#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR=/opt/ha
cd "$PROJECT_DIR"

action=${1:-update}

env_value() {
  local key=$1
  sed -n "s/^${key}=//p" "$PROJECT_DIR/.env" | tail -n 1
}

data_root() {
  local root=${DATA_ROOT:-}
  if [[ -z $root ]]; then
    root=$(env_value DATA_ROOT)
  fi
  printf '%s\n' "${root:-.}"
}

save_env_value() {
  local key=$1
  local value=$2
  local env_file temp_file line found=false
  env_file=$(readlink -f "$PROJECT_DIR/.env")
  temp_file=$(mktemp "$env_file.XXXXXX")

  while IFS= read -r line || [[ -n $line ]]; do
    case "$line" in
    "${key}="*)
      if [[ $found == false ]]; then
        printf '%s=%s\n' "$key" "$value" >>"$temp_file"
        found=true
      fi
      ;;
    *) printf '%s\n' "$line" >>"$temp_file" ;;
    esac
  done <"$env_file"
  if [[ $found == false ]]; then
    printf '%s=%s\n' "$key" "$value" >>"$temp_file"
  fi

  chmod 0600 "$temp_file"
  mv -f "$temp_file" "$env_file"
}

pull_model() {
  local model attempt
  model=$(env_value OLLAMA_MODEL)
  model=${model:-llama3.2}

  docker compose up -d ollama
  for attempt in {1..60}; do
    if docker compose exec -T ollama ollama list >/dev/null 2>&1; then
      docker compose exec -T ollama ollama pull "$model"
      return
    fi
    sleep 2
  done
  printf 'Ollama did not become ready after %s attempts.\n' "$attempt" >&2
  return 1
}

prepare_dozzle_data() {
  local root data_dir existing_files
  root=$(data_root)
  data_dir="$root/dozzle-data"
  install -d -m 0755 "$data_dir"

  if docker inspect --type container dozzle >/dev/null 2>&1; then
    existing_files=$(find "$data_dir" -mindepth 1 -maxdepth 1 -print -quit)
    if [[ -z $existing_files ]]; then
      docker cp -a dozzle:/data/. "$data_dir/"
    fi
  fi
}

configure_dozzle_auth() {
  local root data_dir users_file password users_tmp generated
  root=$(data_root)
  data_dir="$root/dozzle-data"
  users_file="$data_dir/users.yml"
  if [[ -f $users_file ]]; then
    printf 'Using existing Dozzle users file: %s\n' "$users_file"
    return 0
  fi

  password=$(env_value DOZZLE_ADMIN_PASSWORD)
  if [[ -z $password ]]; then
    password=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
    save_env_value DOZZLE_ADMIN_PASSWORD "$password"
    generated=true
  else
    generated=false
  fi

  users_tmp=$(mktemp "$data_dir/.users.yml.XXXXXX")
  if ! printf '%s\n' "$password" |
    docker compose run --rm --no-deps --name "dozzle-auth-generator-$$" -i -T \
      dozzle generate admin --name Admin --user-roles none >"$users_tmp"; then
    rm -f -- "$users_tmp"
    return 1
  fi
  chmod 0644 "$users_tmp"
  mv -f "$users_tmp" "$users_file"
  printf 'Generated the Dozzle admin account in %s.\n' "$users_file"
  if [[ $generated == true ]]; then
    printf 'Dozzle username: admin\nDozzle password: %s\n' "$password"
    printf 'The password is saved in %s with mode 0600.\n' "$PROJECT_DIR/.env"
  fi
}

configure_authelia_user() {
  local root users_file password hash_line generated image
  root=$(data_root)
  install -d -m 0750 "$root/authelia-data"
  users_file="$root/authelia-data/users_database.yml"
  if [[ -d $users_file ]]; then
    printf 'Removing invalid Authelia users path (Docker created a directory): %s\n' "$users_file" >&2
    rm -rf -- "$users_file"
  fi
  if [[ -f $users_file ]]; then
    printf 'Using existing Authelia users file: %s\n' "$users_file"
    return 0
  fi

  password=$(env_value AUTHELIA_PASSWORD)
  if [[ -z $password || $password == replace-with-* ]]; then
    password=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
    save_env_value AUTHELIA_PASSWORD "$password"
    generated=true
  else
    generated=false
  fi

  image=$(
    docker compose config --format json 2>/dev/null |
      python3 -c 'import json,sys; s=json.load(sys.stdin)["services"]["authelia"]["image"]; print(s)' \
        2>/dev/null || true
  )
  image=${image:-authelia/authelia:4.39.28}
  docker pull "$image" >/dev/null
  hash_line=$(
    docker run --rm -e AUTHELIA_HASH_PASSWORD="$password" --entrypoint /bin/sh "$image" -c \
      'authelia crypto hash generate argon2 --password "$AUTHELIA_HASH_PASSWORD"' |
      sed -n 's/^Digest: //p' | tail -n 1
  )
  if [[ -z $hash_line ]]; then
    printf 'Failed to generate Authelia password hash.\n' >&2
    return 1
  fi

  cat >"$users_file" <<EOF
---
users:
  admin:
    disabled: false
    displayname: Admin
    password: "$hash_line"
    email: admin@localhost
    groups:
      - admins
EOF
  chmod 0600 "$users_file"
  printf 'Generated Authelia admin user in %s.\n' "$users_file"
  if [[ $generated == true ]]; then
    printf 'Authelia username: admin\nAuthelia password: %s\n' "$password"
    printf 'The password is saved in %s with mode 0600.\n' "$PROJECT_DIR/.env"
  fi
}

configure_diun_ntfy() {
  local token topic password attempt
  topic=$(env_value DIUN_NTFY_TOPIC)
  topic=${topic:-diun}
  token=$(env_value DIUN_NTFY_TOKEN)
  if [[ -n $token ]]; then
    printf 'Using existing Diun ntfy token.\n'
    return 0
  fi

  docker compose up -d ntfy >/dev/null
  for attempt in {1..30}; do
    if docker compose exec -T ntfy wget -q -O /dev/null http://127.0.0.1:80/v1/health 2>/dev/null ||
      docker compose exec -T ntfy ntfy user list >/dev/null 2>&1; then
      break
    fi
    sleep 1
  done

  password=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
  if ! grep -qE '(^| )diun( |$)' < <(docker compose exec -T ntfy ntfy user list 2>/dev/null); then
    docker compose exec -T -e NTFY_PASSWORD="$password" ntfy \
      ntfy user add --role=user diun >/dev/null
  fi
  docker compose exec -T ntfy ntfy access diun "$topic" write-only >/dev/null || true

  token=$(
    docker compose exec -T ntfy ntfy token add diun 2>/dev/null |
      sed -n 's/.*\(tk_[A-Za-z0-9]*\).*/\1/p' | tail -n 1
  )
  if [[ -z $token ]]; then
    token=$(
      docker compose exec -T ntfy ntfy token list diun 2>/dev/null |
        sed -n 's/.*\(tk_[A-Za-z0-9]*\).*/\1/p' | tail -n 1
    )
  fi
  if [[ -z $token ]]; then
    printf 'Warning: could not create ntfy token for Diun; set DIUN_NTFY_TOKEN manually.\n' >&2
    return 0
  fi

  save_env_value DIUN_NTFY_TOKEN "$token"
  save_env_value DIUN_NTFY_TOPIC "$topic"
  printf 'Configured Diun ntfy topic %s with a write token.\n' "$topic"
}

reload_caddy() {
  # Caddyfile is bind-mounted. `caddy reload` is a no-op when the in-container
  # file never changed (stale /opt/ha). Always recreate so the current bind
  # mount is attached, then reload from that file.
  local hosts
  if [[ ! -f $PROJECT_DIR/Caddyfile ]]; then
    printf 'Missing %s/Caddyfile\n' "$PROJECT_DIR" >&2
    return 1
  fi
  hosts=$(grep -E '^[a-zA-Z0-9_.*{}$.-]+[[:space:]]*\{' "$PROJECT_DIR/Caddyfile" | tr -d '{' | xargs || true)
  printf 'Caddyfile hosts: %s\n' "${hosts:-none}"
  if ! grep -q 'openwebui' "$PROJECT_DIR/Caddyfile"; then
    printf 'WARNING: %s/Caddyfile has no openwebui site — sync the git tree before update.\n' "$PROJECT_DIR" >&2
  fi
  docker compose up -d --force-recreate --no-deps caddy
  sleep 2
  if docker compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
    printf 'Recreated and reloaded Caddy.\n'
  else
    printf 'Caddy recreated (reload skipped/failed).\n'
  fi
}

export_caddy_root_cert() {
  local root dest attempt
  root=$(data_root)
  dest="$root/caddy-root.crt"

  reload_caddy || docker compose up -d caddy >/dev/null
  for attempt in {1..30}; do
    if docker compose exec -T caddy \
      test -f /data/caddy/pki/authorities/local/root.crt; then
      docker compose cp \
        caddy:/data/caddy/pki/authorities/local/root.crt \
        "$dest"
      chmod 0644 "$dest" || true
      printf 'Caddy root CA exported to %s (install on client devices).\n' "$dest"
      return 0
    fi
    sleep 1
  done
  printf 'Warning: Caddy root CA not ready; skip export to %s.\n' "$dest" >&2
  return 0
}

diagnose_tls() {
  local domain bind_ip host ca
  domain=$(env_value LAN_DOMAIN)
  domain=${domain:-homelab.home.arpa}
  bind_ip=$(env_value LAN_BIND_IP)
  bind_ip=${bind_ip:-127.0.0.1}
  ca="$(data_root)/caddy-root.crt"

  printf 'LAN_DOMAIN=%s LAN_BIND_IP=%s\n' "$domain" "$bind_ip"
  printf 'On-disk Caddyfile sites:\n'
  if [[ -f $PROJECT_DIR/Caddyfile ]]; then
    grep -E '^[a-zA-Z0-9_.*{}$.-]+[[:space:]]*\{' "$PROJECT_DIR/Caddyfile" | sed 's/[[:space:]]*{//' || true
    printf 'openwebui present in file: %s\n' "$(grep -q openwebui "$PROJECT_DIR/Caddyfile" && echo yes || echo NO)"
  else
    printf 'MISSING %s/Caddyfile\n' "$PROJECT_DIR"
  fi
  printf 'In-container Caddyfile sites:\n'
  docker compose exec -T caddy sh -c 'grep -E "^[a-zA-Z0-9_.*{}$.-]+[[:space:]]*\\{" /etc/caddy/Caddyfile 2>/dev/null | sed "s/[[:space:]]*{//"' || true
  printf 'openwebui present in container: %s\n' \
    "$(docker compose exec -T caddy grep -q openwebui /etc/caddy/Caddyfile 2>/dev/null && echo yes || echo NO)"

  docker compose ps caddy authelia homepage open-webui vaultwarden uptime-kuma beszel 2>/dev/null || true
  printf '\nCaddy last logs:\n'
  docker compose logs caddy --tail 40 2>/dev/null || true
  printf '\nAuthelia last logs:\n'
  docker compose logs authelia --tail 20 2>/dev/null || true

  if [[ ! -f $ca ]]; then
    export_caddy_root_cert
  fi
  printf '\nCA file: %s (%s)\n' "$ca" "$([[ -f $ca ]] && echo present || echo MISSING)"

  for host in \
    "homepage.$domain" \
    "auth.$domain" \
    "openwebui.$domain" \
    "vaultwarden.$domain" \
    "uptime.$domain" \
    "beszel.$domain"; do
    printf '\n--- %s ---\n' "$host"
    getent hosts "$host" 2>/dev/null || true
    # Handshake only; do not require CA trust inside the LXC.
    if echo | openssl s_client -connect "${bind_ip}:443" -servername "$host" -tls1_2 2>/dev/null |
      openssl x509 -noout -subject -issuer -dates 2>/dev/null; then
      printf 'TLS handshake: OK\n'
    else
      printf 'TLS handshake: FAILED (no cert for this name — Caddyfile likely stale)\n'
    fi
  done

  printf '\nIf openwebui is NO in the Caddyfile above, run ./install.sh update from the\n'
  printf 'git checkout that contains the new hosts, then re-run diagnose-tls.\n'
  printf 'If handshake is OK but browsers fail: install %s as a trusted root CA.\n' "$ca"
}

compose_profiles=()
# Optional stacks (off by default on ~12 GiB Proxmox hosts).
# COMPOSE_PROFILES in .env may list: ai,obsidian,tailscale
profiles_csv=$(env_value COMPOSE_PROFILES)
if [[ -n $profiles_csv ]]; then
  IFS=',' read -r -a _profile_items <<<"$profiles_csv"
  for _p in "${_profile_items[@]}"; do
    _p=${_p// /}
    [[ -n $_p ]] && compose_profiles+=(--profile "$_p")
  done
fi
if [[ -n $(env_value TAILSCALE_AUTHKEY) ]]; then
  compose_profiles+=(--profile tailscale)
fi
if [[ $(env_value ENABLE_AI) == true || $(env_value ENABLE_AI) == 1 ]]; then
  compose_profiles+=(--profile ai)
fi
if [[ $(env_value ENABLE_OBSIDIAN) == true || $(env_value ENABLE_OBSIDIAN) == 1 ]]; then
  compose_profiles+=(--profile obsidian)
fi

recover_core() {
  # Free RAM so Caddy stays up. On a 12 GiB host, AI/Obsidian must not run with
  # the full core stack or the LXC OOMs (timeouts / connection resets).
  printf 'Stopping heavy optional services (ai/obsidian profiles)...\n'
  docker compose --profile ai --profile obsidian stop \
    ollama open-webui assistant-api obsidian 2>/dev/null || true
  docker compose stop beszel-agent diun 2>/dev/null || true
  docker compose up -d \
    caddy homepage ntfy dozzle vaultwarden uptime-kuma adguardhome n8n beszel
  reload_caddy
  printf '\nHost memory:\n'
  free -h 2>/dev/null || true
  printf '\nContainer stats:\n'
  docker stats --no-stream 2>/dev/null || true
  printf '\n'
  diagnose_tls
  printf '\nCore stack only. On a 12 GiB Proxmox box prefer:\n'
  printf '  HAOS ~2 GiB, services LXC ~7 GiB, leave ~2–3 GiB for Proxmox.\n'
  printf 'Enable AI only when needed (and stop Obsidian first):\n'
  printf '  ENABLE_AI=true in .env, then: docker compose --profile ai up -d\n'
}

case "$action" in
install | update)
  prepare_dozzle_data
  configure_authelia_user
  docker compose "${compose_profiles[@]}" pull
  configure_dozzle_auth
  # Model pull is heavy; only on install or when explicitly requested.
  if [[ $action == install || $(env_value OLLAMA_AUTO_PULL) == true ]]; then
    pull_model
  fi
  docker compose "${compose_profiles[@]}" up -d --build --remove-orphans
  configure_diun_ntfy
  docker compose "${compose_profiles[@]}" up -d diun
  reload_caddy
  export_caddy_root_cert
  if [[ ${#compose_profiles[@]} -eq 0 ]]; then
    printf 'Tailscale profile idle (set TAILSCALE_AUTHKEY in .env to enable).\n'
  fi
  ;;
status)
  docker compose "${compose_profiles[@]}" ps
  ;;
diagnose-tls)
  diagnose_tls
  ;;
recover)
  recover_core
  ;;
uninstall)
  docker compose --profile tailscale down
  ;;
*)
  echo "Usage: $0 {install|update|status|diagnose-tls|recover|uninstall}" >&2
  exit 2
  ;;
esac
