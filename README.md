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
`http://host.docker.internal:8123`); Ollama is reached at `ollama:11434`.
Each request is independent; conversation history is not persisted. Keep the
API on localhost or access it remotely through a VPN/authenticated proxy.
`mise run studio` remains available for local graph development.

## Mini PC services

The Compose stack also includes Pi-hole, Wyoming Whisper and Piper for
Home Assistant voice, an Obsidian web desktop, Homepage, ntfy, Dozzle, and
Caddy as the HTTPS reverse proxy. Set up a `.env` from
`.env.example` before starting the stack:

```sh
cp .env.example .env
```

Replace the password placeholders. Set `LAN_BIND_IP` to the mini PC's static
LAN address. The default is localhost, so LAN services are not reachable from
other devices until you deliberately set the address. For an existing `.env`,
update the domain-related values to match the proxy:

```dotenv
LAN_DOMAIN=homelab.home.arpa
HOMEPAGE_ALLOWED_HOSTS=homelab.home.arpa,homepage.homelab.home.arpa
NTFY_BASE_URL=https://ntfy.homelab.home.arpa
```

The default internal domain is `homelab.home.arpa`. In Pi-hole's Local DNS
Records page, create records pointing to `LAN_BIND_IP` for the domain itself
and each dashboard host: `homepage`, `homeassistant`, `n8n`, `obsidian`,
`pihole`, `ntfy`, and `dozzle`, each suffixed
with `.homelab.home.arpa`. For example, `homepage.homelab.home.arpa` resolves
to the mini PC. If you choose a different domain, update `LAN_DOMAIN`,
`HOMEPAGE_ALLOWED_HOSTS`, and `NTFY_BASE_URL` in `.env`, plus the Pi-hole DNS
records.

Ensure `CADDY_NETWORK_SUBNET` does not overlap your LAN or another Docker
network. Keep `CADDY_NETWORK_IP` within that subnet but outside
`CADDY_NETWORK_IP_RANGE`, which is reserved for dynamic container addresses.
The defaults reserve `172.30.0.254` for Caddy and allocate other containers
from `172.30.0.0/25`. In Home Assistant's HTTP configuration UI, enable
`use_x_forwarded_for` and add `172.30.0.254/32` to `trusted_proxies`. If you
change `CADDY_NETWORK_IP`, use the new address there. This Home Assistant
version migrates HTTP settings into its stored configuration; after migration,
changes to an `http:` block in `configuration.yaml` are ignored. Remove any
legacy `http:` block after configuring the UI.

If `.env` was copied before the network fix, update its `CADDY_NETWORK_IP` and
add `CADDY_NETWORK_IP_RANGE` from `.env.example`. Recreate the Compose network
once for the new allocation range to take effect:

```sh
docker compose down
docker compose up -d
```

This briefly stops the stack but keeps bind-mounted service data. Do not add
`-v` to the `down` command. Home Assistant restarts when its HTTP settings are
applied; confirm the new settings after the restart so they are retained.

Start the services with `docker compose up -d`. Homepage is at
`https://homepage.homelab.home.arpa`; the other dashboards use their names above.
Caddy uses its internal certificate authority, so no internet port forwarding
or public domain is needed. After starting the stack and making an HTTPS
request, copy
`caddy:/data/caddy/pki/authorities/local/root.crt` to each client device and
install it as a trusted root certificate. For example:

```sh
docker compose cp caddy:/data/caddy/pki/authorities/local/root.crt ./caddy-root.crt
```

The root certificate is ignored by Git. Trust it only on devices you control;
keep the private CA key under `caddy-data/` private and backed up securely.
The certificate will be untrusted until the root certificate is installed.

Pi-hole is configured as a DNS resolver only; DHCP remains with the router.
Give the mini PC a static address or DHCP reservation, and configure the
router's DHCP DNS setting to advertise Pi-hole. Do not configure Docker's
daemon or the mini PC to use Pi-hole as its only resolver: Docker and the host
then remain able to resolve names while Pi-hole is unavailable. Configure a
router or other DNS resolver as a client fallback; this may bypass Pi-hole
filtering and DNS failover behavior varies by client. If Pi-hole is down,
dashboard names may not resolve unless the router also has local DNS records.
The reverse proxy also serves Homepage at `https://<LAN_BIND_IP>` as a fallback;
clients must still trust Caddy's root certificate. If filtering must remain
available during an outage, run a second Pi-hole on a different device and
advertise both.

Web dashboards are no longer published on individual host ports. Caddy is
bound to `LAN_BIND_IP` on ports 80/443; Pi-hole DNS uses port 53, and Whisper
and Piper expose their Wyoming ports 10300 and 10200. The assistant API and
Ollama host ports remain bound to localhost. Home Assistant retains host
networking for device discovery and remains directly reachable on port 8123;
use its HTTPS reverse-proxy URL for normal browsing and do not forward the
port from the internet.

Whisper and Piper are Wyoming endpoints, not standalone web apps. Add them to
Home Assistant as Wyoming integrations at `<LAN_BIND_IP>:10300` (Whisper) and
`<LAN_BIND_IP>:10200` (Piper).

Obsidian is served as a browser-based desktop at
`https://obsidian.homelab.home.arpa`; its config and vaults persist under the
ignored `obsidian-data/` directory. Agent access to the vault is intentionally
not mounted into the assistant container. When adding that integration later,
expose only a dedicated vault and start with read-only access.

ntfy is at `https://ntfy.homelab.home.arpa`. It denies anonymous access by
default. Create an admin account after startup:

```sh
docker compose exec ntfy ntfy user add --role=admin admin
```

`NTFY_BASE_URL` is the HTTPS URL clients use to reach the server.

## Dependency updates

Renovate is configured to update Python dependencies and `uv.lock`, pre-commit
hooks, `mise` tools, GitHub Actions, Dockerfiles, and Docker Compose images.
Updates are grouped by ecosystem and scheduled weekly; Renovate does not merge
pull requests automatically. Install the [Renovate GitHub App](https://github.com/apps/renovate)
on this repository to enable the configuration in `renovate.json`.

Dozzle is at `https://dozzle.homelab.home.arpa` and reads the Docker socket to
display logs. These interfaces are intended for a trusted LAN; do not forward
their ports directly to the internet. Use a VPN for remote access.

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
