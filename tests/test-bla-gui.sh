#!/usr/bin/env bash
# Tests for bla --gui: the publish address bla works out for the agent account
# matches the library's, the combinations bla refuses, and the background helper
# that opens the browser (against a fake web UI and a fake browser).
#
# Sources bin/bla for its functions (main is not run), so it needs no agent
# account, no sudo and no /run/nsls2. The helper test runs a copy of bin/bla
# with the account, port and browser constants changed, because they are
# readonly. Needs bash 4 or newer, python3 and curl.
# Run on any host:  tests/test-bla-gui.sh

# shellcheck disable=SC2016  # patterns are single quoted on purpose
set -uo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/bla-gui-test.XXXXXX")"
SERVER_PID=""
trap '[[ -z "${SERVER_PID}" ]] || kill "${SERVER_PID}" 2> /dev/null; rm -rf "${T}"' EXIT

PASS=0
FAIL=0
check() { # check DESCRIPTION CONDITION-COMMAND...
    local _desc="$1"
    shift
    if "$@"; then
        PASS=$((PASS + 1))
        printf 'ok    %s\n' "${_desc}"
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL  %s\n' "${_desc}"
    fi
}
contains() { grep -qF -- "$2" <<< "$1"; }
lacks() { ! grep -qF -- "$2" <<< "$1"; }
is() { [[ "$1" == "$2" ]]; }

# ── the address ─────────────────────────────────────────────────────────

# shellcheck source=../bin/bla
source "${ROOT}/bin/bla"
# shellcheck source=../lib/bwrap_sandbox_lib.sh
source "${ROOT}/lib/bwrap_sandbox_lib.sh"
set +o errexit

# net_publish_prefix asks id for the uid; the function answers with the one
# under test. Defined after the sourcing above, which needs the real id.
FAKE_UID=0
# shellcheck disable=SC2329  # called by net_publish_prefix
id() { echo "${FAKE_UID}"; }
for FAKE_UID in 0 1 500 1000 408777 65534 4294967294; do
    check "the address for uid ${FAKE_UID} is the library's" \
        is "$(publish_prefix "${FAKE_UID}")" "$(net_publish_prefix)"
done
unset -f id

# ── what is refused ─────────────────────────────────────────────────────

BLA="${ROOT}/bin/bla"
if [[ "$(id -u)" -ne 0 ]]; then
    check '--gui with another agent is refused' \
        contains "$("${BLA}" --gui claude 2>&1)" 'opencode2 only'
    check '--gui with --continue is refused' \
        contains "$("${BLA}" -g -c opencode2 2>&1)" 'cannot be combined with --continue'
    check '--gui without a desktop is refused' \
        contains "$(env -u DISPLAY "${BLA}" --gui 2>&1)" 'DISPLAY is not set'
fi
check 'the usage names both spellings' contains "$("${BLA}" --help)" '[-g | --gui]'

# ── the helper ──────────────────────────────────────────────────────────

# A copy with an account whose uid is known everywhere (root, so the address is
# that of uid 0), a port of its own and a browser that only records what it was
# given.
PORT=$((24800 + RANDOM % 100))
ADDR="$(publish_prefix 0).1"
printf '#!/bin/sh\necho "$@" > "%s/browser-args"\n' "${T}" > "${T}/browser"
chmod +x "${T}/browser"
sed -e "s|^readonly AGENT_ACCOUNT=.*|readonly AGENT_ACCOUNT=root|" \
    -e "s|^readonly GUI_PORT=.*|readonly GUI_PORT=${PORT}|" \
    -e "s|^readonly GUI_BROWSER=.*|readonly GUI_BROWSER=${T}/browser|" \
    "${ROOT}/bin/bla" > "${T}/bla-copy"

# A web UI that answers /api/pair with a code when the password is right.
cat > "${T}/server.py" << 'EOF'
import base64, http.server, sys

addr, port, password = sys.argv[1], int(sys.argv[2]), sys.argv[3]
want = "Basic " + base64.b64encode(f"opencode:{password}".encode()).decode()

class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        ok = self.path == "/api/pair" and self.headers.get("Authorization") == want
        self.send_response(200 if ok else 401)
        self.end_headers()
        self.wfile.write(b'{"code":"abc-123_X"}' if ok else b"")
    def log_message(self, *a):
        pass

http.server.HTTPServer((addr, port), H).serve_forever()
EOF

if python3 "${T}/server.py" "${ADDR}" "${PORT}" secret000000 2> "${T}/server.err" & then
    SERVER_PID=$!
fi
sleep 1
if kill -0 "${SERVER_PID}" 2> /dev/null; then
    HOME="${T}/home" bash -c 'source "$1"; set +o errexit; open_gui_when_ready secret000000 > /dev/null 2>&1 < /dev/null & sleep 4' _ "${T}/bla-copy"
    ARGS="$(cat "${T}/browser-args" 2> /dev/null)"
    check 'the browser opens on the one-time link' \
        contains "${ARGS}" "--app=http://${ADDR}:${PORT}/auth/connect/abc-123_X"
    check 'the browser gets a profile of its own' \
        contains "${ARGS}" "--user-data-dir=${T}/home/.config/bla/chrome"
    check 'the password is not on the browser command line' lacks "${ARGS}" secret000000
else
    printf 'skip  the helper: no server on %s:%s (%s)\n' "${ADDR}" "${PORT}" "$(head -c 200 "${T}/server.err")"
fi

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
