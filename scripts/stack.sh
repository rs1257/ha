#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR=/opt/ha
cd "$PROJECT_DIR"

action=${1:-update}

pull_model() {
  local model attempt
  model=$(sed -n 's/^OLLAMA_MODEL=//p' "$PROJECT_DIR/.env" | tail -n 1)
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
  local data_root data_dir existing_files
  data_root=${DATA_ROOT:-}
  if [[ -z $data_root ]]; then
    data_root=$(sed -n 's/^DATA_ROOT=//p' "$PROJECT_DIR/.env" | tail -n 1)
  fi
  data_root=${data_root:-.}
  data_dir="$data_root/dozzle-data"
  install -d -m 0755 "$data_dir"

  if docker inspect --type container dozzle >/dev/null 2>&1; then
    existing_files=$(find "$data_dir" -mindepth 1 -maxdepth 1 -print -quit)
    if [[ -z $existing_files ]]; then
      docker cp -a dozzle:/data/. "$data_dir/"
    fi
  fi
}

save_dozzle_password() {
  local password env_file temp_file line found=false
  password=$1
  env_file=$(readlink -f "$PROJECT_DIR/.env")
  temp_file=$(mktemp "$env_file.XXXXXX")

  while IFS= read -r line || [[ -n $line ]]; do
    case "$line" in
    DOZZLE_ADMIN_PASSWORD=*)
      if [[ $found == false ]]; then
        printf 'DOZZLE_ADMIN_PASSWORD=%s\n' "$password" >>"$temp_file"
        found=true
      fi
      ;;
    *) printf '%s\n' "$line" >>"$temp_file" ;;
    esac
  done <"$env_file"
  if [[ $found == false ]]; then
    printf 'DOZZLE_ADMIN_PASSWORD=%s\n' "$password" >>"$temp_file"
  fi

  chmod 0600 "$temp_file"
  mv -f "$temp_file" "$env_file"
}

configure_dozzle_auth() {
  local data_root data_dir users_file password users_tmp generated
  data_root=${DATA_ROOT:-}
  if [[ -z $data_root ]]; then
    data_root=$(sed -n 's/^DATA_ROOT=//p' "$PROJECT_DIR/.env" | tail -n 1)
  fi
  data_root=${data_root:-.}
  data_dir="$data_root/dozzle-data"
  users_file="$data_dir/users.yml"
  if [[ -f $users_file ]]; then
    printf 'Using existing Dozzle users file: %s\n' "$users_file"
    return 0
  fi

  password=$(sed -n 's/^DOZZLE_ADMIN_PASSWORD=//p' "$PROJECT_DIR/.env" | tail -n 1)
  if [[ -z $password ]]; then
    password=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
    save_dozzle_password "$password"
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

export_caddy_root_cert() {
  local data_root dest attempt
  data_root=${DATA_ROOT:-}
  if [[ -z $data_root ]]; then
    data_root=$(sed -n 's/^DATA_ROOT=//p' "$PROJECT_DIR/.env" | tail -n 1)
  fi
  data_root=${data_root:-.}
  dest="$data_root/caddy-root.crt"

  docker compose up -d caddy >/dev/null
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

case "$action" in
install | update)
  prepare_dozzle_data
  docker compose pull
  configure_dozzle_auth
  pull_model
  docker compose up -d --build --remove-orphans
  export_caddy_root_cert
  ;;
status)
  docker compose ps
  ;;
uninstall)
  docker compose down
  ;;
*)
  echo "Usage: $0 {install|update|status|uninstall}" >&2
  exit 2
  ;;
esac
