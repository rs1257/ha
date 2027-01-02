#!/usr/bin/env bash
# Run on the Proxmox host. Registers HAOS VM + services LXC with ha-manager so
# Summary → HA State is not "none" (shows started / error / …).
set -Eeuo pipefail

PERSIST_ROOT=${PERSIST_ROOT:-/var/lib/ha-proxmox-stack}
STATE_FILE=${STATE_FILE:-$PERSIST_ROOT/state}
HEALTH_DIR=${HEALTH_DIR:-$PERSIST_ROOT/health}
HA_GROUP=${HA_GROUP:-ha-stack}
NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)

if [[ -f $STATE_FILE ]]; then
  # shellcheck disable=SC1090
  source "$STATE_FILE"
fi

HA_VM_ID=${HA_VM_ID:-}
SERVICES_CT_ID=${SERVICES_CT_ID:-}

install -d -m 0755 "$HEALTH_DIR"

# Summary "HA State" comes from pve-ha-manager. Opt-in only: single-node HA
# restarts have caused full guest bounces / browser connection resets.
ensure_ha_resources() {
  local node cfg sid enable
  enable=${ENABLE_PROXMOX_HA:-false}
  if [[ -f $PERSIST_ROOT/data/.env ]]; then
    enable=$(sed -n 's/^ENABLE_PROXMOX_HA=//p' "$PERSIST_ROOT/data/.env" | tail -n1)
    enable=${enable:-false}
  fi
  if [[ $enable != true && $enable != 1 ]]; then
    # Remove prior managed resources so HA State stops restarting guests.
    if command -v ha-manager >/dev/null 2>&1; then
      cfg=$(ha-manager config 2>/dev/null || true)
      if [[ -n $HA_VM_ID ]] && grep -qF "vm:${HA_VM_ID}" <<<"$cfg"; then
        ha-manager remove "vm:${HA_VM_ID}" 2>/dev/null || true
      fi
      if [[ -n $SERVICES_CT_ID ]] && grep -qF "ct:${SERVICES_CT_ID}" <<<"$cfg"; then
        ha-manager remove "ct:${SERVICES_CT_ID}" 2>/dev/null || true
      fi
    fi
    return 0
  fi

  command -v ha-manager >/dev/null 2>&1 || {
    printf 'ha-manager not found; skip HA State registration.\n' >&2
    return 0
  }

  node=$(hostname -s 2>/dev/null || hostname)
  cfg=$(ha-manager config 2>/dev/null || true)

  if ! grep -qE "^group:[[:space:]]*${HA_GROUP}\b" <<<"$cfg"; then
    ha-manager groupadd "$HA_GROUP" --nodes "$node" --restricted 0 --nofailback ||
      ha-manager groupset "$HA_GROUP" --nodes "$node" --restricted 0 --nofailback || true
  fi

  cfg=$(ha-manager config 2>/dev/null || true)

  if [[ -n $HA_VM_ID ]] && qm status "$HA_VM_ID" >/dev/null 2>&1; then
    sid="vm:${HA_VM_ID}"
    if ! grep -qF "$sid" <<<"$cfg"; then
      ha-manager add "$sid" \
        --group "$HA_GROUP" \
        --state started \
        --max_restart 0 \
        --max_relocate 0 2>/dev/null || true
    fi
  fi

  if [[ -n $SERVICES_CT_ID ]] && pct status "$SERVICES_CT_ID" >/dev/null 2>&1; then
    sid="ct:${SERVICES_CT_ID}"
    if ! grep -qF "$sid" <<<"$cfg"; then
      ha-manager add "$sid" \
        --group "$HA_GROUP" \
        --state started \
        --max_restart 0 \
        --max_relocate 0 2>/dev/null || true
    fi
  fi
}

print_ha_state() {
  command -v ha-manager >/dev/null 2>&1 || return 0
  printf '\nProxmox HA manager status:\n'
  ha-manager status 2>/dev/null || true
}

status_line() {
  local name=$1
  local state=$2
  local detail=$3
  printf '%s|%s|%s\n' "$name" "$state" "$detail"
}

haos_health() {
  local state=DOWN detail="VM id not configured" agent=no ha_http=skip

  if [[ -z $HA_VM_ID ]]; then
    status_line haos "$state" "$detail"
    return
  fi
  if ! qm status "$HA_VM_ID" >/dev/null 2>&1; then
    status_line haos DOWN "VM $HA_VM_ID missing"
    return
  fi

  local qm_status
  qm_status=$(qm status "$HA_VM_ID" 2>/dev/null | awk '{print $2}')
  if [[ $qm_status != running ]]; then
    status_line haos DOWN "qm status=$qm_status"
    return
  fi

  if qm guest cmd "$HA_VM_ID" ping >/dev/null 2>&1; then
    agent=yes
  else
    agent=no
  fi

  # Optional HTTP probe if URL known from services .env
  local ha_url=""
  if [[ -f $PERSIST_ROOT/data/.env ]]; then
    ha_url=$(sed -n 's/^HOME_ASSISTANT_DOCKER_URL=//p' "$PERSIST_ROOT/data/.env" | tail -n1)
  fi
  if [[ -n $ha_url ]]; then
    if curl -fsS -m 5 -o /dev/null "$ha_url" 2>/dev/null ||
      curl -fsS -m 5 -o /dev/null "${ha_url%/}/api/" 2>/dev/null; then
      ha_http=ok
    else
      ha_http=fail
    fi
  fi

  if [[ $agent == yes && $ha_http != fail ]]; then
    state=OK
  elif [[ $agent == yes || $ha_http == ok ]]; then
    state=DEGRADED
  else
    state=DEGRADED
  fi
  detail="running agent=$agent http=$ha_http"
  status_line haos "$state" "$detail"
}

services_health() {
  local state=DOWN detail="CT id not configured"

  if [[ -z $SERVICES_CT_ID ]]; then
    status_line services "$state" "$detail"
    return
  fi
  if ! pct status "$SERVICES_CT_ID" >/dev/null 2>&1; then
    status_line services DOWN "CT $SERVICES_CT_ID missing"
    return
  fi

  local ct_status
  ct_status=$(pct status "$SERVICES_CT_ID" 2>/dev/null | awk '{print $2}')
  if [[ $ct_status != running ]]; then
    status_line services DOWN "pct status=$ct_status"
    return
  fi

  local ps_out healthy=0 unhealthy=0 starting=0 total=0
  ps_out=$(
    pct exec "$SERVICES_CT_ID" -- bash -lc \
      'cd /opt/ha 2>/dev/null && docker compose ps --format json 2>/dev/null' || true
  )

  if [[ -z $ps_out ]]; then
    # Fallback: any docker ps
    if grep -q . < <(pct exec "$SERVICES_CT_ID" -- docker ps -q 2>/dev/null); then
      status_line services DEGRADED "running (compose ps unavailable)"
    else
      status_line services DOWN "no docker containers"
    fi
    return
  fi

  # docker compose ps --format json may be JSONL (one object per line)
  while IFS= read -r line; do
    [[ -z $line ]] && continue
    total=$((total + 1))
    health=$(printf '%s' "$line" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); print((d.get("Health") or d.get("State") or "").lower())' 2>/dev/null || echo "")
    # Order matters: *healthy* would also match unhealthy.
    case "$health" in
    *unhealthy*) unhealthy=$((unhealthy + 1)) ;;
    *starting*) starting=$((starting + 1)) ;;
    *healthy*) healthy=$((healthy + 1)) ;;
    *running*) healthy=$((healthy + 1)) ;; # no healthcheck = treat running as ok
    *) ;;
    esac
  done <<<"$ps_out"

  if ((total == 0)); then
    state=DOWN
    detail="no compose services"
  elif ((unhealthy > 0)); then
    state=DEGRADED
    detail="containers=$total healthy=$healthy unhealthy=$unhealthy starting=$starting"
  elif ((starting > 0 && healthy == 0)); then
    state=DEGRADED
    detail="starting containers=$total"
  else
    state=OK
    detail="containers=$total healthy_or_running=$healthy starting=$starting"
  fi
  status_line services "$state" "$detail"
}

clear_descriptions() {
  # One-shot cleanup if a prior version wrote Notes; keep user blank.
  if [[ -n $HA_VM_ID ]] && qm status "$HA_VM_ID" >/dev/null 2>&1; then
    if grep -q '^description:.*ha-proxmox-stack' < <(qm config "$HA_VM_ID" 2>/dev/null); then
      qm set "$HA_VM_ID" -description "" >/dev/null 2>&1 || true
    fi
  fi
  if [[ -n $SERVICES_CT_ID ]] && pct status "$SERVICES_CT_ID" >/dev/null 2>&1; then
    if grep -q '^description:.*ha-proxmox-stack' < <(pct config "$SERVICES_CT_ID" 2>/dev/null); then
      pct set "$SERVICES_CT_ID" -description "" >/dev/null 2>&1 || true
    fi
  fi
}

main() {
  ensure_ha_resources
  clear_descriptions

  {
    haos_health
    services_health
  } >"$HEALTH_DIR/latest.tsv"

  cp -f "$HEALTH_DIR/latest.tsv" "$HEALTH_DIR/latest-$NOW.tsv" 2>/dev/null || true
  find "$HEALTH_DIR" -name 'latest-*.tsv' -mtime +2 -delete 2>/dev/null || true

  printf 'Proxmox health @ %s\n' "$NOW"
  column -t -s '|' "$HEALTH_DIR/latest.tsv" 2>/dev/null || cat "$HEALTH_DIR/latest.tsv"
  print_ha_state
}

main "$@"
