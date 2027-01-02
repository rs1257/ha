# Agent context

## Project

This is a private, single-user Home Assistant assistant. It uses Python 3.12,
LangChain, LangGraph, a local Ollama model by default, and FastAPI for its
Docker HTTP API.

## Architecture

- `src/ha/graph.py` builds the chatbot graph.
- `src/ha/agent.py` builds the Home Assistant tool-using agent graph.
- `src/ha/home_assistant.py` contains read-only Home Assistant tools.
- `src/ha/api.py` exposes `/health`, `/chatbot`, and `/agent`.
- `src/ha/studio.py` exposes the graphs to the local LangGraph Studio server.
- `src/ha/telegram.py` sends results only when `TELEGRAM_AUTO_SEND` is enabled.

Keep the Home Assistant integration read-only. Do not add service calls or
other state-changing operations to its tools. Telegram auto-send must remain
disabled by default.

## Deployment (Proxmox)

- Production is Proxmox: HAOS VM + services LXC. This git tree is the source
  synced by `./install.sh`; local WSL/Docker is not the LAN stack.
- Persistent state: `/var/lib/ha-proxmox-stack/` (`state`, MACs, `data/`,
  `backups/`). Compose app data and `.env` live under `data/` (LXC `mp0`).
- Operational entrypoints:
  `./install.sh {install,update,status,info,health,backup,uninstall}` on the
  Proxmox host; `scripts/stack.sh` only inside the services LXC.
- HA HTTP reverse-proxy trust is UI / `.storage/http` only (HA ≥2026.8). Never
  add YAML `http:` for trusted proxies; the installer updates the store via
  guest agent. Caddy terminates TLS with a local CA (clients must trust it).
- Prefer hostnames under `LAN_DOMAIN` for HTTPS, not raw IPs. Prefer one AdGuard
  wildcard rewrite (`*.${LAN_DOMAIN}` → services LXC IP) over per-host entries.
  AdGuard rewrites and Google WiFi DNS stay manual; so do first-run HA
  onboarding and client trust stores.
- Full backup = weekly HAOS `vzdump` (`./install.sh backup` /
  `scripts/proxmox_backup.sh`, keep 3 under `backups/`) + Backrest/restic for
  Compose `data/` (`https://backrest.<LAN_DOMAIN>/`, repos in
  `data/backrest-repos`) + copy dumps/repos off-host.
- Services LXC rootfs defaults to 64 GiB (`SERVICES_CT_DISK_GB`). Image pulls
  fail with `no space left on device` on small disks — prune Docker then
  `pct resize` rootfs. Use `scripts/stack.sh recover` / `diagnose-tls` when
  the proxy path misbehaves.
- Proxmox Summary **HA State** is set via `ha-manager` (group `ha-stack`);
  `scripts/proxmox_health.sh` timer (`./install.sh health`) — no VM/CT Notes.

## Security and configuration

- Never put credentials, tokens, or private URLs with embedded credentials in
  source, documentation, tests, or example configuration.
- Read secrets from environment variables. `.env` and `.env.*` are ignored;
  `.env.example` must contain placeholders only.
- The Docker API is bound to localhost. Do not expose it on a wider interface
  without adding appropriate authentication and transport security.
- LangSmith tracing can include prompts and tool results. Keep Docker tracing
  disabled by default and avoid sending sensitive data to traces.

## Automation preference

- Prefer automated, idempotent installer/runtime solutions over manual operator
  steps whenever it is safe and reliable to do so.
- Put repeatable setup in `install.sh`, Compose, Caddy, or package config—not
  in one-off README instructions—when the host/guest APIs can do the work
  (for example QEMU guest agent edits on HAOS, env probing, service restarts).
- Keep a documented manual fallback only when automation is impossible
  (missing guest agent, first-run onboarding credentials, client trust stores,
  external DHCP/DNS UIs). Do not choose a manual process if automation fits.
- When adding a new operational requirement, implement it in code first, then
  document how the automation runs and what remains manual.

## Development

- Use `mise` and `uv` for project tools and Python dependencies.
- Pre-commit runs through **prek** (not the `pre-commit` CLI). Config is
  `.pre-commit-config.yaml`; install hooks with `mise run hooks-install`.
- **CI gate (required):** GitHub Actions `.github/workflows/ci.yml` runs
  `mise run setup` then `mise run hooks`, plus `docker build` for the API
  image. Before finishing work, run the same locally and fix every failure:
  `mise run setup && mise run hooks`. Do not leave Ruff, Mypy, tests,
  ShellCheck, shfmt, Hadolint, Compose, uv lock, Codespell, Bandit, Gitleaks,
  or the API image build red.
- `mise run setup` creates/fills `.env` via `scripts/ensure_env.py` so Compose
  `${VAR:?...}` keys are non-empty (`OBSIDIAN_PASSWORD`, `OPEN_WEBUI_SECRET_KEY`,
  Authelia secrets, etc.). `.env.example` may leave secrets blank (Gitleaks);
  never commit `.env`. After adding a new required Compose env var, update
  `scripts/ensure_env.py` and `.env.example`.
- The `docker-compose-config` hook runs `docker compose config --quiet` and
  fails if required env vars are missing—same check CI uses after setup.
- Run tests with `env LANGSMITH_TRACING=false uv run python -m unittest discover -s tests -v`.
- Keep `uv.lock` synchronized when changing `pyproject.toml` (`uv lock`).
- `mise run studio` is for local graph development; Docker runs the FastAPI
  service.
- Update the README when changing setup, API, or operational behavior.
- Commit messages must be Conventional Commits (`feat`, `fix`, `docs`, …);
  the commit-msg hook enforces this via `scripts/check_commit_message.py`.
