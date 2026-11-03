#!/usr/bin/env bash
# `ods remote on|off|status|pair` (scripts/ods-remote.sh): argument handling,
# .env edits, the pair link request and its output. Stubs only: no Docker, no
# network. The shared helper is driven both directly and through ods-cli.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT

TOKEN="pairTOKEN_0123456789abcdefghijklmnopqrstu"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$*"; }
contains() { [[ "$1" == *"$2"* ]] || fail "expected '$2' in: $1"; }
lacks() { [[ "$1" != *"$2"* ]] || fail "did not expect '$2' in: $1"; }

# --- PATH stubs ---------------------------------------------------------------
stubs="$tmp/bin"
mkdir -p "$stubs"
cat > "$stubs/uname" <<'EOF'
#!/usr/bin/env bash
echo Linux
EOF
cat > "$stubs/ip" <<'EOF'
#!/usr/bin/env bash
[[ -n "${STUB_LAN_IP:-}" ]] || exit 1
echo "1.1.1.1 via 192.168.1.1 dev wlan0 src ${STUB_LAN_IP} uid 1000"
EOF
cat > "$stubs/hostname" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
# qrencode must receive the URL on stdin, never in its arguments.
cat > "$stubs/qrencode" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$STUB_LOG/qrencode.args"
cat > "$STUB_LOG/qrencode.stdin"
echo "[QR]"
EOF
# curl stub for ods-cli's _remote_provider_request: records the request and
# answers like the Dashboard API.
cat > "$stubs/curl" <<'EOF'
#!/usr/bin/env bash
out="" method="" data="" url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --output) out="$2"; shift 2 ;;
        --request) method="$2"; shift 2 ;;
        --data-binary) data="$2"; shift 2 ;;
        --header|--max-time|--write-out) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
header="$(cat)"
{ printf '%s %s\n' "$method" "${url#*://*/}"; [[ "$header" == "Authorization: Bearer unit-test-key" ]] && echo auth-ok
  [[ -n "$data" ]] && cat "${data#@}" && echo; } >> "$STUB_LOG/curl.log"
case "$url" in
    */api/auth/dashboard-session/link) printf '{"token":"%s","fragment":"#ods-login=%s","expiresIn":600,"purpose":"pair"}' "$STUB_TOKEN" "$STUB_TOKEN" > "$out" ;;
    */api/auth/dashboard-session/revoke-all) printf '{"revoked":true,"session":false}' > "$out" ;;
esac
printf '%s' "${STUB_HTTP:-200}"
EOF
chmod +x "$stubs"/*
export PATH="$stubs:$PATH" STUB_LOG="$tmp/log" STUB_TOKEN="$TOKEN" NO_COLOR=1
mkdir -p "$STUB_LOG"

new_install() {
    INSTALL_DIR="$tmp/install-$1"
    rm -rf "$INSTALL_DIR" "$STUB_LOG"
    mkdir -p "$INSTALL_DIR" "$STUB_LOG"
    printf 'services: {}\n' > "$INSTALL_DIR/docker-compose.base.yml"
    printf '%s' "$2" > "$INSTALL_DIR/.env"
    chmod 600 "$INSTALL_DIR/.env"
    export INSTALL_DIR
}
env_value() { awk -v k="$1" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { print v }' "$INSTALL_DIR/.env"; }

# --- Direct: the shared helper with stub hooks ------------------------------
# shellcheck source=../scripts/ods-remote.sh
source "$ROOT/scripts/ods-remote.sh"
ods_remote_recreate_dashboard() { echo recreate >> "$STUB_LOG/recreate"; }
_remote_provider_request() {
    local method="$1" path="$2" response="$3" payload="${4:-}"
    { echo "$method $path"; [[ -z "$payload" ]] || { cat "$payload"; echo; }; } >> "$STUB_LOG/api.log"
    case "$path" in
        /api/auth/dashboard-session/link) printf '{"token":"%s","expiresIn":600}' "$STUB_TOKEN" > "$response" ;;
        *) printf '{}' > "$response" ;;
    esac
    printf '%s' "${STUB_HTTP:-200}"
}
recreated() { [[ -f "$STUB_LOG/recreate" ]] && wc -l < "$STUB_LOG/recreate" | tr -d ' ' || echo 0; }

# on: flips BIND_ADDRESS, keeps other lines and the file mode, recreates once,
# records the LAN address, mints a pair link and prints URL + QR + warning.
new_install on $'# comment\nBIND_ADDRESS=127.0.0.1\nDASHBOARD_REMOTE_PORT=3111\nOTHER=x\n'
inode_before="$(ls -i "$INSTALL_DIR/.env" | awk '{print $1}')"
out="$(STUB_LAN_IP=192.168.1.50 ods_remote_main on 2>&1)"
[[ "$(env_value BIND_ADDRESS)" == "0.0.0.0" ]] || fail "on did not set BIND_ADDRESS"
[[ "$(env_value ODS_REMOTE_HOST)" == "192.168.1.50" ]] || fail "on did not record the LAN address"
[[ "$(env_value OTHER)" == "x" ]] || fail "on lost OTHER"
grep -q '^# comment$' "$INSTALL_DIR/.env" || fail "on lost a comment line"
[[ "$(grep -c '^BIND_ADDRESS=' "$INSTALL_DIR/.env")" == 1 ]] || fail "duplicate BIND_ADDRESS"
[[ "$(ls -i "$INSTALL_DIR/.env" | awk '{print $1}')" == "$inode_before" ]] || fail ".env inode changed"
[[ "$(stat -c %a "$INSTALL_DIR/.env" 2>/dev/null || stat -f %Lp "$INSTALL_DIR/.env")" == 600 ]] || fail ".env mode changed"
[[ "$(recreated)" == 1 ]] || fail "on must recreate the dashboard once"
contains "$(cat "$STUB_LOG/api.log")" $'POST /api/auth/dashboard-session/link\n{"purpose":"pair"}'
contains "$out" "http://192.168.1.50:3111/remote#ods-login=$TOKEN"
contains "$out" "[QR]"
contains "$out" "signs a device in"
contains "$out" "expires in 10 minutes"
contains "$out" "Wi-Fi you trust"
[[ "$(cat "$STUB_LOG/qrencode.stdin")" == "http://192.168.1.50:3111/remote#ods-login=$TOKEN" ]] || fail "QR content"
lacks "$(cat "$STUB_LOG/qrencode.args")" "$TOKEN"
lacks "$out" "?ods-login"
for leftover in "$INSTALL_DIR"/.env.remote.*; do [[ -e "$leftover" ]] && fail "staging file left behind"; done
pass "on sets BIND_ADDRESS, recreates the dashboard and prints a pair QR"

# on again: already on, no recreate, still pairs.
rm -f "$STUB_LOG/recreate"
out="$(STUB_LAN_IP=192.168.1.50 ods_remote_main on 2>&1)"
contains "$out" "already on"
[[ "$(recreated)" == 0 ]] || fail "second on must not recreate"
contains "$out" "#ods-login=$TOKEN"
pass "on is idempotent"

# pair: --host wins and is recorded; an owner hostname is kept afterwards.
out="$(ods_remote_main pair --host ods-box.local 2>&1)"
contains "$out" "http://ods-box.local:3111/remote#ods-login="
[[ "$(env_value ODS_REMOTE_HOST)" == "ods-box.local" ]] || fail "--host not recorded"
out="$(STUB_LAN_IP=192.168.1.77 ods_remote_main pair 2>&1)"
contains "$out" "http://ods-box.local:3111/"
# A recorded IP is refreshed from detection (DHCP may change it).
printf 'BIND_ADDRESS=0.0.0.0\nODS_REMOTE_HOST=192.168.1.50\n' > "$INSTALL_DIR/.env"
out="$(STUB_LAN_IP=192.168.1.77 ods_remote_main pair 2>&1)"
contains "$out" "http://192.168.1.77:3011/remote#"
[[ "$(env_value ODS_REMOTE_HOST)" == "192.168.1.77" ]] || fail "recorded IP not refreshed"
# Detection failing falls back to the last recorded address.
out="$(ods_remote_main pair 2>&1)"
contains "$out" "http://192.168.1.77:3011/remote#"
pass "pair resolves the phone address"

# pair refuses when off, on API refusal, and on a bad token, printing no link.
new_install off-pair $'BIND_ADDRESS=127.0.0.1\n'
if out="$(STUB_LAN_IP=192.168.1.50 ods_remote_main pair 2>&1)"; then fail "pair while off must fail"; fi
contains "$out" "ods remote on"
[[ ! -f "$STUB_LOG/api.log" ]] || fail "pair while off must not mint a link"
new_install refused $'BIND_ADDRESS=0.0.0.0\n'
if out="$(STUB_HTTP=403 STUB_LAN_IP=192.168.1.50 ods_remote_main pair 2>&1)"; then fail "refused pair must fail"; fi
contains "$out" "HTTP 403"
lacks "$out" "$TOKEN"
if out="$(STUB_TOKEN='bad token' STUB_LAN_IP=192.168.1.50 ods_remote_main pair 2>&1)"; then fail "bad token must fail"; fi
contains "$out" "unexpected pair token"
if out="$(ods_remote_main pair --host 'bad host' 2>&1)"; then fail "bad --host must fail"; fi
contains "$out" "Not a usable address"
if out="$(ods_remote_main pair --host 127.0.0.1 2>&1)"; then fail "loopback --host must fail"; fi
printf 'BIND_ADDRESS=0.0.0.0\n' > "$INSTALL_DIR/.env"
if out="$(ods_remote_main pair 2>&1)"; then fail "pair without any address must fail"; fi
contains "$out" "--host"
pass "pair failures print no link"

# status: off and on, never calls the API.
new_install status $'BIND_ADDRESS=127.0.0.1\n'
out="$(ods_remote_main status 2>&1)"
contains "$out" "Network access: off"
contains "$out" "ods remote on"
printf 'BIND_ADDRESS=0.0.0.0\nODS_REMOTE_HOST=192.168.1.9\nDASHBOARD_REMOTE_PORT=3011\n' > "$INSTALL_DIR/.env"
out="$(ods_remote_main status 2>&1)"
contains "$out" "Network access: on"
contains "$out" "http://192.168.1.9:3011/"
[[ ! -f "$STUB_LOG/api.log" ]] || fail "status must not call the API"
pass "status"

# off: back to loopback, recreate, revoke-all; already off still revokes.
new_install off $'BIND_ADDRESS=0.0.0.0\nODS_REMOTE_HOST=192.168.1.9\n'
out="$(ods_remote_main off 2>&1)"
[[ "$(env_value BIND_ADDRESS)" == "127.0.0.1" ]] || fail "off did not reset BIND_ADDRESS"
[[ "$(recreated)" == 1 ]] || fail "off must recreate the dashboard"
contains "$(cat "$STUB_LOG/api.log")" "POST /api/auth/dashboard-session/revoke-all"
contains "$out" "Signed out every phone"
rm -f "$STUB_LOG/recreate" "$STUB_LOG/api.log"
out="$(ods_remote_main off 2>&1)"
contains "$out" "already off"
[[ "$(recreated)" == 0 ]] || fail "off while off must not recreate"
contains "$(cat "$STUB_LOG/api.log")" "revoke-all"
if out="$(STUB_HTTP=000 ods_remote_main off 2>&1)"; then fail "failed revoke must fail"; fi
contains "$out" "Could not sign out"
pass "off resets BIND_ADDRESS, recreates and signs out all phones"

# Argument handling.
for args in "bogus" "status --host x" "on --host" "pair --wat"; do
    # shellcheck disable=SC2086
    if out="$(ods_remote_main $args 2>&1)"; then fail "'remote $args' must fail"; fi
done
out="$(ods_remote_main --help 2>&1)"; contains "$out" "Usage: ods remote"
out="$(ods_remote_main 2>&1)"; contains "$out" "Usage: ods remote"
rm -f "$INSTALL_DIR/.env"
if out="$(ods_remote_main status 2>&1)"; then fail "missing .env must fail"; fi
contains "$out" ".env"
pass "argument handling"

# --- Through ods-cli: dispatch, the real API helper (curl stub), completions ---
new_install cli $'DASHBOARD_API_KEY=unit-test-key\nBIND_ADDRESS=0.0.0.0\nODS_REMOTE_HOST=10.0.0.8\n'
out="$(bash "$ROOT/ods-cli" remote pair 2>&1)" || fail "ods-cli remote pair: $out"
contains "$out" "http://10.0.0.8:3011/remote#ods-login=$TOKEN"
log="$(cat "$STUB_LOG/curl.log")"
contains "$log" "POST api/auth/dashboard-session/link"
contains "$log" "auth-ok"
contains "$log" '{"purpose":"pair"}'
out="$(bash "$ROOT/ods-cli" remote status 2>&1)"
contains "$out" "Network access: on"
if out="$(bash "$ROOT/ods-cli" remote nope 2>&1)"; then fail "ods-cli remote nope must fail"; fi
contains "$out" "Unknown remote command"
contains "$(bash "$ROOT/ods-cli" help 2>&1)" "remote on"
pass "ods-cli dispatches ods remote"

# shellcheck disable=SC2034
_init_completion() { words=("${COMP_WORDS[@]}"); cword="$COMP_CWORD"; cur="${words[cword]}"; prev="${words[cword-1]}"; }
# shellcheck source=../completions/ods-cli.bash
source "$ROOT/completions/ods-cli.bash"
COMP_WORDS=(ods rem); COMP_CWORD=1; COMPREPLY=(); _ods_completion
[[ " ${COMPREPLY[*]} " == *" remote "* ]] || fail "completion: remote"
COMP_WORDS=(ods remote ""); COMP_CWORD=2; COMPREPLY=(); _ods_completion
[[ "${COMPREPLY[*]}" == "on off status pair" ]] || fail "completion: remote subcommands (${COMPREPLY[*]})"
pass "completions"

grep -q 'remote)     cmd_remote "\$@" ;;' "$ROOT/installers/macos/ods-macos.sh" || fail "macOS CLI does not dispatch remote"
grep -q 'scripts/ods-remote.sh' "$ROOT/installers/macos/ods-macos.sh" || fail "macOS CLI does not use the shared helper"
pass "macOS CLI uses the shared helper"
