#!/usr/bin/env bash
# ods-remote.sh - `ods remote on|off|status|pair`: use the dashboard from a
# phone on the same Wi-Fi.
#
# Sourced by ods-cli (Linux) and installers/macos/ods-macos.sh; both call
# ods_remote_main "$@". The caller must set INSTALL_DIR and define
#   ods_remote_recreate_dashboard   recreate only the dashboard container
# using its own lifecycle path (so macOS keeps DOCKER_HOST and its compose
# flags). When the caller defines _remote_provider_request (ods-cli), the
# authenticated Dashboard API call goes through it; otherwise a local
# equivalent sends the key the same way, on stdin, never in argv.
#
# Network access is ODS's LAN mode: BIND_ADDRESS=0.0.0.0 publishes the
# dashboard's sign-in-required listener (DASHBOARD_REMOTE_PORT, default 3011).
# It is plain HTTP on the local network. Pair links are one-time, expire in
# 10 minutes and travel only in the URL fragment; this script never logs them
# and hands them to QR renderers on stdin, not on a command line.
#
# The API cannot see the host's network interfaces from its container, so
# `on` and `pair` record the detected LAN address as ODS_REMOTE_HOST in .env
# for the dashboard's "Pair a phone" button. A hostname the owner set there
# (e.g. ods-box.local) is kept; `--host` replaces it.

ODS_REMOTE_PATH="/remote"

_ods_remote_say() { printf '%s\n' "$*"; }
_ods_remote_warn() { printf 'Warning: %s\n' "$*" >&2; }
# Prints only; callers return their own status (callers may run under set -e).
_ods_remote_err() { printf 'Error: %s\n' "$*" >&2; }

ods_remote_usage() {
    cat <<'EOF'
Usage: ods remote <command> [--host HOST]

Use the ODS dashboard from a phone on the same Wi-Fi.

Commands:
  on       Turn on network access (BIND_ADDRESS=0.0.0.0), recreate the
           dashboard and show a QR code that signs a phone in
  pair     Show a new one-time QR code / link for another phone
  status   Show whether network access is on and the phone address
  off      Turn network access off (BIND_ADDRESS=127.0.0.1), recreate the
           dashboard and sign out every phone

Options:
  --host HOST   Address phones use for this machine (IPv4 or hostname, e.g.
                ods-box.local). Default: detected LAN address.

Network access is plain HTTP on your local network: use it only on Wi-Fi you
trust. For access from outside your home, use Tailscale (docs/TAILSCALE.md).
EOF
}

_ods_remote_env_file() { printf '%s/.env' "$INSTALL_DIR"; }

_ods_remote_env_get() {
    local key="$1" file value
    file="$(_ods_remote_env_file)"
    [[ -f "$file" ]] || { printf ''; return 0; }
    value="$(awk -v k="$key" 'index($0, k "=") == 1 { value = substr($0, length(k) + 2); found = 1 }
        END { if (found) print value }' "$file" 2>/dev/null | tr -d '\r')"
    case "$value" in
        \"*\") value="${value:1:${#value}-2}" ;;
        \'*\') value="${value:1:${#value}-2}" ;;
    esac
    printf '%s' "$value"
}

# Replace or append KEY=value in place. The file keeps its inode (the API
# container bind-mounts the install directory) and its permissions.
_ods_remote_env_set() {
    local key="$1" value="$2" file staged
    file="$(_ods_remote_env_file)"
    [[ -f "$file" && ! -L "$file" ]] || { _ods_remote_err "ODS settings not found at $file"; return 1; }
    staged="$(umask 077 && mktemp "${file}.remote.XXXXXX")" || return 1
    if ! awk -v k="$key" -v v="$value" '
        index($0, k "=") == 1 { if (!done) print k "=" v; done = 1; next }
        { print }
        END { if (!done) print k "=" v }' "$file" > "$staged"; then
        rm -f "$staged"
        return 1
    fi
    if ! cat "$staged" > "$file"; then
        rm -f "$staged"
        _ods_remote_err "Could not update $file"
        return 1
    fi
    rm -f "$staged"
}

_ods_remote_bind_is_network() {
    case "${1:-127.0.0.1}" in
        127.*|::1|\[::1\]|localhost) return 1 ;;
        *) return 0 ;;
    esac
}

_ods_remote_port() {
    local port
    port="$(_ods_remote_env_get DASHBOARD_REMOTE_PORT)"
    [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( port > 0 && port < 65536 )) || port="3011"
    printf '%s' "$port"
}

_ods_remote_is_ipv4() {
    [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local octet
    for octet in "${BASH_REMATCH[@]:1}"; do
        (( 10#$octet <= 255 )) || return 1
    done
}

# An address a phone can open: IPv4 (not loopback/unspecified) or a DNS name.
_ods_remote_valid_host() {
    local host="$1"
    [[ -n "$host" && ${#host} -le 253 ]] || return 1
    case "$host" in
        127.*|0.0.0.0|localhost) return 1 ;;
    esac
    if [[ "$host" =~ ^[0-9.]+$ ]]; then
        _ods_remote_is_ipv4 "$host"
        return
    fi
    [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]
}

# Best-effort LAN address of this machine (the interface with the default route).
_ods_remote_detect_lan_ip() {
    local ip=""
    if [[ "$(uname -s 2>/dev/null)" == "Darwin" ]]; then
        local iface
        iface="$(route -n get default 2>/dev/null | awk '/interface:/ { print $2; exit }')"
        for iface in ${iface:+"$iface"} en0 en1; do
            ip="$(ipconfig getifaddr "$iface" 2>/dev/null || true)"
            [[ -n "$ip" ]] && break
        done
    else
        if command -v ip >/dev/null 2>&1; then
            ip="$(ip -4 route get 1.1.1.1 2>/dev/null \
                | awk '{ for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit } }')"
        fi
        if [[ -z "$ip" ]] && command -v hostname >/dev/null 2>&1; then
            ip="$(hostname -I 2>/dev/null | awk '{ print $1 }')"
        fi
    fi
    _ods_remote_valid_host "$ip" || return 1
    printf '%s' "$ip"
}

# The address phones use: --host, then an owner-set hostname in
# ODS_REMOTE_HOST, then a specific BIND_ADDRESS, then the detected LAN IP.
# Records the result in ODS_REMOTE_HOST when it came from --host or detection.
_ods_remote_resolve_host() {
    local requested="$1" bind recorded host=""
    bind="$(_ods_remote_env_get BIND_ADDRESS)"
    recorded="$(_ods_remote_env_get ODS_REMOTE_HOST)"
    if [[ -n "$requested" ]]; then
        _ods_remote_valid_host "$requested" || { _ods_remote_err "Not a usable address: $requested"; return 1; }
        host="$requested"
    elif [[ -n "$recorded" ]] && ! _ods_remote_is_ipv4 "$recorded" && _ods_remote_valid_host "$recorded"; then
        printf '%s' "$recorded"
        return 0
    elif [[ "$bind" != "0.0.0.0" && "$bind" != "::" ]] && _ods_remote_valid_host "$bind"; then
        printf '%s' "$bind"
        return 0
    elif ! host="$(_ods_remote_detect_lan_ip)"; then
        if _ods_remote_valid_host "$recorded"; then
            _ods_remote_warn "Could not detect this machine's network address; using the last one ($recorded)."
            printf '%s' "$recorded"
            return 0
        fi
        _ods_remote_err "Could not detect this machine's network address. Run: ods remote pair --host <this-machine-ip>"
        return 1
    fi
    if [[ "$host" != "$recorded" ]]; then
        _ods_remote_env_set ODS_REMOTE_HOST "$host" || return 1
    fi
    printf '%s' "$host"
}

_ods_remote_api_key() {
    local key
    key="$(_ods_remote_env_get DASHBOARD_API_KEY)"
    if [[ -z "$key" && -f "$INSTALL_DIR/data/dashboard-api-key.txt" ]]; then
        key="$(cat "$INSTALL_DIR/data/dashboard-api-key.txt" 2>/dev/null || true)"
    fi
    printf '%s' "$key" | tr -d '\r\n '
}

_ods_remote_api_base_url() {
    local base="${ODS_DASHBOARD_API_URL:-}" port
    [[ -n "$base" ]] || base="$(_ods_remote_env_get ODS_DASHBOARD_API_URL)"
    if [[ -z "$base" ]]; then
        port="$(_ods_remote_env_get DASHBOARD_API_PORT)"
        [[ "$port" =~ ^[0-9]+$ ]] || port="3002"
        base="http://127.0.0.1:${port}"
    fi
    printf '%s' "${base%/}"
}

# _ods_remote_api METHOD PATH RESPONSE_FILE [PAYLOAD_FILE] -> prints HTTP code
_ods_remote_api() {
    local method="$1" path="$2" response_file="$3" payload_file="${4:-}"
    if declare -F _remote_provider_request >/dev/null; then
        _remote_provider_request "$method" "$path" "$response_file" "$payload_file" 15
        return
    fi
    local key base
    key="$(_ods_remote_api_key)"
    [[ -n "$key" ]] || { _ods_remote_err "Dashboard API key is missing from .env or data/dashboard-api-key.txt"; return 1; }
    base="$(_ods_remote_api_base_url)"
    local -a body=()
    [[ -z "$payload_file" ]] || body=(--header 'Content-Type: application/json' --data-binary @"$payload_file")
    printf 'Authorization: Bearer %s\n' "$key" | \
        curl --silent --show-error --max-time 15 --output "$response_file" --write-out '%{http_code}' \
            --request "$method" --header @- ${body[@]+"${body[@]}"} "${base}${path}"
}

# Print a QR code for the URL on stdin: qrencode, else python3 qrcode, else nothing.
_ods_remote_print_qr() {
    local url="$1"
    if command -v qrencode >/dev/null 2>&1; then
        printf '%s' "$url" | qrencode -t ANSIUTF8 -m 2 && return 0
    fi
    if command -v python3 >/dev/null 2>&1 && python3 -c 'import qrcode' >/dev/null 2>&1; then
        printf '%s' "$url" | python3 -c '
import sys, qrcode
code = qrcode.QRCode(border=2)
code.add_data(sys.stdin.read())
code.print_ascii(out=sys.stdout, invert=True)
' && return 0
    fi
    return 1
}

ods_remote_pair() {
    local requested_host="$1" bind host port tmp http_code token url
    bind="$(_ods_remote_env_get BIND_ADDRESS)"
    _ods_remote_bind_is_network "$bind" || {
        _ods_remote_err "Network access is off. Turn it on first: ods remote on"
        return 1
    }
    host="$(_ods_remote_resolve_host "$requested_host")" || return 1
    port="$(_ods_remote_port)"

    command -v curl >/dev/null 2>&1 || { _ods_remote_err "curl is required for ods remote pair"; return 1; }
    tmp="$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/ods-remote.XXXXXX")" || return 1
    printf '{"purpose":"pair"}' > "$tmp/payload.json"
    if ! http_code="$(_ods_remote_api POST /api/auth/dashboard-session/link "$tmp/response.json" "$tmp/payload.json")"; then
        rm -rf "$tmp"
        _ods_remote_err "The Dashboard API is not reachable. Check that ODS is running: ods status"
        return 1
    fi
    if [[ "$http_code" != "200" ]]; then
        rm -rf "$tmp"
        _ods_remote_err "The Dashboard API refused the pair link request (HTTP $http_code)."
        return 1
    fi
    token="$(sed -n 's/.*"token"[[:space:]]*:[[:space:]]*"\([A-Za-z0-9_-]*\)".*/\1/p' "$tmp/response.json" | head -n 1)"
    rm -rf "$tmp"
    [[ "$token" =~ ^[A-Za-z0-9_-]{16,128}$ ]] || {
        _ods_remote_err "The Dashboard API returned an unexpected pair token."
        return 1
    }
    url="http://${host}:${port}${ODS_REMOTE_PATH}#ods-login=${token}"

    _ods_remote_say ""
    _ods_remote_say "Scan with your phone's camera (same Wi-Fi as this machine):"
    _ods_remote_say ""
    if ! _ods_remote_print_qr "$url"; then
        _ods_remote_say "  (Install qrencode to show a QR code here.)"
    fi
    _ods_remote_say ""
    _ods_remote_say "  $url"
    _ods_remote_say ""
    _ods_remote_say "This QR code signs a device in to ODS. It works once and expires in 10 minutes."
    _ods_remote_say "Do not share it. Sign every phone out with: ods remote off (or Settings > Phone remote)."
}

ods_remote_status() {
    local bind host port
    bind="$(_ods_remote_env_get BIND_ADDRESS)"
    port="$(_ods_remote_port)"
    if ! _ods_remote_bind_is_network "$bind"; then
        _ods_remote_say "Network access: off (BIND_ADDRESS=${bind:-127.0.0.1})"
        _ods_remote_say "Turn it on to use ODS from a phone on this Wi-Fi: ods remote on"
        return 0
    fi
    _ods_remote_say "Network access: on (BIND_ADDRESS=${bind})"
    host="$(_ods_remote_env_get ODS_REMOTE_HOST)"
    _ods_remote_valid_host "$host" || {
        if [[ "$bind" != "0.0.0.0" ]] && _ods_remote_valid_host "$bind"; then host="$bind"
        else host="$(_ods_remote_detect_lan_ip || true)"; fi
    }
    if [[ -n "$host" ]]; then
        _ods_remote_say "Phone address: http://${host}:${port}/"
    else
        _ods_remote_say "Phone address: http://<this-machine-ip>:${port}/"
    fi
    _ods_remote_say "Pair a phone: ods remote pair    Sign out all phones: ods remote off"
}

ods_remote_on() {
    local requested_host="$1" bind
    bind="$(_ods_remote_env_get BIND_ADDRESS)"
    if _ods_remote_bind_is_network "$bind"; then
        _ods_remote_say "Network access is already on (BIND_ADDRESS=${bind})."
    else
        _ods_remote_env_set BIND_ADDRESS 0.0.0.0 || return 1
        _ods_remote_say "Network access on: set BIND_ADDRESS=0.0.0.0. Recreating the dashboard..."
        ods_remote_recreate_dashboard || {
            _ods_remote_err "Could not recreate the dashboard. Run: ods restart dashboard"
            return 1
        }
        _ods_remote_say "The dashboard now also listens on port $(_ods_remote_port) of this machine (sign-in required)."
        _ods_remote_say "Services that follow BIND_ADDRESS (such as Open WebUI) join the network at their next restart."
        _ods_remote_say "Network access is plain HTTP: use it only on Wi-Fi you trust. Outside your home, use Tailscale."
    fi
    ods_remote_pair "$requested_host"
}

ods_remote_off() {
    local bind tmp http_code
    bind="$(_ods_remote_env_get BIND_ADDRESS)"
    if _ods_remote_bind_is_network "$bind"; then
        _ods_remote_env_set BIND_ADDRESS 127.0.0.1 || return 1
        _ods_remote_say "Network access off: set BIND_ADDRESS=127.0.0.1. Recreating the dashboard..."
        ods_remote_recreate_dashboard || {
            _ods_remote_err "Could not recreate the dashboard. Run: ods restart dashboard"
            return 1
        }
        _ods_remote_say "Other services that follow BIND_ADDRESS return to this machine only at their next restart: ods restart"
    else
        _ods_remote_say "Network access is already off."
    fi
    tmp="$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/ods-remote.XXXXXX")" || return 1
    http_code="$(_ods_remote_api POST /api/auth/dashboard-session/revoke-all "$tmp/response.json")" || http_code=""
    rm -rf "$tmp"
    if [[ "$http_code" == "200" ]]; then
        _ods_remote_say "Signed out every phone and other device. On this machine, http://localhost never asks."
        return 0
    fi
    _ods_remote_warn "Could not sign out paired devices (Dashboard API: ${http_code:+HTTP }${http_code:-not reachable}). Run 'ods remote off' again once ODS is running."
    return 1
}

ods_remote_main() {
    local action="${1:-}" host=""
    [[ $# -gt 0 ]] && shift
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --host)
                [[ $# -ge 2 && -n "$2" ]] || { _ods_remote_err "--host needs an address"; return 2; }
                host="$2"; shift 2 ;;
            --host=*) host="${1#--host=}"; shift ;;
            -h|--help) ods_remote_usage; return 0 ;;
            *) _ods_remote_err "Unknown argument: $1"; ods_remote_usage >&2; return 2 ;;
        esac
    done
    if [[ -n "$host" && "$action" != "on" && "$action" != "pair" ]]; then
        _ods_remote_err "--host applies to 'on' and 'pair'"
        return 2
    fi
    case "$action" in
        on|off|status|pair)
            if [[ -z "${INSTALL_DIR:-}" || ! -f "$INSTALL_DIR/.env" ]]; then
                _ods_remote_err "ODS settings (.env) not found in ${INSTALL_DIR:-the install directory}"
                return 1
            fi ;;
    esac
    case "$action" in
        on) ods_remote_on "$host" ;;
        off) ods_remote_off ;;
        status) ods_remote_status ;;
        pair) ods_remote_pair "$host" ;;
        ""|help|-h|--help) ods_remote_usage ;;
        *) _ods_remote_err "Unknown remote command: $action"; ods_remote_usage >&2; return 2 ;;
    esac
}
