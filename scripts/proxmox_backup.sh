#!/usr/bin/env bash
# Run on the Proxmox host. Snapshot-backup HAOS into PERSIST_ROOT/backups and
# prune old vzdump archives. App/Docker data is backed up via Backrest in the
# services LXC (https://backrest.<LAN_DOMAIN>/).
set -Eeuo pipefail

PERSIST_ROOT=${PERSIST_ROOT:-/var/lib/ha-proxmox-stack}
STATE_FILE=${STATE_FILE:-$PERSIST_ROOT/state}
BACKUP_DIR=${BACKUP_DIR:-$PERSIST_ROOT/backups}
# Keep this many HAOS vzdump archives (newest first).
HAOS_BACKUP_KEEP=${HAOS_BACKUP_KEEP:-3}
# snapshot = online; stop = cold (uninstall uses stop separately).
HAOS_VZDUMP_MODE=${HAOS_VZDUMP_MODE:-snapshot}

if [[ -f $STATE_FILE ]]; then
  # shellcheck disable=SC1090
  source "$STATE_FILE"
fi

HA_VM_ID=${HA_VM_ID:-}

if [[ -z $HA_VM_ID ]]; then
  printf 'No HA_VM_ID in %s; skip HAOS vzdump.\n' "$STATE_FILE" >&2
  exit 0
fi

if ! command -v vzdump >/dev/null 2>&1; then
  printf 'vzdump not found; not a Proxmox host?\n' >&2
  exit 1
fi

if ! qm status "$HA_VM_ID" >/dev/null 2>&1; then
  printf 'HAOS VM %s not found; skip vzdump.\n' "$HA_VM_ID" >&2
  exit 0
fi

install -d -m 0750 "$BACKUP_DIR"

printf 'HAOS vzdump vm:%s mode=%s -> %s\n' "$HA_VM_ID" "$HAOS_VZDUMP_MODE" "$BACKUP_DIR"
vzdump "$HA_VM_ID" \
  --mode "$HAOS_VZDUMP_MODE" \
  --compress zstd \
  --dumpdir "$BACKUP_DIR" \
  --remove 0

# Prune older archives; keep HAOS_BACKUP_KEEP newest matching this VM.
mapfile -t archives < <(
  find "$BACKUP_DIR" -maxdepth 1 -type f \
    \( -name "vzdump-qemu-${HA_VM_ID}-*.vma.zst" -o -name "vzdump-qemu-${HA_VM_ID}-*.vma.lzo" \
    -o -name "vzdump-qemu-${HA_VM_ID}-*.vma.gz" -o -name "vzdump-qemu-${HA_VM_ID}-*.tar.zst" \
    -o -name "vzdump-qemu-${HA_VM_ID}-*.tar.lzo" -o -name "vzdump-qemu-${HA_VM_ID}-*.tar.gz" \) \
    -printf '%T@ %p\n' 2>/dev/null | sort -nr | awk '{print $2}'
)

if ((${#archives[@]} > HAOS_BACKUP_KEEP)); then
  for old in "${archives[@]:HAOS_BACKUP_KEEP}"; do
    printf 'Prune old HAOS backup: %s\n' "$old"
    rm -f -- "$old"
    rm -f -- "${old%.vma.*}.log" "${old%.tar.*}.log" 2>/dev/null || true
  done
fi

printf 'HAOS backups retained: %s (keep=%s)\n' \
  "$(find "$BACKUP_DIR" -maxdepth 1 -type f -name "vzdump-qemu-${HA_VM_ID}-*" 2>/dev/null | wc -l | tr -d ' ')" \
  "$HAOS_BACKUP_KEEP"
