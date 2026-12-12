#!/usr/bin/env bash
#
# torsystem.sh — Route TCP and DNS traffic through the Tor network
#
# Usage:
#   sudo ./torsystem.sh install     Install prerequisites and configure Tor
#   sudo ./torsystem.sh start       Enable transparent routing through Tor
#   sudo ./torsystem.sh stop        Restore normal networking
#   sudo ./torsystem.sh uninstall   Remove torsystem config (keeps packages)
#   sudo ./torsystem.sh restart     Request a new Tor identity (new exit IP)
#   sudo ./torsystem.sh status      Show current status and exit IP
#   sudo ./torsystem.sh check       Test for DNS/IP leaks
#   sudo ./torsystem.sh exit-node <CC|any>  Set or clear the exit country
#   ./torsystem.sh about            Show torsystem version
#   ./torsystem.sh update           Check for a newer release (does not install)
#   After install, the kill switch is restored before networking on boot.
#
set -euo pipefail

VERSION="2.1.0"

# ---------- Colors & style ----------
if [[ -t 1 ]]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_DIM=$'\033[2m'
    C_GREEN=$'\033[38;5;42m'
    C_RED=$'\033[38;5;196m'
    C_YELLOW=$'\033[38;5;220m'
    C_PURPLE=$'\033[38;5;135m'
    C_CYAN=$'\033[38;5;51m'
    C_GRAY=$'\033[38;5;244m'
else
    C_RESET=""; C_BOLD=""; C_DIM=""; C_GREEN=""; C_RED=""; C_YELLOW=""; C_PURPLE=""; C_CYAN=""; C_GRAY=""
fi

# ---------- Config ----------
detect_tor_uid() {
    for u in debian-tor tor _tor toranon; do
        if id -u "$u" >/dev/null 2>&1; then
            id -u "$u"
            return 0
        fi
    done
    return 1
}
TOR_UID=""
TRANS_PORT=9040
DNS_PORT=5353
TOR_CONTROL_PORT=9051
VIRT_NET="10.192.0.0/10"
NON_TOR_NETS=("127.0.0.0/8" "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16")

TORRC_PATH="/etc/tor/torrc"
TORRC_BACKUP="/etc/tor/torrc.torsystem.bak"
KILLSWITCH_SCRIPT_PATH="/usr/local/sbin/torsystem.sh"
KILLSWITCH_SERVICE_PATH="/etc/systemd/system/torsystem-killswitch.service"
IPTABLES_SAVE_PATH="/var/lib/torsystem/iptables.rules.bak"
IP6TABLES_SAVE_PATH="/var/lib/torsystem/ip6tables.rules.bak"
NFTABLES_SAVE_PATH="/var/lib/torsystem/nftables.rules.bak"
STATE_DIR="/var/lib/torsystem"
STATE_FILE="$STATE_DIR/state"
BACKEND_FILE="$STATE_DIR/firewall-backend"
# Records the IPv6 sysctls torsystem changed when ip6tables is unusable, so
# 'stop' can restore only the interfaces that were actually modified.
IPV6_DISABLED_MARKER="$STATE_DIR/ipv6-disabled"
# Records whether the tor service was already enabled at boot when torsystem
# first enabled it, so 'uninstall' can restore that state.
TOR_WAS_ENABLED_MARKER="$STATE_DIR/tor-was-enabled"
IPTABLES_CHAIN="TORSYSTEM_OUT"
NAT_CHAIN="TORSYSTEM_NAT"
IP6TABLES_CHAIN="TORSYSTEM6_OUT"
NFTABLES_TABLE="torsystem"

# ---------- Banner ----------
print_banner() {
    echo -e "${C_PURPLE}${C_BOLD}"
    cat <<'EOF'
████████╗ ██████╗ ██████╗ ███████╗██╗   ██╗███████╗████████╗███████╗███╗   ███╗
╚══██╔══╝██╔═══██╗██╔══██╗██╔════╝╚██╗ ██╔╝██╔════╝╚══██╔══╝██╔════╝████╗ ████║
   ██║   ██║   ██║██████╔╝███████╗ ╚████╔╝ ███████╗   ██║   █████╗  ██╔████╔██║
   ██║   ██║   ██║██╔══██╗╚════██║  ╚██╔╝  ╚════██║   ██║   ██╔══╝  ██║╚██╔╝██║
   ██║   ╚██████╔╝██║  ██║███████║   ██║   ███████║   ██║   ███████╗██║ ╚═╝ ██║
   ╚═╝    ╚═════╝ ╚═╝  ╚═╝╚══════╝   ╚═╝   ╚══════╝   ╚═╝   ╚══════╝╚═╝     ╚═╝
EOF
    echo -e "${C_RESET}${C_GRAY}         route TCP and DNS traffic through Tor${C_RESET}"
    echo ""
}

# ---------- Helpers ----------
log()   { echo -e "  ${C_CYAN}●${C_RESET} $*"; }
ok()    { echo -e "  ${C_GREEN}✔${C_RESET} $*"; }
warn()  { echo -e "  ${C_YELLOW}⚠${C_RESET} $*"; }
err()   { echo -e "  ${C_RED}✘${C_RESET} $*" >&2; }
die()   { err "$*"; exit 1; }

require_root() {
    [[ $EUID -eq 0 ]] || die "This script must be run with sudo/root."
}

require_cmds() {
    local missing=()
    for c in "$@"; do
        command -v "$c" >/dev/null 2>&1 || missing+=("$c")
    done
    if (( ${#missing[@]} > 0 )); then
        die "Missing tools: ${missing[*]} — run 'install' first."
    fi
}

require_tor_uid() {
    TOR_UID="$(detect_tor_uid)" ||
        die "Could not find the Tor service account (debian-tor/tor/_tor/toranon)."
}

ensure_state_dir() {
    mkdir -p "$STATE_DIR"
}

detect_firewall_backend() {
    if [[ -n "${TORSYSTEM_BACKEND:-}" ]]; then
        case "$TORSYSTEM_BACKEND" in
            nft|nftables) echo "nftables"; return 0 ;;
            iptables|chains) echo "chains"; return 0 ;;
            *) die "Unsupported TORSYSTEM_BACKEND: $TORSYSTEM_BACKEND (expected 'nftables' or 'iptables')." ;;
        esac
    fi

    if command -v nft >/dev/null 2>&1; then
        echo "nftables"
    elif command -v iptables >/dev/null 2>&1; then
        echo "chains"
    else
        die "Neither nftables (nft) nor iptables was found on this system."
    fi
}

# infer_boot_backend — choose a backend when the ownership marker is missing.
# Prefer existing torsystem-owned rules (so we tear down the right stack),
# otherwise fall back to whichever firewall tool is available.
infer_boot_backend() {
    if command -v nft >/dev/null 2>&1 &&
        nft list table inet "$NFTABLES_TABLE" >/dev/null 2>&1; then
        echo "nftables"
        return 0
    fi
    if command -v iptables >/dev/null 2>&1 &&
        { iptables -t nat -S "$NAT_CHAIN" >/dev/null 2>&1 ||
            iptables -S "$IPTABLES_CHAIN" >/dev/null 2>&1; }; then
        echo "chains"
        return 0
    fi
    detect_firewall_backend
}

is_active() {
    [[ -f "$STATE_FILE" ]] &&
        [[ "$(cat "$STATE_FILE")" == "active" ]] || return 1
    if [[ -f "$BACKEND_FILE" ]] && [[ "$(<"$BACKEND_FILE")" == "nftables" ]]; then
        command -v nft >/dev/null 2>&1 || return 1
        nft list table inet "$NFTABLES_TABLE" >/dev/null 2>&1 || return 1
        # The full rule set includes the NAT redirect chain. The fail-closed
        # fallback only installs filter_output, so a table alone is not enough.
        nft list chain inet "$NFTABLES_TABLE" nat_output >/dev/null 2>&1 || return 1
        return 0
    elif [[ -f "$BACKEND_FILE" ]] && [[ "$(<"$BACKEND_FILE")" == "chains" ]]; then
        command -v iptables >/dev/null 2>&1 || return 1
        iptables -C OUTPUT -j "$IPTABLES_CHAIN" >/dev/null 2>&1 || return 1
        iptables -t nat -C OUTPUT -j "$NAT_CHAIN" >/dev/null 2>&1 || return 1
        if command -v ip6tables >/dev/null 2>&1 &&
            ip6tables -C OUTPUT -j "$IP6TABLES_CHAIN" >/dev/null 2>&1; then
            return 0
        fi
        # Fallback: IPv6 is blocked by disabling it in the kernel.
        _ipv6_kernel_disabled && return 0
        return 1
    else
        return 1
    fi
}

# is_fail_closed — true when routing is marked active/starting but only the
# minimal loopback-only DROP fallback is installed. This is a degraded state:
# traffic is not leaking, but it is not being routed through Tor either.
is_fail_closed() {
    [[ -f "$STATE_FILE" ]] || return 1
    local state
    state="$(<"$STATE_FILE")"
    [[ "$state" == "active" || "$state" == "starting" ]] || return 1
    [[ -f "$BACKEND_FILE" ]] || return 1

    local backend
    backend="$(<"$BACKEND_FILE")"
    if [[ "$backend" == "nftables" ]]; then
        command -v nft >/dev/null 2>&1 || return 1
        nft list table inet "$NFTABLES_TABLE" >/dev/null 2>&1 || return 1
        # If the NAT chain exists, the full rule set is present.
        nft list chain inet "$NFTABLES_TABLE" nat_output >/dev/null 2>&1 && return 1
        # Otherwise it is the fail-closed table only if filter_output exists.
        nft list chain inet "$NFTABLES_TABLE" filter_output >/dev/null 2>&1 || return 1
        return 0
    fi
    if [[ "$backend" == "chains" ]]; then
        command -v iptables >/dev/null 2>&1 || return 1
        iptables -C OUTPUT -j "$IPTABLES_CHAIN" >/dev/null 2>&1 || return 1
        # Fail-closed is the IPv4 DROP chain without the NAT redirect hook.
        iptables -t nat -C OUTPUT -j "$NAT_CHAIN" >/dev/null 2>&1 && return 1
        return 0
    fi
    return 1
}

detect_pkg_manager() {
    if command -v pacman >/dev/null 2>&1; then
        echo "pacman"
    elif command -v apt-get >/dev/null 2>&1; then
        echo "apt"
    elif command -v dnf >/dev/null 2>&1; then
        echo "dnf"
    else
        die "No supported package manager found (pacman/apt/dnf)."
    fi
}

install_killswitch_service() {
    local source_path
    source_path="$(readlink -f -- "$0")" ||
        die "Could not resolve the torsystem script path."

    install -d -m 755 "$(dirname "$KILLSWITCH_SCRIPT_PATH")"
    if [[ "$source_path" != "$KILLSWITCH_SCRIPT_PATH" ]]; then
        install -m 755 "$source_path" "$KILLSWITCH_SCRIPT_PATH"
    fi

    cat > "$KILLSWITCH_SERVICE_PATH" <<EOF
[Unit]
Description=torsystem persistent Tor kill switch
DefaultDependencies=no
After=local-fs.target
Wants=network-pre.target
Before=network-pre.target tor.service

[Service]
Type=oneshot
ExecStart=$KILLSWITCH_SCRIPT_PATH boot-lock

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable torsystem-killswitch.service >/dev/null
}

# ---------- Spinner animation ----------
# spinner_run "Message" -- command args...
spinner_run() {
    local msg="$1"; shift
    if [[ "$1" == "--" ]]; then shift; fi

    local frames=("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
    local logfile
    logfile="$(mktemp)"

    ("$@" >"$logfile" 2>&1) &
    local pid=$!

    local i=0
    if [[ -t 1 ]]; then
        while kill -0 "$pid" 2>/dev/null; do
            printf "\r  ${C_CYAN}%s${C_RESET} %s" "${frames[$((i % ${#frames[@]}))]}" "$msg"
            i=$((i + 1))
            sleep 0.08
        done
    fi

    local status=0
    if wait "$pid"; then
        status=0
    else
        status=$?
    fi

    local cr=""
    [[ -t 1 ]] && cr="\r"

    if [[ $status -eq 0 ]]; then
        printf "${cr}  ${C_GREEN}✔${C_RESET} %s\n" "$msg"
    else
        printf "${cr}  ${C_RED}✘${C_RESET} %s\n" "$msg"
        echo -e "${C_GRAY}"
        sed 's/^/      /' "$logfile"
        echo -e "${C_RESET}"
    fi
    rm -f "$logfile"
    return $status
}

# Query Tor's authenticated control port for its current bootstrap percentage.
get_tor_bootstrap_progress() {
    python3 - "$TOR_CONTROL_PORT" <<'PY' 2>/dev/null
import re
import socket
import sys

with socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=2) as control:
    control.settimeout(2)
    reader = control.makefile("r", encoding="utf-8", newline="\r\n")

    def command(text):
        control.sendall((text + "\r\n").encode("ascii"))
        lines = []
        while True:
            line = reader.readline()
            if not line:
                raise RuntimeError("Tor closed the control connection")
            lines.append(line)
            if line.startswith("250 "):
                return "".join(lines)
            if not line.startswith("250-"):
                raise RuntimeError("Tor control command failed")

    protocol = command("PROTOCOLINFO 1")
    match = re.search(r'COOKIEFILE="((?:\\.|[^"])*)"', protocol)
    if not match:
        raise RuntimeError("Tor did not provide a cookie file")
    cookie_path = match.group(1).replace(r"\"", '"').replace(r"\\", "\\")
    with open(cookie_path, "rb") as cookie_file:
        cookie = cookie_file.read()
    if len(cookie) != 32:
        raise RuntimeError("Invalid Tor control cookie")

    command("AUTHENTICATE " + cookie.hex())
    status = command("GETINFO status/bootstrap-phase")
    progress = re.search(r"\bPROGRESS=(\d+)\b", status)
    if progress:
        print(progress.group(1))
PY
}

# wait_for_tor_bootstrap [timeout_seconds]
# Prefer the authenticated control port; fall back to systemd journal logs.
# Routing is not enabled unless Tor finishes bootstrapping.
wait_for_tor_bootstrap() {
    local timeout="${1:-180}"
    local waited=0
    local frames=("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
    local i=0
    local pct=""

    while (( waited < timeout )); do
        pct="$(get_tor_bootstrap_progress || true)"
        if [[ -z "$pct" ]]; then
            pct=$(journalctl -u tor -u tor@default --no-pager -n 100 2>/dev/null |
                grep -oP 'Bootstrapped \K[0-9]+(?=%)' | tail -1 || true)
        fi
        if [[ "$pct" == "100" ]]; then
            if [[ -t 1 ]]; then printf "\r  ${C_GREEN}✔${C_RESET} Tor bootstrap complete (100%%)               \n"; fi
            return 0
        fi
        if [[ -t 1 ]]; then
            printf "\r  ${C_CYAN}%s${C_RESET} Waiting for Tor to bootstrap%s   " \
                "${frames[$((i % ${#frames[@]}))]}" "${pct:+ ($pct%)}"
        fi
        i=$((i + 1))
        sleep 1
        waited=$((waited + 1))
    done

    echo ""
    warn "Tor did not report 100% bootstrap within ${timeout}s."
    warn "Check: ${C_DIM}systemctl status tor tor@default --no-pager${C_RESET}"
    warn "Logs:  ${C_DIM}journalctl -u tor -u tor@default -n 80 --no-pager${C_RESET}"
    return 1
}

# wait_for_ports_listening — make sure TransPort/DNSPort are actually up
# before we redirect all system traffic into them.
wait_for_ports_listening() {
    local retries=10 tcp_listeners udp_listeners
    while (( retries > 0 )); do
        # Capture first instead of piping into 'grep -q': with 'pipefail', an
        # early grep exit can make the producer die of SIGPIPE (141) and turn
        # a successful match into a false negative.
        tcp_listeners="$(ss -tln 2>/dev/null || true)"
        udp_listeners="$(ss -uln 2>/dev/null || true)"
        if grep -q ":${TRANS_PORT} " <<<"$tcp_listeners" &&
           grep -q ":${DNS_PORT} " <<<"$udp_listeners"; then
            return 0
        fi
        sleep 1
        retries=$((retries - 1))
    done
    warn "TransPort (${TRANS_PORT}) or DNSPort (${DNS_PORT}) not detected as listening; routing cannot be enabled."
    warn "Routing may fail. Check: ${C_DIM}ss -tlnp | grep -E '${TRANS_PORT}|${DNS_PORT}'${C_RESET}"
    return 1
}

# progress_bar "Message" seconds
progress_bar() {
    local msg="$1"
    local duration="${2:-2}"
    local width=28
    local steps=30
    local sleep_time
    sleep_time=$(awk -v d="$duration" -v s="$steps" 'BEGIN { print d / s }')

    if [[ ! -t 1 ]]; then
        sleep "$duration"
        return
    fi

    for ((i = 0; i <= steps; i++)); do
        local filled=$((i * width / steps))
        local empty=$((width - filled))
        local bar
        bar="$(printf "%${filled}s" | tr ' ' '#')$(printf "%${empty}s" | tr ' ' '-')"
        printf "\r  ${C_PURPLE}%s${C_RESET} [${C_CYAN}%s${C_RESET}] %d%%" "$msg" "$bar" $((i * 100 / steps))
        sleep "$sleep_time"
    done
    echo ""
}

# ---------- Install ----------
cmd_install() {
    require_root
    print_banner
    local pm
    pm="$(detect_pkg_manager)"
    log "Detected package manager: ${C_BOLD}$pm${C_RESET}"

    case "$pm" in
        pacman)
            spinner_run "Syncing package databases" -- pacman -Sy --noconfirm
            spinner_run "Installing tor, nftables, iptables, curl, iproute2, python" -- pacman -S --noconfirm --needed tor nftables iptables curl iproute2 python
            ;;
        apt)
            spinner_run "Updating package lists" -- apt-get update -qq
            spinner_run "Installing tor, nftables, iptables, curl, iproute2, python3" -- apt-get install -y tor nftables iptables curl iproute2 python3
            ;;
        dnf)
            spinner_run "Installing tor, nftables, iptables, curl, iproute, python3" -- dnf install -y tor nftables iptables curl iproute python3
            ;;
    esac

    ensure_state_dir

    if [[ ! -f "$TORRC_BACKUP" ]]; then
        cp "$TORRC_PATH" "$TORRC_BACKUP"
        ok "Backed up original torrc to ${C_DIM}$TORRC_BACKUP${C_RESET}"
    fi

    if ! grep -q "## torsystem-managed" "$TORRC_PATH" 2>/dev/null; then
        cat >> "$TORRC_PATH" <<EOF

## torsystem-managed — added by torsystem.sh
VirtualAddrNetwork $VIRT_NET
AutomapHostsOnResolve 1
TransPort $TRANS_PORT
DNSPort $DNS_PORT
SocksPort 9050
EOF
        ok "Applied required settings to $TORRC_PATH"
    else
        log "torrc settings already present, skipping."
    fi

    sed -i '/^## torsystem-control-managed$/,/^## torsystem-control-managed-end$/d' "$TORRC_PATH"
    cat >> "$TORRC_PATH" <<EOF

## torsystem-control-managed
ControlPort 127.0.0.1:$TOR_CONTROL_PORT
CookieAuthentication 1
## torsystem-control-managed-end
EOF
    ok "Configured the localhost Tor control port with cookie authentication."

    if [[ ! -f "$TOR_WAS_ENABLED_MARKER" ]]; then
        if systemctl is-enabled tor >/dev/null 2>&1; then
            printf 'enabled\n' > "$TOR_WAS_ENABLED_MARKER" 2>/dev/null || true
        else
            printf 'disabled\n' > "$TOR_WAS_ENABLED_MARKER" 2>/dev/null || true
        fi
    fi

    if ! systemctl enable tor >/dev/null 2>&1; then
        warn "Could not enable Tor at boot; you may need to enable the tor service manually."
    fi
    install_killswitch_service ||
        die "Could not install/enable the persistent kill-switch service."
    echo ""
    ok "${C_BOLD}Installation complete.${C_RESET} Run '${C_CYAN}start${C_RESET}' to go live. The kill switch will be restored before networking on boot."
}

# ---------- IPv6 leak protection ----------
# Tor only routes IPv4 in this setup; if IPv6 is enabled on the system it
# could bypass Tor entirely. Fail-safe approach: block ALL outbound IPv6
# traffic while routing is active, rather than trying to route it (which
# Tor doesn't support here). No IPv6 = no IPv6 leak.
block_ipv6_leaks() {
    if ! command -v ip6tables >/dev/null 2>&1; then
        err "ip6tables is required to prevent IPv6 traffic from bypassing Tor."
        return 1
    fi

    log "Blocking outbound IPv6 traffic (Tor routing here supports IPv4 only)..."
    if ip6tables -S "$IP6TABLES_CHAIN" >/dev/null 2>&1; then
        # Already protecting IPv6? Leave the live chain untouched (flushing a
        # hooked chain briefly exposes IPv6); only rebuild when incomplete.
        if ip6tables -C OUTPUT -j "$IP6TABLES_CHAIN" >/dev/null 2>&1 &&
            ip6tables -C "$IP6TABLES_CHAIN" -o lo -j ACCEPT >/dev/null 2>&1 &&
            ip6tables -C "$IP6TABLES_CHAIN" -j DROP >/dev/null 2>&1; then
            return 0
        fi
        ip6tables -F "$IP6TABLES_CHAIN" || return 1
    else
        ip6tables -N "$IP6TABLES_CHAIN" || return 1
    fi
    ip6tables -A "$IP6TABLES_CHAIN" -o lo -j ACCEPT || return 1
    ip6tables -A "$IP6TABLES_CHAIN" -j DROP || return 1
    ip6tables -C OUTPUT -j "$IP6TABLES_CHAIN" 2>/dev/null ||
        ip6tables -I OUTPUT 1 -j "$IP6TABLES_CHAIN" || return 1
}

restore_ipv6() {
    local rc=0
    if command -v ip6tables >/dev/null 2>&1; then
        while ip6tables -C OUTPUT -j "$IP6TABLES_CHAIN" >/dev/null 2>&1; do
            ip6tables -D OUTPUT -j "$IP6TABLES_CHAIN" || { rc=1; break; }
        done
        if (( rc == 0 )) && ip6tables -S "$IP6TABLES_CHAIN" >/dev/null 2>&1; then
            ip6tables -F "$IP6TABLES_CHAIN" || rc=1
            ip6tables -X "$IP6TABLES_CHAIN" || rc=1
        fi
    elif [[ -f "$IPV6_DISABLED_MARKER" ]]; then
        # IPv6 was blocked by disabling it in the kernel, so there are no
        # ip6tables rules to remove here.
        return 0
    else
        err "ip6tables is unavailable; cannot remove torsystem IPv6 rules."
        return 1
    fi
    return "$rc"
}

# _ipv6_kernel_disabled — true when every IPv6 interface is disabled (or the
# kernel has no IPv6 stack at all), i.e. IPv6 cannot leak.
_ipv6_kernel_disabled() {
    local p
    for p in /proc/sys/net/ipv6/conf/*/disable_ipv6; do
        [[ -e "$p" ]] || continue
        [[ "$(<"$p")" == "1" ]] || return 1
    done
    return 0
}

# _disable_ipv6_kernel — disable IPv6 for every interface and remember the
# previous value of each sysctl so reenable_ipv6_if_disabled can undo exactly
# what we changed. Returns 0 only if IPv6 is actually gone.
_disable_ipv6_kernel() {
    [[ -d /proc/sys/net/ipv6 ]] || return 0

    local p orig
    : > "$IPV6_DISABLED_MARKER" 2>/dev/null || true
    for p in /proc/sys/net/ipv6/conf/*/disable_ipv6; do
        [[ -e "$p" ]] || continue
        orig="$(<"$p")" 2>/dev/null || orig=""
        if [[ "$orig" == "1" ]]; then
            printf '%s 1\n' "$p" >> "$IPV6_DISABLED_MARKER" 2>/dev/null || true
            continue
        fi
        printf '1\n' > "$p" 2>/dev/null || continue
        printf '%s %s\n' "$p" "${orig:-0}" >> "$IPV6_DISABLED_MARKER" 2>/dev/null || true
    done

    _ipv6_kernel_disabled
}

# reenable_ipv6_if_disabled — undo the kernel-off fallback. Only sysctls that
# torsystem changed are touched; interfaces the user had already disabled stay
# disabled.
reenable_ipv6_if_disabled() {
    [[ -f "$IPV6_DISABLED_MARKER" ]] || return 0
    local path orig
    while read -r path orig; do
        [[ -n "$path" && -e "$path" ]] || continue
        printf '%s\n' "${orig:-0}" > "$path" 2>/dev/null || true
    done < "$IPV6_DISABLED_MARKER"
    rm -f "$IPV6_DISABLED_MARKER"
    return 0
}

# apply_fail_closed_ipv6_rules — last-resort IPv6 kill switch.
# Used when the normal IPv6 block cannot be installed (typically during the
# boot hook): try ip6tables, and if that is missing or broken, disable IPv6 in
# the kernel. Returns 0 only when outbound IPv6 is actually prevented.
apply_fail_closed_ipv6_rules() {
    if command -v ip6tables >/dev/null 2>&1; then
        ip6tables -N "$IP6TABLES_CHAIN" 2>/dev/null || true
        ip6tables -F "$IP6TABLES_CHAIN" 2>/dev/null || true
        if ip6tables -A "$IP6TABLES_CHAIN" -o lo -j ACCEPT 2>/dev/null &&
            ip6tables -A "$IP6TABLES_CHAIN" -j DROP 2>/dev/null &&
            { ip6tables -C OUTPUT -j "$IP6TABLES_CHAIN" >/dev/null 2>&1 ||
                ip6tables -I OUTPUT 1 -j "$IP6TABLES_CHAIN" 2>/dev/null; } &&
            ip6tables -C OUTPUT -j "$IP6TABLES_CHAIN" >/dev/null 2>&1; then
            return 0
        fi
    fi

    if [[ ! -d /proc/sys/net/ipv6 ]] || _disable_ipv6_kernel; then
        [[ -d /proc/sys/net/ipv6 ]] &&
            warn "ip6tables could not block IPv6; IPv6 has been disabled in the kernel instead."
        return 0
    fi
    return 1
}

save_nftables_snapshot() {
    local nft_tmp
    nft_tmp="$(mktemp "$STATE_DIR/nftables.XXXXXX")" || return 1
    if ! nft list ruleset > "$nft_tmp" 2>/dev/null; then
        rm -f "$nft_tmp"
        return 1
    fi
    if ! mv -f "$nft_tmp" "$NFTABLES_SAVE_PATH"; then
        rm -f "$nft_tmp"
        return 1
    fi
    chmod 600 "$NFTABLES_SAVE_PATH"
}

apply_nftables_rules() {
    local elements_str
    elements_str=$(IFS=, ; echo "${NON_TOR_NETS[*]}")

    local tor_uid_nat=""
    local tor_uid_filter=""
    if [[ -n "$TOR_UID" ]]; then
        tor_uid_nat="meta skuid $TOR_UID return"
        tor_uid_filter="meta skuid $TOR_UID accept"
    fi

    local delete_clause=""
    if nft list table inet "$NFTABLES_TABLE" >/dev/null 2>&1; then
        # Delete and recreate in the same nft transaction so the old rules
        # stay active until the new ones are committed (no leak window).
        delete_clause="delete table inet $NFTABLES_TABLE"
    fi

    nft -f - <<EOF || return 1
${delete_clause}
table inet $NFTABLES_TABLE {
    set non_tor_nets {
        type ipv4_addr
        flags interval
        elements = { ${elements_str} }
    }

    chain nat_output {
        type nat hook output priority -100; policy accept;
        ${tor_uid_nat}
        # Tor's DNSPort is UDP-only. TCP DNS is intentionally left to the
        # TransPort redirect below instead of being sent to DNSPort.
        udp dport 53 redirect to :$DNS_PORT
        ip daddr $VIRT_NET tcp flags & (fin | syn | rst | ack) == syn redirect to :$TRANS_PORT
        ip daddr @non_tor_nets return
        tcp flags & (fin | syn | rst | ack) == syn redirect to :$TRANS_PORT
    }

    chain filter_output {
        type filter hook output priority 0; policy drop;
        oifname "lo" accept
        meta nfproto ipv6 drop
        ${tor_uid_filter}
        ip daddr @non_tor_nets accept
    }
}
EOF
}

apply_fail_closed_nftables_rules() {
    local delete_clause=""
    if nft list table inet "$NFTABLES_TABLE" >/dev/null 2>&1; then
        delete_clause="delete table inet $NFTABLES_TABLE"
    fi
    nft -f - <<EOF || return 1
${delete_clause}
table inet $NFTABLES_TABLE {
    chain filter_output {
        type filter hook output priority 0; policy drop;
        oifname "lo" accept
    }
}
EOF
}

remove_nftables_rules() {
    if nft list table inet "$NFTABLES_TABLE" >/dev/null 2>&1; then
        nft delete table inet "$NFTABLES_TABLE" || return 1
    fi
    return 0
}

save_firewall_snapshots() {
    local ipv4_tmp ipv6_tmp
    ipv4_tmp="$(mktemp "$STATE_DIR/iptables.XXXXXX")" || return 1
    ipv6_tmp="$(mktemp "$STATE_DIR/ip6tables.XXXXXX")" || {
        rm -f "$ipv4_tmp"
        return 1
    }

    if ! iptables-save > "$ipv4_tmp" || ! ip6tables-save > "$ipv6_tmp"; then
        rm -f "$ipv4_tmp" "$ipv6_tmp"
        return 1
    fi
    if ! mv -f "$ipv4_tmp" "$IPTABLES_SAVE_PATH" ||
        ! mv -f "$ipv6_tmp" "$IP6TABLES_SAVE_PATH"; then
        rm -f "$ipv4_tmp" "$ipv6_tmp"
        return 1
    fi
    chmod 600 "$IPTABLES_SAVE_PATH" "$IP6TABLES_SAVE_PATH"
}

apply_iptables_rules() {
    iptables -N "$IPTABLES_CHAIN" || return 1

    iptables -A "$IPTABLES_CHAIN" -o lo -j ACCEPT || return 1
    for net in "${NON_TOR_NETS[@]}"; do
        iptables -A "$IPTABLES_CHAIN" -d "$net" -j ACCEPT || return 1
    done
    if [[ -n "$TOR_UID" ]]; then
        iptables -A "$IPTABLES_CHAIN" -m owner --uid-owner "$TOR_UID" -j ACCEPT || return 1
    fi
    iptables -A "$IPTABLES_CHAIN" -j DROP || return 1

    iptables -C OUTPUT -j "$IPTABLES_CHAIN" 2>/dev/null ||
        iptables -I OUTPUT 1 -j "$IPTABLES_CHAIN" || return 1

    iptables -t nat -N "$NAT_CHAIN" || return 1
    if [[ -n "$TOR_UID" ]]; then
        iptables -t nat -A "$NAT_CHAIN" -m owner --uid-owner "$TOR_UID" -j RETURN || return 1
    fi
    # Tor's DNSPort is UDP-only, so TCP DNS must not be redirected to it.
    # External TCP DNS falls through to the general TransPort redirect below;
    # private-network TCP DNS is exempt like other private traffic.
    iptables -t nat -A "$NAT_CHAIN" -p udp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" || return 1
    iptables -t nat -A "$NAT_CHAIN" -p tcp -d "$VIRT_NET" --syn -j REDIRECT --to-ports "$TRANS_PORT" || return 1
    for net in "${NON_TOR_NETS[@]}"; do
        iptables -t nat -A "$NAT_CHAIN" -d "$net" -j RETURN || return 1
    done
    iptables -t nat -A "$NAT_CHAIN" -p tcp --syn -j REDIRECT --to-ports "$TRANS_PORT" || return 1
    iptables -t nat -C OUTPUT -j "$NAT_CHAIN" 2>/dev/null ||
        iptables -t nat -I OUTPUT 1 -j "$NAT_CHAIN" || return 1
}

# apply_fail_closed_rules — last-resort IPv4 kill switch.
# Used when the full rule set cannot be restored: block all outbound IPv4
# except loopback instead of letting traffic escape outside Tor. It reuses the
# torsystem chain, so a later 'stop' still tears it down normally.
apply_fail_closed_rules() {
    iptables -N "$IPTABLES_CHAIN" 2>/dev/null || true
    iptables -F "$IPTABLES_CHAIN" || return 1
    iptables -A "$IPTABLES_CHAIN" -o lo -j ACCEPT || return 1
    iptables -A "$IPTABLES_CHAIN" -j DROP || return 1
    iptables -C OUTPUT -j "$IPTABLES_CHAIN" 2>/dev/null ||
        iptables -I OUTPUT 1 -j "$IPTABLES_CHAIN" || return 1
}

# allow_tor_through_stale_firewall — while repairing an existing fail-closed
# rule set, let only the Tor user reach the network so Tor can bootstrap. The
# kill switch stays in place for every other process until the full rules
# replace it. No-op when the full routing rules are already installed.
allow_tor_through_stale_firewall() {
    [[ -n "${TOR_UID:-}" ]] || return 0
    [[ -f "$BACKEND_FILE" ]] || return 0

    local stale
    stale="$(<"$BACKEND_FILE")"
    if [[ "$stale" == "nftables" ]]; then
        command -v nft >/dev/null 2>&1 || return 0
        nft list chain inet "$NFTABLES_TABLE" filter_output >/dev/null 2>&1 || return 0
        # Full rules already allow the Tor user out.
        nft list chain inet "$NFTABLES_TABLE" nat_output >/dev/null 2>&1 && return 0
        nft add rule inet "$NFTABLES_TABLE" filter_output \
            meta skuid "$TOR_UID" accept 2>/dev/null || true
        return 0
    fi
    if [[ "$stale" == "chains" ]]; then
        command -v iptables >/dev/null 2>&1 || return 0
        iptables -S "$IPTABLES_CHAIN" >/dev/null 2>&1 || return 0
        # Full rules already allow the Tor user out.
        iptables -t nat -C OUTPUT -j "$NAT_CHAIN" >/dev/null 2>&1 && return 0
        iptables -C "$IPTABLES_CHAIN" -m owner --uid-owner "$TOR_UID" -j ACCEPT >/dev/null 2>&1 ||
            iptables -I "$IPTABLES_CHAIN" 1 -m owner --uid-owner "$TOR_UID" -j ACCEPT 2>/dev/null || true
        return 0
    fi
    return 0
}

remove_iptables_rules() {
    local failed=0
    local chain table
    while iptables -C OUTPUT -j "$IPTABLES_CHAIN" >/dev/null 2>&1; do
        iptables -D OUTPUT -j "$IPTABLES_CHAIN" || return 1
    done
    while iptables -t nat -C OUTPUT -j "$NAT_CHAIN" >/dev/null 2>&1; do
        iptables -t nat -D OUTPUT -j "$NAT_CHAIN" || return 1
    done
    for chain in "$IPTABLES_CHAIN" "$NAT_CHAIN"; do
        table="filter"
        [[ "$chain" == "$NAT_CHAIN" ]] && table="nat"
        if iptables -t "$table" -S "$chain" >/dev/null 2>&1; then
            iptables -t "$table" -F "$chain" || failed=1
            iptables -t "$table" -X "$chain" || failed=1
        fi
    done
    return "$failed"
}

# ---------- Start ----------
cmd_start() {
    require_root

    # Refuse to start when torsystem is not installed (for example after
    # 'uninstall'). Without the managed torrc block Tor will not open
    # TransPort/DNSPort, and the boot kill-switch unit is part of a complete
    # install. Checking both makes a post-uninstall 'start' a clear error
    # instead of a half-start or an accidental re-enable.
    if [[ ! -f "$KILLSWITCH_SERVICE_PATH" ]] ||
        [[ ! -f "$TORRC_PATH" ]] ||
        ! grep -q '^## torsystem-managed' "$TORRC_PATH" 2>/dev/null; then
        die "torsystem is not installed (missing the boot kill-switch unit or torsystem-managed entries in ${TORRC_PATH}). Run 'sudo $0 install' first."
    fi

    local backend
    backend="$(detect_firewall_backend)"

    if [[ "$backend" == "nftables" ]]; then
        require_cmds tor nft curl ss systemctl python3
    else
        require_cmds tor iptables iptables-save ip6tables ip6tables-save curl ss systemctl python3
    fi
    require_tor_uid
    print_banner

    if is_active; then
        local current_backend=""
        [[ -f "$BACKEND_FILE" ]] && current_backend="$(cat "$BACKEND_FILE")"
        if [[ "$current_backend" != "chains" && "$current_backend" != "nftables" ]]; then
            die "Legacy Tor routing is marked active. Run 'stop' to restore its saved firewall rules before starting again."
        fi
        warn "Already active (backend: $current_backend). Use '${C_CYAN}restart${C_RESET}' to change identity."
        return 0
    fi

    ensure_state_dir
    local stale_backend=""
    if [[ -f "$BACKEND_FILE" ]]; then
        stale_backend="$(<"$BACKEND_FILE")"
        if [[ "$stale_backend" != "chains" && "$stale_backend" != "nftables" ]]; then
            stale_backend=""
        fi
    else
        if [[ "$backend" == "nftables" ]]; then
            if nft list table inet "$NFTABLES_TABLE" >/dev/null 2>&1; then
                die "A reserved torsystem nftables table already exists without an ownership marker; refusing to modify it."
            fi
        else
            if iptables -t nat -S "$NAT_CHAIN" >/dev/null 2>&1 ||
                iptables -S "$IPTABLES_CHAIN" >/dev/null 2>&1; then
                die "A reserved torsystem firewall chain already exists without an ownership marker; refusing to modify it."
            fi
            if command -v ip6tables >/dev/null 2>&1 &&
                ip6tables -S "$IP6TABLES_CHAIN" >/dev/null 2>&1; then
                die "A reserved torsystem IPv6 chain already exists without an ownership marker; refusing to modify it."
            fi
        fi
    fi

    # Snapshot only when we do not already have one from the original start;
    # repairs must never overwrite the pre-torsystem firewall backup. When the
    # backend is changing, capture the target backend's state fresh.
    local need_snapshot=0
    if [[ -z "$stale_backend" || "$stale_backend" != "$backend" ]]; then
        need_snapshot=1
    elif [[ "$backend" == "nftables" ]]; then
        [[ -f "$NFTABLES_SAVE_PATH" ]] || need_snapshot=1
    else
        [[ -f "$IPTABLES_SAVE_PATH" && -f "$IP6TABLES_SAVE_PATH" ]] || need_snapshot=1
    fi

    # Keep the old kill switch active while Tor restarts. In the minimal
    # fail-closed state, temporarily let only the Tor user out so it can
    # bootstrap; everything else stays blocked until the full rules go in.
    allow_tor_through_stale_firewall

    spinner_run "Restarting Tor service" -- systemctl restart tor
    wait_for_tor_bootstrap 180 || die "Tor did not finish bootstrapping; routing was not enabled."
    wait_for_ports_listening || die "Tor's transparent proxy ports are not listening; routing was not enabled."

    if [[ "$backend" == "nftables" ]]; then
        if (( need_snapshot )); then
            if ! save_nftables_snapshot; then
                apply_fail_closed_nftables_rules || true
                printf '%s\n' "active" > "$STATE_FILE"
                die "Could not save the nftables snapshot; a fail-closed DROP rule was applied instead."
            fi
        fi
        printf '%s\n' "nftables" > "$BACKEND_FILE"
        printf '%s\n' "starting" > "$STATE_FILE"
        # apply_nftables_rules replaces any existing table in one transaction.
        if ! apply_nftables_rules; then
            if apply_fail_closed_nftables_rules; then
                printf '%s\n' "active" > "$STATE_FILE"
                die "Could not apply the full nftables rule set; a fail-closed DROP rule was applied instead. Run 'start' to retry or 'stop' to restore networking."
            fi
            die "Could not apply nftables firewall protection."
        fi
        # New nftables rules are committed; only now drop a stale iptables
        # stack so traffic is never left without a kill switch.
        if [[ "$stale_backend" == "chains" ]]; then
            restore_ipv6 || warn "Could not remove stale torsystem IPv6 rules; they may still block IPv6."
            remove_iptables_rules ||
                warn "Could not remove stale iptables rules; both backends may be active. Run 'stop' to clean up."
        fi
    else
        if (( need_snapshot )); then
            if ! save_firewall_snapshots; then
                apply_fail_closed_rules || true
                apply_fail_closed_ipv6_rules || true
                printf '%s\n' "active" > "$STATE_FILE"
                die "Could not save firewall snapshots; fail-closed protection was applied instead."
            fi
        fi
        printf '%s\n' "chains" > "$BACKEND_FILE"
        printf '%s\n' "starting" > "$STATE_FILE"

        # iptables cannot replace a hooked chain atomically, so a same-backend
        # repair has a few-command remove/apply gap. Tor is already bootstrapped
        # at this point. IPv6 protection is deliberately left in place.
        if [[ "$stale_backend" == "chains" ]]; then
            if ! remove_iptables_rules; then
                # Partial teardown may have weakened the old rule set, so put
                # an explicit fail-closed rule in place instead of returning
                # with unknown protection.
                apply_fail_closed_rules || true
                apply_fail_closed_ipv6_rules || true
                printf '%s\n' "active" > "$STATE_FILE"
                die "Could not rebuild stale torsystem IPv4 chains; a fail-closed DROP rule was applied instead. Run 'start' to retry or 'stop' to restore networking."
            fi
        fi

        if ! block_ipv6_leaks || ! apply_iptables_rules; then
            local fc_ok=1
            apply_fail_closed_rules || fc_ok=0
            apply_fail_closed_ipv6_rules || fc_ok=0
            if (( fc_ok )); then
                printf '%s\n' "active" > "$STATE_FILE"
                die "Could not apply the full iptables rule set; a fail-closed DROP rule was applied instead. Run 'start' to retry or 'stop' to restore networking."
            fi
            die "Could not apply iptables firewall protection."
        fi

        # iptables is up; now remove a stale nftables stack if we switched.
        if [[ "$stale_backend" == "nftables" ]]; then
            remove_nftables_rules ||
                warn "Could not remove stale nftables table; both backends may be active. Run 'stop' to clean up."
        fi
    fi

    echo "active" > "$STATE_FILE"
    echo ""
    ok "${C_BOLD}${C_GREEN}Tor routing is now ACTIVE (${backend}).${C_RESET} External IPv4 TCP and DNS go through Tor; private networks are exempt and other UDP is blocked."
    echo ""
    cmd_status --no-banner
}

# ---------- Persistent kill switch boot hook ----------
cmd_boot_lock() {
    require_root

    local current_state="" backend=""
    [[ -f "$STATE_FILE" ]] && current_state="$(<"$STATE_FILE")"
    [[ -f "$BACKEND_FILE" ]] && backend="$(<"$BACKEND_FILE")"
    current_state="${current_state//[[:space:]]/}"
    backend="${backend//[[:space:]]/}"

    # Routing was never enabled (or was cleanly stopped): nothing to restore.
    if [[ "$current_state" != "active" && "$current_state" != "starting" ]]; then
        return 0
    fi

    ensure_state_dir

    # State says routing is on, but the ownership marker is missing/corrupt
    # (e.g. after an upgrade or an interrupted write). Returning here would
    # leave the host fail-open, so infer the backend from any surviving
    # torsystem rules and persist it so 'stop' can tear the rules down.
    if [[ "$backend" != "chains" && "$backend" != "nftables" ]]; then
        warn "Firewall backend marker is missing or invalid; applying a fail-closed boot restore."
        if ! backend="$(infer_boot_backend)"; then
            die "Routing is marked active but no usable firewall backend was found; the boot kill switch could not be applied."
        fi
        if printf '%s\n' "$backend" > "$BACKEND_FILE" 2>/dev/null; then
            log "Recovered firewall backend marker: ${C_BOLD}${backend}${C_RESET}"
        else
            warn "Could not record the recovered firewall backend; run 'stop' after boot to clean up."
        fi
    fi

    if ! TOR_UID="$(detect_tor_uid)"; then
        TOR_UID=""
        warn "Tor service account is missing; boot protection will block external traffic."
    fi

    # If the preferred backend's tooling is missing at boot, switch to the
    # other available backend instead of exiting before any protection exists.
    if [[ "$backend" == "nftables" ]] && ! command -v nft >/dev/null 2>&1; then
        if ! command -v iptables >/dev/null 2>&1; then
            die "Neither nft nor iptables is available; the boot kill switch could not be applied."
        fi
        warn "nft is missing at boot; falling back to iptables for the kill switch."
        backend="chains"
        printf '%s\n' "$backend" > "$BACKEND_FILE" 2>/dev/null ||
            warn "Could not update the backend marker; run 'stop' after boot to clean up."
    elif [[ "$backend" == "chains" ]] && ! command -v iptables >/dev/null 2>&1; then
        if ! command -v nft >/dev/null 2>&1; then
            die "Neither iptables nor nft is available; the boot kill switch could not be applied."
        fi
        warn "iptables is missing at boot; falling back to nftables for the kill switch."
        backend="nftables"
        printf '%s\n' "$backend" > "$BACKEND_FILE" 2>/dev/null ||
            warn "Could not update the backend marker; run 'stop' after boot to clean up."
    fi

    if [[ "$backend" == "nftables" ]]; then
        require_cmds nft
        remove_nftables_rules || true
        if ! apply_nftables_rules; then
            if apply_fail_closed_nftables_rules; then
                die "Could not restore the full nftables rule set; a fail-closed DROP rule was applied instead. Run 'stop' to recover."
            fi
            die "Could not restore firewall protection; the boot kill switch was not fully applied."
        fi
        return 0
    fi

    require_cmds iptables
    if iptables -t nat -S "$NAT_CHAIN" >/dev/null 2>&1 ||
        iptables -S "$IPTABLES_CHAIN" >/dev/null 2>&1; then
        remove_iptables_rules ||
            die "Could not clear stale torsystem IPv4 rules while restoring the boot kill switch."
    fi
    if command -v ip6tables >/dev/null 2>&1 &&
        ip6tables -S "$IP6TABLES_CHAIN" >/dev/null 2>&1; then
        restore_ipv6 ||
            warn "Could not clear stale torsystem IPv6 rules; continuing with fail-closed IPv6 protection."
    fi

    # Restore IPv6 protection first. If the normal block cannot be installed,
    # fall back to a fail-closed IPv6 rule (or disable IPv6 in the kernel) so
    # an IPv4-only kill switch never leaves an IPv6 leak at boot.
    local ipv6_ok=1
    if ! block_ipv6_leaks; then
        if apply_fail_closed_ipv6_rules; then
            ipv6_ok=1
        else
            ipv6_ok=0
            warn "IPv6 could not be blocked or disabled; applying IPv4 fail-closed rules anyway."
        fi
    fi

    if ! apply_iptables_rules; then
        if apply_fail_closed_rules; then
            die "Could not restore the full IPv4 rule set; a fail-closed DROP rule was applied instead. Run 'stop' to recover."
        fi
        die "Could not restore IPv4 protection; the boot kill switch was not fully applied."
    fi

    if (( ipv6_ok == 0 )); then
        die "IPv6 protection could not be restored and IPv6 could not be disabled; IPv4 traffic is fail-closed, but IPv6 may leak. Run 'stop' and check ip6tables."
    fi
}

# ---------- Stop ----------
cmd_stop() {
    require_root
    print_banner
    ensure_state_dir

    local current_state="" backend=""
    [[ -f "$STATE_FILE" ]] && current_state="$(cat "$STATE_FILE")"
    [[ -f "$BACKEND_FILE" ]] && backend="$(cat "$BACKEND_FILE")"

    if [[ "$current_state" != "active" ]] &&
        { [[ ! -f "$BACKEND_FILE" ]] || { [[ "$backend" != "chains" ]] && [[ "$backend" != "nftables" ]]; }; }; then
        log "Tor routing is not marked active; leaving firewall rules unchanged."
        return 0
    fi

    if [[ "$backend" == "nftables" ]]; then
        if ! remove_nftables_rules; then
            die "Could not remove torsystem nftables table; state was retained for recovery."
        fi
    elif [[ "$backend" == "chains" ]]; then
        if ! remove_iptables_rules || ! restore_ipv6; then
            die "Could not remove all torsystem firewall rules; state was retained for recovery."
        fi
    else
        warn "Legacy firewall setup detected; restoring its saved firewall snapshots."
        if [[ ! -f "$IPTABLES_SAVE_PATH" ]]; then
            die "Legacy IPv4 firewall backup is missing; refusing to flush firewall rules."
        fi
        if command -v ip6tables-restore >/dev/null 2>&1 &&
            [[ ! -f "$IP6TABLES_SAVE_PATH" ]]; then
            die "Legacy IPv6 firewall backup is missing; refusing to mark routing inactive."
        fi
        # NB: do not put '< file' on the spinner_run call. spinner_run runs
        # the command in the background, and non-interactive bash gives
        # background jobs /dev/null on stdin, so the restore would silently
        # read nothing. Redirect inside the wrapper instead.
        spinner_run "Restoring previous IPv4 firewall rules" -- \
            bash -c 'iptables-restore < "$1"' _ "$IPTABLES_SAVE_PATH"
        if command -v ip6tables-restore >/dev/null 2>&1; then
            spinner_run "Restoring previous IPv6 firewall rules" -- \
                bash -c 'ip6tables-restore < "$1"' _ "$IP6TABLES_SAVE_PATH"
        fi
    fi

    # If the boot kill switch had to disable IPv6 because ip6tables was
    # unusable, restore only the sysctls torsystem changed.
    reenable_ipv6_if_disabled

    echo "inactive" > "$STATE_FILE"
    rm -f "$BACKEND_FILE"
    echo ""
    ok "${C_BOLD}Back to normal networking.${C_RESET}"
}

# ---------- Uninstall ----------
# _strip_torsystem_torrc <source> <destination> — write a copy of the torrc
# without the blocks and directives that 'install' and 'exit-node' added.
# Blocks that are missing their end marker are kept intact, so a damaged file
# is never silently truncated.
_strip_torsystem_torrc() {
    local src="$1" dst="$2"
    awk '
        {
            raw[NR] = $0
            line[NR] = $0
            sub(/\r$/, "", line[NR])
        }
        END {
            i = 1
            while (i <= NR) {
                if (line[i] == "## torsystem-control-managed") {
                    j = i + 1
                    while (j <= NR && line[j] != "## torsystem-control-managed-end") j++
                    if (j <= NR) { i = j + 1; continue }
                }
                if (line[i] == "# torsystem-exit-node-begin") {
                    j = i + 1
                    while (j <= NR && line[j] != "# torsystem-exit-node-end") j++
                    if (j <= NR) { i = j + 1; continue }
                }
                # The managed block is written as the marker plus five lines in
                # this exact order. Match the directive names rather than their
                # values, so ports/networks changed later (or CRLF endings) are
                # still recognised and removed.
                if (line[i] ~ /^## torsystem-managed/ &&
                    line[i + 1] ~ /^VirtualAddrNetwork[[:blank:]]/ &&
                    line[i + 2] ~ /^AutomapHostsOnResolve[[:blank:]]/ &&
                    line[i + 3] ~ /^TransPort[[:blank:]]/ &&
                    line[i + 4] ~ /^DNSPort[[:blank:]]/ &&
                    line[i + 5] ~ /^SocksPort[[:blank:]]/) {
                    i += 6
                    continue
                }
                print raw[i]
                i++
            }
        }
    ' "$src" > "$dst"
}

# cmd_uninstall — remove torsystem's configuration, firewall leftovers, state,
# installed copy and boot service. Packages are deliberately left installed.
# Refuses to run while routing is active.
cmd_uninstall() {
    require_root
    print_banner

    local assume_yes=0 uninstall_ok=1
    case "${1:-}" in
        --yes|-y) assume_yes=1 ;;
        "") ;;
        *) die "Usage: sudo $0 uninstall [--yes]" ;;
    esac

    # Only allow uninstall after 'stop'; an active kill switch means the user
    # has not restored normal networking yet.
    local current_state=""
    [[ -f "$STATE_FILE" ]] && current_state="$(<"$STATE_FILE")"
    current_state="${current_state//[[:space:]]/}"
    if is_active || [[ "$current_state" == "active" || "$current_state" == "starting" ]]; then
        die "Tor routing is still active. Run 'sudo $0 stop' first, then run 'uninstall' again."
    fi

    if (( ! assume_yes )); then
        echo ""
        warn "This will remove torsystem's configuration:"
        echo "    - torrc entries added by torsystem (TransPort/DNSPort, ControlPort, exit node)"
        echo "    - the kill-switch systemd unit and the /usr/local/sbin/torsystem.sh copy"
        echo "    - torsystem state, firewall snapshots and the original torrc backup"
        echo ""
        log "Installed packages (tor, nftables, iptables, ...) will NOT be removed."
        echo ""
        local answer=""
        if ! read -r -p "  Continue? [y/N] " answer; then
            echo ""
            log "Uninstall cancelled."
            return 0
        fi
        case "$answer" in
            y|Y|yes|YES) ;;
            *)
                log "Uninstall cancelled."
                return 0
                ;;
        esac
    fi

    echo ""
    log "Removing torsystem configuration..."

    # Stop and remove the boot kill-switch unit first, so it cannot re-apply
    # rules while we tear the firewall down.
    if command -v systemctl >/dev/null 2>&1; then
        systemctl stop torsystem-killswitch.service >/dev/null 2>&1 || true
        systemctl disable torsystem-killswitch.service >/dev/null 2>&1 || true
    fi
    rm -f -- "$KILLSWITCH_SERVICE_PATH" "$KILLSWITCH_SCRIPT_PATH"
    if command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    ok "Removed the kill-switch service and installed script copy."

    # Remove any firewall leftovers (normally already gone after 'stop', but
    # this also recovers systems whose state files were lost).
    if command -v nft >/dev/null 2>&1; then
        remove_nftables_rules || warn "Could not remove the torsystem nftables table."
    fi
    if command -v iptables >/dev/null 2>&1; then
        remove_iptables_rules || warn "Could not remove all torsystem iptables rules."
    fi
    if command -v ip6tables >/dev/null 2>&1 || [[ -f "$IPV6_DISABLED_MARKER" ]]; then
        restore_ipv6 || warn "Could not remove all torsystem IPv6 rules."
    fi
    reenable_ipv6_if_disabled
    ok "Removed torsystem firewall rules and restored IPv6 settings."

    # Restore torrc by removing only torsystem's blocks; edits made by the user
    # after installation are preserved.
    if [[ -f "$TORRC_PATH" ]]; then
        local tmp
        tmp="$(mktemp)" || die "Could not create a temporary file for the torrc restore."
        _strip_torsystem_torrc "$TORRC_PATH" "$tmp"
        while [[ -s "$tmp" ]] && [[ -z "$(tail -n 1 "$tmp")" ]]; do
            sed -i '$d' "$tmp"
        done
        if [[ -f "$TORRC_BACKUP" ]] && ! cmp -s "$tmp" "$TORRC_BACKUP"; then
            warn "torrc has other edits; removed only torsystem's entries (your edits were kept)."
        fi
        if ! cat "$tmp" > "$TORRC_PATH"; then
            rm -f "$tmp"
            die "Could not write the restored torrc."
        fi
        rm -f "$tmp"
        rm -f -- "$TORRC_BACKUP"
        local leftovers=""
        leftovers="$(grep -nE '^## torsystem-managed|^## torsystem-control-managed|^# torsystem-exit-node-begin' "$TORRC_PATH" || true)"
        if [[ -n "$leftovers" ]]; then
            warn "Some torsystem entries in torrc could not be removed automatically:"
            local entry
            while IFS= read -r entry; do
                echo "      $entry"
            done <<<"$leftovers"
            warn "Remove them manually from $TORRC_PATH, or re-run 'install' and then 'uninstall'."
            uninstall_ok=0
        fi
        ok "Removed torsystem entries from ${C_DIM}$TORRC_PATH${C_RESET}."
    else
        warn "torrc not found; skipping torrc cleanup."
    fi

    # Restore Tor's boot enablement when the pre-install state was recorded.
    if command -v systemctl >/dev/null 2>&1; then
        if [[ -f "$TOR_WAS_ENABLED_MARKER" ]]; then
            local tor_was
            tor_was="$(tr -d '[:space:]' < "$TOR_WAS_ENABLED_MARKER")"
            if [[ "$tor_was" == "disabled" ]]; then
                systemctl disable tor >/dev/null 2>&1 || true
                ok "Restored Tor's boot enablement (it was disabled before torsystem enabled it)."
            else
                ok "Left Tor enabled at boot (it was already enabled)."
            fi
        else
            warn "Tor's prior boot-enablement state was not recorded; leaving enablement unchanged."
        fi

        if systemctl is-active --quiet tor; then
            spinner_run "Restarting Tor with the restored configuration" -- systemctl restart tor ||
                warn "Could not restart Tor; restart it manually to apply the restored torrc."
        fi
    fi

    # Remove state, snapshots and markers last: reenable_ipv6_if_disabled()
    # above still needs the IPv6 marker.
    rm -rf -- "$STATE_DIR"
    ok "Removed torsystem state and firewall snapshots (${C_DIM}$STATE_DIR${C_RESET})."

    echo ""
    if (( uninstall_ok )); then
        ok "${C_BOLD}${C_GREEN}torsystem has been uninstalled.${C_RESET} Installed packages were left in place."
        echo ""
        return 0
    fi
    err "torsystem was only partially uninstalled; review the warnings above."
    echo ""
    return 1
}

# ---------- Restart / new identity ----------
cmd_restart() {
    require_root
    require_cmds python3
    print_banner
    if ! is_active; then
        die "Not currently active. Run '${C_CYAN}start${C_RESET}' first."
    fi

    if ! python3 - "$TOR_CONTROL_PORT" <<'PY'
import re
import socket
import sys

port = int(sys.argv[1])

with socket.create_connection(("127.0.0.1", port), timeout=5) as control:
    control.settimeout(5)
    reader = control.makefile("r", encoding="utf-8", newline="\r\n")

    def command(text):
        control.sendall((text + "\r\n").encode("ascii"))
        lines = []
        while True:
            line = reader.readline()
            if not line:
                raise RuntimeError("Tor closed the control connection")
            lines.append(line)
            if line.startswith("250 "):
                return "".join(lines)
            if not line.startswith("250-"):
                raise RuntimeError("Tor control command failed: " + "".join(lines).strip())

    protocol = command("PROTOCOLINFO 1")
    match = re.search(r'COOKIEFILE="((?:\\.|[^"])*)"', protocol)
    if not match:
        raise RuntimeError("Tor did not provide a cookie file for authentication")
    cookie_path = match.group(1).replace(r"\"", '"').replace(r"\\", "\\")
    with open(cookie_path, "rb") as cookie_file:
        cookie = cookie_file.read()
    if len(cookie) != 32:
        raise RuntimeError("Tor control authentication cookie has an unexpected length")
    command("AUTHENTICATE " + cookie.hex())
    command("SIGNAL NEWNYM")
    command("QUIT")
PY
    then
        die "Could not authenticate to Tor's control port or request a new identity."
    fi

    echo ""
    ok "${C_BOLD}Tor accepted the NEWNYM request.${C_RESET} Existing connections may continue on their current circuits."
    echo ""
    cmd_status --no-banner
}

# ---------- Status ----------
cmd_status() {
    [[ "${1:-}" == "--no-banner" ]] || print_banner

    # is_active verifies the firewall with 'nft list table' or 'iptables -C', which needs root.
    # Without it we can still read the state file, but we must say that the
    # firewall check was skipped instead of falsely reporting INACTIVE.
    local state="" backend=""
    [[ -f "$STATE_FILE" ]] && state="$(cat "$STATE_FILE")"
    [[ -f "$BACKEND_FILE" ]] && backend="$(cat "$BACKEND_FILE")"
    if [[ $EUID -eq 0 ]]; then
        if is_active; then
            echo -e "  Status: ${C_GREEN}${C_BOLD}ACTIVE${C_RESET} (${backend:-unknown}) ✅"
        elif is_fail_closed; then
            echo -e "  Status: ${C_YELLOW}${C_BOLD}FAIL-CLOSED${C_RESET} (${backend:-unknown}) ⚠"
            echo -e "  ${C_DIM}Tor routing is incomplete; traffic is blocked. Run 'start' to repair or 'stop' to restore normal networking.${C_RESET}"
        else
            echo -e "  Status: ${C_GRAY}${C_BOLD}INACTIVE${C_RESET} ⭕"
        fi
    elif [[ "$state" == "active" ]]; then
        echo -e "  Status: ${C_YELLOW}${C_BOLD}ACTIVE${C_RESET} (${backend:-unknown}, unverified — run with sudo to confirm firewall rules) ✅"
    else
        echo -e "  Status: ${C_GRAY}${C_BOLD}INACTIVE${C_RESET} ⭕"
    fi
    if [[ -f "$KILLSWITCH_SERVICE_PATH" ]] &&
        systemctl is-enabled --quiet torsystem-killswitch.service 2>/dev/null; then
        echo -e "  Boot kill switch: ${C_GREEN}enabled${C_RESET}"
    else
        echo -e "  Boot kill switch: ${C_YELLOW}not installed/enabled${C_RESET} (run install)"
    fi

    if command -v curl >/dev/null 2>&1; then
        local ip_info exit_ip
        if ip_info=$(_tor_check_fetch); then
            exit_ip=$(echo "$ip_info" | grep -oE '"IP":"[^"]+"' | cut -d'"' -f4 || true)
            if [[ -n "$exit_ip" ]]; then
                echo -e "  Exit IP: ${C_BOLD}${exit_ip}${C_RESET}"
            fi
            echo -e "  ${C_DIM}$ip_info${C_RESET}"
        else
            _tor_check_diagnose "$?"
        fi
    fi
}

# _tor_check_fetch — try check.torproject.org, then a fallback endpoint.
# Prints the JSON response on success; returns curl's exit code on failure.
_tor_check_fetch() {
    local resp curl_status
    if resp=$(curl -fsS --max-time 20 --retry 2 --retry-delay 2 \
        https://check.torproject.org/api/ip 2>/dev/null); then
        curl_status=0
    else
        curl_status=$?
    fi
    if [[ $curl_status -eq 0 && -n "$resp" ]]; then
        echo "$resp"
        return 0
    fi

    # Fallback: check.torproject.org itself may be blocked/filtered by some
    # ISPs/networks even when Tor routing works fine. Confirm at least that
    # traffic is going out somewhere, and note the fallback was used.
    local ip
    if ip=$(curl -fsS --max-time 20 --retry 2 --retry-delay 2 https://api.ipify.org 2>/dev/null) &&
        [[ -n "$ip" ]]; then
        echo "{\"IsTor\":\"unknown (check.torproject.org unreachable, used fallback)\",\"IP\":\"$ip\"}"
        return 0
    fi

    return "$curl_status"
}

# _tor_check_diagnose <curl-exit-code> — print a specific reason instead of
# a generic "could not reach" message.
_tor_check_diagnose() {
    local code="$1"
    case "$code" in
        6)  err "DNS resolution failed. If Tor just restarted, wait a few seconds and try again — otherwise DNS routing (DNSPort) may not be active." ;;
        7)  err "Connection refused. Is Tor actually running? Check: ${C_DIM}systemctl status tor${C_RESET}" ;;
        28) err "Connection timed out. check.torproject.org may be blocked/filtered on your network, or the Tor circuit is slow/still building." ;;
        35|60) err "TLS/certificate error while connecting." ;;
        *)  err "Could not reach check.torproject.org (curl exit code: $code)." ;;
    esac
    warn "This can also happen if check.torproject.org is blocked on your network."
    warn "Try again in a few seconds, or run: ${C_DIM}curl -v https://check.torproject.org/api/ip${C_RESET} manually to see more detail."
}

# ---------- Leak check ----------
cmd_check() {
    print_banner
    require_cmds curl
    log "Verifying traffic is routed through Tor..."
    local resp curl_status
    if resp=$(_tor_check_fetch); then
        curl_status=0
    else
        curl_status=$?
    fi
    local fw_diag="sudo iptables -t nat -L -n -v"
    local cur_backend=""
    [[ -f "$BACKEND_FILE" ]] && cur_backend="$(cat "$BACKEND_FILE")"
    if [[ "$cur_backend" == "nftables" ]]; then
        fw_diag="sudo nft list table inet $NFTABLES_TABLE"
    fi

    if [[ $curl_status -ne 0 || -z "$resp" ]]; then
        _tor_check_diagnose "$curl_status"
        echo ""
        warn "Further diagnostics:"
        echo -e "    ${C_DIM}journalctl -u tor -n 50${C_RESET}          (Tor bootstrap / errors)"
        echo -e "    ${C_DIM}ss -tlnp | grep -E '9040|5353'${C_RESET}   (TransPort / DNSPort listening?)"
        echo -e "    ${C_DIM}${fw_diag}${C_RESET}    (rules actually applied?)"
        return 1
    fi
    echo -e "  ${C_DIM}$resp${C_RESET}"
    if echo "$resp" | grep -q '"IsTor":true'; then
        ok "${C_GREEN}${C_BOLD}Confirmed:${C_RESET} traffic is exiting through Tor."
    elif echo "$resp" | grep -q '"IsTor":"unknown'; then
        warn "check.torproject.org was unreachable, so Tor exit status could not be confirmed directly."
        warn "A fallback IP lookup succeeded, meaning routing works, but this does NOT confirm it's via Tor."
        echo -e "    ${C_DIM}journalctl -u tor -n 50${C_RESET}          (Tor bootstrap / errors)"
        return 2
    else
        err "${C_RED}${C_BOLD}Warning:${C_RESET} traffic is NOT exiting through Tor — possible leak."
        echo ""
        warn "Diagnostics to check:"
        echo -e "    ${C_DIM}journalctl -u tor -n 50${C_RESET}          (Tor bootstrap / errors)"
        echo -e "    ${C_DIM}ss -tlnp | grep -E '9040|5353'${C_RESET}   (TransPort / DNSPort listening?)"
        echo -e "    ${C_DIM}${fw_diag}${C_RESET}    (rules actually applied?)"
        return 1
    fi
    return 0
}


# ---------- Exit node preference ----------
# set_torrc_exit_node <CC|""> — set or clear a preferred exit country.
# Passing an empty string clears the restriction (any exit node, default).
set_torrc_exit_node() {
    local code="${1:-}"
    require_root
    is_active ||
        die "Tor routing is stopped. Run 'start' first before changing the exit location."
    require_cmds tor

    if [[ -n "$code" && ! "$code" =~ ^[A-Z]{2}$ ]]; then
        die "Exit country must be a two-letter uppercase country code."
    fi

    sed -i '/^# torsystem-exit-node-begin$/,/^# torsystem-exit-node-end$/d' "$TORRC_PATH"

    if [[ -n "$code" ]]; then
        log "Setting preferred exit country to: ${C_BOLD}$code${C_RESET}"
        cat >> "$TORRC_PATH" <<EOF
# torsystem-exit-node-begin
ExitNodes {$code}
StrictNodes 1
# torsystem-exit-node-end
EOF
    else
        log "Clearing exit node preference (any country)."
    fi

    spinner_run "Restarting Tor to apply the change" -- systemctl restart tor
    wait_for_tor_bootstrap 180
    wait_for_ports_listening
    echo ""
    ok "${C_BOLD}Exit node preference updated.${C_RESET}"
    echo ""
    cmd_status --no-banner
}

cmd_exit_node() {
    if (( $# == 1 )) && [[ "$1" == "show" ]]; then
        cmd_exit_node_show
        return
    fi
    if (( $# != 1 )); then
        die "Usage: sudo $0 exit-node <CC|any|show> (e.g. 'exit-node DE', 'exit-node any', or 'exit-node show')."
    fi

    local country code=""
    country="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    if [[ "$country" != "any" ]]; then
        code="$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')"
        [[ "$code" =~ ^[A-Z]{2}$ ]] ||
            die "Exit country must be a two-letter country code (e.g. DE), or 'any' to clear the restriction."
    fi

    set_torrc_exit_node "$code"
}

cmd_exit_node_show() {
    [[ -r "$TORRC_PATH" ]] ||
        die "Cannot read Tor configuration at $TORRC_PATH. Run 'install' first."

    local code
    code="$(sed -n \
        '/^# torsystem-exit-node-begin$/,/^# torsystem-exit-node-end$/s/^ExitNodes {\([A-Z][A-Z]\)}$/\1/p' \
        "$TORRC_PATH" | head -n 1)"

    if [[ -z "$code" ]]; then
        echo "Selected exit location: Any country (default)"
        return 0
    fi

    local country
    case "$code" in
        DE) country="Germany" ;;
        NL) country="Netherlands" ;;
        US) country="United States" ;;
        GB) country="United Kingdom" ;;
        FR) country="France" ;;
        SE) country="Sweden" ;;
        CH) country="Switzerland" ;;
        *) country="country code $code" ;;
    esac
    echo "Selected exit location: $country ($code)"
}

# ---------- TUI (interactive menu) ----------
# Runs a cmd_* function in a subshell so an internal 'exit' (e.g. from die())
# only ends that subshell, not the whole TUI session; output is captured to
# a temp file and shown in a scrollable box.
_tui_run_and_show() {
    local backend="$1" title="$2"; shift 2
    local tmp
    tmp="$(mktemp)"

    local status=0
    if ( "$@" ) > "$tmp" 2>&1; then
        status=0
    else
        status=$?
    fi

    sed -ri 's/\x1B\[[0-9;]*[a-zA-Z]//g; s/\r//g' "$tmp" 2>/dev/null || true
    "$backend" --title "$title" --textbox "$tmp" 25 90 || true
    rm -f "$tmp"
    return $status
}

_tui_confirm() {
    local backend="$1" msg="$2"
    "$backend" --title "Confirm" --yesno "$msg" 10 60
}

_tui_about() {
    local backend="$1"
    while true; do
        local choice exitstatus
        if choice=$("$backend" --title "About torsystem" \
            --menu "Installed version: torsystem v${VERSION}" 12 60 2 \
            "check-update" "Check for update" \
            "back" "Back" \
            3>&1 1>&2 2>&3); then
            exitstatus=0
        else
            exitstatus=$?
        fi

        if [[ $exitstatus -ne 0 ]] || [[ "$choice" == "back" ]]; then
            break
        fi
        if [[ "$choice" == "check-update" ]]; then
            _tui_run_and_show "$backend" "Update check" cmd_update || true
        fi
    done
}

cmd_tui() {
    local backend=""
    if command -v whiptail >/dev/null 2>&1; then
        backend="whiptail"
    elif command -v dialog >/dev/null 2>&1; then
        backend="dialog"
    else
        die "Neither 'whiptail' nor 'dialog' is installed.
  Debian/Ubuntu: sudo apt install whiptail
  Arch:          sudo pacman -S dialog
  Fedora:        sudo dnf install dialog"
    fi

    require_root

    while true; do
        local choice exitstatus
        if choice=$("$backend" --title "torsystem — Tor Network Control" \
            --menu "Choose an action:" 23 72 11 \
            "1" "Install prerequisites"                 \
            "2" "Start routing through Tor"              \
            "3" "Stop routing (restore normal network)"   \
            "4" "Restart / get new Tor identity"            \
            "5" "Show status"                                \
            "6" "Run leak check"                              \
            "7" "Advanced settings"                            \
            "8" "About / version"                              \
            "9" "Uninstall torsystem (keep packages)"          \
            "10" "Exit" \
            3>&1 1>&2 2>&3); then
            exitstatus=0
        else
            exitstatus=$?
        fi

        if [[ $exitstatus -ne 0 ]]; then
            break
        fi

        case "$choice" in
            1) _tui_run_and_show "$backend" "Installing prerequisites..." cmd_install || true ;;
            2) _tui_run_and_show "$backend" "Starting Tor routing..." cmd_start || true ;;
            3)
                if _tui_confirm "$backend" "Stop Tor routing and restore normal networking?"; then
                    _tui_run_and_show "$backend" "Stopping..." cmd_stop || true
                fi
                ;;
            4) _tui_run_and_show "$backend" "Getting new Tor identity..." cmd_restart || true ;;
            5) _tui_run_and_show "$backend" "Status" cmd_status || true ;;
            6) _tui_run_and_show "$backend" "Leak check" cmd_check || true ;;
            7) cmd_tui_advanced "$backend" ;;
            8) _tui_about "$backend" || true ;;
            9)
                if _tui_confirm "$backend" "Uninstall torsystem and remove its configuration? Packages will NOT be removed, and Tor routing must be stopped first."; then
                    if _tui_run_and_show "$backend" "Uninstalling torsystem..." cmd_uninstall --yes; then
                        break
                    fi
                fi
                ;;
            10) break ;;
        esac
    done
    clear
}

# ---------- TUI: Advanced Settings submenu ----------
cmd_tui_advanced() {
    local backend="$1"
    while true; do
        local choice exitstatus
        if choice=$("$backend" --title "Advanced Settings" \
            --menu "Preferred exit node country:" 22 68 12 \
            "SHOW" "Show selected exit location" \
            "DE" "Germany"                     \
            "NL" "Netherlands"                  \
            "US" "United States"                 \
            "GB" "United Kingdom"                 \
            "FR" "France"                           \
            "SE" "Sweden"                             \
            "CH" "Switzerland"                         \
            "CUSTOM" "Enter a custom country code..."   \
            "ANY"    "Any country (clear preference)"    \
            "BACK"   "Back to main menu" \
            3>&1 1>&2 2>&3); then
            exitstatus=0
        else
            exitstatus=$?
        fi

        if [[ $exitstatus -ne 0 ]] || [[ "$choice" == "BACK" ]]; then
            break
        fi

        case "$choice" in
            SHOW)
                _tui_run_and_show "$backend" "Selected exit location" cmd_exit_node_show || true
                ;;
            ANY)
                _tui_run_and_show "$backend" "Clearing exit node preference..." set_torrc_exit_node "" || true
                ;;
            CUSTOM)
                local code custom_status
                if code=$("$backend" --title "Custom Exit Node" \
                    --inputbox "Enter a 2-letter country code (e.g. DE, NL, JP):" 10 60 \
                    3>&1 1>&2 2>&3); then
                    custom_status=0
                else
                    custom_status=$?
                fi
                if [[ $custom_status -eq 0 && -n "$code" ]]; then
                    code="$(printf '%s' "$code" | tr '[:lower:]' '[:upper:]')"
                    if [[ "$code" =~ ^[A-Z]{2}$ ]]; then
                        _tui_run_and_show "$backend" "Setting exit node to $code..." set_torrc_exit_node "$code" || true
                    else
                        "$backend" --title "Invalid input" --msgbox "Please enter exactly 2 letters (ISO country code), e.g. DE or JP." 9 60
                    fi
                fi
                ;;
            *)
                _tui_run_and_show "$backend" "Setting exit node to $choice..." set_torrc_exit_node "$choice" || true
                ;;
        esac
    done
}

# ---------- Usage ----------
cmd_about() {
    printf 'torsystem v%s\n' "$VERSION"
}

cmd_update() {
    require_cmds curl python3

    local release_json update_info latest tag_url result
    if ! release_json=$(curl -fsS --connect-timeout 5 --max-time 15 \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/amgpulse/torsystem/releases/latest"); then
        err "Could not check GitHub for the latest release. Check your internet connection and try again."
        return 1
    fi

    if ! update_info=$(printf '%s' "$release_json" | python3 -c '
import json
import re
import sys

try:
    release = json.load(sys.stdin)
except json.JSONDecodeError as error:
    print(f"Invalid release response from GitHub: {error}", file=sys.stderr)
    sys.exit(1)

tag = release.get("tag_name")
url = release.get("html_url")
if not isinstance(tag, str) or not isinstance(url, str):
    print("GitHub returned an invalid latest-release response.", file=sys.stderr)
    sys.exit(1)
match = re.fullmatch(r"v?([0-9]+)\.([0-9]+)\.([0-9]+)", tag)
if not match or not url.startswith(
    "https://github.com/amgpulse/torsystem/releases/tag/"
):
    print("GitHub returned an invalid latest-release response.", file=sys.stderr)
    sys.exit(1)

latest_version = tuple(map(int, match.groups()))
current = tuple(map(int, sys.argv[1].split(".")))
if latest_version > current:
    result = "available"
elif latest_version < current:
    result = "ahead"
else:
    result = "current"
print(f"{tag}\t{url}\t{result}")
' "$VERSION"); then
        err "Could not read the latest release information."
        return 1
    fi

    IFS=$'\t' read -r latest tag_url result <<< "$update_info"
    if [[ "$result" == "available" ]]; then
        warn "A newer release is available: torsystem $latest (you have v$VERSION)."
        printf '  Download: %s\n' "$tag_url"
    elif [[ "$result" == "ahead" ]]; then
        ok "torsystem v$VERSION is newer than the latest published release ($latest)."
    else
        ok "torsystem v$VERSION is up to date (latest: $latest)."
    fi
}

usage() {
    print_banner
    cat <<EOF
  ${C_BOLD}Usage:${C_RESET} sudo $0 <command>

  ${C_BOLD}Commands:${C_RESET}
    ${C_CYAN}install${C_RESET}     Install prerequisites and configure torrc
    ${C_CYAN}start${C_RESET}       Enable transparent routing through Tor
    ${C_CYAN}stop${C_RESET}        Restore normal networking
    ${C_CYAN}uninstall${C_RESET}   Remove torsystem configuration and boot service (keeps packages)
    ${C_CYAN}restart${C_RESET}     Request a new Tor identity
    ${C_CYAN}status${C_RESET}      Show current status and exit IP
    ${C_CYAN}check${C_RESET}       Verify traffic is really passing through Tor
    ${C_CYAN}exit-node${C_RESET}   Set preferred exit country (CC) or clear it with 'any'
    ${C_CYAN}exit-node show${C_RESET} Show the selected exit country
    ${C_CYAN}about${C_RESET}       Show torsystem version
    ${C_CYAN}update${C_RESET}      Check for a newer release (does not install it)
    ${C_CYAN}tui${C_RESET}         Launch an interactive menu (whiptail/dialog)

EOF
}

# ---------- Entry point ----------
main() {
    local cmd="${1:-}"
    case "$cmd" in
        install)  cmd_install ;;
        start)    cmd_start ;;
        boot-lock) cmd_boot_lock ;;
        stop)     cmd_stop ;;
        uninstall) shift; cmd_uninstall "$@" ;;
        restart)  cmd_restart ;;
        status)   cmd_status ;;
        check)    cmd_check ;;
        exit-node) shift; cmd_exit_node "$@" ;;
        about)    cmd_about ;;
        update)   cmd_update ;;
        tui)      cmd_tui ;;
        *)        usage; exit 1 ;;
    esac
}

main "$@"
