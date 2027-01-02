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

# Docker Compose .env treats $foo as interpolation; PBKDF2 digests must use $$.
compose_escape() {
  printf '%s' "$1" | sed 's/\$/$$/g'
}

compose_unescape() {
  printf '%s' "$1" | sed 's/\$\$/$/g'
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
      - openwebui
      - openwebui-admin
      - dozzle-admins
EOF
  chmod 0600 "$users_file"
  printf 'Generated Authelia admin user in %s.\n' "$users_file"
  if [[ $generated == true ]]; then
    printf 'Authelia username: admin\nAuthelia password: %s\n' "$password"
    printf 'The password is saved in %s with mode 0600.\n' "$PROJECT_DIR/.env"
  fi
}

ensure_authelia_oidc_groups() {
  local root users_file
  root=$(data_root)
  users_file="$root/authelia-data/users_database.yml"
  [[ -f $users_file ]] || return 0
  python3 - "$users_file" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
needed = ["openwebui", "openwebui-admin", "dozzle-admins"]
missing = [g for g in needed if f"- {g}" not in text and f"- '{g}'" not in text]
if not missing or "groups:" not in text:
    raise SystemExit(0)
lines = text.splitlines()
out = []
for line in lines:
    out.append(line)
    if line.strip() == "groups:":
        for g in needed:
            out.append(f"      - {g}")
path.write_text("\n".join(out) + "\n")
PY
}

configure_authelia_oidc() {
  local root secrets_dir jwks image secret_plain digest key
  root=$(data_root)
  secrets_dir="$root/authelia-data/secrets/oidc"
  install -d -m 0750 "$root/authelia-data" "$secrets_dir"
  jwks="$root/authelia-data/oidc-jwks.pem"

  if [[ ! -f $jwks ]]; then
    openssl genrsa -out "$jwks" 2048
    chmod 0600 "$jwks"
    printf 'Generated Authelia OIDC JWKS key at %s\n' "$jwks"
  fi
  ln -f "$jwks" "$secrets_dir/jwks.pem" 2>/dev/null || cp -f "$jwks" "$secrets_dir/jwks.pem"

  # Do not call `docker compose config` here — it needs OIDC digests that we
  # are about to create (chicken-and-egg with ${VAR:?} / missing digests).
  image=authelia/authelia:4.39.28
  if [[ -f $PROJECT_DIR/docker-compose.yml ]]; then
    image=$(
      sed -n 's/^[[:space:]]*image:[[:space:]]*authelia\/authelia:\([^[:space:]#]*\).*/authelia\/authelia:\1/p' \
        "$PROJECT_DIR/docker-compose.yml" | head -n1
    )
    image=${image:-authelia/authelia:4.39.28}
  fi

  # Prefer OIDC_HMAC_SECRET; migrate old name if present.
  if [[ -z $(env_value OIDC_HMAC_SECRET) ]]; then
    if [[ -n $(env_value AUTHELIA_OIDC_HMAC_SECRET) ]]; then
      save_env_value OIDC_HMAC_SECRET "$(env_value AUTHELIA_OIDC_HMAC_SECRET)"
    else
      save_env_value OIDC_HMAC_SECRET "$(openssl rand -base64 48 | tr -d '\n')"
    fi
  fi

  for key in \
    OIDC_OPENWEBUI_CLIENT_SECRET \
    OIDC_BESZEL_CLIENT_SECRET \
    OIDC_DOZZLE_CLIENT_SECRET \
    OIDC_VAULTWARDEN_CLIENT_SECRET; do
    if [[ -z $(env_value "$key") ]]; then
      save_env_value "$key" "$(openssl rand -base64 32 | tr -d '\n=/+' | head -c 48)"
    fi
  done

  # Store digests as files Authelia reads via secret filter — never in Compose .env
  # (PBKDF2 digests contain $ and Compose interpolates them away).
  clients_dir="$root/authelia-data/oidc-clients"
  install -d -m 0750 "$clients_dir"
  declare -A client_files=(
    [OPENWEBUI]=open-webui
    [BESZEL]=beszel
    [DOZZLE]=dozzle
    [VAULTWARDEN]=vaultwarden
  )

  docker pull "$image" >/dev/null
  for key in OPENWEBUI BESZEL DOZZLE VAULTWARDEN; do
    secret_plain=$(env_value "OIDC_${key}_CLIENT_SECRET")
    if [[ -z $secret_plain ]]; then
      printf 'Missing OIDC_%s_CLIENT_SECRET after generate\n' "$key" >&2
      return 1
    fi
    digest_file="$clients_dir/${client_files[$key]}.digest"
    if [[ -f $digest_file ]]; then
      existing=$(tr -d '\n' <"$digest_file")
      if [[ $existing == \$pbkdf2-sha512\$* ]]; then
        continue
      fi
    fi
    digest=$(
      docker run --rm -e P="$secret_plain" --entrypoint /bin/sh "$image" -c \
        'authelia crypto hash generate pbkdf2 --variant sha512 --password "$P"' |
        sed -n 's/^Digest: //p' | tail -n 1
    )
    if [[ -z $digest || $digest != \$pbkdf2-sha512\$* ]]; then
      printf 'Failed to hash OIDC client secret for %s\n' "$key" >&2
      return 1
    fi
    printf '%s\n' "$digest" >"$digest_file"
    chmod 0600 "$digest_file"
  done

  for key in OPENWEBUI BESZEL DOZZLE VAULTWARDEN; do
    digest_file="$clients_dir/${client_files[$key]}.digest"
    existing=$(tr -d '\n' <"$digest_file" 2>/dev/null || true)
    if [[ $existing != \$pbkdf2-sha512\$* ]]; then
      printf 'OIDC digest file invalid for %s (%s)\n' "$key" "$digest_file" >&2
      return 1
    fi
  done

  ensure_authelia_oidc_groups
  printf 'Authelia OIDC clients ready: open-webui, beszel, dozzle, vaultwarden.\n'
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

wait_http_ok() {
  # wait_http_ok <service> <url> [attempts]
  local service=$1 url=$2 attempts=${3:-30} _
  for _ in $(seq 1 "$attempts"); do
    if docker compose exec -T "$service" wget -q -O /dev/null "$url" 2>/dev/null; then
      return 0
    fi
    sleep 1
  done
  return 1
}

reload_caddy() {
  # Prefer in-place reload. force-recreate drops every LAN TLS session and shows
  # up in browsers as ERR_CONNECTION_RESET after ./install.sh update.
  # Pass "recreate" to force one container bounce (recover path only).
  local mode=${1:-reload} hosts
  if [[ ! -f $PROJECT_DIR/Caddyfile ]]; then
    printf 'Missing %s/Caddyfile\n' "$PROJECT_DIR" >&2
    return 1
  fi
  hosts=$(grep -E '^[a-zA-Z0-9_.*{}$.-]+[[:space:]]*\{' "$PROJECT_DIR/Caddyfile" | tr -d '{' | xargs || true)
  printf 'Caddyfile hosts: %s\n' "${hosts:-none}"
  if ! grep -q 'openwebui' "$PROJECT_DIR/Caddyfile"; then
    printf 'WARNING: %s/Caddyfile has no openwebui site — sync the git tree before update.\n' "$PROJECT_DIR" >&2
  fi
  if grep -q 'forward_auth' "$PROJECT_DIR/Caddyfile"; then
    docker compose up -d --no-deps authelia >/dev/null
    wait_http_ok authelia http://127.0.0.1:9091/ 15 || true
  fi

  # Reattach to compose network / refresh bind mounts without recreating when possible.
  docker compose up -d --no-deps caddy >/dev/null

  if [[ $mode == recreate ]] || ! wait_http_ok caddy http://127.0.0.1:2019/config/ 10; then
    if [[ $mode == recreate ]]; then
      printf 'Recreating Caddy (explicit recover)...\n' >&2
    else
      printf 'Caddy admin API not up; recreating once...\n' >&2
    fi
    docker compose up -d --force-recreate --no-deps caddy >/dev/null
    sleep 2
  fi

  if docker compose exec -T caddy caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1 &&
    docker compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
    printf 'Caddy config reloaded (container kept).\n'
  else
    printf 'Caddy reload failed after validate; recreating once...\n' >&2
    docker compose up -d --force-recreate --no-deps caddy >/dev/null
    sleep 2
    docker compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile >/dev/null 2>&1 || true
    printf 'Caddy recreated.\n'
  fi
  wait_http_ok caddy http://127.0.0.1:2019/config/ 15 || true
}

export_caddy_root_cert() {
  local root dest attempt
  root=$(data_root)
  dest="$root/caddy-root.crt"

  # Never bounce Caddy just to copy the CA — that caused post-update resets.
  docker compose up -d --no-deps caddy >/dev/null 2>&1 || true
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

wait_core_ready() {
  printf 'Waiting for Homepage + Caddy...\n'
  docker compose up -d --no-deps homepage caddy >/dev/null 2>&1 || true
  wait_http_ok homepage http://127.0.0.1:3000/ 40 ||
    printf 'Warning: Homepage not ready yet.\n' >&2
  wait_http_ok caddy http://127.0.0.1:2019/config/ 20 ||
    printf 'Warning: Caddy admin API not ready yet.\n' >&2
  if docker compose exec -T caddy wget -q -O /dev/null http://homepage:3000/ 2>/dev/null; then
    printf 'Proxy path OK (Caddy → Homepage).\n'
  else
    printf 'Warning: Caddy cannot reach Homepage yet.\n' >&2
  fi
}

ensure_proxy_path() {
  # In-Docker checks only. Do NOT dial LAN_BIND_IP from inside the LXC:
  # hairpin to the published address often fails while real LAN clients work,
  # and treating that as failure used to force-recreate Caddy (browser resets).
  local ok=true
  if ! docker compose exec -T caddy wget -q -O /dev/null http://127.0.0.1:2019/config/ 2>/dev/null; then
    printf 'Caddy admin API: DOWN\n' >&2
    ok=false
  else
    printf 'Caddy admin API: OK\n'
  fi
  if ! docker compose exec -T homepage wget -q -O /dev/null http://127.0.0.1:3000/ 2>/dev/null; then
    printf 'Homepage :3000: DOWN\n' >&2
    ok=false
  else
    printf 'Homepage :3000: OK\n'
  fi
  if ! docker compose exec -T caddy wget -q -O /dev/null http://homepage:3000/ 2>/dev/null; then
    printf 'Caddy → Homepage: DOWN\n' >&2
    ok=false
  else
    printf 'Caddy → Homepage: OK\n'
  fi
  # docker-proxy listening on host (no TLS hairpin required)
  if grep -qE ':443\s' < <(ss -lnt 2>/dev/null); then
    printf 'Host :443 listener: OK\n'
  else
    printf 'Host :443 listener: MISSING\n' >&2
    ok=false
  fi
  [[ $ok == true ]]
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
  printf '\nRestart counts (flapping?):\n'
  docker inspect -f '{{.Name}} restarts={{.RestartCount}} oom={{.State.OOMKilled}} status={{.State.Status}}' \
    caddy homepage authelia 2>/dev/null || true
  printf 'MemAvailable: '
  awk '/MemAvailable:/ {printf "%s kB\n", $2}' /proc/meminfo 2>/dev/null || true
  printf '\nCaddy last logs:\n'
  docker compose logs caddy --tail 40 2>/dev/null || true
  printf '\nHomepage last logs:\n'
  docker compose logs homepage --tail 30 2>/dev/null || true
  printf '\nAuthelia last logs:\n'
  docker compose logs authelia --tail 20 2>/dev/null || true

  if [[ ! -f $ca ]]; then
    export_caddy_root_cert
  fi
  printf '\nCA file: %s (%s)\n' "$ca" "$([[ -f $ca ]] && echo present || echo MISSING)"

  printf '\nDNS from this LXC:\n'
  getent hosts "homepage.$domain" 2>/dev/null || printf 'homepage.%s: NOT RESOLVED\n' "$domain"
  getent hosts "$bind_ip" 2>/dev/null || true

  printf '\nHomepage env HOMEPAGE_ALLOWED_HOSTS=%s\n' \
    "$(docker compose exec -T homepage sh -c 'printf %s "$HOMEPAGE_ALLOWED_HOSTS"' 2>/dev/null || echo unknown)"

  for host in \
    "homepage.$domain" \
    "$bind_ip" \
    "auth.$domain" \
    "openwebui.$domain"; do
    printf '\n--- %s ---\n' "$host"
    getent hosts "$host" 2>/dev/null || true
    if echo | openssl s_client -connect "${bind_ip}:443" -servername "$host" -tls1_2 2>/dev/null |
      openssl x509 -noout -subject -issuer -dates 2>/dev/null; then
      printf 'TLS handshake: OK\n'
    else
      printf 'TLS handshake: FAILED\n'
      continue
    fi
    # Prefer probing via the Caddy container (avoids LXC hairpin/NAT + missing curl).
    code=$(
      docker compose exec -T caddy wget -qSO- \
        --header="Host: $host" \
        "http://127.0.0.1/" 2>&1 |
        sed -n 's/^\s*HTTP\/[0-9.]* //p' | head -n1 | awk '{print $1}'
    )
    if [[ -z $code ]]; then
      code=$(
        python3 - "$bind_ip" "$host" <<'PY' 2>/dev/null || true
import socket, ssl, sys
ip, server_name = sys.argv[1], sys.argv[2]
ctx = ssl.create_default_context()
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE
with socket.create_connection((ip, 443), timeout=5) as raw:
    with ctx.wrap_socket(raw, server_hostname=server_name) as sock:
        req = (
            f"GET / HTTP/1.1\r\nHost: {server_name}\r\n"
            "Connection: close\r\nUser-Agent: ha-diagnose\r\n\r\n"
        )
        sock.sendall(req.encode())
        data = sock.recv(256).decode("latin1", "replace")
print(data.split(" ", 2)[1] if data.startswith("HTTP/") else f"raw:{data[:40]!r}")
PY
      )
    fi
    printf 'HTTP status: %s\n' "${code:-failed}"
  done

  printf '\nIf HTTP status is 200/30x here but the browser fails: install %s as a trusted root CA.\n' "$ca"
  printf 'If HTTP status failed: check homepage/caddy logs and HOMEPAGE_ALLOWED_HOSTS.\n'
}

compose_profiles=()
if [[ -n $(env_value TAILSCALE_AUTHKEY) ]]; then
  compose_profiles+=(--profile tailscale)
fi
if [[ -n $(env_value BESZEL_AGENT_TOKEN) && -n $(env_value BESZEL_AGENT_KEY) ]]; then
  compose_profiles+=(--profile beszel-agent)
fi
if [[ -n $(env_value DIUN_NTFY_TOKEN) ]]; then
  compose_profiles+=(--profile diun)
fi

recover_core() {
  # Restore the proxy path without depending on Authelia/OIDC health.
  printf 'Stopping crash-loop optional services and restoring proxy path...\n'
  docker compose stop beszel-agent diun 2>/dev/null || true
  docker compose rm -f beszel-agent diun 2>/dev/null || true
  docker compose up -d --no-deps homepage ntfy caddy
  sleep 1
  reload_caddy recreate
  wait_core_ready
  ensure_proxy_path || true
  printf '\nCaddy logs:\n'
  docker compose logs caddy --tail 20 2>/dev/null || true
  printf '\nAuthelia (OIDC only):\n'
  docker compose ps authelia 2>/dev/null || true
  printf '\nCompose ps:\n'
  docker compose ps 2>/dev/null || true
  printf '\nInternal probes:\n'
  docker compose exec -T homepage wget -qSO- http://127.0.0.1:3000/ 2>&1 | head -10 || true
  docker compose exec -T caddy wget -qSO- http://homepage:3000/ 2>&1 | head -10 || true
  printf '\n'
  diagnose_tls
}

case "$action" in
install | update)
  prepare_dozzle_data
  configure_authelia_user
  configure_authelia_oidc
  docker compose "${compose_profiles[@]}" pull
  configure_dozzle_auth
  # Model pull is heavy; only on install or when explicitly requested.
  if [[ $action == install || $(env_value OLLAMA_AUTO_PULL) == true ]]; then
    pull_model
  fi
  # Keep Caddy outside the mass recreate so :443 stays up across update.
  docker compose up -d --no-deps caddy >/dev/null
  mapfile -t app_services < <(
    docker compose "${compose_profiles[@]}" config --services 2>/dev/null | grep -v '^caddy$' || true
  )
  if ((${#app_services[@]} > 0)); then
    docker compose "${compose_profiles[@]}" up -d --build --remove-orphans -- "${app_services[@]}"
  else
    docker compose "${compose_profiles[@]}" up -d --build --remove-orphans
  fi
  # Reattach Caddy to the compose network if apps recreated it (no bounce).
  docker compose up -d --no-deps caddy >/dev/null
  configure_diun_ntfy
  # Recompute profiles after diun token may have been created.
  compose_profiles=()
  if [[ -n $(env_value TAILSCALE_AUTHKEY) ]]; then
    compose_profiles+=(--profile tailscale)
  fi
  if [[ -n $(env_value BESZEL_AGENT_TOKEN) && -n $(env_value BESZEL_AGENT_KEY) ]]; then
    compose_profiles+=(--profile beszel-agent)
  fi
  if [[ -n $(env_value DIUN_NTFY_TOKEN) ]]; then
    compose_profiles+=(--profile diun)
  fi
  if [[ -n $(env_value DIUN_NTFY_TOKEN) ]]; then
    docker compose "${compose_profiles[@]}" up -d diun
  else
    printf 'Diun profile idle (no DIUN_NTFY_TOKEN yet).\n'
  fi
  reload_caddy
  export_caddy_root_cert
  wait_core_ready
  if ! ensure_proxy_path; then
    printf 'Proxy path degraded after update (not force-bouncing Caddy).\n' >&2
    printf 'Run: bash /opt/ha/scripts/stack.sh recover\n' >&2
  fi
  printf 'Optional profiles: tailscale=%s beszel-agent=%s diun=%s\n' \
    "$([[ -n $(env_value TAILSCALE_AUTHKEY) ]] && echo on || echo off)" \
    "$([[ -n $(env_value BESZEL_AGENT_TOKEN) && -n $(env_value BESZEL_AGENT_KEY) ]] && echo on || echo off)" \
    "$([[ -n $(env_value DIUN_NTFY_TOKEN) ]] && echo on || echo off)"
  domain=$(env_value LAN_DOMAIN)
  domain=${domain:-homelab.home.arpa}
  printf 'OIDC ready: openwebui, dozzle, vaultwarden (auto); beszel (finish in UI).\n'
  printf '  https://openwebui.%s  https://dozzle.%s  https://vaultwarden.%s\n' \
    "$domain" "$domain" "$domain"
  printf 'Caddy was not force-recreated on success. Browser reset after update → hard-refresh; install caddy-root.crt if cert errors.\n'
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
