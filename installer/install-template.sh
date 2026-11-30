#!/usr/bin/env bash
#
# Bobcat Miner 300 (G290/G295) -> Reticulum LoRa node, one-step installer.
#
# Turns a Bobcat running the community Armbian image (sicXnull/Bobcat-Armbian)
# into a Reticulum node that uses its onboard SX1302 radio as a single
# RNode-compatible LoRa channel. Self-extracting: the code is appended to this
# file, so copying this one file to the node is all that is needed.
#
#   scp bobcat-g295-install.sh root@<bobcat>:  &&  ssh root@<bobcat> ./bobcat-g295-install.sh
#
# Everything can be given as options or as a config file (--config FILE, see
# docs/config-reference.md). Options override the file. --dry-run shows the
# resulting plan without touching anything.
#
# What it does (safe to re-run):
#   1. checks this really is a Bobcat 29x with /dev/spidev5.0
#   2. optionally sets up networking through netplan (Wi-Fi, Ethernet, or your own file)
#   3. optionally applies OS settings (hostname, timezone, SSH keys, root password)
#   4. installs python3-venv, python3-pip, gcc, make, patch, gpiod if missing
#      (never runs apt upgrade; holds the kernel/u-boot packages like the image docs say)
#   5. unpacks the code to /opt/bobcat-lora, builds the HAL, makes a venv with rns
#   6. writes /etc/reticulum/config, links the interface
#   7. installs and starts the rnsd-sx1302 systemd service, then checks the radio is up
#      and installs self-recovery: persistent logs, hardware watchdog, network watchdog
#   8. keeps a copy of the config file (and the files it points to) in /etc/bobcat-lora/
#
# Build: @BUILD_INFO@

set -euo pipefail

# Locations can be overridden through the environment (used by the tests).
PREFIX="${BOBCAT_PREFIX:-/opt/bobcat-lora}"
CONFIGDIR="${BOBCAT_RETICULUM_DIR:-/etc/reticulum}"
STATEDIR="${BOBCAT_STATE_DIR:-/etc/bobcat-lora}"
SSH_DIR="${BOBCAT_SSH_DIR:-/root/.ssh}"
SYSTEMD_DIR="${BOBCAT_SYSTEMD_DIR:-/etc/systemd}"
SBIN_DIR="${BOBCAT_SBIN_DIR:-/usr/local/sbin}"
SYSCTL_DIR="${BOBCAT_SYSCTL_DIR:-/etc/sysctl.d}"
WATCHDOG_DEV="${BOBCAT_WATCHDOG_DEV:-/dev/watchdog0}"
# A plain public key line: type, base64 blob, optional comment. Options such as
# command="..." in front are deliberately not accepted.
SSH_KEY_RE='^(ssh-(rsa|ed25519)|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)[[:space:]]+[A-Za-z0-9+/=]+([[:space:]].*)?$'
SERVICE="rnsd-sx1302"
PROFILE="$PREFIX/bobcat-g295/bobcat-g295-us915.conf"

# Radio
OPT_FREQ="" OPT_BW="" OPT_SF="" OPT_CR="" OPT_TXP="" OPT_PREAMBLE=""
# Reticulum
OPT_TRANSPORT=1 OPT_AUTOIF=1 OPT_RNODE_FRAMING=1 OPT_IFMODE=""
OPT_RADIO=auto RADIO_ABSENT=0      # auto: use the radio if one answers; no: none fitted, skip it; yes: insist on it
OPT_IFAC_NET="" OPT_IFAC_PASS="" OPT_IFAC_PASS_FILE=""
OPT_RESILIENCE=1 OPT_NW_TARGET="" OPT_NW_REBOOT=20 OPT_LOG_DAYS=14 OPT_LOG_MB=100
OPT_TCP_PORT="" OPT_TCP_CLIENTS=() OPT_RNS_CONFIG=""
OPT_WG_B64="" OPT_WG_FILE="" OPT_WG_IFACE=wg0 WG_TEXT=""
WG_DIR="${BOBCAT_WG_DIR:-/etc/wireguard}"
OPT_WEBUI=0 OPT_WEBUI_HASH="" OPT_WEBUI_PORT=443 OPT_WEBUI_DOMAIN="" OPT_CF_TOKEN="" OPT_CF_ZONE="" OPT_ACME_EMAIL=""
LE_DIR="${BOBCAT_LE_DIR:-/etc/letsencrypt}"
ACME_SERVER="${BOBCAT_ACME_SERVER:-}"      # for tests or the Let's Encrypt staging server
# The web interface is this release of github.com/nmadd57/rnsd-webui, installed as the wheel the release workflow built, and
# only if its SHA-256 is the one below (pip refuses anything else). Its dependencies come from the hashed lock file.
# To move to a new release: update the three values below from the release's SHA256SUMS file.
WEBUI_REF="v0.1.3"
WEBUI_WHEEL="rnsd_webui-0.1.3-py3-none-any.whl"
WEBUI_WHEEL_SHA256="e103d697f046e6fdf0fc057af1fa03053f4a24b90eb0f1de0c94d0ceff5bf251"
WEBUI_WHEEL_URL="https://github.com/nmadd57/rnsd-webui/releases/download/$WEBUI_REF/$WEBUI_WHEEL"
WEBUI_SPEC="${BOBCAT_WEBUI_SPEC:-}"        # tests or a mirror: install this instead (not hash-checked)
WEBUI_DIR="${BOBCAT_WEBUI_DIR:-/var/lib/rnsd-webui}"
WEBUI_USER="${BOBCAT_WEBUI_USER:-rnsd-webui}"
# Behaviour
OPT_FORCE_CONFIG=0 OPT_START=1 OPT_HOLD=1 OPT_FORCE_BOARD=0 OPT_EXTRACT_ONLY=""
OPT_DRY_RUN=0 OPT_CONFIG=""
# Network
OPT_WIFI_SSID="" OPT_WIFI_PASS="${BOBCAT_WIFI_PASS:-}" OPT_WIFI_PASS_FILE=""
OPT_WIFI_HIDDEN=0 OPT_WIFI_OPEN=0 OPT_NETPLAN_FILE="" OPT_NO_APPLY=0
OPT_ETH_MODE="" OPT_ETH_ADDR="" OPT_ETH_GW="" OPT_ETH_DNS=""
OPT_NETWORK_ONLY=0 OPT_REVERT_SECS=180
# Operating system
OPT_HOSTNAME="" OPT_TIMEZONE="" OPT_SSH_KEYS="" OPT_SSH_KEYS_FILE="" OPT_GH_USERS=()
OPT_ROOT_HASH="" OPT_SKIP_WIZARD=0
OPT_USER_NAME="" OPT_USER_HASH="" OPT_USER_SUDO=0 OPT_USER_KEYS="" OPT_USER_GH_USERS=()

SERVICE_STARTED_AT=""
CURRENT_CONFIG=""

log()  { printf '==> %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

usage() {
    cat <<'EOF'
Usage: bobcat-g295-install.sh [options]

Config file:
  --config FILE         read KEY=value settings from FILE (see docs/config-reference.md).
                        Options below override the file. A copy is kept in /etc/bobcat-lora/.
  --dry-run             validate everything and print the plan and the generated
                        configs (secrets masked); change nothing, needs no root

Radio settings (default: 915 MHz, 125 kHz, SF8, CR 4/5, 14 dBm - must match
the other nodes on your network):
  --frequency HZ        e.g. 915000000
  --bandwidth HZ        125000, 250000 or 500000 (the SX1302 cannot do 62.5 kHz)
  --spreadingfactor N   7-12
  --codingrate N        5-8 (4/5 .. 4/8)
  --txpower DBM         12-16 (limit of the shipped TX gain table)
  --preamble N          preamble symbols, 6-1000 (profile default 18, RNode's minimum)

Reticulum:
  --no-radio            no LoRa radio is fitted: skip the HAL build and the radio interface (Reticulum still runs)
  --radio               insist on the radio (the default, auto, notices a missing one and carries on without it)
  --no-transport        do not forward/repeat other nodes' traffic
  --no-autointerface    do not enable the LAN AutoInterface
  --no-rnode-framing    send raw frames (only for talking to another raw node)
  --interface-mode M    full | gateway | access_point | roaming | boundary | pointtopoint
  --ifac-netname NAME   interface access control network name (must match peers)
  --ifac-passphrase-file F   IFAC passphrase, first line of F
  --tcp-server-port N   also listen for Reticulum TCP links on port N (opens a port)
  --tcp-client HOST:PORT  also connect to a Reticulum TCP server (repeatable)
  --webui               also install the rnsd web interface (HTTPS on port 443, plain HTTP redirected)
  --webui-password-hash H  its login password as a hash (pbkdf2-sha256$... or scrypt$...)
  --webui-port N        its HTTPS port (default 443)
  --webui-domain NAME   a trusted certificate for this name from Let's Encrypt, validated through DNS
  --cloudflare-token-file F  the Cloudflare API token (Zone:DNS:Edit) certbot uses for that, first line of F
  --cloudflare-zone-id ID    the zone's ID (32 hex digits, on the zone's Overview page): the zone is then not looked up by
                        name, so the token needs no Zone:Zone:Read permission (optional)
  --acme-email ADDR     contact address for Let's Encrypt (optional)
  --wireguard-config F  connect to a WireGuard VPN at boot with this wg-quick config (no PostUp-style hooks)
  --wireguard-interface NAME  its interface name (default wg0)
  --reticulum-config F  use F as /etc/reticulum/config instead of generating one
  --force-config        overwrite /etc/reticulum/config even if it was edited by hand

Self-recovery (on by default; see docs/self-recovery.md):
  --no-resilience       do not install, and remove if present: journal flushing, the
                        hardware watchdog and the network watchdog
  --netwatch-target H   ping this address instead of the default gateway
  --netwatch-reboot-minutes N
                        reboot after N minutes without network (5-1440, default 20;
                        0 = never reboot, the other recovery steps still run)
  --log-keep-days N     keep rotated logs and journal this long (1-365, default 14)
  --log-max-mb N        cap on rotated logs kept on disk (20-2000, default 100)

Networking (netplan, rendered by NetworkManager; applied BEFORE packages are
installed, so a node with no cable can get online first):
  --wifi-ssid SSID      join this Wi-Fi network (2.4 GHz only on this hardware)
  --wifi-pass PASS      its passphrase (visible in `ps`/history: prefer one of
                        the next two)
  --wifi-pass-file F    read the passphrase from the first line of file F
                        (or set BOBCAT_WIFI_PASS in the environment)
  --wifi-hidden         the SSID is hidden (not broadcast)
  --wifi-open           the network has no password
  --eth-mode MODE       dhcp | static | keep (default keep: leave Ethernet alone)
  --eth-address CIDR    static address, e.g. 192.168.1.50/24 (with --eth-mode static)
  --eth-gateway IP      default gateway for static Ethernet
  --eth-dns A,B         DNS servers for static Ethernet
  --netplan-file F      install your own netplan YAML instead ("-" = read stdin).
                        Mutually exclusive with the Wi-Fi/Ethernet options.
  --no-apply            write/validate the netplan file but do not apply it
  --network-only        stop after the networking step
  --revert-after SECS   auto-revert a netplan change that leaves no internet
                        after this long (default 180)

Operating system:
  --hostname NAME       set the hostname
  --timezone ZONE       e.g. America/New_York
  --ssh-key-file F      add the public keys in F to root's authorized_keys
  --ssh-github-user U   also add the public keys GitHub publishes for user U
                        (https://github.com/U.keys), fetched at install time;
                        repeatable. The install stops if U does not exist or has
                        no usable keys, rather than leave you without access
  --root-password-hash H   set root's password from a crypt(3) hash (mkpasswd -m sha-512)
  --skip-first-login-wizard   remove Armbian's interactive first-login prompt

Other:
  --no-start            install but do not enable/start the service
  --no-hold             do not apt-mark hold the kernel/u-boot packages
  --force-board         skip the "is this a Bobcat 29x" check
  --extract-only DIR    just unpack the code into DIR and stop
  -h, --help            this help
EOF
}

# ---------------------------------------------------------------------------
# Config file parsing. The file is parsed, never executed; only known keys count.
# ---------------------------------------------------------------------------

# Does root still have the community image's public password (1234)? True also when it cannot be told (not root, or no
# shadow entry), because the answer is used to refuse to leave that password in place. A locked account (no password
# login) is not the default. BOBCAT_SHADOW names a shadow-format file, for tests.
root_password_is_default() {
    local line hash
    if [[ -n "${BOBCAT_SHADOW:-}" ]]; then line="$(grep '^root:' "$BOBCAT_SHADOW" 2>/dev/null || true)"; else line="$(getent shadow root 2>/dev/null || true)"; fi
    [[ -n "$line" ]] || return 0
    hash="$(cut -d: -f2 <<<"$line")"
    [[ -n "$hash" ]] || return 0                                  # an empty hash is a password-less root
    case "$hash" in '!'*|'*'*) return 1 ;; esac                   # locked: no password login at all
    have perl || return 0
    [[ "$(perl -e 'print crypt($ARGV[0], $ARGV[1])' 1234 "$hash" 2>/dev/null)" == "$hash" ]]
}

# Check a wg-quick config as data. Prints one line per problem and returns 1 if there are any. Only plain WireGuard
# settings are accepted: PreUp/PostUp/PreDown/PostDown run shell commands as root, and a settings file is never code.
wg_problems() {
    local text="$1" line key val lower section="" bad=0 iface_seen=0 priv=0 addr=0 peers=0 pub=0 allowed=0
    local b64='^[A-Za-z0-9+/]{43}=$' cidr='^[0-9A-Fa-f:.]+/[0-9]{1,3}$' item
    problem() { echo "$1"; bad=1; }
    peer_done() { [[ "$section" != peer ]] || { [[ "$pub" -eq 1 && "$allowed" -eq 1 ]] || problem "every [Peer] needs a PublicKey and AllowedIPs"; }; }
    [[ "${#text}" -le 8192 ]] || problem "the WireGuard config is larger than 8 KiB"
    LC_ALL=C grep -q '[^[:print:][:space:]]' <<<"$text" && problem "the WireGuard config contains control or non-ASCII characters"
    while IFS= read -r line; do
        line="${line%$'\r'}"; line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
        [[ -n "$line" ]] || continue
        if [[ "$line" =~ ^\[([A-Za-z]+)\]$ ]]; then
            peer_done
            lower="${BASH_REMATCH[1],,}"
            case "$lower" in
                interface) [[ "$iface_seen" -eq 0 ]] || problem "only one [Interface] section is allowed"; iface_seen=1; section=interface ;;
                peer) section=peer; peers=$((peers + 1)); pub=0; allowed=0 ;;
                *) problem "unknown section [${BASH_REMATCH[1]}]"; section="" ;;
            esac
            continue
        fi
        if [[ ! "$line" =~ ^([A-Za-z]+)[[:space:]]*=[[:space:]]*(.*)$ ]]; then problem "not a 'Key = value' line: ${line:0:40}"; continue; fi
        key="${BASH_REMATCH[1],,}"; val="${BASH_REMATCH[2]}"
        case "$key" in
            preup|postup|predown|postdown|saveconfig) problem "$key is not supported: script hooks would run commands as root (the settings are data, never code)"; continue ;;
        esac
        case "$section:$key" in
            interface:privatekey) priv=1; [[ "$val" =~ $b64 ]] || problem "PrivateKey is not a WireGuard key (44 characters of base64)" ;;
            interface:address) addr=1; for item in ${val//,/ }; do [[ "$item" =~ $cidr ]] || problem "Address '$item' must look like 10.0.0.2/24"; done ;;
            interface:listenport) [[ "$val" =~ ^[0-9]+$ ]] && ((val >= 1 && val <= 65535)) || problem "ListenPort must be 1-65535" ;;
            interface:dns) [[ "$val" =~ ^[A-Za-z0-9.:,[:space:]-]+$ ]] || problem "DNS has odd characters" ;;
            interface:mtu) [[ "$val" =~ ^[0-9]+$ ]] && ((val >= 576 && val <= 9000)) || problem "MTU must be 576-9000" ;;
            interface:table) [[ "$val" =~ ^(off|auto|[0-9]+)$ ]] || problem "Table must be off, auto or a number" ;;
            interface:fwmark) [[ "$val" =~ ^(off|0x[0-9a-fA-F]+|[0-9]+)$ ]] || problem "FwMark must be off or a number" ;;
            peer:publickey) pub=1; [[ "$val" =~ $b64 ]] || problem "PublicKey is not a WireGuard key (44 characters of base64)" ;;
            peer:presharedkey) [[ "$val" =~ $b64 ]] || problem "PresharedKey is not a WireGuard key (44 characters of base64)" ;;
            peer:allowedips) allowed=1; for item in ${val//,/ }; do [[ "$item" =~ $cidr ]] || problem "AllowedIPs '$item' must look like 10.0.0.0/24"; done ;;
            peer:endpoint) [[ "$val" =~ ^([A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\]):[0-9]{1,5}$ ]] && ((${val##*:} >= 1 && ${val##*:} <= 65535)) || problem "Endpoint must look like host:port" ;;
            peer:persistentkeepalive) [[ "$val" =~ ^[0-9]+$ ]] && ((val <= 65535)) || problem "PersistentKeepalive must be 0-65535" ;;
            *) problem "'$key' is not a setting this installer accepts in [${section:-no section}]" ;;
        esac
    done <<<"$text"
    peer_done
    [[ "$iface_seen" -eq 1 && "$priv" -eq 1 && "$addr" -eq 1 ]] || problem "the config needs an [Interface] with a PrivateKey and an Address"
    [[ "$peers" -ge 1 ]] || problem "the config needs at least one [Peer]"
    return "$bad"
}

# yes | no | auto for the RADIO setting.
to_radio() {
    case "${1,,}" in
        yes|true|1|on)  echo yes ;;
        no|false|0|off) echo no ;;
        auto)           echo auto ;;
        *) fail "${CURRENT_CONFIG:+$CURRENT_CONFIG: }RADIO must be yes, no or auto (got '$1')" ;;
    esac
}

to_bool() {
    case "${1,,}" in
        1|yes|true|on)  echo 1 ;;
        0|no|false|off) echo 0 ;;
        *) fail "${CURRENT_CONFIG:+$CURRENT_CONFIG: }'$1' is not yes/no" ;;
    esac
}

abs_path() {   # abs_path <path> <base dir>: empty stays empty
    if [[ -z "$1" ]]; then echo ""
    elif [[ "$1" == /* ]]; then echo "$1"
    else echo "$2/$1"; fi
}

apply_config_key() {
    local key="$1" val="$2" base="$3"
    case "$key" in
        WIFI_SSID)            OPT_WIFI_SSID="$val" ;;
        WIFI_PASS)            OPT_WIFI_PASS="$val" ;;
        WIFI_HIDDEN)          OPT_WIFI_HIDDEN="$(to_bool "$val")" ;;
        WIFI_OPEN)            OPT_WIFI_OPEN="$(to_bool "$val")" ;;
        ETH_MODE)             OPT_ETH_MODE="${val,,}" ;;
        ETH_ADDRESS)          OPT_ETH_ADDR="$val" ;;
        ETH_GATEWAY)          OPT_ETH_GW="$val" ;;
        ETH_DNS)              OPT_ETH_DNS="${val// /}" ;;
        NETPLAN_FILE)         OPT_NETPLAN_FILE="$(abs_path "$val" "$base")" ;;
        HOSTNAME)             OPT_HOSTNAME="$val" ;;
        TIMEZONE)             OPT_TIMEZONE="$val" ;;
        SSH_AUTHORIZED_KEY)   [[ -z "$val" ]] || OPT_SSH_KEYS+="$val"$'\n' ;;
        SSH_AUTHORIZED_KEYS_FILE) OPT_SSH_KEYS_FILE="$(abs_path "$val" "$base")" ;;
        SSH_GITHUB_USER)      [[ -z "$val" ]] || OPT_GH_USERS+=("$val") ;;
        ROOT_PASSWORD_HASH)   OPT_ROOT_HASH="$val" ;;
        USER_NAME)            OPT_USER_NAME="$val" ;;
        USER_PASSWORD_HASH)   OPT_USER_HASH="$val" ;;
        USER_SUDO)            OPT_USER_SUDO="$(to_bool "$val")" ;;
        USER_SSH_KEY)         [[ -z "$val" ]] || OPT_USER_KEYS+="$val"$'\n' ;;
        USER_SSH_GITHUB_USER) [[ -z "$val" ]] || OPT_USER_GH_USERS+=("$val") ;;
        SKIP_FIRSTLOGIN_WIZARD) OPT_SKIP_WIZARD="$(to_bool "$val")" ;;
        FREQUENCY)            OPT_FREQ="$val" ;;
        BANDWIDTH)            OPT_BW="$val" ;;
        SPREADINGFACTOR)      OPT_SF="$val" ;;
        CODINGRATE)           OPT_CR="$val" ;;
        TXPOWER)              OPT_TXP="$val" ;;
        PREAMBLE)             OPT_PREAMBLE="$val" ;;
        RNODE_FRAMING)        OPT_RNODE_FRAMING="$(to_bool "$val")" ;;
        TRANSPORT)            OPT_TRANSPORT="$(to_bool "$val")" ;;
        RADIO)                OPT_RADIO="$(to_radio "$val")" ;;
        AUTOINTERFACE)        OPT_AUTOIF="$(to_bool "$val")" ;;
        INTERFACE_MODE)       OPT_IFMODE="${val,,}" ;;
        IFAC_NETNAME)         OPT_IFAC_NET="$val" ;;
        IFAC_PASSPHRASE)      OPT_IFAC_PASS="$val" ;;
        TCP_SERVER_PORT)      OPT_TCP_PORT="$val" ;;
        WEBUI)                OPT_WEBUI="$(to_bool "$val")" ;;
        WEBUI_PASSWORD_HASH)  OPT_WEBUI_HASH="$val" ;;
        WEBUI_PORT)           OPT_WEBUI_PORT="$val" ;;
        WEBUI_DOMAIN)         OPT_WEBUI_DOMAIN="${val,,}" ;;
        CLOUDFLARE_API_TOKEN) OPT_CF_TOKEN="$val" ;;
        CLOUDFLARE_ZONE_ID)   OPT_CF_ZONE="${val,,}" ;;
        ACME_EMAIL)           OPT_ACME_EMAIL="$val" ;;
        WIREGUARD_CONFIG_B64) OPT_WG_B64="$val" ;;
        WIREGUARD_CONFIG_FILE) OPT_WG_FILE="$(abs_path "$val" "$base")" ;;
        WIREGUARD_INTERFACE)  OPT_WG_IFACE="$val" ;;
        TCP_CLIENT)           [[ -z "$val" ]] || OPT_TCP_CLIENTS+=("$val") ;;
        RETICULUM_CONFIG_FILE) OPT_RNS_CONFIG="$(abs_path "$val" "$base")" ;;
        RESILIENCE)           OPT_RESILIENCE="$(to_bool "$val")" ;;
        NETWATCH_TARGET)      OPT_NW_TARGET="$val" ;;
        NETWATCH_REBOOT_MINUTES) OPT_NW_REBOOT="$val" ;;
        LOG_KEEP_DAYS)        OPT_LOG_DAYS="$val" ;;
        LOG_MAX_MB)           OPT_LOG_MB="$val" ;;
        SCRUB_BOOT_CONF)      : ;;   # used by the first-boot service only
        *)                    warn "$CURRENT_CONFIG: ignoring unknown key $key" ;;
    esac
}

load_config_file() {
    local file="$1" base line key val
    [[ -n "$file" && -r "$file" ]] || fail "cannot read config file '$file'"
    base="$(cd "$(dirname "$file")" && pwd)"
    CURRENT_CONFIG="$file"
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        if [[ "$line" =~ ^[[:space:]]*([A-Z0-9_]+)[[:space:]]*=(.*)$ ]]; then
            key="${BASH_REMATCH[1]}"
            val="${BASH_REMATCH[2]}"
            val="${val#"${val%%[![:space:]]*}"}"
            if [[ "$val" =~ ^\"(.*)\"$ ]]; then val="${BASH_REMATCH[1]}"
            elif [[ "$val" =~ ^\'(.*)\'$ ]]; then val="${BASH_REMATCH[1]}"; fi
            apply_config_key "$key" "$val" "$base"
        else
            warn "$file: ignoring a line that is not KEY=value (not shown: it may be a secret)"
        fi
    done < "$file"
    CURRENT_CONFIG=""
}

# The config file is loaded first so that options on the command line win.
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
    if [[ "${args[i]}" == "--config" ]]; then
        OPT_CONFIG="${args[i + 1]:-}"
        [[ -n "$OPT_CONFIG" ]] || fail "--config needs a file"
        load_config_file "$OPT_CONFIG"
        OPT_CONFIG="$(cd "$(dirname "$OPT_CONFIG")" && pwd)/$(basename "$OPT_CONFIG")"
    fi
done

while [[ $# -gt 0 ]]; do
    need() { [[ $# -ge 2 ]] || fail "$1 needs a value"; }
    case "$1" in
        --config)          need "$@"; shift 2 ;;   # already loaded above
        --dry-run)         OPT_DRY_RUN=1; shift ;;
        --frequency)       need "$@"; OPT_FREQ="$2"; shift 2 ;;
        --bandwidth)       need "$@"; OPT_BW="$2"; shift 2 ;;
        --spreadingfactor) need "$@"; OPT_SF="$2"; shift 2 ;;
        --codingrate)      need "$@"; OPT_CR="$2"; shift 2 ;;
        --txpower)         need "$@"; OPT_TXP="$2"; shift 2 ;;
        --preamble)        need "$@"; OPT_PREAMBLE="$2"; shift 2 ;;
        --no-transport)    OPT_TRANSPORT=0; shift ;;
        --no-radio)        OPT_RADIO=no; shift ;;
        --radio)           OPT_RADIO=yes; shift ;;
        --no-autointerface) OPT_AUTOIF=0; shift ;;
        --no-rnode-framing) OPT_RNODE_FRAMING=0; shift ;;
        --interface-mode)  need "$@"; OPT_IFMODE="${2,,}"; shift 2 ;;
        --ifac-netname)    need "$@"; OPT_IFAC_NET="$2"; shift 2 ;;
        --ifac-passphrase-file) need "$@"; OPT_IFAC_PASS_FILE="$2"; shift 2 ;;
        --tcp-server-port) need "$@"; OPT_TCP_PORT="$2"; shift 2 ;;
        --webui)           OPT_WEBUI=1; shift ;;
        --webui-password-hash) need "$@"; OPT_WEBUI_HASH="$2"; shift 2 ;;
        --webui-port)      need "$@"; OPT_WEBUI_PORT="$2"; shift 2 ;;
        --webui-domain)    need "$@"; OPT_WEBUI_DOMAIN="${2,,}"; shift 2 ;;
        --cloudflare-token-file) need "$@"; OPT_CF_TOKEN_FILE="$2"; shift 2 ;;
        --cloudflare-zone-id) need "$@"; OPT_CF_ZONE="${2,,}"; shift 2 ;;
        --acme-email)      need "$@"; OPT_ACME_EMAIL="$2"; shift 2 ;;
        --wireguard-config) need "$@"; OPT_WG_FILE="$2"; shift 2 ;;
        --wireguard-interface) need "$@"; OPT_WG_IFACE="$2"; shift 2 ;;
        --tcp-client)      need "$@"; OPT_TCP_CLIENTS+=("$2"); shift 2 ;;
        --reticulum-config) need "$@"; OPT_RNS_CONFIG="$2"; shift 2 ;;
        --force-config)    OPT_FORCE_CONFIG=1; shift ;;
        --no-resilience)   OPT_RESILIENCE=0; shift ;;
        --netwatch-target) need "$@"; OPT_NW_TARGET="$2"; shift 2 ;;
        --netwatch-reboot-minutes) need "$@"; OPT_NW_REBOOT="$2"; shift 2 ;;
        --log-keep-days)   need "$@"; OPT_LOG_DAYS="$2"; shift 2 ;;
        --log-max-mb)      need "$@"; OPT_LOG_MB="$2"; shift 2 ;;
        --no-start)        OPT_START=0; shift ;;
        --no-hold)         OPT_HOLD=0; shift ;;
        --force-board)     OPT_FORCE_BOARD=1; shift ;;
        --extract-only)    need "$@"; OPT_EXTRACT_ONLY="$2"; shift 2 ;;
        --wifi-ssid)       need "$@"; OPT_WIFI_SSID="$2"; shift 2 ;;
        --wifi-pass)       need "$@"; OPT_WIFI_PASS="$2"; shift 2 ;;
        --wifi-pass-file)  need "$@"; OPT_WIFI_PASS_FILE="$2"; shift 2 ;;
        --wifi-hidden)     OPT_WIFI_HIDDEN=1; shift ;;
        --wifi-open)       OPT_WIFI_OPEN=1; shift ;;
        --eth-mode)        need "$@"; OPT_ETH_MODE="${2,,}"; shift 2 ;;
        --eth-address)     need "$@"; OPT_ETH_ADDR="$2"; shift 2 ;;
        --eth-gateway)     need "$@"; OPT_ETH_GW="$2"; shift 2 ;;
        --eth-dns)         need "$@"; OPT_ETH_DNS="${2// /}"; shift 2 ;;
        --netplan-file)    need "$@"; OPT_NETPLAN_FILE="$2"; shift 2 ;;
        --no-apply)        OPT_NO_APPLY=1; shift ;;
        --network-only)    OPT_NETWORK_ONLY=1; shift ;;
        --revert-after)    need "$@"; OPT_REVERT_SECS="$2"; shift 2 ;;
        --hostname)        need "$@"; OPT_HOSTNAME="$2"; shift 2 ;;
        --timezone)        need "$@"; OPT_TIMEZONE="$2"; shift 2 ;;
        --ssh-key-file)    need "$@"; OPT_SSH_KEYS_FILE="$2"; shift 2 ;;
        --ssh-github-user) need "$@"; OPT_GH_USERS+=("$2"); shift 2 ;;
        --root-password-hash) need "$@"; OPT_ROOT_HASH="$2"; shift 2 ;;
        --user)            need "$@"; OPT_USER_NAME="$2"; shift 2 ;;
        --user-password-hash) need "$@"; OPT_USER_HASH="$2"; shift 2 ;;
        --user-sudo)       OPT_USER_SUDO=1; shift ;;
        --user-ssh-key)    need "$@"; OPT_USER_KEYS+="$2"$'\n'; shift 2 ;;
        --user-ssh-github-user) need "$@"; OPT_USER_GH_USERS+=("$2"); shift 2 ;;
        --skip-first-login-wizard) OPT_SKIP_WIZARD=1; shift ;;
        -h|--help)         usage; exit 0 ;;
        *)                 fail "unknown option: $1 (try --help)" ;;
    esac
done

# ---------------------------------------------------------------------------
# Validation (runs before anything is changed)
# ---------------------------------------------------------------------------

is_ipv4() {
    local ip="$1" o
    [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    local IFS=.
    for o in $ip; do ((o <= 255)) || return 1; done
}

validate_options() {
    local pair value ssid_bytes pass_len key line

    for pair in "frequency:$OPT_FREQ" "bandwidth:$OPT_BW" "spreadingfactor:$OPT_SF" \
                "codingrate:$OPT_CR" "txpower:$OPT_TXP" "preamble:$OPT_PREAMBLE"; do
        value="${pair#*:}"
        [[ -z "$value" || "$value" =~ ^[0-9]+$ ]] || fail "${pair%%:*} must be a whole number"
    done
    [[ -z "$OPT_BW" || "$OPT_BW" =~ ^(125000|250000|500000)$ ]] ||
        fail "bandwidth must be 125000, 250000 or 500000"
    [[ -z "$OPT_SF" ]] || { ((OPT_SF >= 7 && OPT_SF <= 12)) || fail "spreadingfactor must be 7-12"; }
    [[ -z "$OPT_CR" ]] || { ((OPT_CR >= 5 && OPT_CR <= 8)) || fail "codingrate must be 5-8"; }
    [[ -z "$OPT_FREQ" ]] || { ((OPT_FREQ >= 150000000 && OPT_FREQ <= 960000000)) ||
        fail "frequency must be between 150 MHz and 960 MHz (SX1250 range)"; }
    [[ -z "$OPT_TXP" ]] || { ((OPT_TXP >= 12 && OPT_TXP <= 16)) ||
        fail "txpower must be 12-16 dBm (limit of the shipped TX gain table)"; }
    [[ -z "$OPT_PREAMBLE" ]] || { ((OPT_PREAMBLE >= 6 && OPT_PREAMBLE <= 1000)) ||
        fail "preamble must be 6-1000 symbols"; }

    [[ "$OPT_REVERT_SECS" =~ ^[0-9]+$ ]] && ((OPT_REVERT_SECS >= 30)) ||
        fail "--revert-after must be a number of seconds, at least 30"

    # --- Reticulum
    [[ -z "$OPT_IFMODE" || "$OPT_IFMODE" =~ ^(full|gateway|access_point|roaming|boundary|pointtopoint)$ ]] ||
        fail "interface mode must be full, gateway, access_point, roaming, boundary or pointtopoint"
    if [[ -n "$OPT_IFAC_PASS_FILE" ]]; then
        [[ -r "$OPT_IFAC_PASS_FILE" ]] || fail "cannot read --ifac-passphrase-file $OPT_IFAC_PASS_FILE"
        OPT_IFAC_PASS="$(head -n1 "$OPT_IFAC_PASS_FILE" | tr -d '\r')"
    fi
    for value in "$OPT_IFAC_NET" "$OPT_IFAC_PASS"; do
        [[ "$value" != *$'\n'* && "$value" != *'"'* && "$value" != *'\'* ]] ||
            fail "IFAC name/passphrase must not contain a newline, a double quote or a backslash"
    done
    if [[ -n "$OPT_TCP_PORT" ]]; then
        [[ "$OPT_TCP_PORT" =~ ^[0-9]+$ ]] && ((OPT_TCP_PORT >= 1 && OPT_TCP_PORT <= 65535)) ||
            fail "TCP server port must be 1-65535"
    fi
    if [[ "$OPT_WEBUI" -eq 1 ]]; then
        [[ -n "$OPT_WEBUI_HASH" ]] ||
            fail "WEBUI needs WEBUI_PASSWORD_HASH (the web page makes one for you), or nobody could sign in"
        [[ "$OPT_WEBUI_PORT" =~ ^[0-9]+$ ]] && ((OPT_WEBUI_PORT >= 1 && OPT_WEBUI_PORT <= 65535)) ||
            fail "WEBUI_PORT must be 1-65535"
        [[ "$OPT_WEBUI_PORT" != "$OPT_TCP_PORT" ]] || fail "WEBUI_PORT and TCP_SERVER_PORT must differ"
    elif [[ -n "$OPT_WEBUI_HASH$OPT_WEBUI_DOMAIN$OPT_CF_TOKEN$OPT_CF_ZONE" ]]; then
        fail "WEBUI_PASSWORD_HASH, WEBUI_DOMAIN, CLOUDFLARE_API_TOKEN and CLOUDFLARE_ZONE_ID need WEBUI=yes"
    fi
    if [[ -n "${OPT_CF_TOKEN_FILE:-}" ]]; then
        [[ -r "$OPT_CF_TOKEN_FILE" ]] || fail "cannot read Cloudflare token file $OPT_CF_TOKEN_FILE"
        OPT_CF_TOKEN="$(head -n1 "$OPT_CF_TOKEN_FILE" | tr -d '\r\n')"
    fi
    if [[ -n "$OPT_CF_ZONE" ]]; then
        [[ "$OPT_CF_ZONE" =~ ^[0-9a-f]{32}$ ]] ||
            fail "CLOUDFLARE_ZONE_ID must be the zone's 32-digit ID (hexadecimal; copy it from the zone's Overview page in Cloudflare)"
        [[ -n "$OPT_WEBUI_DOMAIN" && -n "$OPT_CF_TOKEN" ]] || fail "CLOUDFLARE_ZONE_ID needs WEBUI_DOMAIN and CLOUDFLARE_API_TOKEN too"
    fi
    if [[ -n "$OPT_WEBUI_DOMAIN$OPT_CF_TOKEN" ]]; then
        [[ -n "$OPT_WEBUI_DOMAIN" && -n "$OPT_CF_TOKEN" ]] || fail "a trusted certificate needs both WEBUI_DOMAIN and CLOUDFLARE_API_TOKEN"
        [[ "$OPT_WEBUI_DOMAIN" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]] ||
            fail "WEBUI_DOMAIN must be a full domain name such as bobcat.example.com"
        [[ "$OPT_CF_TOKEN" =~ ^[A-Za-z0-9_-]{20,100}$ ]] ||
            fail "CLOUDFLARE_API_TOKEN does not look like a Cloudflare API token (create one with the Zone:DNS:Edit permission)"
    fi
    if [[ -n "$OPT_WG_B64" && -n "$OPT_WG_FILE" ]]; then fail "give the WireGuard config once: WIREGUARD_CONFIG_B64 or WIREGUARD_CONFIG_FILE, not both"; fi
    if [[ -n "$OPT_WG_B64" ]]; then
        [[ "$OPT_WG_B64" =~ ^[A-Za-z0-9+/=]+$ ]] || fail "WIREGUARD_CONFIG_B64 is not base64"
        WG_TEXT="$(printf '%s' "$OPT_WG_B64" | base64 -d 2>/dev/null)" || fail "WIREGUARD_CONFIG_B64 is not valid base64"
    elif [[ -n "$OPT_WG_FILE" ]]; then
        [[ -r "$OPT_WG_FILE" ]] || fail "cannot read WireGuard config file $OPT_WG_FILE"
        WG_TEXT="$(tr -d '\r' < "$OPT_WG_FILE")"
    fi
    [[ "$OPT_WG_IFACE" =~ ^[A-Za-z0-9_=+.-]{1,15}$ ]] || fail "the WireGuard interface name must be 1-15 characters (letters, digits, _ = + . -)"
    if [[ -n "$WG_TEXT" ]]; then
        wg_msgs="$(wg_problems "$WG_TEXT")" || fail "WireGuard config: $(head -n1 <<<"$wg_msgs")$([[ "$(wc -l <<<"$wg_msgs")" -gt 1 ]] && echo " (and $(($(wc -l <<<"$wg_msgs") - 1)) more)")"
    fi
    [[ -z "$OPT_ACME_EMAIL" || "$OPT_ACME_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || fail "ACME_EMAIL is not an email address"
    if [[ "$OPT_SKIP_WIZARD" -eq 1 && -z "$OPT_ROOT_HASH" ]] && root_password_is_default; then
        fail "SKIP_FIRSTLOGIN_WIZARD would leave the image's public default root password (1234) in place: set ROOT_PASSWORD_HASH (SSH keys do not turn the default password off), or leave the first-login prompt on"
    fi
    [[ -z "$OPT_WEBUI_HASH" || "$OPT_WEBUI_HASH" =~ ^(pbkdf2-sha256\$[0-9]{1,7}\$[0-9a-f]{2,}\$[0-9a-f]{2,}|scrypt\$[0-9]+\$[0-9]+\$[0-9]+\$[0-9a-f]+\$[0-9a-f]+)$ ]] ||
        fail "WEBUI_PASSWORD_HASH must be a pbkdf2-sha256\$... or scrypt\$... hash (the web page makes one), not a password"
    for value in "${OPT_TCP_CLIENTS[@]+"${OPT_TCP_CLIENTS[@]}"}"; do
        [[ "$value" =~ ^[A-Za-z0-9._-]+:[0-9]{1,5}$ ]] || fail "TCP client '$value' must look like host:port"
        ((${value##*:} >= 1 && ${value##*:} <= 65535)) || fail "TCP client '$value': port out of range"
    done
    [[ -z "$OPT_RNS_CONFIG" || -r "$OPT_RNS_CONFIG" ]] || fail "cannot read Reticulum config '$OPT_RNS_CONFIG'"
    if [[ -n "$OPT_RNS_CONFIG" ]]; then
        if [[ -n "$OPT_FREQ$OPT_BW$OPT_SF$OPT_CR$OPT_TXP$OPT_PREAMBLE$OPT_IFMODE$OPT_IFAC_NET$OPT_IFAC_PASS$OPT_TCP_PORT" ||
              ${#OPT_TCP_CLIENTS[@]} -gt 0 ]]; then
            warn "a complete Reticulum config was given, so the radio, IFAC, mode and TCP settings are ignored"
        fi
    fi

    # --- self-recovery
    [[ "$OPT_NW_REBOOT" =~ ^[0-9]+$ ]] && { ((OPT_NW_REBOOT == 0 || (OPT_NW_REBOOT >= 5 && OPT_NW_REBOOT <= 1440))); } ||
        fail "netwatch reboot minutes must be 0 (never) or 5-1440"
    [[ -z "$OPT_NW_TARGET" || "$OPT_NW_TARGET" =~ ^[A-Za-z0-9._-]+$ ]] ||
        fail "the netwatch target must be a host name or IP address"
    [[ "$OPT_LOG_DAYS" =~ ^[0-9]+$ ]] && ((OPT_LOG_DAYS >= 1 && OPT_LOG_DAYS <= 365)) ||
        fail "log keep days must be 1-365"
    [[ "$OPT_LOG_MB" =~ ^[0-9]+$ ]] && ((OPT_LOG_MB >= 20 && OPT_LOG_MB <= 2000)) ||
        fail "log size cap must be 20-2000 MB"

    # --- network
    if [[ -n "$OPT_NETPLAN_FILE" && ( -n "$OPT_WIFI_SSID" || -n "$OPT_ETH_MODE" && "$OPT_ETH_MODE" != "keep" ) ]]; then
        fail "a complete netplan file cannot be combined with the Wi-Fi or Ethernet settings"
    fi
    if [[ -z "$OPT_WIFI_SSID" ]]; then
        [[ -z "$OPT_WIFI_PASS_FILE" && "$OPT_WIFI_HIDDEN$OPT_WIFI_OPEN" == "00" ]] ||
            fail "wifi pass file / hidden / open need a Wi-Fi SSID"
    fi
    if [[ -n "$OPT_WIFI_PASS_FILE" ]]; then
        [[ -r "$OPT_WIFI_PASS_FILE" ]] || fail "cannot read --wifi-pass-file $OPT_WIFI_PASS_FILE"
        OPT_WIFI_PASS="$(head -n1 "$OPT_WIFI_PASS_FILE" | tr -d '\r')"
    fi
    if [[ -n "$OPT_WIFI_SSID" ]]; then
        ssid_bytes="$(printf '%s' "$OPT_WIFI_SSID" | wc -c)"
        ((ssid_bytes >= 1 && ssid_bytes <= 32)) || fail "the SSID must be 1-32 bytes"
        [[ "$OPT_WIFI_SSID$OPT_WIFI_PASS" != *$'\n'* ]] || fail "the SSID/passphrase must not contain a newline"
        if [[ "$OPT_WIFI_OPEN" -eq 1 ]]; then
            [[ -z "$OPT_WIFI_PASS" ]] || fail "an open network and a passphrase are contradictory"
        else
            [[ -n "$OPT_WIFI_PASS" ]] || fail "no Wi-Fi passphrase given (use a pass file, BOBCAT_WIFI_PASS, WIFI_PASS, or open)"
            pass_len="${#OPT_WIFI_PASS}"
            ((pass_len >= 8 && pass_len <= 64)) || fail "a WPA passphrase must be 8-63 characters (or 64 hex digits)"
        fi
    fi
    [[ -z "$OPT_ETH_MODE" || "$OPT_ETH_MODE" =~ ^(dhcp|static|keep)$ ]] ||
        fail "Ethernet mode must be dhcp, static or keep"
    if [[ "$OPT_ETH_MODE" == "static" ]]; then
        [[ "$OPT_ETH_ADDR" =~ ^[0-9.]+/[0-9]{1,2}$ ]] && is_ipv4 "${OPT_ETH_ADDR%/*}" &&
            ((${OPT_ETH_ADDR#*/} >= 1 && ${OPT_ETH_ADDR#*/} <= 32)) ||
            fail "static Ethernet needs an address like 192.168.1.50/24"
        [[ -z "$OPT_ETH_GW" ]] || is_ipv4 "$OPT_ETH_GW" || fail "the Ethernet gateway must be an IPv4 address"
        if [[ -n "$OPT_ETH_DNS" ]]; then
            local IFS=','
            for value in $OPT_ETH_DNS; do is_ipv4 "$value" || fail "DNS server '$value' is not an IPv4 address"; done
        fi
    elif [[ -n "$OPT_ETH_ADDR$OPT_ETH_GW$OPT_ETH_DNS" ]]; then
        fail "Ethernet address/gateway/DNS need Ethernet mode 'static'"
    fi
    [[ -z "$OPT_NETPLAN_FILE" || "$OPT_NETPLAN_FILE" == "-" || -r "$OPT_NETPLAN_FILE" ]] ||
        fail "cannot read netplan file $OPT_NETPLAN_FILE"

    # --- operating system
    [[ -z "$OPT_HOSTNAME" || "$OPT_HOSTNAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] ||
        fail "hostname must be letters, digits and hyphens (1-63 characters, no leading/trailing hyphen)"
    [[ -z "$OPT_TIMEZONE" || ( "$OPT_TIMEZONE" =~ ^[A-Za-z0-9_+/-]+$ && "$OPT_TIMEZONE" != *..* ) ]] ||
        fail "timezone '$OPT_TIMEZONE' is not valid (example: America/New_York)"
    [[ -z "$OPT_ROOT_HASH" || "$OPT_ROOT_HASH" =~ ^\$[0-9a-z]+\$[^[:space:]:]+$ ]] ||
        fail "the root password must be given as a crypt(3) hash, e.g. from: mkpasswd -m sha-512"
    [[ -z "$OPT_USER_HASH" || "$OPT_USER_HASH" =~ ^\$[0-9a-z]+\$[^[:space:]:]+$ ]] ||
        fail "the user's password must be given as a crypt(3) hash, e.g. from: mkpasswd -m sha-512"
    if [[ -n "$OPT_USER_NAME" ]]; then
        [[ "$OPT_USER_NAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] ||
            fail "the user name must be lowercase letters, digits, - and _ (start with a letter or _, at most 32 characters)"
        [[ "$OPT_USER_NAME" != root ]] || fail "USER_NAME is for a second user; root is already there (use ROOT_PASSWORD_HASH)"
        [[ -n "$OPT_USER_HASH" || -n "$OPT_USER_KEYS" || ${#OPT_USER_GH_USERS[@]} -gt 0 ]] ||
            fail "USER_NAME needs USER_PASSWORD_HASH (a crypt(3) hash), USER_SSH_KEY or USER_SSH_GITHUB_USER, or the user could not log in"
        [[ "$OPT_USER_SUDO" -eq 0 || -n "$OPT_USER_HASH" ]] || fail "USER_SUDO needs USER_PASSWORD_HASH (sudo asks for the password)"
    elif [[ -n "$OPT_USER_HASH$OPT_USER_KEYS" || ${#OPT_USER_GH_USERS[@]} -gt 0 || "$OPT_USER_SUDO" -eq 1 ]]; then
        fail "USER_PASSWORD_HASH, USER_SSH_KEY, USER_SSH_GITHUB_USER and USER_SUDO need USER_NAME"
    fi
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        [[ "$line" =~ $SSH_KEY_RE ]] || fail "a USER_SSH_KEY is not a plain public key (options such as command= are not accepted)"
    done <<< "$OPT_USER_KEYS"
    for value in "${OPT_USER_GH_USERS[@]+"${OPT_USER_GH_USERS[@]}"}"; do
        [[ "$value" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$ && "$value" != *--* ]] ||
            fail "'$value' is not a valid GitHub username (letters, digits, single hyphens, up to 39 characters)"
    done
    if [[ -n "$OPT_SSH_KEYS_FILE" ]]; then
        [[ -r "$OPT_SSH_KEYS_FILE" ]] || fail "cannot read SSH key file $OPT_SSH_KEYS_FILE"
        OPT_SSH_KEYS+="$(tr -d '\r' < "$OPT_SSH_KEYS_FILE")"$'\n'
    fi
    while IFS= read -r line; do
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        [[ "$line" =~ $SSH_KEY_RE ]] ||
            fail "an SSH key line is not a plain public key (options such as command= are not accepted)"
    done <<< "$OPT_SSH_KEYS"
    for value in "${OPT_GH_USERS[@]+"${OPT_GH_USERS[@]}"}"; do
        [[ "$value" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$ && "$value" != *--* ]] ||
            fail "'$value' is not a valid GitHub username (letters, digits, single hyphens, up to 39 characters)"
    done
}

validate_options

# ---------------------------------------------------------------------------
# Unpack the appended payload
# ---------------------------------------------------------------------------

extract_payload() {
    local dest="$1" start
    start="$(LC_ALL=C awk '/^__PAYLOAD_BELOW__$/ { print NR + 1; exit }' "$0")"
    [[ -n "$start" ]] || fail "no payload found in $0"
    mkdir -p "$dest"
    tail -n +"$start" "$0" | tar -xzf - -C "$dest"
}

if [[ -n "$OPT_EXTRACT_ONLY" ]]; then
    extract_payload "$OPT_EXTRACT_ONLY"
    log "Unpacked to $OPT_EXTRACT_ONLY"
    exit 0
fi

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------

preflight() {
    log "Checking this machine"
    [[ "$EUID" -eq 0 ]] || fail "run as root (the radio, GPIO and systemd all need it)"
    have apt-get || fail "apt-get not found; this installer supports Debian/Armbian only"
    have systemctl || fail "systemd is required"

    local model compat
    model="$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || true)"
    compat="$(tr '\0' ' ' < /proc/device-tree/compatible 2>/dev/null || true)"
    note "board: ${model:-unknown} (${compat:-unknown})"

    if [[ "$OPT_FORCE_BOARD" -eq 0 ]]; then
        [[ "$compat" == *"bobcat,29x"* ]] ||
            fail "this is not a Bobcat 29x (G290/G295). Use --force-board to override at your own risk"
    fi
    if [[ "$OPT_RADIO" != no ]]; then
        [[ -e /dev/spidev5.0 ]] ||
            fail "/dev/spidev5.0 is missing: this is not the community Bobcat-Armbian image (the radio's SPI bus is exposed by its device tree)"
    fi

    if pgrep -f '[b]in/rnsd' >/dev/null 2>&1 && ! systemctl is-active --quiet "$SERVICE"; then
        fail "an rnsd is already running outside the $SERVICE service; stop it first (it would hold the radio)"
    fi
    if [[ "$OPT_RADIO" == no ]]; then note "ok: Bobcat 29x (no radio fitted: the radio interface is skipped)"; else note "ok: Bobcat 29x with /dev/spidev5.0"; fi
}

# ---------------------------------------------------------------------------
# Networking through netplan
# ---------------------------------------------------------------------------

mask_secrets() {
    sed -E 's/((password|passphrase|pass_phrase|psk|key|hash|token|b64)[a-z_0-9-]*[[:space:]]*[:=][[:space:]]*).*/\1<hidden>/I'
}

net_ok() {
    # A default route and a TCP connection to PyPI (needed by this installer).
    ip route show default 2>/dev/null | grep -q . &&
        timeout 5 bash -c 'exec 3<>/dev/tcp/pypi.org/443' 2>/dev/null
}

wait_for() {
    local seconds="$1" i
    shift
    for ((i = 0; i < seconds; i += 2)); do
        "$@" && return 0
        sleep 2
    done
    return 1
}

wifi_connected() {
    [[ "$(nmcli -g GENERAL.STATE dev show "$1" 2>/dev/null)" == 100* ]]
}

wants_generated_network() {
    [[ -n "$OPT_WIFI_SSID" || "$OPT_ETH_MODE" == "dhcp" || "$OPT_ETH_MODE" == "static" ]]
}

# Write the Wi-Fi and/or Ethernet definitions with PyYAML so any SSID or
# passphrase is quoted correctly. Secrets travel in the environment, never on
# a command line.
generate_network_yaml() {
    local out="$1" wifi_iface="$2" eth_iface="$3"
    W_SSID="$OPT_WIFI_SSID" W_PASS="$OPT_WIFI_PASS" W_IFACE="$wifi_iface" W_HIDDEN="$OPT_WIFI_HIDDEN" \
    E_IFACE="$eth_iface" E_MODE="$OPT_ETH_MODE" E_ADDR="$OPT_ETH_ADDR" E_GW="$OPT_ETH_GW" E_DNS="$OPT_ETH_DNS" \
    N_DIR="${BOBCAT_NETPLAN_DIR:-/etc/netplan}" \
    python3 - "$out" <<'PY'
import glob, ipaddress, os, sys
import yaml

env = os.environ
ssid, pw, hidden = env["W_SSID"], env["W_PASS"], env["W_HIDDEN"] == "1"
wifi_iface, eth_iface = env["W_IFACE"], env["E_IFACE"]
mode, addr, gw = env["E_MODE"], env["E_ADDR"], env["E_GW"]
dns = [d for d in env["E_DNS"].split(",") if d]
out = sys.argv[1]
mine = os.path.basename(out)

# Netplan rejects the same access point in two files, and a second definition of
# the same Ethernet interface would silently merge with this one.
for path in sorted(glob.glob(os.path.join(env["N_DIR"], "*.yaml"))):
    if os.path.basename(path) == mine:
        continue
    try:
        doc = yaml.safe_load(open(path)) or {}
    except PermissionError:
        # Only happens in a dry run as a normal user; a real install runs as root.
        print(f"note: cannot read {path} (permission denied); not checked for duplicates", file=sys.stderr)
        continue
    except Exception as exc:
        sys.exit(f"cannot read {path}: {exc}")
    net = doc.get("network") or {}
    if ssid:
        for dev in (net.get("wifis") or {}).values():
            if ssid in {str(k) for k in ((dev or {}).get("access-points") or {})}:
                sys.exit(
                    f"this SSID is already defined in {path}; netplan rejects duplicate "
                    "access points. Edit it there, or pass a complete config with --netplan-file"
                )
    if mode in ("dhcp", "static") and eth_iface in (net.get("ethernets") or {}):
        sys.exit(
            f"{eth_iface} is already defined in {path}. Remove it there first, "
            "or use Ethernet mode 'keep'"
        )

network = {"version": 2, "renderer": "NetworkManager"}

if mode == "dhcp":
    network["ethernets"] = {eth_iface: {"dhcp4": True}}
elif mode == "static":
    try:
        ipaddress.ip_interface(addr)
        if gw:
            ipaddress.ip_address(gw)
        for d in dns:
            ipaddress.ip_address(d)
    except ValueError as exc:
        sys.exit(f"bad Ethernet address settings: {exc}")
    eth = {"dhcp4": False, "addresses": [addr]}
    if gw:
        eth["routes"] = [{"to": "0.0.0.0/0", "via": gw}]
    if dns:
        eth["nameservers"] = {"addresses": dns}
    network["ethernets"] = {eth_iface: eth}

if ssid:
    ap = {}
    if hidden:
        ap["hidden"] = True
    if pw:
        ap["password"] = pw
    network["wifis"] = {
        wifi_iface: {"dhcp4": True, "optional": True, "access-points": {ssid: ap}}
    }

with open(out, "w") as fh:
    fh.write("# Generated by bobcat-g295-install.sh\n")
    yaml.safe_dump({"network": network}, fh, sort_keys=False, allow_unicode=True)
PY
}

setup_network() {
    wants_generated_network || [[ -n "$OPT_NETPLAN_FILE" ]] || return 0
    log "Network configuration (netplan)"

    have netplan || fail "netplan is not installed (apt install netplan.io)"
    python3 -c 'import yaml' 2>/dev/null || fail "python3-yaml is missing (it normally comes with netplan)"
    systemctl is-active --quiet NetworkManager ||
        fail "NetworkManager is not running; this installer renders netplan through NetworkManager"

    local stage new name wifi_iface="" eth_iface="" out backup revert eth_change=0
    stage="$(mktemp -d)"
    chmod 700 "$stage"

    # 1. Produce the file to install.
    if wants_generated_network; then
        wifi_iface="$(nmcli -t -f DEVICE,TYPE dev 2>/dev/null | awk -F: '$2=="wifi" { print $1; exit }')"
        eth_iface="$(nmcli -t -f DEVICE,TYPE dev 2>/dev/null | awk -F: '$2=="ethernet" { print $1; exit }')"
        if [[ -n "$OPT_WIFI_SSID" && -z "$wifi_iface" ]]; then rm -rf "$stage"; fail "no Wi-Fi interface found on this machine"; fi
        if [[ "$OPT_ETH_MODE" =~ ^(dhcp|static)$ && -z "$eth_iface" ]]; then rm -rf "$stage"; fail "no Ethernet interface found on this machine"; fi
        name="60-bobcat-network.yaml"
        new="$stage/$name"
        generate_network_yaml "$new" "${wifi_iface:-wlan0}" "${eth_iface:-end0}" ||
            { rm -rf "$stage"; fail "could not build the netplan file"; }
        [[ -z "$OPT_WIFI_SSID" ]] || note "Wi-Fi: SSID '$OPT_WIFI_SSID' on $wifi_iface$([[ $OPT_WIFI_HIDDEN -eq 1 ]] && echo ' (hidden)')"
        if [[ "$OPT_ETH_MODE" =~ ^(dhcp|static)$ ]]; then
            eth_change=1
            note "Ethernet: $eth_iface $OPT_ETH_MODE${OPT_ETH_ADDR:+ $OPT_ETH_ADDR}"
        fi
    else
        name="60-bobcat-custom.yaml"
        new="$stage/$name"
        if [[ "$OPT_NETPLAN_FILE" == "-" ]]; then cat > "$new"; else cp "$OPT_NETPLAN_FILE" "$new"; fi
        grep -q '^network:' "$new" || { rm -rf "$stage"; fail "that file does not look like a netplan config (no top-level 'network:')"; }
        eth_change=1
        note "custom netplan file -> /etc/netplan/$name"
    fi
    chmod 600 "$new"

    # 2. Already installed and identical? Nothing to do.
    if cmp -s "$new" "/etc/netplan/$name" 2>/dev/null; then
        note "/etc/netplan/$name is already up to date"
        rm -rf "$stage"
        return 0
    fi

    # 3. Validate in a scratch root so a bad file never touches the live config.
    mkdir -p "$stage/root/etc/netplan"
    cp -a /etc/netplan/. "$stage/root/etc/netplan/" 2>/dev/null || true
    install -m 600 "$new" "$stage/root/etc/netplan/$name"
    if ! out="$(netplan generate --root-dir "$stage/root" 2>&1)"; then
        printf '%s\n' "$out" | mask_secrets >&2
        rm -rf "$stage"
        fail "netplan rejected the configuration (nothing was changed)"
    fi
    note "validated"

    # 4. Back up, install, and (unless --no-apply) apply under an auto-revert.
    backup="/root/netplan-backup-$(date +%Y%m%d%H%M%S)"
    mkdir -m 700 "$backup"
    cp -a /etc/netplan/. "$backup/" 2>/dev/null || true
    install -m 600 "$new" "/etc/netplan/$name"
    rm -rf "$stage"
    note "previous netplan files saved to $backup (may contain secrets)"

    if [[ "$OPT_NO_APPLY" -eq 1 ]]; then
        note "--no-apply: written but not applied; run 'netplan apply' or reboot"
        return 0
    fi

    # Changing the Ethernet link can change this machine's address and end an
    # SSH session. Keep going without a terminal and log to a file instead.
    if [[ "$eth_change" -eq 1 && -n "${SSH_CONNECTION:-}" ]]; then
        warn "you are connected over SSH and the Ethernet settings are changing: this session may drop"
        note "the installer keeps running; follow /var/log/bobcat-install.log"
        note "the change is undone after ${OPT_REVERT_SECS}s unless internet is confirmed"
        trap '' HUP
        exec >>/var/log/bobcat-install.log 2>&1
    fi

    revert="/root/bobcat-netplan-revert.sh"
    cat > "$revert" <<EOF
#!/bin/bash
# Auto-revert: undo the netplan change if it left this node offline.
rm -f /etc/netplan/$name
cp -a "$backup"/. /etc/netplan/
netplan generate && netplan apply
# NetworkManager keeps an active profile in memory after its file is gone.
nmcli -t -f UUID,NAME con show | while IFS=: read -r u n; do
    case "\$n" in
        netplan-*)
            grep -qxF "id=\$n" /run/NetworkManager/system-connections/*.nmconnection 2>/dev/null ||
                nmcli connection delete uuid "\$u" >/dev/null 2>&1 ;;
    esac
done
EOF
    chmod 700 "$revert"
    systemctl stop bobcat-netplan-revert.timer >/dev/null 2>&1 || true
    systemd-run --quiet --unit=bobcat-netplan-revert --on-active="$OPT_REVERT_SECS" \
        --collect "$revert"
    note "auto-revert armed (${OPT_REVERT_SECS}s) in case this cuts the connection"

    netplan generate || { "$revert"; fail "netplan generate failed after install; reverted"; }
    nmcli connection reload
    if [[ "$eth_change" -eq 0 && -n "$wifi_iface" ]]; then
        # Wi-Fi only: bring up just the new profile; do not disturb other links.
        nmcli --wait 30 connection up "netplan-$wifi_iface-$OPT_WIFI_SSID" >/dev/null 2>&1 ||
            nmcli --wait 30 device connect "$wifi_iface" >/dev/null 2>&1 || true
    else
        netplan apply
    fi

    note "waiting for the network"
    if ! wait_for 60 net_ok; then
        warn "no internet after applying the new network config"
        note "it will revert by itself in about ${OPT_REVERT_SECS}s (backup: $backup)"
        fail "network check failed"
    fi
    systemctl stop bobcat-netplan-revert.timer >/dev/null 2>&1 || true
    rm -f "$revert"
    note "internet reachable; auto-revert cancelled"

    if [[ -n "$OPT_WIFI_SSID" && -n "$wifi_iface" ]]; then
        if wait_for 30 wifi_connected "$wifi_iface"; then
            note "Wi-Fi up: $(ip -br -4 addr show "$wifi_iface" | awk '{ print $3 }')"
        else
            warn "the network works (another link) but $wifi_iface did not join '$OPT_WIFI_SSID'"
            note "check the passphrase; hidden network? add --wifi-hidden; this chip is 2.4 GHz only"
            note "details: journalctl -u NetworkManager -n 40 --no-pager"
        fi
    fi
}

# ---------------------------------------------------------------------------
# Operating system settings
# ---------------------------------------------------------------------------

wants_os_settings() {
    [[ -n "$OPT_HOSTNAME$OPT_TIMEZONE$OPT_SSH_KEYS$OPT_ROOT_HASH$OPT_USER_NAME" || "$OPT_SKIP_WIZARD" -eq 1 ||
       ${#OPT_GH_USERS[@]} -gt 0 ]]
}

# Print the public keys GitHub publishes for a user. Exit status: 0 ok, 3 no such
# user, 4 GitHub could not be reached. The base URL can be overridden for tests.
fetch_github_keys() {
    G_USER="$1" G_BASE="${BOBCAT_GITHUB_URL:-https://github.com}" G_DELAY="${BOBCAT_GITHUB_RETRY_DELAY:-2}" python3 - <<'PY'
import os, sys, time, urllib.error, urllib.request

url = f"{os.environ['G_BASE']}/{os.environ['G_USER']}.keys"
err = "unknown error"
for attempt in range(3):
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "bobcat-reticulum-node"})
        with urllib.request.urlopen(req, timeout=20) as resp:
            sys.stdout.write(resp.read().decode("utf-8", "replace"))
            sys.exit(0)
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            sys.exit(3)
        err = f"HTTP {exc.code}"
    except Exception as exc:          # DNS, TLS (wrong clock), timeout, reset
        err = str(exc)
    time.sleep(float(os.environ["G_DELAY"]) * (attempt + 1))
print(err, file=sys.stderr)
sys.exit(4)
PY
}

# Add the keys GitHub publishes for $1 to authorized_keys in directory $2 (default: root's), skipping duplicates.
# Stops the install if the keys cannot be had: carrying on would leave a node
# the caller expects to reach with a key it does not have.
add_github_keys() {
    local user="$1" dir="${2:-$SSH_DIR}" keys rc=0 line added=0 valid=0
    keys="$(fetch_github_keys "$user")" || rc=$?
    case "$rc" in
        0) ;;
        3) fail "GitHub user '$user' was not found (${BOBCAT_GITHUB_URL:-https://github.com}/$user.keys gave 404): check the name" ;;
        *) fail "could not reach GitHub to fetch the keys of '$user'; will be retried" ;;
    esac
    printf '# keys published by GitHub user %s, fetched %s\n' "$user" "$(date -u +%Y-%m-%d)" >> "$dir/authorized_keys.new"
    while IFS= read -r line; do
        line="${line%$'\r'}"
        [[ -n "$line" ]] || continue
        if [[ "$line" =~ $SSH_KEY_RE ]]; then
            valid=$((valid + 1))
            if ! grep -qxF -- "$line" "$dir/authorized_keys"; then
                printf '%s\n' "$line" >> "$dir/authorized_keys.new"
                added=$((added + 1))
            fi
        else
            warn "ignoring a line from GitHub's keys for '$user' that is not a plain public key"
        fi
    done <<< "$keys"
    if [[ "$valid" -eq 0 ]]; then
        rm -f "$dir/authorized_keys.new"
        fail "GitHub user '$user' has no usable SSH public keys"
    fi
    if [[ "$added" -gt 0 ]]; then
        cat "$dir/authorized_keys.new" >> "$dir/authorized_keys"
    fi
    rm -f "$dir/authorized_keys.new"
    note "SSH keys from GitHub user $user: $added added ($valid found)"
}

setup_os() {
    wants_os_settings || return 0
    log "System settings"
    local key user

    if [[ -n "$OPT_HOSTNAME" ]]; then
        if [[ "$(hostname)" != "$OPT_HOSTNAME" ]]; then
            hostnamectl set-hostname "$OPT_HOSTNAME"
            if grep -qE '^127\.0\.1\.1[[:space:]]' /etc/hosts; then
                sed -i -E "s/^(127\.0\.1\.1[[:space:]]+).*/\1$OPT_HOSTNAME/" /etc/hosts
            else
                printf '127.0.1.1\t%s\n' "$OPT_HOSTNAME" >> /etc/hosts
            fi
        fi
        note "hostname: $OPT_HOSTNAME"
    fi

    if [[ -n "$OPT_TIMEZONE" ]]; then
        [[ -e "/usr/share/zoneinfo/$OPT_TIMEZONE" ]] || fail "unknown timezone '$OPT_TIMEZONE'"
        timedatectl set-timezone "$OPT_TIMEZONE"
        note "timezone: $OPT_TIMEZONE"
    fi

    if [[ -n "$OPT_SSH_KEYS" || ${#OPT_GH_USERS[@]} -gt 0 ]]; then
        install -d -m 700 "$SSH_DIR"
        touch "$SSH_DIR/authorized_keys"
        chmod 600 "$SSH_DIR/authorized_keys"
    fi
    if [[ -n "$OPT_SSH_KEYS" ]]; then
        local added=0
        while IFS= read -r key; do
            [[ -z "$key" || "$key" =~ ^[[:space:]]*# ]] && continue
            if ! grep -qxF -- "$key" "$SSH_DIR/authorized_keys"; then
                printf '%s\n' "$key" >> "$SSH_DIR/authorized_keys"
                added=$((added + 1))
            fi
        done <<< "$OPT_SSH_KEYS"
        note "SSH keys: $added added to root's authorized_keys"
    fi
    for user in "${OPT_GH_USERS[@]+"${OPT_GH_USERS[@]}"}"; do
        add_github_keys "$user"
    done

    if [[ -n "$OPT_ROOT_HASH" ]]; then
        printf 'root:%s\n' "$OPT_ROOT_HASH" | chpasswd -e
        note "root password set"
    fi

    if [[ -n "$OPT_USER_NAME" ]]; then
        if id -u "$OPT_USER_NAME" >/dev/null 2>&1; then
            note "user $OPT_USER_NAME already exists; updating its password"
        else
            useradd -m -s /bin/bash "$OPT_USER_NAME" && note "user $OPT_USER_NAME created"
        fi
        [[ -z "$OPT_USER_HASH" ]] || printf '%s:%s\n' "$OPT_USER_NAME" "$OPT_USER_HASH" | chpasswd -e
        if [[ -n "$OPT_USER_KEYS" ]]; then
            local uhome ukey
            uhome="$(getent passwd "$OPT_USER_NAME" | cut -d: -f6)"
            install -d -m 700 -o "$OPT_USER_NAME" -g "$OPT_USER_NAME" "$uhome/.ssh"
            touch "$uhome/.ssh/authorized_keys"
            while IFS= read -r ukey; do
                [[ -n "$ukey" ]] && ! grep -qxF -- "$ukey" "$uhome/.ssh/authorized_keys" && printf '%s\n' "$ukey" >> "$uhome/.ssh/authorized_keys"
            done <<< "$OPT_USER_KEYS"
            chown "$OPT_USER_NAME:$OPT_USER_NAME" "$uhome/.ssh/authorized_keys"; chmod 600 "$uhome/.ssh/authorized_keys"
            note "SSH keys installed for $OPT_USER_NAME"
        fi
        if [[ ${#OPT_USER_GH_USERS[@]} -gt 0 ]]; then
            local uh ugh
            uh="$(getent passwd "$OPT_USER_NAME" | cut -d: -f6)"
            install -d -m 700 -o "$OPT_USER_NAME" -g "$OPT_USER_NAME" "$uh/.ssh"
            touch "$uh/.ssh/authorized_keys"
            for ugh in "${OPT_USER_GH_USERS[@]}"; do add_github_keys "$ugh" "$uh/.ssh"; done
            chown "$OPT_USER_NAME:$OPT_USER_NAME" "$uh/.ssh/authorized_keys"; chmod 600 "$uh/.ssh/authorized_keys"
        fi
        if [[ "$OPT_USER_SUDO" -eq 1 ]]; then
            usermod -aG sudo "$OPT_USER_NAME" && note "$OPT_USER_NAME can use sudo"
        fi
    fi

    if [[ "$OPT_SKIP_WIZARD" -eq 1 ]]; then
        rm -f /root/.not_logged_in_yet
        note "Armbian first-login prompt disabled"
    fi
}

# ---------------------------------------------------------------------------
# System packages
# ---------------------------------------------------------------------------

# Print the packages this install still needs from apt, one per line.
missing_packages() {
    have gcc     || echo gcc
    have make    || echo make
    have patch   || echo patch
    have gpioset || echo gpiod
    python3 -c 'import venv, ensurepip' >/dev/null 2>&1 || echo python3-venv
    python3 -m pip --version >/dev/null 2>&1 || echo python3-pip
    if [[ "$OPT_WEBUI" -eq 1 ]]; then have openssl || echo openssl; fi
    if [[ -n "$WG_TEXT" ]]; then have wg-quick || echo wireguard-tools; fi
    if [[ -n "$OPT_WEBUI_DOMAIN" ]]; then
        have certbot || echo certbot
        dpkg -s python3-certbot-dns-cloudflare >/dev/null 2>&1 || echo python3-certbot-dns-cloudflare
    fi
}

# Is Reticulum installed in the venv, and is this code directory registered as the
# package? The registration is an editable install (a link to the directory), so
# once it points here, new code needs no reinstall and no network.
python_ready() {
    "$PREFIX/venv/bin/python" - "$PREFIX/sx1302_rns" >/dev/null 2>&1 <<'PY'
import os, sys
import RNS
import sx1302_reticulum
here = os.path.dirname(os.path.dirname(sx1302_reticulum.__file__))
sys.exit(0 if os.path.realpath(here) == os.path.realpath(sys.argv[1]) else 1)
PY
}

# Does anything this run does need the internet? Prints the reasons.
internet_needs() {
    [[ ${#OPT_GH_USERS[@]} -eq 0 ]] || echo "fetching SSH keys from GitHub"
    [[ -z "$(missing_packages)" ]] || echo "installing system packages"
    python_ready || echo "installing Reticulum from PyPI"
}

# Fail early, before anything on the node is changed, when the install needs the
# internet and there is none (for example a Wi-Fi network that only reaches the
# local network).
# The board has no battery-backed clock, so after boot it believes it is the image's build date until chrony has
# synced. TLS (apt, pip, GitHub) fails on a stale clock, so wait for it once the network is up. Never fatal.
wait_for_clock() {
    local waited=0 max="${BOBCAT_CLOCK_WAIT:-120}"
    have timedatectl || return 0
    [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" == "yes" ]] && return 0
    note "waiting for the clock to sync (up to ${max}s)"
    while [[ "$waited" -lt "$max" ]]; do
        [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" == "yes" ]] && { note "clock synced: $(date -Is)"; return 0; }
        sleep 2; waited=$((waited + 2))
    done
    warn "the clock did not sync within ${max}s; continuing (downloads may fail until it does)"
    return 0
}

precheck_internet() {
    local needs
    needs="$(internet_needs)"
    [[ -n "$needs" ]] || { note "nothing here needs the internet"; return 0; }
    if wait_for 40 net_ok; then
        note "internet reachable"
        return 0
    fi
    warn "this install needs internet access for: $(tr '\n' ',' <<<"$needs" | sed 's/,$//; s/,/, /g')"
    warn "but there is no route to the internet from this node (a gateway that answers is not enough)"
    note "a Wi-Fi network that only reaches the local network cannot install a node; use one that"
    note "has internet access for the install. An already-installed node keeps working without it."
    fail "no internet access; nothing was changed"
}

install_packages() {
    local missing=() pkg
    mapfile -t missing < <(missing_packages)

    if [[ ${#missing[@]} -gt 0 ]]; then
        log "Installing packages: ${missing[*]}"
        export DEBIAN_FRONTEND=noninteractive
        if ! apt-get install -y --no-install-recommends "${missing[@]}"; then
            note "install failed, refreshing package lists and retrying"
            apt-get update
            apt-get install -y --no-install-recommends "${missing[@]}"
        fi
    else
        note "system packages already present"
    fi

    # The image docs warn that upgrading these breaks boot. Never upgrade; hold.
    if [[ "$OPT_HOLD" -eq 1 ]]; then
        for pkg in linux-image-current-rockchip64 linux-dtb-current-rockchip64 \
                   linux-u-boot-bobcat-29x-current; do
            if dpkg -s "$pkg" >/dev/null 2>&1; then
                apt-mark hold "$pkg" >/dev/null
            fi
        done
        note "kernel/u-boot packages held"
    fi
}

# ---------------------------------------------------------------------------
# Code, venv, HAL
# ---------------------------------------------------------------------------

install_code() {
    log "Installing code to $PREFIX"
    # A running service is left alone until the new code is ready: install_service
    # restarts it at the end. Stopping it first would take the node down for the
    # whole install, and leave it down if a step in the middle fails.
    extract_payload "$PREFIX"
    chmod +x "$PREFIX/bobcat-g295/reset_bobcat_g295.sh" "$PREFIX/bobcat-g295/cf_acme_hook.py" \
             "$PREFIX/bobcat-g295/announce_test.py" \
             "$PREFIX"/sx1302_rns/scripts/*.sh

    log "Python environment"
    [[ -x "$PREFIX/venv/bin/python" ]] || python3 -m venv "$PREFIX/venv"
    if python_ready; then
        note "Reticulum and the interface package are already installed here"
    else
        # Every package comes from the hashed lock file: pip refuses a file whose SHA-256 is not listed there.
        "$PREFIX/venv/bin/pip" install --quiet --require-hashes --no-deps -r "$PREFIX/sx1302_rns/requirements/base.txt"
        "$PREFIX/venv/bin/pip" install --quiet --no-deps --no-build-isolation -e "$PREFIX/sx1302_rns"
    fi
    "$PREFIX/venv/bin/python" -c 'import RNS, sx1302_reticulum; print("    RNS", RNS.__version__)'

    if [[ "$OPT_RADIO" == no ]]; then
        log "No radio fitted: not building the SX1302 HAL"
        return 0
    fi
    log "Building the SX1302 HAL (about a minute)"
    (cd "$PREFIX/sx1302_rns" && ./scripts/build_hal.sh >/tmp/bobcat-hal-build.log 2>&1) ||
        { tail -20 /tmp/bobcat-hal-build.log >&2; fail "HAL build failed (full log: /tmp/bobcat-hal-build.log)"; }
    note "built $PREFIX/sx1302_rns/build/libloragw.so"
}

# ---------------------------------------------------------------------------
# Reticulum config, interface shim, service
# ---------------------------------------------------------------------------

# Does the generated config carry the LoRa radio interface?
radio_in_config() { [[ "$OPT_RADIO" != no && "$RADIO_ABSENT" -ne 1 ]]; }

# Print the generated Reticulum config. Values that may hold spaces or '#' are
# double-quoted, which Reticulum's config parser understands.
render_reticulum_config() {
    local transport="yes" client host port
    [[ "$OPT_TRANSPORT" -eq 1 ]] || transport="no"

    cat <<EOF
# Reticulum config for a Bobcat G290/G295 node (SX1302 LoRa).
# Generated by bobcat-g295-install.sh. Radio defaults live in
# $PROFILE; values set in the stanza below override them.
[reticulum]
  enable_transport = $transport
  share_instance = yes
  instance_name = default${RPC_KEY:+
  rpc_key = $RPC_KEY}

[logging]
  loglevel = 4

[interfaces]
EOF
    if [[ "$OPT_AUTOIF" -eq 1 ]]; then
        cat <<'EOF'

  [[Default Interface]]
    type = AutoInterface
    enabled = yes
EOF
    fi
    if ! radio_in_config; then
        printf '\n  # No LoRa radio is fitted, so there is no SX1302 interface. To add one later: set RADIO=yes and re-run the installer.\n'
    else
    cat <<EOF

  [[SX1302 LoRa]]
    type = SX1302
    enabled = yes
    board_profile = $PROFILE
    library = $PREFIX/sx1302_rns/build/libloragw.so
EOF
    if [[ "$OPT_RNODE_FRAMING" -eq 1 ]]; then
        echo "    # RNode 1-byte framing is on by default; needed to talk to real RNodes."
        echo "    # rnode_framing = yes"
    else
        echo "    rnode_framing = no"
    fi
    [[ -z "$OPT_FREQ"     ]] || echo "    frequency = $OPT_FREQ"
    [[ -z "$OPT_BW"       ]] || echo "    bandwidth = $OPT_BW"
    [[ -z "$OPT_SF"       ]] || echo "    spreadingfactor = $OPT_SF"
    [[ -z "$OPT_CR"       ]] || echo "    codingrate = $OPT_CR"
    [[ -z "$OPT_TXP"      ]] || echo "    txpower = $OPT_TXP"
    [[ -z "$OPT_PREAMBLE" ]] || echo "    preamble = $OPT_PREAMBLE"
    [[ -z "$OPT_IFMODE"   ]] || echo "    mode = $OPT_IFMODE"
    [[ -z "$OPT_IFAC_NET" ]] || echo "    network_name = \"$OPT_IFAC_NET\""
    [[ -z "$OPT_IFAC_PASS" ]] || echo "    passphrase = \"$OPT_IFAC_PASS\""
    fi

    if [[ -n "$OPT_TCP_PORT" ]]; then
        cat <<EOF

  [[TCP Server]]
    type = TCPServerInterface
    enabled = yes
    listen_ip = 0.0.0.0
    listen_port = $OPT_TCP_PORT
EOF
    fi
    local n=0
    for client in "${OPT_TCP_CLIENTS[@]+"${OPT_TCP_CLIENTS[@]}"}"; do
        n=$((n + 1))
        host="${client%:*}"
        port="${client##*:}"
        cat <<EOF

  [[TCP Client $n]]
    type = TCPClientInterface
    enabled = yes
    target_host = $host
    target_port = $port
EOF
    done
}

# The rpc_key set in a Reticulum config (nothing when there is none).
config_rpc_key() {
    [[ -r "$1" ]] || return 0
    sed -n 's/^[[:space:]]*rpc_key[[:space:]]*=[[:space:]]*\([0-9a-fA-F]\{32,\}\)[[:space:]]*$/\1/p' "$1" | head -n 1
}

write_config() {
    log "Reticulum configuration"
    mkdir -p "$CONFIGDIR/interfaces"
    ln -sfn "$PREFIX/sx1302_rns/interfaces/SX1302.py" "$CONFIGDIR/interfaces/SX1302.py"

    local cfg="$CONFIGDIR/config" stamp="$CONFIGDIR/.bobcat-config.sha256" replace=0
    # The web interface runs as its own user and talks to rnsd with a shared key (kept when the config is regenerated).
    RPC_KEY=""
    if [[ "$OPT_WEBUI" -eq 1 ]]; then
        RPC_KEY="$(config_rpc_key "$cfg")"
        [[ -n "$RPC_KEY" ]] || RPC_KEY="$(openssl rand -hex 32)"
    fi
    if [[ -e "$cfg" ]]; then
        # Safe to regenerate when the file is still exactly what we wrote last
        # time. If someone edited it, keep their changes unless told otherwise.
        if [[ "$OPT_FORCE_CONFIG" -eq 1 || -n "$OPT_RNS_CONFIG" ]]; then
            replace=1
        elif [[ -r "$stamp" && "$(sha256sum "$cfg" | cut -d' ' -f1)" == "$(cat "$stamp")" ]]; then
            replace=1
        elif [[ ! -s "$cfg" ]]; then
            # An empty file is what a power loss or watchdog reset leaves behind (the data was never flushed);
            # nobody edited it, and keeping it would leave the node without its radio interface.
            replace=1
        fi
        if [[ "$replace" -eq 0 ]]; then
            note "keeping $cfg (edited by hand; use --force-config to replace it)"
            grep -q 'type = SX1302' "$cfg" ||
                warn "the existing config has no SX1302 interface; add the [[SX1302 LoRa]] stanza or use --force-config"
            return
        fi
        cp -a "$cfg" "$cfg.bak.$(date +%Y%m%d%H%M%S)"
        note "old config backed up"
    fi

    if [[ -n "$OPT_RNS_CONFIG" ]]; then
        install -m 600 "$OPT_RNS_CONFIG" "$cfg"
        grep -q 'type = SX1302' "$cfg" ||
            warn "your Reticulum config has no 'type = SX1302' interface, so the LoRa radio will not be used"
        rm -f "$stamp"
        note "installed your Reticulum config as $cfg"
        return
    fi

    render_reticulum_config > "$cfg"
    chmod 600 "$cfg"
    sha256sum "$cfg" | cut -d' ' -f1 > "$stamp"
    sync "$cfg" "$stamp" 2>/dev/null || sync   # reach the disk now: a reset during the rest of the install must not leave empty files
    note "wrote $cfg"
}

# Self-recovery: logs that survive a hard reset, a watchdog for hangs, and a
# network watchdog. Files come from the bundle (bobcat-g295/resilience).
RESILIENCE_UNITS="bobcat-netwatch.service bobcat-netwatch.timer bobcat-logflush.service bobcat-logflush.timer bobcat-logprune.service bobcat-logprune.timer"

remove_resilience() {
    local removed=0 u
    for u in bobcat-netwatch.timer bobcat-logflush.timer bobcat-logprune.timer; do
        if [[ -e "$SYSTEMD_DIR/system/$u" ]]; then
            systemctl disable --now "$u" >/dev/null 2>&1 || true
        fi
    done
    for u in $RESILIENCE_UNITS; do
        [[ -e "$SYSTEMD_DIR/system/$u" ]] && { rm -f "$SYSTEMD_DIR/system/$u"; removed=1; }
    done
    for f in "$SBIN_DIR/bobcat-netwatch" "$SBIN_DIR/bobcat-logprune" \
             "$SYSTEMD_DIR/journald.conf.d/10-bobcat-journal.conf" \
             "$SYSCTL_DIR/10-bobcat-panic.conf" "$STATEDIR/netwatch.conf" "$STATEDIR/logs.conf"; do
        [[ -e "$f" ]] && { rm -f "$f"; removed=1; }
    done
    if [[ -e "$SYSTEMD_DIR/system.conf.d/10-bobcat-watchdog.conf" ]]; then
        rm -f "$SYSTEMD_DIR/system.conf.d/10-bobcat-watchdog.conf"
        removed=1
        note "the hardware watchdog cannot be disarmed while running: it stops at the next reboot"
    fi
    if [[ "$removed" -eq 1 ]]; then
        systemctl daemon-reload
        note "self-recovery removed"
    else
        note "self-recovery not installed (nothing to remove)"
    fi
}

setup_resilience() {
    log "Self-recovery"
    if [[ "$OPT_RESILIENCE" -eq 0 ]]; then
        remove_resilience
        return 0
    fi
    local src="$PREFIX/bobcat-g295/resilience" u
    [[ -d "$src" ]] || fail "the self-recovery files are missing from the bundle ($src)"

    install -d "$SBIN_DIR" "$SYSTEMD_DIR/system" "$SYSTEMD_DIR/journald.conf.d" "$SYSCTL_DIR" "$STATEDIR"
    install -m 755 "$src/bobcat-netwatch" "$SBIN_DIR/bobcat-netwatch"
    install -m 755 "$src/bobcat-logprune" "$SBIN_DIR/bobcat-logprune"
    for u in $RESILIENCE_UNITS; do
        install -m 644 "$src/$u" "$SYSTEMD_DIR/system/$u"
    done
    sed "s/@KEEP_DAYS@/$OPT_LOG_DAYS/" "$src/10-bobcat-journal.conf" > "$SYSTEMD_DIR/journald.conf.d/10-bobcat-journal.conf"
    chmod 644 "$SYSTEMD_DIR/journald.conf.d/10-bobcat-journal.conf"
    install -m 644 "$src/10-bobcat-panic.conf" "$SYSCTL_DIR/10-bobcat-panic.conf"
    {
        echo "# Written by bobcat-g295-install.sh; see /usr/local/sbin/bobcat-netwatch"
        echo "REBOOT_MINUTES=$OPT_NW_REBOOT"
        [[ -z "$OPT_NW_TARGET" ]] || echo "TARGET=$OPT_NW_TARGET"
    } > "$STATEDIR/netwatch.conf"
    chmod 644 "$STATEDIR/netwatch.conf"
    printf '# Written by bobcat-g295-install.sh; see /usr/local/sbin/bobcat-logprune\nLOG_KEEP_DAYS=%s\nLOG_MAX_MB=%s\n' \
        "$OPT_LOG_DAYS" "$OPT_LOG_MB" > "$STATEDIR/logs.conf"
    chmod 644 "$STATEDIR/logs.conf"

    if [[ -e "$WATCHDOG_DEV" ]]; then
        install -d "$SYSTEMD_DIR/system.conf.d"
        install -m 644 "$src/10-bobcat-watchdog.conf" "$SYSTEMD_DIR/system.conf.d/10-bobcat-watchdog.conf"
        note "hardware watchdog: armed through systemd (it cannot be disarmed until reboot)"
    else
        note "no hardware watchdog device ($WATCHDOG_DEV); skipping that part"
    fi

    systemctl daemon-reload
    sysctl -q -p "$SYSCTL_DIR/10-bobcat-panic.conf" >/dev/null 2>&1 || warn "could not apply the kernel panic settings now (they apply at next boot)"
    systemctl daemon-reexec          # applies the watchdog setting
    systemctl restart systemd-journald
    journalctl --flush >/dev/null 2>&1 || true
    if [[ "$OPT_START" -eq 1 ]]; then
        systemctl enable --now bobcat-netwatch.timer bobcat-logflush.timer bobcat-logprune.timer >/dev/null 2>&1
        note "journal flush every 5 minutes; network watchdog every minute (reboot after ${OPT_NW_REBOOT} min, 0 = never)"
        note "logs kept ${OPT_LOG_DAYS} days, rotated archives on disk capped at ${OPT_LOG_MB} MB"
    else
        systemctl enable bobcat-netwatch.timer bobcat-logflush.timer bobcat-logprune.timer >/dev/null 2>&1
        note "installed and enabled; the timers start at next boot (--no-start)"
    fi
}

install_service() {
    log "systemd service"
    cat > "/etc/systemd/system/$SERVICE.service" <<EOF
[Unit]
Description=Reticulum (rnsd) with the Bobcat SX1302 LoRa interface
Documentation=https://reticulum.network/
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$PREFIX
Environment=PYTHONUNBUFFERED=1
Environment=SX1302_HAL_LIB=$PREFIX/sx1302_rns/build/libloragw.so
# The interface resets the radio (GPIO4_21) itself when it starts and stops.
ExecStart=$PREFIX/venv/bin/rnsd --config $CONFIGDIR
Restart=on-failure
RestartSec=10
SyslogIdentifier=$SERVICE

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    if [[ "$OPT_START" -eq 1 ]]; then
        systemctl enable "$SERVICE" >/dev/null 2>&1
        SERVICE_STARTED_AT="$(date '+%Y-%m-%d %H:%M:%S')"
        systemctl restart "$SERVICE"
        note "$SERVICE enabled and started"
    else
        note "installed, not started (--no-start)"
    fi
}

# Nothing answered on the radio's SPI bus (the HAL reads a chip version of 0xFF: the bus floats high) and the setting is
# "auto": carry on without a radio. Rewrites the config without the radio interface when it is still the one this
# installer wrote, restarts rnsd and waits for it. Returns 1 when the config was edited by hand (it is left alone).
radio_absent_fallback() {
    local cfg="$CONFIGDIR/config" stamp="$CONFIGDIR/.bobcat-config.sha256" i
    if [[ ! -r "$stamp" || "$(sha256sum "$cfg" | cut -d' ' -f1)" != "$(cat "$stamp")" ]]; then
        warn "no radio answered, but $cfg was edited by hand, so it is left as it is"
        return 1
    fi
    warn "no radio answered (the SPI bus reads all ones): running Reticulum without the radio interface"
    note "fitted one later? set RADIO=yes and re-run; or RADIO=no to stop looking for it"
    RADIO_ABSENT=1
    cp -a "$cfg" "$cfg.bak.$(date +%Y%m%d%H%M%S)"
    render_reticulum_config > "$cfg"; chmod 600 "$cfg"
    sha256sum "$cfg" | cut -d' ' -f1 > "$stamp"
    SERVICE_STARTED_AT="$(date '+%Y-%m-%d %H:%M:%S')"
    systemctl restart "$SERVICE"
    for i in $(seq 1 15); do
        journalctl -u "$SERVICE" --since "$SERVICE_STARTED_AT" --no-pager -o cat 2>/dev/null | grep -q 'Started rnsd version' && return 0
        sleep 2
    done
    return 1
}

verify() {
    [[ "$OPT_START" -eq 1 ]] || return 0
    if ! radio_in_config; then
        log "Checking Reticulum came up (no radio)"
        for _ in $(seq 1 15); do
            if journalctl -u "$SERVICE" --since "$SERVICE_STARTED_AT" --no-pager -o cat 2>/dev/null | grep -q 'Started rnsd version'; then
                note "rnsd is running without a radio"; return 0
            fi
            sleep 2
        done
        warn "rnsd did not report that it started"; note "look at: journalctl -u $SERVICE -n 50 --no-pager"; return 1
    fi
    log "Checking the radio came up"

    # Do NOT call rnstatus until the service itself reports the interface is
    # online. A Reticulum client started before rnsd owns the shared-instance
    # socket becomes the instance itself, grabs the radio, and leaves the real
    # service attached to it as a client.
    local i out log
    for i in $(seq 1 30); do
        log="$(journalctl -u "$SERVICE" --since "$SERVICE_STARTED_AT" --no-pager -o cat 2>/dev/null || true)"
        if grep -q 'connected to another shared local instance' <<<"$log"; then
            warn "another Reticulum instance already holds the radio/socket"
            note "stop it (systemctl stop $SERVICE; pgrep -af rns) and re-run"
            return 1
        fi
        if [[ "$OPT_RADIO" == auto ]] && grep -q 'chip version is 0xFF' <<<"$log"; then
            radio_absent_fallback
            return $?
        fi
        if grep -q 'SX1302Interface.*is online' <<<"$log"; then
            out="$("$PREFIX/venv/bin/rnstatus" --config "$CONFIGDIR" 2>/dev/null || true)"
            grep -A5 'SX1302Interface' <<<"$out" | sed 's/^/    /'
            return 0
        fi
        sleep 2
    done
    warn "the SX1302 interface did not come online within a minute"
    note "look at: journalctl -u $SERVICE -n 50 --no-pager"
    return 1
}

# ---------------------------------------------------------------------------
# Keep a copy of the settings on the installed system
# ---------------------------------------------------------------------------

# The rnsd web interface (github.com/nmadd57/rnsd-webui): installed into the same venv and served over HTTPS (port 443 by
# default, with plain HTTP on port 80 redirecting to it). Its certificate is either a trusted Let's Encrypt one, made with a
# Cloudflare DNS token for WEBUI_DOMAIN (certbot, renewed by its own timer), or, without those, one made here for the
# hostname (self-signed: the browser warns once). The login password comes from the hash in the settings.

# The web interface runs as an unprivileged user and cannot read /etc/letsencrypt (root only), so the certificate it serves is
# always the copy in its own directory: made here (self-signed) or copied from Let's Encrypt (and again on every renewal).
webui_cert_paths() {
    WEBUI_CERT="$WEBUI_DIR/tls/cert.pem"; WEBUI_KEY="$WEBUI_DIR/tls/key.pem"
    if [[ -n "$OPT_WEBUI_DOMAIN" && -s "$LE_DIR/live/$OPT_WEBUI_DOMAIN/fullchain.pem" && -s "$LE_DIR/live/$OPT_WEBUI_DOMAIN/privkey.pem" ]]; then
        WEBUI_TRUSTED=1
    else
        WEBUI_TRUSTED=0
    fi
}

# Copy the Let's Encrypt certificate for the domain into the web interface's directory, readable by its user only.
webui_copy_cert() {
    install -d -m 700 -o "$WEBUI_USER" -g "$WEBUI_USER" "$WEBUI_DIR/tls"
    install -m 644 -o "$WEBUI_USER" -g "$WEBUI_USER" "$LE_DIR/live/$OPT_WEBUI_DOMAIN/fullchain.pem" "$WEBUI_DIR/tls/cert.pem"
    install -m 600 -o "$WEBUI_USER" -g "$WEBUI_USER" "$LE_DIR/live/$OPT_WEBUI_DOMAIN/privkey.pem" "$WEBUI_DIR/tls/key.pem"
}

render_webui_unit() {
    webui_cert_paths
    local redirect=""
    [[ "$OPT_WEBUI_PORT" -ne 443 ]] || redirect=" --http-redirect 80"
    cat <<EOF
[Unit]
Description=Web interface for rnsd (rnsd-webui)
Documentation=https://github.com/nmadd57/rnsd-webui
After=network-online.target $SERVICE.service
Wants=network-online.target

[Service]
Type=simple
User=$WEBUI_USER
Group=$WEBUI_USER
ExecStart=$PREFIX/venv/bin/rnsd-webui --listen 0.0.0.0:$OPT_WEBUI_PORT --rns-config $WEBUI_DIR/reticulum --data-dir $WEBUI_DIR --tls-cert $WEBUI_CERT --tls-key $WEBUI_KEY$redirect
Restart=on-failure
RestartSec=10
# Not root: only the right to listen on ports below 1024 (443 and 80) is kept.
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ReadWritePaths=$WEBUI_DIR
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
SystemCallArchitectures=native
UMask=0077
SyslogIdentifier=rnsd-webui

[Install]
WantedBy=multi-user.target
EOF
}

# Ask Let's Encrypt for a certificate for WEBUI_DOMAIN, proving control of the name through a TXT record that certbot
# adds with the Cloudflare token (DNS-01: nothing has to be reachable from the internet). Returns 1 on failure.
webui_acme() {
    local cred="$LE_DIR/cloudflare-rnsd-webui.ini" args=()
    install -d -m 755 "$LE_DIR"
    ( umask 077; printf '# Cloudflare API token for certbot (Zone:DNS:Edit)\ndns_cloudflare_api_token = %s\n' "$OPT_CF_TOKEN" > "$cred"
      [[ -z "$OPT_CF_ZONE" ]] || printf 'dns_cloudflare_zone_id = %s\n' "$OPT_CF_ZONE" >> "$cred" )
    chmod 600 "$cred"
    args=(certonly --non-interactive --agree-tos --cert-name "$OPT_WEBUI_DOMAIN" -d "$OPT_WEBUI_DOMAIN")
    if [[ -n "$OPT_CF_ZONE" ]]; then
        # With a zone ID the zone is not looked up by name (certbot's Cloudflare plugin always does that, which needs a
        # token with Zone:Zone:Read): a small hook adds and removes the challenge record in that zone directly. The hooks
        # are stored in the certificate's renewal settings, so renewals use them too.
        local hook="$PREFIX/bobcat-g295/cf_acme_hook.py"
        args+=(--manual --preferred-challenges dns --manual-auth-hook "python3 $hook auth $cred"
               --manual-cleanup-hook "python3 $hook cleanup $cred")
    else
        args+=(--dns-cloudflare --dns-cloudflare-credentials "$cred" --dns-cloudflare-propagation-seconds 30)
    fi
    if [[ -n "$OPT_ACME_EMAIL" ]]; then args+=(--email "$OPT_ACME_EMAIL"); else args+=(--register-unsafely-without-email); fi
    [[ -z "$ACME_SERVER" ]] || args+=(--server "$ACME_SERVER")
    note "asking Let's Encrypt for a certificate for $OPT_WEBUI_DOMAIN (DNS validation through Cloudflare)"
    if ! certbot "${args[@]}" >/tmp/bobcat-certbot.log 2>&1; then
        tail -8 /tmp/bobcat-certbot.log >&2
        return 1
    fi
    # certbot renews on its own timer; the web interface only reads the certificate when it starts.
    install -d -m 755 "$LE_DIR/renewal-hooks/deploy"
    printf '#!/bin/sh\n# Copy the renewed certificate to where the web interface (not root) reads it, and restart it.\nL="%s/live/%s"\ninstall -m 644 -o %s -g %s "$L/fullchain.pem" "%s/tls/cert.pem" && install -m 600 -o %s -g %s "$L/privkey.pem" "%s/tls/key.pem" && systemctl restart rnsd-webui >/dev/null 2>&1 || true\n' \
        "$LE_DIR" "$OPT_WEBUI_DOMAIN" "$WEBUI_USER" "$WEBUI_USER" "$WEBUI_DIR" "$WEBUI_USER" "$WEBUI_USER" "$WEBUI_DIR" > "$LE_DIR/renewal-hooks/deploy/rnsd-webui"
    chmod 755 "$LE_DIR/renewal-hooks/deploy/rnsd-webui"
    systemctl enable --now certbot.timer >/dev/null 2>&1 || true
    return 0
}

webui_self_signed() {
    [[ -s "$WEBUI_DIR/tls/cert.pem" && -s "$WEBUI_DIR/tls/key.pem" ]] && return 0
    local host san; host="$(hostname)"
    san="DNS:$host,DNS:$host.local"; [[ -z "$OPT_WEBUI_DOMAIN" ]] || san="$san,DNS:$OPT_WEBUI_DOMAIN"
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=${OPT_WEBUI_DOMAIN:-$host}" -addext "subjectAltName=$san" \
        -keyout "$WEBUI_DIR/tls/key.pem" -out "$WEBUI_DIR/tls/cert.pem" >/dev/null 2>&1 || fail "could not make the web interface's certificate"
    chmod 600 "$WEBUI_DIR/tls/key.pem"
    note "certificate made for ${OPT_WEBUI_DOMAIN:-$host} (self-signed, valid 10 years)"
}

# Install rnsd-webui: the pinned wheel (hash-checked) and its dependencies from the hashed lock file.
webui_pip_install() {
    local pip="$PREFIX/venv/bin/pip" req
    if [[ -n "$WEBUI_SPEC" ]]; then
        warn "installing the web interface from $WEBUI_SPEC (BOBCAT_WEBUI_SPEC): not hash-checked"
        "$pip" install --quiet "$WEBUI_SPEC" || fail "could not install rnsd-webui from $WEBUI_SPEC"
        return
    fi
    "$pip" install --quiet --require-hashes --no-deps -r "$PREFIX/sx1302_rns/requirements/webui.txt" ||
        fail "could not install the web interface's dependencies from the hashed lock file"
    req="$(mktemp)"
    printf '%s --hash=sha256:%s\n' "$WEBUI_WHEEL_URL" "$WEBUI_WHEEL_SHA256" > "$req"
    "$pip" install --quiet --require-hashes --no-deps -r "$req" ||
        { rm -f "$req"; fail "could not install rnsd-webui $WEBUI_REF: the download failed or its SHA-256 is not $WEBUI_WHEEL_SHA256"; }
    rm -f "$req"
}

# Make sure rnsd's config carries an rpc_key (a config written by an older installer, or by hand, may not); prints the key.
# Sets RNSD_NEEDS_RESTART when it had to be added, because rnsd only reads it at start.
webui_rpc_key() {
    local cfg="$CONFIGDIR/config" stamp="$CONFIGDIR/.bobcat-config.sha256" key was_ours=0
    key="$(config_rpc_key "$cfg")"
    if [[ -z "$key" ]]; then
        [[ -r "$cfg" ]] && grep -q '^\[reticulum\]' "$cfg" || return 1
        [[ -r "$stamp" && "$(sha256sum "$cfg" | cut -d' ' -f1)" == "$(cat "$stamp")" ]] && was_ours=1
        key="$(openssl rand -hex 32)"
        cp -a "$cfg" "$cfg.bak.$(date +%Y%m%d%H%M%S)"
        sed -i "0,/^\[reticulum\]/s//[reticulum]\n  rpc_key = $key/" "$cfg" || return 1
        [[ "$was_ours" -eq 0 ]] || sha256sum "$cfg" | cut -d' ' -f1 > "$stamp"
        RNSD_NEEDS_RESTART=1
    fi
    printf '%s\n' "$key"
}

# The web interface's own Reticulum client config: it joins rnsd's shared instance (same name, same ports, same rpc_key).
webui_client_config() {
    local key="$1" cfg="$CONFIGDIR/config" name port ctl
    name="$(sed -n 's/^[[:space:]]*instance_name[[:space:]]*=[[:space:]]*\([A-Za-z0-9_.-]\+\)[[:space:]]*$/\1/p' "$cfg" 2>/dev/null | head -n 1)"
    port="$(sed -n 's/^[[:space:]]*shared_instance_port[[:space:]]*=[[:space:]]*\([0-9]\+\)[[:space:]]*$/\1/p' "$cfg" 2>/dev/null | head -n 1)"
    ctl="$(sed -n 's/^[[:space:]]*instance_control_port[[:space:]]*=[[:space:]]*\([0-9]\+\)[[:space:]]*$/\1/p' "$cfg" 2>/dev/null | head -n 1)"
    install -d -m 700 -o "$WEBUI_USER" -g "$WEBUI_USER" "$WEBUI_DIR/reticulum"
    {
        echo "# Client config for rnsd-webui: it attaches to rnsd's shared instance and has no interfaces of its own."
        echo "[reticulum]"
        echo "  share_instance = yes"
        [[ -z "$name" ]] || echo "  instance_name = $name"
        [[ -z "$port" ]] || echo "  shared_instance_port = $port"
        [[ -z "$ctl"  ]] || echo "  instance_control_port = $ctl"
        echo "  rpc_key = $key"
        printf '\n[logging]\n  loglevel = 2\n\n[interfaces]\n'
    } > "$WEBUI_DIR/reticulum/config"
    chown "$WEBUI_USER:$WEBUI_USER" "$WEBUI_DIR/reticulum/config"; chmod 600 "$WEBUI_DIR/reticulum/config"
}

install_webui() {
    [[ "$OPT_WEBUI" -eq 1 ]] || return 0
    log "Web interface"
    webui_pip_install
    id "$WEBUI_USER" >/dev/null 2>&1 ||
        useradd --system --user-group --home-dir "$WEBUI_DIR" --no-create-home --shell /usr/sbin/nologin "$WEBUI_USER" ||
        fail "could not create the $WEBUI_USER user"
    install -d -m 700 "$WEBUI_DIR" "$WEBUI_DIR/tls"

    local key
    RNSD_NEEDS_RESTART=0
    key="$(webui_rpc_key)" || fail "could not set up the key the web interface uses to talk to rnsd (is $CONFIGDIR/config a Reticulum config with a [reticulum] section?)"
    webui_client_config "$key"

    if [[ -n "$OPT_WEBUI_DOMAIN" ]]; then
        webui_acme || warn "no certificate from Let's Encrypt (details above); using a self-signed one instead. Check the Cloudflare token and that $OPT_WEBUI_DOMAIN is a name in that account, then re-run the installer"
    fi
    webui_cert_paths
    if [[ "$WEBUI_TRUSTED" -eq 1 ]]; then webui_copy_cert; else webui_self_signed; fi
    webui_cert_paths

    printf '%s\n' "$OPT_WEBUI_HASH" | "$PREFIX/venv/bin/rnsd-webui" set-hash --data-dir "$WEBUI_DIR" >/dev/null ||
        fail "could not store the web interface password"
    chown -R "$WEBUI_USER:$WEBUI_USER" "$WEBUI_DIR"; chmod 700 "$WEBUI_DIR"
    render_webui_unit > /etc/systemd/system/rnsd-webui.service
    systemctl daemon-reload
    if [[ "$OPT_START" -eq 1 ]]; then
        if [[ "$RNSD_NEEDS_RESTART" -eq 1 ]]; then
            note "restarting $SERVICE once so it picks up the new rpc_key"
            SERVICE_STARTED_AT="$(date '+%Y-%m-%d %H:%M:%S')"
            systemctl restart "$SERVICE"
        fi
        systemctl enable rnsd-webui >/dev/null 2>&1
        systemctl restart rnsd-webui
        local i up=0
        for i in $(seq 1 20); do
            if "$PREFIX/venv/bin/python" - "$OPT_WEBUI_PORT" >/dev/null 2>&1 <<'PY'
import ssl, sys, urllib.request
ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
urllib.request.urlopen(f"https://127.0.0.1:{sys.argv[1]}/api/session", context=ctx, timeout=3).read()
PY
            then up=1; break; fi
            sleep 1
        done
        local where="${OPT_WEBUI_DOMAIN:-$(hostname)}" suffix=""
        [[ "$OPT_WEBUI_PORT" -eq 443 ]] || suffix=":$OPT_WEBUI_PORT"
        if [[ "$up" -eq 1 ]]; then
            if [[ "$WEBUI_TRUSTED" -eq 1 ]]; then
                note "web interface: https://$where$suffix/ (trusted certificate; point a DNS record for $where at this node: $(hostname -I 2>/dev/null | awk '{print $1}'))"
            else
                note "web interface: https://$where$suffix/ (self-signed certificate: the browser warns once)"
            fi
            note "it runs as the unprivileged user $WEBUI_USER"
        else
            warn "the web interface did not answer (see: journalctl -u rnsd-webui -n 30)"
        fi
    else
        note "installed, not started (--no-start)"
    fi
}

# ---------------------------------------------------------------------------
# WireGuard (optional): a wg-quick style config, started at boot as wg-quick@<interface>
# ---------------------------------------------------------------------------

install_wireguard() {
    [[ -n "$WG_TEXT" ]] || return 0
    log "WireGuard ($OPT_WG_IFACE)"
    local conf="$WG_DIR/$OPT_WG_IFACE.conf" tmp="/tmp/bobcat-wg-$$"
    install -d -m 700 "$WG_DIR"
    # wg-quick sets the tunnel's DNS through resolvconf; without it a DNS line makes wg-quick fail, so leave that line out
    if grep -qiE '^[[:space:]]*DNS[[:space:]]*=' <<<"$WG_TEXT" && ! have resolvconf; then
        WG_TEXT="$(sed -E 's/^([[:space:]]*DNS[[:space:]]*=.*)$/# \1  (left out by the installer: no resolvconf on this system)/I' <<<"$WG_TEXT")"
        warn "the config's DNS line is left out: this system has no resolvconf for wg-quick to use"
    fi
    ( umask 077; printf '%s\n' "$WG_TEXT" > "$tmp" )
    install -m 600 "$tmp" "$conf"; rm -f "$tmp"
    note "config installed as $conf (root only)"
    if grep -qiE '^[[:space:]]*AllowedIPs[[:space:]]*=.*(0\.0\.0\.0/0|::/0)' <<<"$WG_TEXT"; then
        warn "AllowedIPs sends all traffic through the tunnel; if the endpoint is unreachable, so is this node"
    fi

    if ! ip link add "wgtest$$" type wireguard >/dev/null 2>&1; then
        modprobe wireguard >/dev/null 2>&1 || true
        if ! ip link add "wgtest$$" type wireguard >/dev/null 2>&1; then
            warn "this kernel cannot create WireGuard interfaces (no wireguard module); the config is installed but the tunnel cannot start"
        fi
    fi
    ip link del "wgtest$$" >/dev/null 2>&1 || true

    systemctl daemon-reload
    systemctl enable "wg-quick@$OPT_WG_IFACE" >/dev/null 2>&1 || warn "could not enable wg-quick@$OPT_WG_IFACE"
    if [[ "$OPT_START" -eq 1 ]]; then
        systemctl restart "wg-quick@$OPT_WG_IFACE" >/dev/null 2>&1 || { warn "wg-quick@$OPT_WG_IFACE did not start (see: journalctl -u wg-quick@$OPT_WG_IFACE -n 20)"; return 0; }
        local i hs=0
        for i in $(seq 1 15); do
            if wg show "$OPT_WG_IFACE" latest-handshakes 2>/dev/null | awk '$2 > 0 { found = 1 } END { exit !found }'; then hs=1; break; fi
            sleep 1
        done
        if [[ "$hs" -eq 1 ]]; then note "tunnel up: a handshake with the peer completed"
        else note "tunnel configured and started; no handshake yet (one happens when traffic first flows; check the endpoint and keys if it never does)"; fi
    else
        note "installed, not started (--no-start)"
    fi
}


persist_config() {
    [[ -n "$OPT_CONFIG" ]] || return 0
    local src="$OPT_CONFIG" dst="$STATEDIR/install.conf" key path name

    # Already living in the state directory (first-boot install): nothing to copy.
    [[ "$(dirname "$src")" != "$STATEDIR" ]] || return 0

    install -d -m 700 "$STATEDIR" "$STATEDIR/files"
    tr -d '\r' < "$src" > "$dst"
    chmod 600 "$dst"

    # Files the config points to are copied too, and the copy's paths rewritten.
    for pair in "NETPLAN_FILE:$OPT_NETPLAN_FILE" "SSH_AUTHORIZED_KEYS_FILE:$OPT_SSH_KEYS_FILE" \
                "RETICULUM_CONFIG_FILE:$OPT_RNS_CONFIG" "WIREGUARD_CONFIG_FILE:$OPT_WG_FILE"; do
        key="${pair%%:*}"
        path="${pair#*:}"
        [[ -n "$path" && "$path" != "-" && -r "$path" ]] || continue
        grep -qE "^[[:space:]]*${key}[[:space:]]*=" "$dst" || continue
        name="$(basename "$path")"
        install -m 600 "$path" "$STATEDIR/files/$name"
        sed -i -E "s|^([[:space:]]*${key}[[:space:]]*=).*|\1${STATEDIR}/files/${name}|" "$dst"
    done
    note "settings saved to $dst"
}

# ---------------------------------------------------------------------------
# Dry run: show the plan without changing anything
# ---------------------------------------------------------------------------

print_plan() {
    local tmp client
    tmp="$(mktemp -d)"
    chmod 700 "$tmp"

    echo "== Plan (dry run: nothing is changed)"
    echo "config file:   ${OPT_CONFIG:-none}"
    echo
    echo "-- radio"
    echo "frequency:     ${OPT_FREQ:-profile default}"
    echo "bandwidth:     ${OPT_BW:-profile default}"
    echo "spreading:     ${OPT_SF:-profile default}"
    echo "coding rate:   ${OPT_CR:-profile default}"
    echo "tx power:      ${OPT_TXP:-profile default}"
    echo "preamble:      ${OPT_PREAMBLE:-profile default}"
    echo
    echo "-- reticulum"
    echo "radio:         $OPT_RADIO$([[ $OPT_RADIO == no ]] && echo ' (none fitted: no HAL, no radio interface)')"
    echo "transport:     $([[ $OPT_TRANSPORT -eq 1 ]] && echo yes || echo no)"
    echo "autointerface: $([[ $OPT_AUTOIF -eq 1 ]] && echo yes || echo no)"
    echo "rnode framing: $([[ $OPT_RNODE_FRAMING -eq 1 ]] && echo yes || echo no)"
    echo "interface mode: ${OPT_IFMODE:-default}"
    echo "IFAC:          ${OPT_IFAC_NET:+network name set }$([[ -n $OPT_IFAC_PASS ]] && echo 'passphrase set')$([[ -z $OPT_IFAC_NET$OPT_IFAC_PASS ]] && echo none)"
    echo "tcp server:    ${OPT_TCP_PORT:-none}"
    echo "web interface: $([[ $OPT_WEBUI -eq 1 ]] && echo "yes (rnsd-webui $WEBUI_REF, https on port $OPT_WEBUI_PORT$([[ $OPT_WEBUI_PORT -eq 443 ]] && echo ', http on 80 redirects'), password from the hash)" || echo no)"
    if [[ -n "$WG_TEXT" ]]; then
        echo "vpn:           WireGuard $OPT_WG_IFACE, started at boot ($(grep -ciE '^[[:space:]]*\[Peer\]' <<<"$WG_TEXT") peer(s)$(grep -qiE '^[[:space:]]*AllowedIPs[[:space:]]*=.*(0\.0\.0\.0/0|::/0)' <<<"$WG_TEXT" && echo ', all traffic through the tunnel'), keys not shown)"
    else
        echo "vpn:           none"
    fi
    if [[ -n "$OPT_WEBUI_DOMAIN" ]]; then
        echo "  certificate: Let's Encrypt for $OPT_WEBUI_DOMAIN, DNS validation through Cloudflare (token set${OPT_CF_ZONE:+, zone ID given}${OPT_ACME_EMAIL:+, contact $OPT_ACME_EMAIL})"
    elif [[ $OPT_WEBUI -eq 1 ]]; then
        echo "  certificate: self-signed, made on the node"
    fi
    for client in "${OPT_TCP_CLIENTS[@]+"${OPT_TCP_CLIENTS[@]}"}"; do echo "tcp client:    $client"; done
    echo "own config:    ${OPT_RNS_CONFIG:-none (one is generated)}"
    echo
    echo "-- network"
    echo "wifi:          ${OPT_WIFI_SSID:-not configured}$([[ $OPT_WIFI_HIDDEN -eq 1 ]] && echo ' (hidden)')$([[ $OPT_WIFI_OPEN -eq 1 ]] && echo ' (open)')"
    echo "ethernet:      ${OPT_ETH_MODE:-keep}${OPT_ETH_ADDR:+ $OPT_ETH_ADDR}${OPT_ETH_GW:+ via $OPT_ETH_GW}${OPT_ETH_DNS:+ dns $OPT_ETH_DNS}"
    echo "netplan file:  ${OPT_NETPLAN_FILE:-none}"
    echo
    echo "-- operating system"
    echo "hostname:      ${OPT_HOSTNAME:-unchanged}"
    echo "timezone:      ${OPT_TIMEZONE:-unchanged}"
    echo "ssh keys:      $(printf '%s' "$OPT_SSH_KEYS" | grep -cvE '^[[:space:]]*(#|$)' || true)"
    if [[ ${#OPT_GH_USERS[@]} -gt 0 ]]; then
        echo "github keys:   ${OPT_GH_USERS[*]} (fetched at install time)"
    else
        echo "github keys:   none"
    fi
    echo "root password: $([[ -n $OPT_ROOT_HASH ]] && echo 'will be set from the hash' || echo unchanged)"
    if [[ -n "$OPT_USER_NAME" ]]; then
        echo "extra user:    $OPT_USER_NAME ($([[ $OPT_USER_SUDO -eq 1 ]] && echo 'with sudo' || echo 'no sudo'), password $([[ -n $OPT_USER_HASH ]] && echo 'from the hash' || echo 'none'), ssh keys: $(grep -c . <<<"$OPT_USER_KEYS"), github keys: ${#OPT_USER_GH_USERS[@]})"
    else
        echo "extra user:    none"
    fi
    echo "first-login wizard: $([[ $OPT_SKIP_WIZARD -eq 1 ]] && echo 'will be skipped' || echo untouched)"
    echo
    echo "-- self-recovery"
    if [[ "$OPT_RESILIENCE" -eq 1 ]]; then
        echo "self-recovery: on (persistent journal, hardware watchdog, network watchdog)"
        echo "netwatch:      pings ${OPT_NW_TARGET:-the default gateway}; reboot after $([[ $OPT_NW_REBOOT -eq 0 ]] && echo 'never' || echo "$OPT_NW_REBOOT minutes")"
        echo "logs on disk:  kept $OPT_LOG_DAYS days, rotated archives capped at $OPT_LOG_MB MB"
    else
        echo "self-recovery: off (installed parts are removed)"
    fi

    if wants_generated_network; then
        echo
        echo "-- generated netplan (secrets masked)"
        if generate_network_yaml "$tmp/net.yaml" wlan0 end0; then
            mask_secrets < "$tmp/net.yaml"
        else
            rm -rf "$tmp"
            fail "the network settings cannot be turned into a netplan file"
        fi
    fi
    if [[ -z "$OPT_RNS_CONFIG" ]]; then
        echo
        echo "-- generated Reticulum config (secrets masked)"
        render_reticulum_config | mask_secrets
    fi
    rm -rf "$tmp"
}

main() {
    if [[ "$OPT_DRY_RUN" -eq 1 ]]; then
        print_plan
        return 0
    fi

    preflight
    setup_network
    if [[ "$OPT_NETWORK_ONLY" -eq 1 ]]; then
        log "Network step finished (--network-only)"
        return 0
    fi
    log "Checking what this install needs"
    wait_for_clock
    precheck_internet
    setup_os
    install_packages
    install_code
    write_config
    install_service
    install_webui
    install_wireguard
    setup_resilience
    persist_config
    local ok=0
    # Exit status 3 means "everything is installed, but the radio did not come online": a node with its radio removed or
    # broken is not an install that is worth repeating (first boot treats 3 as finished, anything else non-zero as a retry).
    verify || ok=3

    echo
    if [[ "$ok" -eq 0 ]]; then
        log "Done. This node is a Reticulum LoRa node."
    else
        log "Installed, but the radio check failed (see above). If the radio is not fitted on purpose, nothing is wrong."
    fi
    cat <<EOF

  status:      $PREFIX/venv/bin/rnstatus --config $CONFIGDIR
  paths:       $PREFIX/venv/bin/rnpath --config $CONFIGDIR -t
  logs:        journalctl -u $SERVICE -f
  send test:   $PREFIX/venv/bin/python $PREFIX/bobcat-g295/announce_test.py "hello" $CONFIGDIR
  radio:       edit $CONFIGDIR/config (frequency, spreadingfactor, ...) then: systemctl restart $SERVICE
  settings:    $STATEDIR/install.conf (re-apply with: bobcat-g295-install.sh --config that file)

  Never power the radio without the antenna attached. TX power is capped at 16 dBm
  until the TX gain table has been measured on your unit.
EOF
    return "$ok"
}

# Tests source this file to call single functions without running the install.
if [[ -n "${BOBCAT_SOURCE_ONLY:-}" ]]; then
    return 0 2>/dev/null || exit 0
fi

main
exit $?

__PAYLOAD_BELOW__
