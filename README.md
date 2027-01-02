# Home Assistant assistant

This project uses LangChain to build a prompt/model chain and LangGraph to run it.
The default model backend is the Ollama service in `docker-compose.yml`.

## Setup

Install the configured Python and uv versions, sync dependencies, and create the
local environment file:

```sh
mise trust
mise run setup
```

Start Ollama and download the default model:

```sh
docker compose up -d ollama
just ollama-pull llama3.2
```

## Run

Pass a question directly:

```sh
uv run ha "What can you help me with?"
```

Or run the interactive prompt:

```sh
mise run dev
```

Configure the backend in `.env` with `OLLAMA_BASE_URL` and `OLLAMA_MODEL`.
Defaults are `http://localhost:11434` and `llama3.2`.

## LangSmith Studio

The [LangSmith Developer plan](https://www.langchain.com/pricing) is free for
one seat and includes 5,000 base traces per month; additional trace usage is
pay-as-you-go. Create a LangSmith account and API key, then add the key to
`.env` as `LANGSMITH_API_KEY`.

Start the local LangGraph development server:

```sh
mise run studio
```

Open the Studio URL printed by the server, or visit
`https://smith.langchain.com/studio/?baseUrl=http://127.0.0.1:2024`. Select
`chatbot` for the basic chain or `home_assistant_agent` for the tool-using
example.

## Docker API

The Docker service runs FastAPI around the same LangGraph workflows; it does
not run the LangGraph development server. Start it with:

```sh
docker compose up -d --build assistant-api
docker compose logs -f assistant-api
```

The API is bound to localhost only:

- `GET http://127.0.0.1:8000/health`
- `GET http://127.0.0.1:8000/ready` (checks Ollama and the configured model)
- `POST http://127.0.0.1:8000/chatbot`
- `POST http://127.0.0.1:8000/agent`
- Interactive API docs: `http://127.0.0.1:8000/docs`

For example:

```sh
curl -X POST http://127.0.0.1:8000/chatbot \
  -H 'Content-Type: application/json' \
  -d '{"question":"What can you help me with?"}'
```

The agent endpoint uses `HOME_ASSISTANT_DOCKER_URL` (default:
`http://homeassistant.local:8123`); Ollama is reached at `ollama:11434`.
Each request is independent; conversation history is not persisted. Keep the
API on localhost or access it remotely through a VPN/authenticated proxy.
`mise run studio` remains available for local graph development.

## Proxmox deployment

The deployment installer runs on the Proxmox VE host as root, but does not
install Docker or application packages on the hypervisor. It creates a
Home Assistant OS VM and a Debian LXC with Docker nesting enabled. The
remaining Compose services run in that LXC. Home Assistant voice services
should be installed as Home Assistant OS add-ons.

From a checkout on the Proxmox host:

```sh
./install.sh install
```

The host must be Proxmox VE 8.4.1 or later and have a LAN-connected `vmbr*`
bridge, active VM/LXC storage, and a Debian 12 or 13 template repository.
The installer selects an active Proxmox storage that supports VM disks and LXC
root filesystems, uses the first `vmbr*` bridge, allocates VM/container IDs,
downloads the newest stable Home Assistant OS QCOW2 image available and a
Debian LXC template, installs Docker inside the LXC, and starts the Compose
stack. Default allocations are 2 vCPUs/4 GiB for HAOS and 4 vCPUs/6 GiB RAM /
64 GiB disk for the services LXC. Override with `HA_VM_CORES`, `HA_VM_MEMORY`,
`SERVICES_CT_CORES`, `SERVICES_CT_MEMORY`, `SERVICES_CT_DISK_GB`, `PVE_STORAGE`,
`PVE_TEMPLATE_STORAGE`, and `PVE_BRIDGE`. If the proxy path fails, run
`pct exec <CTID> -- bash /opt/ha/scripts/stack.sh recover` and
`diagnose-tls`.

Proxmox **Summary → HA State** stays unmanaged by default (`ENABLE_PROXMOX_HA=false`)
because single-node `ha-manager` restarts were causing connection resets. Set
`ENABLE_PROXMOX_HA=true` in the persistent `.env` and run `./install.sh health`
only if you want managed HA State. Snapshots: `/var/lib/ha-proxmox-stack/health/`.

If Compose pulls fail with `no space left on device` inside the services LXC,
reclaim Docker waste then grow the rootfs (defaults used to be 24 GiB):

```sh
# inside the services LXC (or: pct exec <CTID> -- bash -lc '...')
df -h /
docker system df
docker builder prune -af
docker image prune -af
docker system prune -af --volumes   # only if you accept removing unused volumes

# on the Proxmox host — grow rootfs (example +40G), then fix partition inside CT
pct resize <CTID> rootfs +40G
pct exec <CTID> -- bash -lc 'growpart /dev/sda 1 2>/dev/null || true; resize2fs "$(findmnt -no SOURCE /)" 2>/dev/null || xfs_growfs /'
```

Use the same checkout to apply Compose or application changes without
reinstalling:

```sh
./install.sh update
./install.sh status
./install.sh info
./install.sh backup   # HAOS vzdump now + ensure weekly timer
```

`./install.sh info` prints guest IDs, MAC/IP addresses, probed Home Assistant
URL, safe `.env` settings (secrets only as set/empty), service URLs, backup
paths, and Compose status.

The update syncs deployment files into the LXC, pulls current images, rebuilds
the assistant API image, and applies the Compose changes. HAOS itself is updated
through its own update interface. The installer enables Proxmox's QEMU Guest
Agent for the HAOS VM so Proxmox can report its IP. On an existing VM, run
`./install.sh update`, then restart the HAOS VM once to activate the agent. Get
its network addresses from the Proxmox host with:

```sh
qm guest cmd <HAOS-VM-ID> network-get-interfaces
```

On `./install.sh update`, if `HOME_ASSISTANT_DOCKER_URL` is unset, still has
the default `homeassistant.local` value, or already points at the HAOS guest IP
on port 80/8123, the installer probes the HAOS guest-agent IPv4 address and
picks a URL that serves Home Assistant without bouncing to another port. A
fully custom URL on a different host is left unchanged. When the HAOS QEMU
Guest Agent can exec commands, the installer updates Home Assistant's UI HTTP
store (`.storage/http`) with `use_x_forwarded_for` and `trusted_proxies` for
the services LXC IP and Caddy Docker subnet, removes any obsolete YAML `http:`
package left by older installer versions, and restarts Core. Manual fallback
notes are stored at `/var/lib/ha-proxmox-stack/data/homeassistant-http.md`.
Do not put reverse-proxy settings in `configuration.yaml`; HA 2026.8+ ignores
migrated YAML `http:` blocks and will stop supporting them in 2027.2.0.

Uninstall backs up HAOS, removes the managed VM and LXC, and preserves the
Docker service data and HAOS backup for a later reinstall:

```sh
./install.sh uninstall
```

For unattended use, confirm the destructive guest removal explicitly with
`./install.sh uninstall --yes`. Do not delete
`/var/lib/ha-proxmox-stack/data` or `/var/lib/ha-proxmox-stack/backups` if you
want to preserve application data. A later install restores the most recent
HAOS backup. The installer does not copy or change the existing WSL deployment.

The installer generates the Obsidian password and stores persistent service
data and its `.env` at `/var/lib/ha-proxmox-stack/data` on the Proxmox host.
AdGuard Home is included as a LAN DNS resolver. It does not change client DNS
until configured and selected in Google WiFi. After HAOS onboarding, confirm
`HOME_ASSISTANT_DOCKER_URL` is the HAOS VM LAN address the installer probed
(usually `http://<HAOS-IP>:8123`, or `http://<HAOS-IP>` when HA only answers on
port 80) and set `HOME_ASSISTANT_TOKEN` in that `.env` if you want the assistant
API to use Home Assistant tools. The default `.local` hostname may not resolve
from inside the LXC. The API remains bound to localhost inside the services LXC.

A fresh HAOS VM still needs its first-run account/onboarding. Complete that at
the HAOS LAN IP over HTTP (for example `http://<HAOS-IP>:8123` or
`http://<HAOS-IP>/`) before relying on `https://homeassistant.<LAN_DOMAIN>`.
These security-sensitive actions are not automated.

Reserve the services LXC's LAN address in Google WiFi DHCP settings. AdGuard
Home's initial setup is at `http://<services-LXC-IP>:3000`; create an admin
account, configure an upstream resolver (for example, Cloudflare or Google
DNS), and use port 80 for its web interface and port 53 for DNS. After setup,
the admin interface is available at `http://<services-LXC-IP>:3001`; the first
run wizard on port 3000 is unauthenticated, so complete setup promptly. Do not
expose the setup or admin interface to the internet.

The installer saves the HAOS VM MAC address in
`/var/lib/ha-proxmox-stack/haos-vm-mac` and the services LXC MAC address in
`/var/lib/ha-proxmox-stack/services-lxc-mac`. It reuses both when recreating
their guests so DHCP reservations survive reinstalls. If you manually change
either guest's MAC outside the installer, update the matching reservation and
saved MAC file.

To make service names resolve on every client, add an AdGuard DNS rewrite for
`*.homelab.home.arpa` (and optionally the apex `homelab.home.arpa`) pointing at
the services LXC's reserved IP. A wildcard covers Homepage, Authelia, Caddy
vhosts, and future hostnames without per-service rewrite entries. In the Google
Home app, set the network's custom DNS server to the same reserved LXC IP after
testing with `nslookup homepage.homelab.home.arpa <services-LXC-IP>`. If a
secondary DNS address is required, use the AdGuard address there too; a public
secondary resolver may bypass the local rewrites. Reconnect clients or renew
their DHCP leases after changing the network DNS setting.

The AdGuard admin interface is available at `http://<services-LXC-IP>:3001`
or, after the DNS rewrite is active, at
`https://dns.homelab.home.arpa`. Do not forward DNS or admin ports to the
internet.

After HAOS onboarding, add Whisper and Piper from the HAOS Apps store and add
them as Wyoming integrations. Re-run `./install.sh update` so the installer can
write reverse-proxy trust into HAOS `.storage/http` over the guest agent. If
guest exec is unavailable, set **Trust X-Forwarded-For** and trusted proxies
under **Settings → System → Network** (see
`/var/lib/ha-proxmox-stack/data/homeassistant-http.md`). Create a long-lived
Home Assistant token if the assistant API should use the read-only agent tools.

Caddy uses its internal certificate authority. `./install.sh update` exports it
to `/var/lib/ha-proxmox-stack/data/caddy-root.crt`. Until each client trusts
that CA, browsers fail HTTPS — Chrome typically shows
**`NET::ERR_CERT_AUTHORITY_INVALID`** (sometimes described loosely as a
“connection reset”). Always open services by hostname
(`https://homeassistant.homelab.home.arpa`), not by raw IP. The installer does
not modify client trust stores. Keep the CA private and backed up. Do not
forward dashboard ports to the internet; use a VPN for remote access.

**Easiest download (HTTP, no cert needed):** after Caddy is up, open
`http://<services-LXC-IP>/caddy-root.crt` on the device (IP from
`./install.sh info`).

Or copy off the Proxmox host:

```sh
# from a machine that can reach the Proxmox host datastore, or:
pct exec <services-ct-id> -- cat /srv/ha-data/caddy-root.crt
```

Install `caddy-root.crt` as a **trusted root CA** on each phone/PC (not merely
a server cert): Android “CA certificate” (Chrome on Android 7+ may still ignore
user CAs — use Firefox); iOS profile then enable **Full Trust**; Windows
Trusted Root Certification Authorities; macOS Keychain System → Always Trust.
Then fully restart the browser or Companion app (clear site data if the HA UI
still spins on Unable to connect).
AdGuard DNS rewrites and selecting its address in Google WiFi are one-time
manual network steps; the installer cannot change Google Home settings. Caddy
certificate trust on client devices also remains a manual step.

ntfy denies anonymous access by default. After deployment, create an admin
account inside the services LXC:

```sh
pct exec <services-ct-id> -- docker exec ntfy ntfy user add --role=admin admin
```

The installer prints the services container ID and address after installation.

## Dependency updates

Renovate is configured to update Python dependencies and `uv.lock`, pre-commit
hooks, `mise` tools, GitHub Actions, Dockerfiles, and Docker Compose images.
Updates are grouped by ecosystem and scheduled weekly; Renovate does not merge
pull requests automatically. Install the [Renovate GitHub App](https://github.com/apps/renovate)
on this repository to enable the configuration in `renovate.json`.

Dozzle is at `https://dozzle.homelab.home.arpa` and reads the Docker socket to
display logs. Its settings are persisted under `dozzle-data` in `DATA_ROOT`;
the first stack update copies existing `/data` contents there if that directory
is empty. The stack creates a read-only `admin` login with a generated
password, stores the bcrypt user record in `dozzle-data/users.yml`, and prints
the password when first generated. It is also stored in the protected
`DOZZLE_ADMIN_PASSWORD` entry in `/var/lib/ha-proxmox-stack/data/.env`; retrieve
it with `grep '^DOZZLE_ADMIN_PASSWORD=' /var/lib/ha-proxmox-stack/data/.env`.
The session lasts 30 days. Treat Dozzle as a privileged management interface.
These interfaces are intended for a trusted LAN; do not forward their ports
directly to the internet. Use a VPN for remote access.

Open WebUI is at `https://openwebui.homelab.home.arpa` and talks to the Compose
Ollama service. The installer generates `OPEN_WEBUI_SECRET_KEY` so sessions
survive container recreation. Create the first admin account on first visit.

Beszel hub is at `https://beszel.homelab.home.arpa`. Create the hub admin user,
add a local system, set **Host / IP** to `/beszel_socket/beszel.sock`, then put
the shown token and public key into `BESZEL_AGENT_TOKEN` and `BESZEL_AGENT_KEY`
in the persistent `.env` and re-run `./install.sh update` so the agent can
register.

Uptime Kuma is at `https://uptime.homelab.home.arpa`. Create its admin account
on first visit and add monitors for the LAN HTTPS hostnames. Prefer ntfy for
alert delivery.

Vaultwarden is at `https://vaultwarden.homelab.home.arpa`. The installer
generates `VAULTWARDEN_ADMIN_TOKEN` for `/admin`. Signups stay enabled until
you create your account; then set `VAULTWARDEN_SIGNUPS_ALLOWED=false` in `.env`
and run `./install.sh update`.

Authelia is the **OIDC identity provider** at `https://auth.homelab.home.arpa`
(not a Caddy `forward_auth` gate — that pattern caused connection resets here).

| App | OIDC login |
|---|---|
| **Open WebUI** | Built-in “Sign in with Authelia” (`OAUTH_*` env) |
| **Dozzle** | Full OIDC (`DOZZLE_AUTH_PROVIDER=oidc`); roles via `dozzle_roles` claim |
| **Vaultwarden** | SSO button (`SSO_*` env); master password still required by design |
| **Beszel** | Client pre-registered; finish OAuth2 in Beszel UI (see below) |
| **Uptime Kuma** | No user OIDC login (Authelia guide is client-credentials for monitors only) |
| **n8n** | OIDC is enterprise-only; keep local login |
| **Homepage / Obsidian / AdGuard / ntfy / HA** | No usable OIDC login path |

- Portal: `admin` / `AUTHELIA_PASSWORD` in `.env`. Groups on admin include
  `admins`, `openwebui-admin`, `dozzle-admins`.
- **Beszel UI:** Settings → users → OAuth2 → OpenID Connect:
  - Client ID `beszel`, secret `OIDC_BESZEL_CLIENT_SECRET`
  - Auth/Token/Userinfo: `https://auth.…/api/oidc/{authorization,token,userinfo}`
- After changing OIDC secrets, re-run `./install.sh update` so digests refresh.

Tailscale runs in the services LXC. Create a reusable auth key in the
Tailscale admin console, set `TAILSCALE_AUTHKEY` in the persistent `.env`, and
re-run `./install.sh update`. The installer enables `/dev/net/tun` on the LXC.
For full LAN access from the tailnet (HAOS, Proxmox, reserved service IP), set
`TAILSCALE_EXTRA_ARGS=--advertise-routes=<your-lan-cidr> --accept-routes=false`,
approve the subnet routes in the Tailscale admin UI, and enable IP forwarding
if prompted. CrowdSec is intentionally not included: with LAN-only Caddy plus
Tailscale there is little public attack surface for it to defend.

Diun watches Compose images every six hours and publishes to ntfy topic `diun`.
The first stack update creates an ntfy user/token and stores `DIUN_NTFY_TOKEN`.
Subscribe the ntfy app to `https://ntfy.homelab.home.arpa/diun` with your ntfy
account.

### Backups

Two layers cover a full restore:

| Layer | What | How |
|---|---|---|
| **HAOS VM** | Home Assistant OS disk | Weekly host timer `ha-proxmox-stack-backup.timer` (`vzdump` snapshot → `/var/lib/ha-proxmox-stack/backups`, keeps 3) |
| **App data** | Compose volumes under `data/` (Vaultwarden, n8n, Authelia, …) | [Backrest](https://github.com/garethgeorge/backrest) (restic UI) at `https://backrest.homelab.home.arpa` |

Run a HAOS dump immediately:

```sh
./install.sh backup
```

Backrest mounts the whole data tree read-only at `/src/ha-data` and local restic
repos at `/repos` (`data/backrest-repos`). On first visit:

1. Create the Backrest admin account.
2. Add a repo (local path `/repos/ha-data` is fine; add S3/B2/rclone later for off-host).
3. Add a plan for `/src/ha-data` with excludes:
   - `backrest-data`, `backrest-config`, `backrest-cache`, `backrest-repos`
   - `ollama-data` (models are large and re-pullable)
4. Schedule daily/weekly runs; optionally wire ntfy hooks from Backrest.

Off-host copy still matters: take HAOS dumps and restic repos (or the whole
`/var/lib/ha-proxmox-stack` tree) off the Proxmox host. Uninstall keeps HAOS
dumps and app data for reinstall restore.

## Pre-commit checks

Install the configured tools and register the Git hooks:

```sh
mise install
mise run hooks-install
```

Git must support `git diff --no-relative` for prek's Git hooks. The install task
checks this before installing the hooks and reports an error if Git needs an
update.

The hooks run Ruff checks and formatting, Mypy over `src/ha`, Codespell,
Bandit over Python source, Checkov against the Dockerfile, the Python unit
tests, whitespace, file-format, large-file, and secret checks, Hadolint and
Compose validation, ShellCheck and `shfmt`, uv lockfile validation, and
Conventional Commit message validation. Gitleaks scans staged changes and
redacts detected secrets from its output. `.env` and other `.env.*` files are
ignored by Git; `.env.example` is the only exception and must contain
placeholders, never real credentials. Run the hooks manually across the
repository with:

```sh
mise run hooks
```

The commit-message hook requires types such as `feat`, `fix`, `docs`, `test`,
`build`, or `chore`, with an optional scope and breaking-change marker. For
example: `feat(agent): add daily summary`.

If a credential is ever committed, revoke or rotate it immediately; deleting it
in a later commit does not remove it from Git history.

## Continuous integration

GitHub Actions runs the configured `mise run hooks` checks on pull requests and
pushes to `main`, and builds the assistant API Docker image. Configure these
jobs as required status checks in branch protection if merges should be blocked
until they pass.

## Read-only Home Assistant agent

Set `HOME_ASSISTANT_URL` and `HOME_ASSISTANT_TOKEN` in `.env`. Create a
Home Assistant long-lived access token for a dedicated user with the least
privileges available. The token inherits that user's Home Assistant
permissions; the agent tools are constrained to GET requests and cannot change
devices or settings.

The host `mise` environment enables LangSmith tracing. Traces can include
prompts and tool results. The Docker service defaults tracing off; set
`LANGSMITH_TRACING=true` in `.env` if you want Docker runs sent to LangSmith.

## Telegram results

Create a Telegram bot with BotFather, start a chat with it, and set
`TELEGRAM_BOT_TOKEN` and `TELEGRAM_CHAT_ID` in `.env`. Set
`TELEGRAM_AUTO_SEND=true` to send every successful chatbot and Home Assistant
agent result to that chat. It is disabled by default; failed runs are not sent.

# TODO
- I need to decide what I want it to do.
- Then I need to build it incrementally.
- Would like a agent that can do something daily, ideally using ollama or free tier will need to see what it can do.
