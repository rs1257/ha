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

case "$action" in
install | update)
  prepare_dozzle_data
  docker compose pull
  pull_model
  docker compose up -d --build --remove-orphans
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
