#!/usr/bin/env bash
set -Eeuo pipefail

ACTION=${1:-install}
shift || true
CONFIRM=false
while (($#)); do
  case "$1" in
  --yes | -y) CONFIRM=true ;;
  *)
    echo "Unknown option: $1" >&2; exit 2
    ;;
  esac
  shift
done

PERSIST_ROOT=${PERSIST_ROOT:-/var/lib/ha-proxmox-stack}
DATA_DIR="$PERSIST_ROOT/data"
BACKUP_DIR="$PERSIST_ROOT/backups"
STATE_FILE="$PERSIST_ROOT/state"
HA_VM_MAC_FILE="$PERSIST_ROOT/haos-vm-mac"
SERVICES_CT_MAC_FILE="$PERSIST_ROOT/services-lxc-mac"
PROJECT_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
LOCK_FILE=/run/lock/ha-proxmox-stack.lock
TEMP_PATHS=()
LXC_MOUNT_CHANGED=false

HA_VM_CORES=${HA_VM_CORES:-2}
HA_VM_MEMORY=${HA_VM_MEMORY:-4096}
SERVICES_CT_CORES=${SERVICES_CT_CORES:-4}
SERVICES_CT_MEMORY=${SERVICES_CT_MEMORY:-6144}
SERVICES_CT_DISK_GB=${SERVICES_CT_DISK_GB:-24}
PVE_STORAGE=${PVE_STORAGE:-}
PVE_TEMPLATE_STORAGE=${PVE_TEMPLATE_STORAGE:-}
PVE_BRIDGE=${PVE_BRIDGE:-}
HA_VM_ID=${HA_VM_ID:-}
HA_VM_MAC=${HA_VM_MAC:-}
SERVICES_CT_ID=${SERVICES_CT_ID:-}
SERVICES_CT_MAC=${SERVICES_CT_MAC:-}

fail() {
  echo "Error: $*" >&2
  exit 1
}

require_commands() {
  local command
  for command in pveversion pvesh pvesm pveam qm pct vzdump curl python3 tar xz sha256sum ip flock dpkg; do
    command -v "$command" >/dev/null 2>&1 || fail "Required Proxmox command not found: $command"
  done
}

cleanup_temp_paths() {
  local path
  for path in "${TEMP_PATHS[@]}"; do
    if [[ -e $path ]]; then
      rm -rf -- "$path"
    fi
  done
}
trap cleanup_temp_paths EXIT

require_proxmox() {
  local pve_version
  [[ $EUID -eq 0 ]] || fail "Run this command as root on the Proxmox VE host."
  [[ -d /etc/pve ]] || fail "This is not a Proxmox VE host."
  require_commands
  pve_version=$(pveversion | sed -n 's#^pve-manager/\([0-9.]*\).*#\1#p')
  [[ -n $pve_version ]] || fail "Could not determine the Proxmox VE version."
  dpkg --compare-versions "$pve_version" ge 8.4.1 ||
    fail "Home Assistant OS deployment requires Proxmox VE 8.4.1 or later."
}

write_state() {
  install -d -m 0700 "$PERSIST_ROOT"
  local tmp_file
  tmp_file=$(mktemp "$PERSIST_ROOT/state.XXXXXX")
  {
    printf 'HA_VM_ID=%q\n' "$HA_VM_ID"
    printf 'SERVICES_CT_ID=%q\n' "$SERVICES_CT_ID"
    printf 'SERVICES_CT_MAC=%q\n' "$SERVICES_CT_MAC"
    printf 'PVE_STORAGE=%q\n' "$PVE_STORAGE"
    printf 'PVE_TEMPLATE_STORAGE=%q\n' "$PVE_TEMPLATE_STORAGE"
    printf 'PVE_BRIDGE=%q\n' "$PVE_BRIDGE"
  } >"$tmp_file"
  chmod 0600 "$tmp_file"
  mv -f "$tmp_file" "$STATE_FILE"
}

load_state() {
  [[ -f $STATE_FILE ]] || fail "No installation state found at $STATE_FILE."
  # This file is created by this root-only script.
  # shellcheck disable=SC1090
  source "$STATE_FILE"
}

load_haos_vm_mac() {
  local saved_mac
  if [[ -n $HA_VM_MAC ]]; then
    [[ $HA_VM_MAC =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] ||
      fail "Invalid HAOS VM MAC address."
    HA_VM_MAC=${HA_VM_MAC,,}
  fi
  [[ -f $HA_VM_MAC_FILE ]] || return 0
  saved_mac=$(<"$HA_VM_MAC_FILE")
  [[ $saved_mac =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] ||
    fail "Invalid HAOS VM MAC address in $HA_VM_MAC_FILE."
  if [[ -n $HA_VM_MAC && ${HA_VM_MAC,,} != "${saved_mac,,}" ]]; then
    fail "The configured HAOS VM MAC address conflicts with the saved address."
  fi
  HA_VM_MAC=${saved_mac,,}
}

save_haos_vm_mac() {
  local saved_mac tmp_file
  if [[ -f $HA_VM_MAC_FILE ]]; then
    saved_mac=$(<"$HA_VM_MAC_FILE")
    [[ ${HA_VM_MAC,,} == "${saved_mac,,}" ]] ||
      fail "The saved HAOS VM MAC address conflicts with installation state."
    return 0
  fi

  tmp_file=$(mktemp "$PERSIST_ROOT/haos-vm-mac.XXXXXX")
  printf '%s\n' "$HA_VM_MAC" >"$tmp_file"
  chmod 0600 "$tmp_file"
  mv -f "$tmp_file" "$HA_VM_MAC_FILE"
}

capture_haos_vm_mac() {
  local config mac
  config=$(qm config "$HA_VM_ID")
  mac=$(sed -n 's/^net0: [^=]*=\([^,]*\).*/\1/p' <<<"$config")
  [[ $mac =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] ||
    fail "Could not determine the MAC address for Home Assistant OS VM $HA_VM_ID."
  mac=${mac,,}
  if [[ -n $HA_VM_MAC && $HA_VM_MAC != "$mac" ]]; then
    fail "Home Assistant OS VM $HA_VM_ID has MAC $mac, but the saved MAC is $HA_VM_MAC."
  fi
  HA_VM_MAC=$mac
  save_haos_vm_mac
}

load_services_ct_mac() {
  local saved_mac
  [[ -f $SERVICES_CT_MAC_FILE ]] || return 0
  saved_mac=$(<"$SERVICES_CT_MAC_FILE")
  [[ $saved_mac =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] ||
    fail "Invalid services LXC MAC address in $SERVICES_CT_MAC_FILE."
  if [[ -n $SERVICES_CT_MAC && $SERVICES_CT_MAC != "$saved_mac" ]]; then
    fail "The saved services LXC MAC address conflicts with installation state."
  fi
  SERVICES_CT_MAC=$saved_mac
}

save_services_ct_mac() {
  local config mac tmp_file
  config=$(pct config "$SERVICES_CT_ID")
  mac=$(sed -n 's/^net0: //p' <<<"$config" | sed -n 's/.*hwaddr=\([^,]*\).*/\1/p')
  [[ $mac =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] ||
    fail "Could not determine the MAC address for services LXC $SERVICES_CT_ID."
  if [[ -n $SERVICES_CT_MAC && $SERVICES_CT_MAC != "$mac" ]]; then
    fail "Services LXC $SERVICES_CT_ID has MAC $mac, but the saved MAC is $SERVICES_CT_MAC."
  fi

  SERVICES_CT_MAC=$mac
  if [[ ! -f $SERVICES_CT_MAC_FILE ]]; then
    tmp_file=$(mktemp "$PERSIST_ROOT/services-lxc-mac.XXXXXX")
    printf '%s\n' "$SERVICES_CT_MAC" >"$tmp_file"
    chmod 0600 "$tmp_file"
    mv -f "$tmp_file" "$SERVICES_CT_MAC_FILE"
  fi
}

is_vm_running() {
  local status
  status=$(qm status "$1" 2>/dev/null) || return 1
  [[ $status == *"status: running"* ]]
}

ensure_haos_guest_agent() {
  local agent_config
  agent_config=$(qm config "$HA_VM_ID" | sed -n 's/^agent: //p')
  case "$agent_config" in
  1 | enabled=1 | enabled=1,*) return 0 ;;
  esac

  qm set "$HA_VM_ID" --agent enabled=1
  if is_vm_running "$HA_VM_ID"; then
    echo "QEMU Guest Agent enabled; restart Home Assistant OS once to activate it."
  fi
}

haos_ipv4() {
  local interfaces
  interfaces=$(qm guest cmd "$HA_VM_ID" network-get-interfaces) || return 1
  python3 -c '
import ipaddress
import json
import sys

for interface in json.load(sys.stdin):
    if interface.get("name") == "lo":
        continue
    for address in interface.get("ip-addresses", []):
        if address.get("ip-address-type") != "ipv4":
            continue
        ip = ipaddress.IPv4Address(address["ip-address"])
        if not (ip.is_loopback or ip.is_link_local or ip.is_unspecified or ip.is_multicast):
            print(ip)
            raise SystemExit(0)
raise SystemExit("QEMU Guest Agent reported no usable HAOS IPv4 address.")
' <<<"$interfaces"
}

# Prefer a HAOS URL that serves Home Assistant without bouncing to another port.
# Some HA installs answer on :80 while :8123 only redirects there; Caddy following
# that redirect to http:// breaks the HTTPS front door with a redirect loop.
home_assistant_url_for_ip() {
  local ip=$1
  python3 - "$ip" <<'PY'
import sys
import urllib.error
import urllib.request
from urllib.parse import urlparse

ip = sys.argv[1]


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


opener = urllib.request.build_opener(NoRedirect)


def probe(port):
    url = f"http://{ip}:{port}/"
    request = urllib.request.Request(url, method="GET")
    try:
        response = opener.open(request, timeout=3)
    except urllib.error.HTTPError as exc:
        # HTTPError is also a response; 3xx lands here when redirects are disabled.
        response = exc
    except Exception:
        return None
    try:
        status = getattr(response, "status", None) or response.getcode()
        location = response.headers.get("Location", "")
    finally:
        try:
            response.close()
        except Exception:
            pass
    return int(status), location


def usable(port, status, location):
    if status >= 500:
        return False
    if not location or status not in {301, 302, 303, 307, 308}:
        return True
    parsed = urlparse(location)
    host = (parsed.hostname or "").lower()
    if host and host not in {ip.lower(), "localhost", "127.0.0.1"}:
        return False
    redirect_port = parsed.port
    if redirect_port is None:
        redirect_port = 443 if parsed.scheme == "https" else 80
    return redirect_port == port


selected = None
for port in (8123, 80):
    result = probe(port)
    if result is None:
        continue
    status, location = result
    if usable(port, status, location):
        selected = port
        break
    if selected is None:
        selected = port

if selected is None:
    selected = 8123

if selected == 80:
    print(f"http://{ip}")
else:
    print(f"http://{ip}:{selected}")
PY
}

is_lxc_running() {
  local status
  status=$(pct status "$1" 2>/dev/null) || return 1
  [[ $status == *"status: running"* ]]
}

next_id() {
  pvesh get /cluster/nextid | tr -cd '0-9\n' | head -n 1
}

select_storage() {
  local kind=$1
  local storage_json
  storage_json=$(pvesh get /storage --output-format json)

  python3 - "$kind" "$storage_json" <<'PY'
import json
import sys

kind, raw = sys.argv[1:]
for storage in json.loads(raw):
    if storage.get("disable"):
        continue
    content = set(storage.get("content", "").split(","))
    if kind == "vm" and {"images", "rootdir"} <= content:
        print(storage["storage"])
        break
    if kind == "template" and "vztmpl" in content:
        print(storage["storage"])
        break
PY
}

select_bridge() {
  ip -o link show |
    awk -F': ' '$2 ~ /^vmbr[0-9]+$/ { print $2; exit }'
}

latest_haos_backup() {
  find "$BACKUP_DIR" -maxdepth 1 -type f -name 'vzdump-qemu-*.vma.zst' \
    -printf '%T@ %p\n' 2>/dev/null |
    sort -nr |
    head -n 1 |
    cut -d' ' -f2-
}

prepare_settings() {
  PVE_STORAGE=${PVE_STORAGE:-$(select_storage vm)}
  PVE_TEMPLATE_STORAGE=${PVE_TEMPLATE_STORAGE:-$(select_storage template)}
  PVE_BRIDGE=${PVE_BRIDGE:-$(select_bridge)}

  [[ -n $PVE_STORAGE ]] || fail "No active storage supports both VM images and LXC root filesystems. Set PVE_STORAGE explicitly."
  [[ -n $PVE_TEMPLATE_STORAGE ]] || fail "No active Proxmox storage supports LXC templates."
  [[ -n $PVE_BRIDGE ]] || fail "No vmbr network bridge was found. Set PVE_BRIDGE explicitly."
}

write_fresh_state() {
  HA_VM_ID=${HA_VM_ID:-$(next_id)}
  [[ $HA_VM_ID =~ ^[0-9]+$ ]] || fail "Could not allocate a Proxmox VM ID."
  qm status "$HA_VM_ID" >/dev/null 2>&1 && fail "VM ID $HA_VM_ID is already in use."

  write_state
}

get_debian_template() {
  local architecture template
  architecture=$(dpkg --print-architecture)
  template=$(
    pveam available --section system |
      awk -v architecture="$architecture" \
        '$2 ~ /^debian-(13|12)-standard_/ && $2 ~ ("_" architecture "\\.tar\\.") { print $2 }' |
      sort -V |
      tail -n 1
  )
  [[ -n $template ]] ||
    fail "No Debian 12 or 13 LXC template for $architecture is available from the configured Proxmox repositories."

  if ! grep -Fq "$template" < <(pveam list "$PVE_TEMPLATE_STORAGE"); then
    pveam download "$PVE_TEMPLATE_STORAGE" "$template" >&2 ||
      fail "Could not download the Debian LXC template: $template"
  fi
  printf '%s\n' "$template"
}

create_haos_vm() {
  local backup tmp_dir image_url expected_digest image_version image_info imported_disk actual_digest network_config
  backup=$(latest_haos_backup)
  if [[ -n $backup ]]; then
    echo "Restoring Home Assistant OS from preserved backup."
    qmrestore "$backup" "$HA_VM_ID" --storage "$PVE_STORAGE"
    capture_haos_vm_mac
    qm set "$HA_VM_ID" --onboot 1
    return
  fi

  tmp_dir=$(mktemp -d)
  TEMP_PATHS+=("$tmp_dir")
  image_info=$(
    curl -fsSL --retry 3 \
      'https://api.github.com/repos/home-assistant/operating-system/releases?per_page=100' |
      python3 -c '
import json
import sys

for release in json.load(sys.stdin):
    if release.get("draft") or release.get("prerelease"):
        continue
    for asset in release.get("assets", []):
        url = asset.get("browser_download_url", "")
        digest = asset.get("digest", "")
        if (
            asset.get("name", "").startswith("haos_ova-")
            and asset.get("name", "").endswith(".qcow2.xz")
            and url.startswith(
                "https://github.com/home-assistant/operating-system/releases/download/"
            )
            and digest.startswith("sha256:")
        ):
            print(url, digest.removeprefix("sha256:"), release["tag_name"])
            raise SystemExit(0)
raise SystemExit(
    "No stable Home Assistant OS QCOW2 image with a SHA-256 digest was found."
)
'
  )
  read -r image_url expected_digest image_version <<<"$image_info"

  echo "Downloading Home Assistant OS $image_version QCOW2 image."
  curl -fsSL --retry 3 "$image_url" -o "$tmp_dir/haos.qcow2.xz"
  actual_digest=$(sha256sum "$tmp_dir/haos.qcow2.xz" | awk '{print $1}')
  [[ $actual_digest == "$expected_digest" ]] ||
    fail "The Home Assistant OS image digest does not match GitHub's published digest."
  xz -T0 -dk "$tmp_dir/haos.qcow2.xz"

  network_config="virtio,bridge=$PVE_BRIDGE"
  if [[ -n $HA_VM_MAC ]]; then
    network_config="virtio=$HA_VM_MAC,bridge=$PVE_BRIDGE"
  fi
  qm create "$HA_VM_ID" \
    --name home-assistant \
    --ostype l26 \
    --machine q35 \
    --bios ovmf \
    --cpu host \
    --cores "$HA_VM_CORES" \
    --memory "$HA_VM_MEMORY" \
    --agent enabled=1 \
    --net0 "$network_config" \
    --scsihw virtio-scsi-single \
    --serial0 socket \
    --vga serial0 \
    --onboot 1
  capture_haos_vm_mac
  qm set "$HA_VM_ID" --efidisk0 "$PVE_STORAGE:1,pre-enrolled-keys=0"
  qm importdisk "$HA_VM_ID" "$tmp_dir/haos.qcow2" "$PVE_STORAGE"

  imported_disk=$(qm config "$HA_VM_ID" | sed -n 's/^unused0: //p')
  [[ -n $imported_disk ]] || fail "Could not find the imported Home Assistant OS disk."
  qm set "$HA_VM_ID" --scsi0 "$imported_disk,discard=on,iothread=1"
  qm set "$HA_VM_ID" --boot order=scsi0
  rm -rf -- "$tmp_dir"
}

create_services_lxc() {
  local template network_config
  template=$(get_debian_template)
  network_config="name=eth0,bridge=$PVE_BRIDGE,ip=dhcp"
  if [[ -n $SERVICES_CT_MAC ]]; then
    network_config="name=eth0,bridge=$PVE_BRIDGE,hwaddr=$SERVICES_CT_MAC,ip=dhcp"
  fi

  pct create "$SERVICES_CT_ID" "$PVE_TEMPLATE_STORAGE:vztmpl/$template" \
    --hostname ha-services \
    --ostype debian \
    --cores "$SERVICES_CT_CORES" \
    --memory "$SERVICES_CT_MEMORY" \
    --swap 1024 \
    --rootfs "$PVE_STORAGE:$SERVICES_CT_DISK_GB" \
    --net0 "$network_config" \
    --unprivileged 1 \
    --features nesting=1,keyctl=1 \
    --onboot 1
  save_services_ct_mac
}

configure_lxc_data_mount() {
  local expected_config current_config
  expected_config="mp0: $DATA_DIR,mp=/srv/ha-data,backup=0"
  current_config=$(pct config "$SERVICES_CT_ID")
  mkdir -p "$DATA_DIR"
  chown 100000:100000 "$DATA_DIR"
  chmod 0750 "$DATA_DIR"
  if ! grep -Fqx "$expected_config" <<<"$current_config"; then
    pct set "$SERVICES_CT_ID" --mp0 "$DATA_DIR,mp=/srv/ha-data,backup=0"
    LXC_MOUNT_CHANGED=true
  fi
}

install_docker_in_lxc() {
  pct exec "$SERVICES_CT_ID" -- bash -s <<'INSTALL_DOCKER'
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y ca-certificates curl gnupg
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg |
    gpg --dearmor --yes -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg
. /etc/os-release
printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/debian %s stable\n' \
    "$(dpkg --print-architecture)" "$VERSION_CODENAME" \
    >/etc/apt/sources.list.d/docker.list
apt-get update
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
systemctl enable --now docker
docker info >/dev/null
INSTALL_DOCKER
}

sync_project() {
  local archive
  archive=$(mktemp)
  TEMP_PATHS+=("$archive")
  tar -C "$PROJECT_ROOT" -czf "$archive" \
    Dockerfile .dockerignore Caddyfile docker-compose.yml .env.example README.md \
    homeassistant-http.yaml.example pyproject.toml uv.lock langgraph.json \
    homepage src scripts/stack.sh
  pct push "$SERVICES_CT_ID" "$archive" /tmp/ha-proxmox-project.tar.gz
  pct exec "$SERVICES_CT_ID" -- bash -s <<'SYNC_PROJECT'
set -Eeuo pipefail
trap 'rm -f /tmp/ha-proxmox-project.tar.gz' EXIT
if [[ ! -e /opt/ha && -e /opt/ha.old ]]; then
	mv /opt/ha.old /opt/ha
fi
rm -rf /opt/ha.new /opt/ha.old
install -d -m 0755 /opt/ha.new
tar -xzf /tmp/ha-proxmox-project.tar.gz -C /opt/ha.new
ln -s /srv/ha-data/.env /opt/ha.new/.env
docker compose \
	--project-directory /opt/ha.new \
	--env-file /srv/ha-data/.env \
	-f /opt/ha.new/docker-compose.yml \
	config -q
if [[ -d /opt/ha ]]; then
	mv /opt/ha /opt/ha.old
fi
if mv /opt/ha.new /opt/ha; then
	rm -rf /opt/ha.old
else
	if [[ -d /opt/ha.old ]]; then
		mv /opt/ha.old /opt/ha
	fi
	exit 1
fi
rm -f /tmp/ha-proxmox-project.tar.gz
SYNC_PROJECT
  rm -f -- "$archive"
}

services_ip() {
  pct exec "$SERVICES_CT_ID" -- \
    ip -4 -o addr show dev eth0 scope global |
    awk 'NR == 1 { sub(/\/.*/, "", $4); print $4 }'
}

configure_env() {
  local ip_address home_assistant_url home_assistant_ip current_home_assistant_url
  local caddy_network_subnet should_set_home_assistant_url=false
  ip_address=$(services_ip)
  [[ -n $ip_address ]] || fail "The services LXC did not receive an IPv4 address from DHCP."

  [[ ! -L $DATA_DIR/.env ]] || fail "Refusing to use a symlink for the persistent .env file."
  if [[ ! -f $DATA_DIR/.env ]]; then
    install -m 0600 "$PROJECT_ROOT/.env.example" "$DATA_DIR/.env"
  fi
  current_home_assistant_url=$(sed -n 's/^HOME_ASSISTANT_DOCKER_URL=//p' "$DATA_DIR/.env" | tail -n 1)
  caddy_network_subnet=$(sed -n 's/^CADDY_NETWORK_SUBNET=//p' "$DATA_DIR/.env" | tail -n 1)
  caddy_network_subnet=${caddy_network_subnet:-172.30.0.0/24}
  home_assistant_url=""
  if home_assistant_ip=$(haos_ipv4); then
    case "$current_home_assistant_url" in
    "" | "http://homeassistant.local:8123" | "http://homeassistant.local" | \
      "http://$home_assistant_ip" | "http://$home_assistant_ip:80" | \
      "http://$home_assistant_ip:8123")
      should_set_home_assistant_url=true
      ;;
    esac
    if [[ $should_set_home_assistant_url == true ]]; then
      if home_assistant_url=$(home_assistant_url_for_ip "$home_assistant_ip"); then
        echo "Using Home Assistant URL: $home_assistant_url"
      else
        home_assistant_url="http://$home_assistant_ip:8123"
        echo "Warning: could not probe Home Assistant ports; using $home_assistant_url" >&2
      fi
    fi
  elif [[ -z $current_home_assistant_url || $current_home_assistant_url == "http://homeassistant.local:8123" ]]; then
    echo "Warning: HAOS IP is unavailable from QEMU Guest Agent; keeping the default Home Assistant URL." >&2
  fi
  python3 - "$DATA_DIR/.env" "$ip_address" "$home_assistant_url" <<'PY'
from pathlib import Path
import secrets
import sys

env_file = Path(sys.argv[1])
lan_ip = sys.argv[2]
home_assistant_url = sys.argv[3]
lines = env_file.read_text().splitlines()
homepage_allowed_hosts = next(
    (
        line.partition("=")[2]
        for line in lines
        if line.startswith("HOMEPAGE_ALLOWED_HOSTS=")
    ),
    "homelab.home.arpa,homepage.homelab.home.arpa",
)
homepage_allowed_hosts = list(
    dict.fromkeys(
        host.strip()
        for host in homepage_allowed_hosts.split(",")
        if host.strip()
    )
)
if "*" not in homepage_allowed_hosts and lan_ip not in homepage_allowed_hosts:
    homepage_allowed_hosts.append(lan_ip)

values = {
    "DATA_ROOT": "/srv/ha-data",
    "LAN_BIND_IP": lan_ip,
    "HOMEPAGE_ALLOWED_HOSTS": ",".join(homepage_allowed_hosts),
}
if home_assistant_url:
    values["HOME_ASSISTANT_DOCKER_URL"] = home_assistant_url
for key in ("OBSIDIAN_PASSWORD",):
    current = next(
        (
            line.partition("=")[2]
            for line in lines
            if line.startswith(f"{key}=")
        ),
        "",
    )
    if not current or current.startswith("replace-with-"):
        values[key] = secrets.token_urlsafe(32)

found = set()
updated = []
for line in lines:
    key, separator, _ = line.partition("=")
    if separator and key in values:
        updated.append(f"{key}={values[key]}")
        found.add(key)
    else:
        updated.append(line)
for key, value in values.items():
    if key not in found:
        updated.append(f"{key}={value}")
env_file.write_text("\n".join(updated) + "\n")
env_file.chmod(0o600)
PY
  chown 100000:100000 "$DATA_DIR/.env"

  python3 - "$DATA_DIR/homeassistant-http.yaml" "$ip_address" "$caddy_network_subnet" <<'PY'
from pathlib import Path
import sys

snippet = Path(sys.argv[1])
lan_ip = sys.argv[2]
caddy_subnet = sys.argv[3]
snippet.write_text(
    "\n".join(
        [
            "# Add this to Home Assistant configuration.yaml, then restart HA core.",
            "# Required so Caddy's HTTPS reverse proxy is trusted.",
            "http:",
            "  use_x_forwarded_for: true",
            "  trusted_proxies:",
            f"    - {lan_ip}",
            f"    - {caddy_subnet}",
            "",
        ]
    )
)
snippet.chmod(0o644)
PY
  chown 100000:100000 "$DATA_DIR/homeassistant-http.yaml"
  echo "Wrote Home Assistant proxy snippet to $DATA_DIR/homeassistant-http.yaml"

  configure_haos_trusted_proxies "$ip_address" "$caddy_network_subnet"

  pct exec "$SERVICES_CT_ID" -- install -d -o 1000 -g 1000 \
    /srv/ha-data/n8n-data \
    /srv/ha-data/obsidian-data/config \
    /srv/ha-data/obsidian-data/vaults
}

# Run a command inside HAOS via QEMU Guest Agent. Prints stdout. Returns guest exit code.
haos_guest_exec() {
  local timeout=${HAOS_GUEST_EXEC_TIMEOUT:-60}
  python3 - "$HA_VM_ID" "$timeout" "$@" <<'PY'
import base64
import json
import subprocess
import sys

vmid, timeout, *command = sys.argv[1:]
completed = subprocess.run(
    ["qm", "guest", "exec", vmid, "--timeout", timeout, "--", *command],
    check=False,
    capture_output=True,
    text=True,
)
if completed.returncode != 0:
    sys.stderr.write(completed.stderr or completed.stdout or "qm guest exec failed\n")
    raise SystemExit(completed.returncode)
try:
    payload = json.loads(completed.stdout)
except json.JSONDecodeError as exc:
    sys.stderr.write(f"Could not parse qm guest exec output: {exc}\n")
    raise SystemExit(1) from exc

err = payload.get("err-data") or ""
if payload.get("err-data-encoding") == "base64":
    err = base64.b64decode(err).decode("utf-8", "replace")
out = payload.get("out-data") or ""
if payload.get("out-data-encoding") == "base64":
    out = base64.b64decode(out).decode("utf-8", "replace")
if err:
    sys.stderr.write(err)
if not payload.get("exited", True):
    sys.stderr.write("Home Assistant OS guest command did not exit in time.\n")
    raise SystemExit(1)
exitcode = int(payload.get("exitcode", 1))
sys.stdout.write(out)
raise SystemExit(exitcode)
PY
}

# Write a small text file inside HAOS using base64 over guest exec argv.
haos_guest_write_file() {
  local remote_path=$1
  local content=$2
  local b64
  b64=$(printf '%s' "$content" | base64 -w0)
  haos_guest_exec bash -c \
    "printf '%s' '$b64' | base64 -d >'${remote_path}.new' && mv -f '${remote_path}.new' '${remote_path}'" \
    >/dev/null
}

# Idempotently configure HAOS http.trusted_proxies so Caddy can send X-Forwarded-For.
configure_haos_trusted_proxies() {
  local services_ip=$1
  local caddy_subnet=$2
  local config_dir package_file config_file current_package desired_package
  local config_text updated_config changed=false

  [[ -n $HA_VM_ID ]] || return 0
  if ! is_vm_running "$HA_VM_ID"; then
    echo "Warning: HAOS VM is not running; skip automatic trusted_proxies configuration." >&2
    return 0
  fi
  if ! haos_guest_exec true >/dev/null 2>&1; then
    echo "Warning: HAOS QEMU Guest Agent exec is unavailable; leave $DATA_DIR/homeassistant-http.yaml for manual merge." >&2
    return 0
  fi

  config_dir=""
  for candidate in \
    /mnt/data/supervisor/homeassistant \
    /config; do
    if haos_guest_exec test -f "$candidate/configuration.yaml" >/dev/null 2>&1; then
      config_dir=$candidate
      break
    fi
  done
  if [[ -z $config_dir ]]; then
    echo "Warning: could not find Home Assistant configuration.yaml in the HAOS VM yet." >&2
    echo "Finish HAOS onboarding, then re-run ./install.sh update." >&2
    return 0
  fi

  package_file="$config_dir/packages/ha_proxmox_stack.yaml"
  config_file="$config_dir/configuration.yaml"
  desired_package=$(printf '%s\n' \
    '# Managed by ha-proxmox-stack install.sh. Do not edit.' \
    'http:' \
    '  use_x_forwarded_for: true' \
    '  trusted_proxies:' \
    "    - $services_ip" \
    "    - $caddy_subnet" \
    '')

  current_package=$(haos_guest_exec cat "$package_file" 2>/dev/null || true)
  if [[ $current_package != "$desired_package" ]]; then
    haos_guest_exec mkdir -p "$config_dir/packages" >/dev/null
    haos_guest_write_file "$package_file" "$desired_package"
    changed=true
    echo "Updated HAOS package $package_file"
  else
    echo "HAOS trusted_proxies package already up to date."
  fi

  config_text=$(haos_guest_exec cat "$config_file") || {
    echo "Warning: could not read $config_file; skip packages include." >&2
    return 0
  }
  updated_config=$(printf '%s' "$config_text" | python3 -c '
import re
import sys

text = sys.stdin.read()
if not text.endswith("\n"):
    text += "\n"
if re.search(r"include_dir_(named|merge_named)\s+packages\b", text):
    sys.stdout.write(text)
    raise SystemExit(0)

lines = text.splitlines(keepends=True)
for index, line in enumerate(lines):
    if re.match(r"^homeassistant:\s*(#.*)?$", line):
        cursor = index + 1
        while cursor < len(lines):
            candidate = lines[cursor]
            if re.match(r"^\s*$", candidate):
                cursor += 1
                continue
            if not re.match(r"^[ \t]", candidate):
                break
            if re.match(r"^[ \t]+packages:\s*", candidate):
                sys.stdout.write(text)
                raise SystemExit(0)
            cursor += 1
        lines.insert(index + 1, "  packages: !include_dir_named packages\n")
        sys.stdout.write("".join(lines))
        raise SystemExit(0)

marker_begin = "# BEGIN ha-proxmox-stack packages"
marker_end = "# END ha-proxmox-stack packages"
block = "\n".join(
    [
        marker_begin,
        "homeassistant:",
        "  packages: !include_dir_named packages",
        marker_end,
        "",
    ]
)
if text and not text.endswith("\n\n"):
    text += "\n"
text += block
sys.stdout.write(text)
') || {
    echo "Warning: could not merge packages include into configuration.yaml." >&2
    return 0
  }

  if [[ $updated_config != "$config_text" ]]; then
    haos_guest_write_file "$config_file" "$updated_config"
    changed=true
    echo "Enabled Home Assistant packages include for trusted_proxies."
  fi

  if [[ $changed == true ]]; then
    if HAOS_GUEST_EXEC_TIMEOUT=120 haos_guest_exec ha core restart >/dev/null 2>&1 ||
      HAOS_GUEST_EXEC_TIMEOUT=120 haos_guest_exec bash -c 'ha core restart' >/dev/null 2>&1; then
      echo "Restarted Home Assistant Core to apply trusted_proxies."
    else
      echo "Warning: updated HAOS proxy config but could not restart Core automatically." >&2
      echo "Restart Core from the HA UI or with: ha core restart" >&2
    fi
  fi
}

wait_for_lxc() {
  local attempt
  for attempt in {1..30}; do
    if pct exec "$SERVICES_CT_ID" -- true >/dev/null 2>&1; then
      return
    fi
    printf 'Waiting for services LXC (%s/30)...\n' "$attempt"
    sleep 2
  done
  fail "Services LXC did not become ready."
}

install_or_update() {
  require_proxmox
  install -d -m 0700 "$PERSIST_ROOT" "$BACKUP_DIR"
  exec 9>"$LOCK_FILE"
  flock -n 9 || fail "Another installer operation is already running."

  if [[ -f $STATE_FILE ]]; then
    load_state
  else
    prepare_settings
    write_fresh_state
  fi
  load_haos_vm_mac
  load_services_ct_mac

  if ! qm status "$HA_VM_ID" >/dev/null 2>&1; then
    create_haos_vm
    write_state
  fi
  capture_haos_vm_mac
  ensure_haos_guest_agent
  if ! is_vm_running "$HA_VM_ID"; then
    qm start "$HA_VM_ID"
  fi

  if [[ -z $SERVICES_CT_ID ]]; then
    SERVICES_CT_ID=$(next_id)
    [[ $SERVICES_CT_ID =~ ^[0-9]+$ ]] || fail "Could not allocate a Proxmox container ID."
    pct status "$SERVICES_CT_ID" >/dev/null 2>&1 &&
      fail "Container ID $SERVICES_CT_ID is already in use."
    write_state
  fi

  if ! pct status "$SERVICES_CT_ID" >/dev/null 2>&1; then
    prepare_settings
    create_services_lxc
    write_state
  fi

  save_services_ct_mac
  configure_lxc_data_mount
  if [[ $LXC_MOUNT_CHANGED == true ]] && is_lxc_running "$SERVICES_CT_ID"; then
    pct stop "$SERVICES_CT_ID" --timeout 60
  fi
  if ! is_lxc_running "$SERVICES_CT_ID"; then
    pct start "$SERVICES_CT_ID"
  fi

  wait_for_lxc
  install_docker_in_lxc
  configure_env
  sync_project
  pct exec "$SERVICES_CT_ID" -- bash /opt/ha/scripts/stack.sh install

  echo "Deployment is up."
  echo "Home Assistant VM ID: $HA_VM_ID"
  echo "Home Assistant VM MAC: $HA_VM_MAC"
  echo "Query its IP with: qm guest cmd $HA_VM_ID network-get-interfaces"
  echo "Services LXC ID: $SERVICES_CT_ID"
  echo "Services LXC address: $(services_ip)"
  echo "Persistent application data: $DATA_DIR"
}

update_deployment() {
  require_proxmox
  load_state
  load_haos_vm_mac
  load_services_ct_mac
  pct status "$SERVICES_CT_ID" >/dev/null 2>&1 ||
    fail "Services LXC $SERVICES_CT_ID is missing; run install first."
  exec 9>"$LOCK_FILE"
  flock -n 9 || fail "Another installer operation is already running."
  capture_haos_vm_mac
  ensure_haos_guest_agent
  save_services_ct_mac
  if ! is_lxc_running "$SERVICES_CT_ID"; then
    pct start "$SERVICES_CT_ID"
  fi
  wait_for_lxc
  configure_env
  sync_project
  pct exec "$SERVICES_CT_ID" -- bash /opt/ha/scripts/stack.sh update
  echo "Home Assistant VM MAC: $HA_VM_MAC"
}

uninstall_deployment() {
  require_proxmox
  load_state

  if [[ $CONFIRM != true ]]; then
    if [[ ! -t 0 ]]; then
      fail "Uninstall removes the managed VM/LXC. Re-run with --yes to confirm."
    fi
    read -r -p "Back up HAOS, remove the managed VM/LXC, and keep app data? [y/N] " answer
    [[ ${answer,,} == y || ${answer,,} == yes ]] || exit 1
  fi

  exec 9>"$LOCK_FILE"
  flock -n 9 || fail "Another installer operation is already running."

  if [[ -n $SERVICES_CT_ID ]] && is_lxc_running "$SERVICES_CT_ID"; then
    if ! pct exec "$SERVICES_CT_ID" -- bash /opt/ha/scripts/stack.sh uninstall; then
      echo "Warning: Compose did not stop cleanly; removing the LXC will stop its remaining services." >&2
    fi
  fi

  if qm status "$HA_VM_ID" >/dev/null 2>&1; then
    echo "Creating a compressed Home Assistant OS backup before removal."
    vzdump "$HA_VM_ID" --mode stop --compress zstd --dumpdir "$BACKUP_DIR"
    if is_vm_running "$HA_VM_ID"; then
      qm stop "$HA_VM_ID" --timeout 120
    fi
    qm destroy "$HA_VM_ID"
  fi
  if [[ -n $SERVICES_CT_ID ]] && pct status "$SERVICES_CT_ID" >/dev/null 2>&1; then
    if is_lxc_running "$SERVICES_CT_ID"; then
      pct stop "$SERVICES_CT_ID" --timeout 60
    fi
    pct destroy "$SERVICES_CT_ID"
  fi

  rm -f -- "$STATE_FILE"
  echo "Managed VM and LXC removed."
  echo "Application data remains at $DATA_DIR."
  echo "Home Assistant backups remain at $BACKUP_DIR and will be restored by a later install."
}

status_deployment() {
  require_proxmox
  load_state
  echo "Home Assistant VM $HA_VM_ID:"
  qm status "$HA_VM_ID" 2>&1 || true
  echo "Services LXC $SERVICES_CT_ID:"
  pct status "$SERVICES_CT_ID" 2>&1 || true
  if [[ -n $SERVICES_CT_ID ]] && is_lxc_running "$SERVICES_CT_ID"; then
    pct exec "$SERVICES_CT_ID" -- bash /opt/ha/scripts/stack.sh status
  fi
}

env_file_value() {
  local key=$1
  [[ -f $DATA_DIR/.env ]] || return 0
  sed -n "s/^${key}=//p" "$DATA_DIR/.env" | tail -n 1
}

print_secret_status() {
  local key=$1
  local value
  value=$(env_file_value "$key")
  if [[ -n $value ]]; then
    printf '%s: set (%s chars)\n' "$key" "${#value}"
  else
    printf '%s: empty\n' "$key"
  fi
}

guest_mac_from_qm() {
  local config
  config=$(qm config "$1" 2>/dev/null) || return 1
  sed -n 's/^net0: [^=]*=\([^,]*\).*/\1/p' <<<"$config" | tr '[:upper:]' '[:lower:]'
}

guest_mac_from_pct() {
  local config
  config=$(pct config "$1" 2>/dev/null) || return 1
  sed -n 's/^net0: //p' <<<"$config" | sed -n 's/.*hwaddr=\([^,]*\).*/\1/p' | tr '[:upper:]' '[:lower:]'
}

info_deployment() {
  local ha_status lxc_status ha_mac_live lxc_mac_live ha_ip services_address
  local ha_url lan_domain lan_bind_ip caddy_subnet home_assistant_url
  local agent_config backup_count latest_backup

  require_proxmox
  if [[ ! -f $STATE_FILE ]]; then
    fail "No installation state found at $STATE_FILE. Run install first."
  fi
  load_state
  load_haos_vm_mac
  load_services_ct_mac

  ha_status="missing"
  if qm status "$HA_VM_ID" >/dev/null 2>&1; then
    ha_status=$(qm status "$HA_VM_ID" 2>/dev/null | awk '{print $2}')
  fi
  lxc_status="missing"
  if [[ -n $SERVICES_CT_ID ]] && pct status "$SERVICES_CT_ID" >/dev/null 2>&1; then
    lxc_status=$(pct status "$SERVICES_CT_ID" 2>/dev/null | awk '{print $2}')
  fi

  ha_mac_live=$(guest_mac_from_qm "$HA_VM_ID" 2>/dev/null || true)
  lxc_mac_live=$(guest_mac_from_pct "$SERVICES_CT_ID" 2>/dev/null || true)
  ha_ip=""
  if is_vm_running "$HA_VM_ID"; then
    ha_ip=$(haos_ipv4 2>/dev/null || true)
  fi
  services_address=""
  if [[ -n $SERVICES_CT_ID ]] && is_lxc_running "$SERVICES_CT_ID"; then
    services_address=$(services_ip 2>/dev/null || true)
  fi
  ha_url=""
  if [[ -n $ha_ip ]]; then
    ha_url=$(home_assistant_url_for_ip "$ha_ip" 2>/dev/null || printf 'http://%s:8123' "$ha_ip")
  fi
  agent_config=$(qm config "$HA_VM_ID" 2>/dev/null | sed -n 's/^agent: //p' || true)

  lan_domain=$(env_file_value LAN_DOMAIN)
  lan_domain=${lan_domain:-homelab.home.arpa}
  lan_bind_ip=$(env_file_value LAN_BIND_IP)
  lan_bind_ip=${lan_bind_ip:-$services_address}
  caddy_subnet=$(env_file_value CADDY_NETWORK_SUBNET)
  caddy_subnet=${caddy_subnet:-172.30.0.0/24}
  home_assistant_url=$(env_file_value HOME_ASSISTANT_DOCKER_URL)

  backup_count=0
  latest_backup=""
  if [[ -d $BACKUP_DIR ]]; then
    backup_count=$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'vzdump-qemu-*.vma.zst' 2>/dev/null | wc -l | tr -d ' ')
    latest_backup=$(latest_haos_backup || true)
  fi

  echo "=== Proxmox stack ==="
  echo "State file: $STATE_FILE"
  echo "Persistent root: $PERSIST_ROOT"
  echo "Application data: $DATA_DIR"
  echo "HAOS backups: $BACKUP_DIR"
  echo "Bridge: ${PVE_BRIDGE:-unknown}"
  echo "VM storage: ${PVE_STORAGE:-unknown}"
  echo "Template storage: ${PVE_TEMPLATE_STORAGE:-unknown}"
  echo

  echo "=== Home Assistant OS VM ==="
  echo "VM ID: $HA_VM_ID"
  echo "Status: $ha_status"
  echo "MAC (saved): ${HA_VM_MAC:-unset}"
  echo "MAC (live): ${ha_mac_live:-unavailable}"
  echo "IPv4 (guest agent): ${ha_ip:-unavailable}"
  echo "Probed HA URL: ${ha_url:-unavailable}"
  echo "QEMU guest agent config: ${agent_config:-disabled/unknown}"
  if [[ -n $ha_ip ]]; then
    echo "Direct HA UI: $ha_url/"
    echo "Supervisor UI: http://$ha_ip:4357/"
  fi
  echo

  echo "=== Services LXC ==="
  echo "CT ID: ${SERVICES_CT_ID:-unset}"
  echo "Status: $lxc_status"
  echo "MAC (saved): ${SERVICES_CT_MAC:-unset}"
  echo "MAC (live): ${lxc_mac_live:-unavailable}"
  echo "IPv4: ${services_address:-unavailable}"
  if [[ -n $services_address ]]; then
    echo "AdGuard setup: http://$services_address:3000/"
    echo "AdGuard admin: http://$services_address:3001/"
  fi
  echo

  echo "=== Compose / proxy env ==="
  if [[ -f $DATA_DIR/.env ]]; then
    echo "LAN_BIND_IP: ${lan_bind_ip:-unset}"
    echo "LAN_DOMAIN: $lan_domain"
    echo "HOME_ASSISTANT_DOCKER_URL: ${home_assistant_url:-unset}"
    echo "CADDY_NETWORK_SUBNET: $caddy_subnet"
    echo "CADDY_NETWORK_IP: $(env_file_value CADDY_NETWORK_IP)"
    echo "CADDY_NETWORK_IP_RANGE: $(env_file_value CADDY_NETWORK_IP_RANGE)"
    echo "HOMEPAGE_ALLOWED_HOSTS: $(env_file_value HOMEPAGE_ALLOWED_HOSTS)"
    echo "DATA_ROOT: $(env_file_value DATA_ROOT)"
    echo "OLLAMA_MODEL: $(env_file_value OLLAMA_MODEL)"
    echo "NTFY_BASE_URL: $(env_file_value NTFY_BASE_URL)"
    echo "TELEGRAM_AUTO_SEND: $(env_file_value TELEGRAM_AUTO_SEND)"
    print_secret_status HOME_ASSISTANT_TOKEN
    print_secret_status LANGSMITH_API_KEY
    print_secret_status TELEGRAM_BOT_TOKEN
    print_secret_status TELEGRAM_CHAT_ID
    print_secret_status OBSIDIAN_PASSWORD
    print_secret_status DOZZLE_ADMIN_PASSWORD
  else
    echo "No .env at $DATA_DIR/.env"
  fi
  if [[ -f $DATA_DIR/homeassistant-http.yaml ]]; then
    echo "HA proxy snippet: $DATA_DIR/homeassistant-http.yaml"
  else
    echo "HA proxy snippet: missing (run update to generate)"
  fi
  echo

  echo "=== Service URLs ==="
  echo "Homepage: https://$lan_domain/  https://homepage.$lan_domain/"
  echo "Home Assistant: https://homeassistant.$lan_domain/"
  echo "n8n: https://n8n.$lan_domain/"
  echo "Obsidian: https://obsidian.$lan_domain/"
  echo "ntfy: https://ntfy.$lan_domain/"
  echo "Dozzle: https://dozzle.$lan_domain/"
  echo "AdGuard DNS UI: https://dns.$lan_domain/"
  if [[ -n $services_address ]]; then
    echo "Assistant API (LXC localhost only): http://127.0.0.1:8000/docs"
    echo "Ollama (LXC localhost only): http://127.0.0.1:11434/"
  fi
  echo

  echo "=== Backups ==="
  echo "HAOS backup count: $backup_count"
  if [[ -n $latest_backup ]]; then
    echo "Latest HAOS backup: $latest_backup"
  else
    echo "Latest HAOS backup: none"
  fi
  echo

  if [[ -n $SERVICES_CT_ID ]] && is_lxc_running "$SERVICES_CT_ID"; then
    echo "=== Docker Compose ==="
    pct exec "$SERVICES_CT_ID" -- bash /opt/ha/scripts/stack.sh status || true
  else
    echo "=== Docker Compose ==="
    echo "Services LXC is not running; skip compose status."
  fi
}

case "$ACTION" in
install) install_or_update ;;
update) update_deployment ;;
uninstall) uninstall_deployment ;;
status) status_deployment ;;
info) info_deployment ;;
*)
  echo "Usage: $0 {install|update|status|info|uninstall [--yes]}" >&2
  exit 2
  ;;
esac
