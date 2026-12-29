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
    check '--gui with --tui is refused' \
        contains "$("${BLA}" -g -t 2>&1)" '--gui and --tui cannot be combined'
    check '--stop with another option is refused' \
        contains "$("${BLA}" --stop -c 2>&1)" '--stop cannot be combined'
    check '--stop with an agent name is refused' \
        contains "$("${BLA}" --stop opencode2 2>&1)" '--stop cannot be combined'
    check 'a tiled command with --tui is refused' \
        contains "$("${BLA}" tiled-status --tui 2>&1)" 'takes no other arguments or options'
    check 'a tiled command with --stop is refused' \
        contains "$("${BLA}" tiled-status --stop 2>&1)" 'takes no other arguments or options'
fi
check 'the usage names both spellings' contains "$("${BLA}" --help)" '[-g | --gui | -t | --tui]'
check 'the usage names --stop' contains "$("${BLA}" --help)" '--stop'

# ── which display counts ────────────────────────────────────────────────

for D in :0 :1.0 :10; do
    check "DISPLAY=${D} is local" env DISPLAY="${D}" bash -c 'source "$1"; set +o errexit; local_display' _ "${BLA}"
done
for D in localhost:10.0 host.example:0 ""; do
    check "DISPLAY='${D}' is not local" \
        bash -c 'DISPLAY="$2"; source "$1"; set +o errexit; ! local_display' _ "${BLA}" "${D}"
done

# ── the helper ──────────────────────────────────────────────────────────

# A web UI on a port the system chooses, which it writes to a file. It answers
# /api/pair with a code when the password is right.
ADDR="$(publish_prefix 0).1"
cat > "${T}/server.py" << 'EOF'
import base64, http.server, sys

addr, portfile, password = sys.argv[1], sys.argv[2], sys.argv[3]
want = "Basic " + base64.b64encode(f"opencode:{password}".encode()).decode()

class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        ok = self.path == "/api/pair" and self.headers.get("Authorization") == want
        self.send_response(200 if ok else 401)
        self.end_headers()
        self.wfile.write(b'{"code":"abc-123_X"}' if ok else b"")
    def log_message(self, *a):
        pass

server = http.server.HTTPServer((addr, 0), H)
with open(portfile, "w") as f:
    f.write(str(server.server_port))
server.serve_forever()
EOF

python3 "${T}/server.py" "${ADDR}" "${T}/port" secret000000 2> "${T}/server.err" &
SERVER_PID=$!
PORT=""
for _ in {1..50}; do
    [[ -s "${T}/port" ]] && PORT="$(< "${T}/port")" && break
    sleep 0.1
done
check "the fake web UI starts on ${ADDR}" test -n "${PORT}"

if [[ -n "${PORT}" ]]; then
    # A copy with an account whose uid is known everywhere (root, so the
    # address is that of uid 0), the port of the fake web UI and a browser that
    # only records what it was given.
    printf '#!/bin/sh\necho "$@" > "%s/browser-args"\n' "${T}" > "${T}/browser"
    chmod +x "${T}/browser"
    sed -e "s|^readonly AGENT_ACCOUNT=.*|readonly AGENT_ACCOUNT=root|" \
        -e "s|^readonly GUI_PORT=.*|readonly GUI_PORT=${PORT}|" \
        -e "s|^readonly GUI_BROWSER=.*|readonly GUI_BROWSER=${T}/browser|" \
        "${ROOT}/bin/bla" > "${T}/bla-copy"
    HOME="${T}/home" bash -c 'source "$1"; set +o errexit; open_gui_when_ready secret000000 > /dev/null 2>&1 < /dev/null & sleep 4' _ "${T}/bla-copy"
    ARGS="$(cat "${T}/browser-args" 2> /dev/null)"
    check 'the browser opens on the one-time link' \
        contains "${ARGS}" "--app=http://${ADDR}:${PORT}/auth/connect/abc-123_X"
    check 'the browser gets a profile of its own' \
        contains "${ARGS}" "--user-data-dir=${T}/home/.config/bla/chrome"
    check 'the password is not on the browser command line' lacks "${ARGS}" secret000000
fi

# ── the default, as the caller ──────────────────────────────────────────

# A copy run as a caller (the agent account is a name nobody has), with the
# directory set-up steps and the browser helper replaced and a sudo that only
# records what it is asked to run. 75 is what the agent side answers when a web
# UI is already running.
if [[ "$(id -u)" -ne 0 ]]; then
    mkdir -p "${T}/cbin" "${T}/caller" "${T}/agent"
    printf '#!/bin/sh\necho "$*" >> "%s/sudo.log"\nexit "${FAKE_SUDO_RC:-0}"\n' "${T}" > "${T}/cbin/sudo"
    chmod +x "${T}/cbin/sudo"
    sed -e "s|^readonly AGENT_ACCOUNT=.*|readonly AGENT_ACCOUNT=bla-nobody|" \
        -e 's|^        ensure_agent_dir .*|        true|' \
        -e 's|^        check_profile_collection .*|        true|' \
        -e 's|^        share_profile_collection .*|        true|' \
        -e "s#^            open_gui_when_ready .*#            bash -c 'echo \$\$ > ${T}/helper.pid; exec sleep 3' \&#" \
        "${ROOT}/bin/bla" > "${T}/caller/bla"
    chmod +x "${T}/caller/bla"
    caller() { # caller DISPLAY ARGS... : what sudo was asked to run
        local d="$1"
        shift
        : > "${T}/sudo.log"
        PATH="${T}/cbin:${PATH}" DISPLAY="${d}" "${T}/caller/bla" "$@" 2>&1
        cat "${T}/sudo.log"
    }
    OUT="$(caller :0)"
    check 'a local display starts the web UI' contains "${OUT}" '--gui opencode2'
    check 'a local display with --tui starts the terminal' lacks "$(caller :0 --tui)" '--gui'
    check 'a forwarded display starts the terminal' lacks "$(caller localhost:10.0)" '--gui'
    check 'a forwarded display with --gui starts the web UI' contains "$(caller localhost:10.0 --gui)" '--gui opencode2'
    check 'no display starts the terminal' lacks "$(caller '')" '--gui'
    OUT="$(caller :0 --continue)"
    check '--continue on a local display starts the terminal' lacks "${OUT}" '--gui'
    check '--continue on a local display says why' contains "${OUT}" 'opens the terminal agent'
    check '--continue is passed on' contains "${OUT}" '--continue opencode2'
    check '--stop is passed on and nothing else' contains "$(caller :0 --stop)" "-u bla-nobody ${T}/caller/bla --stop"

    caller :0 > /dev/null
    sleep 0.5
    check 'the browser helper runs while the web UI starts' kill -0 "$(< "${T}/helper.pid")"
    FAKE_SUDO_RC=75 caller :0 > /dev/null
    sleep 0.5
    check 'the browser helper is closed when a web UI already runs' \
        bash -c '! kill -0 "$(< "$1")" 2> /dev/null' _ "${T}/helper.pid"
    check 'the exit code of the agent side is passed on' \
        is "$(
              PATH="${T}/cbin:${PATH}" DISPLAY=:0 FAKE_SUDO_RC=75 "${T}/caller/bla" > /dev/null 2>&1
                                                                                                      echo $?
        )"                                                                                                      75
    kill "$(< "${T}/helper.pid")" 2> /dev/null
fi

# ── a web UI that is already running, and --stop ────────────────────────

# The agent side, as the current user, with a session directory of its own. A
# session is a process group led by the pid in <base>/<caller>/gui.pid (what
# the real one writes through record_gui_session); ss answers for the port from
# a file: free, or held by a program that is not a session.
if [[ "$(id -u)" -ne 0 ]]; then
    mkdir -p "${T}/abin" "${T}/agent-base/bla-test-caller"
    cat > "${T}/abin/ss" << EOF
#!/bin/sh
case "\$(cat "${T}/ss.mode")" in
    other) echo "LISTEN 0 5 0.0.0.0:24709 0.0.0.0:*" ;;
    elsewhere) echo "LISTEN 0 5 127.9.9.9:24709 0.0.0.0:*" ;;
    dualstack) echo "LISTEN 0 5 *:24709 *:*" ;;
    v6only) echo "LISTEN 0 5 [::]:24709 [::]:*" ;;
esac
exit 0
EOF
    chmod +x "${T}/abin/ss"
    sed -e "s|^readonly AGENT_ACCOUNT=.*|readonly AGENT_ACCOUNT=$(id -un)|" \
        -e "s|^readonly AGENT_HOME_BASE=.*|readonly AGENT_HOME_BASE=${T}/agent-base|" \
        "${ROOT}/bin/bla" > "${T}/agent/bla"
    chmod +x "${T}/agent/bla"
    agent() { # agent ARGS... : the agent side, with the password on stdin
        local out rc
        out="$(echo secret000000 | PATH="${T}/abin:${PATH}" SUDO_USER=bla-test-caller "${T}/agent/bla" "$@" 2>&1)"
        rc=$?
        printf '%s\nexit=%s\n' "${out}" "${rc}"
    }
    PIDFILE="${T}/agent-base/bla-test-caller/gui.pid"
    # session: a group leader with a child in its group, like bwrap and its
    # helpers; its pid and start time in the pid file, as record_gui_session
    # writes them.
    start_session() { # start_session [IGNORE]: IGNORE gives a group that ignores INT
        rm -f "${T}/leader.pid" "${T}/child.pid"
        setsid bash -c '[[ -z "$3" ]] || trap "" INT; echo $$ > "$1"; sleep 60 & echo $! > "$2"; wait' _ "${T}/leader.pid" "${T}/child.pid" "${1:-}" &
        for _ in {1..50}; do
                             [[ -s "${T}/child.pid" ]] && break
                                                                 sleep 0.1
        done
        printf '%s %s\n' "$(< "${T}/leader.pid")" "$(proc_start "$(< "${T}/leader.pid")")" > "${PIDFILE}"
    }
    gone() { ! kill -0 "$(< "$1")" 2> /dev/null; }
    check 'a pid that is gone gives no output at all' is "$(bash -c 'source "$1"; set +o errexit; proc_start 99999999' _ "${ROOT}/bin/bla" 2>&1)" ''

    echo none > "${T}/ss.mode"
    rm -f "${PIDFILE}"
    check '--stop with nothing running says so' contains "$(agent --stop)" 'no web UI is running'
    check 'a start with nothing running is not refused' lacks "$(agent --gui | head -3)" 'already running'
    printf '%s %s\n' "$$" 1 > "${PIDFILE}"
    check 'a pid file whose start time does not match is ignored' contains "$(agent --stop)" 'no web UI is running'

    start_session
    OUT="$(agent --gui)"
    check 'a second web UI is refused' contains "${OUT}" 'the web UI is already running'
    check 'the refusal names the session' contains "${OUT}" "pid $(< "${T}/leader.pid"), started by bla-test-caller"
    check 'the refusal offers --tui and --stop' contains "${OUT}" '--stop'
    check 'the refusal exits 75' contains "${OUT}" 'exit=75'
    OUT="$(agent --stop)"
    check '--stop ends the session' contains "${OUT}" 'the web UI is stopped'
    check '--stop ends the leader' gone "${T}/leader.pid"
    check '--stop ends the rest of its group' gone "${T}/child.pid"

    start_session ignore
    OUT="$(agent --stop)"
    check '--stop goes on to TERM when INT is ignored' contains "${OUT}" 'the web UI is stopped'
    check '--stop with INT ignored ends the leader' gone "${T}/leader.pid"

    start_session
    echo "$(< "${T}/child.pid") $(proc_start "$(< "${T}/child.pid")")" > "${PIDFILE}"
    OUT="$(agent --stop)"
    check '--stop does not signal a group the recorded pid does not lead' contains "${OUT}" 'does not lead its process group'
    check '--stop left that group alone' bash -c 'kill -0 "$(< "$1")"' _ "${T}/leader.pid"
    kill -- "-$(< "${T}/leader.pid")" 2> /dev/null

    # Two starts at the same moment: the one that comes second, with the first's
    # record already written, is refused and leaves that record alone.
    start_session
    BEFORE="$(< "${PIDFILE}")"
    OUT="$(
           PATH="${T}/abin:${PATH}" bash -c 'source "$1"; set +o errexit; record_gui_session "$2"' _ "${T}/agent/bla" "${T}/agent-base/bla-test-caller" 2>&1
                                                                                                                                                              echo "exit=$?"
    )"
    check 'recording a session while one runs is refused' contains "${OUT}" 'exit=75'
    check 'a refused record leaves the running session record alone' is "$(< "${PIDFILE}")" "${BEFORE}"
    kill -- "-$(< "${T}/leader.pid")" 2> /dev/null
    OUT="$(PATH="${T}/abin:${PATH}" bash -c 'source "$1"; set +o errexit; record_gui_session "$2"; echo "exit=$?"' _ "${T}/agent/bla" "${T}/agent-base/bla-test-caller" 2>&1)"
    check 'recording a session with none running succeeds' contains "${OUT}" 'exit=0'
    check 'the record holds a pid and a start time' bash -c '[[ "$(< "$1")" =~ ^[0-9]+\ [0-9]+$ ]]' _ "${PIDFILE}"

    rm -f "${PIDFILE}"
    echo other > "${T}/ss.mode"
    check 'a port held by another program is refused' contains "$(agent --gui)" 'not a bla session'
    echo elsewhere > "${T}/ss.mode"
    check 'a listener on another loopback address is not in the way' lacks "$(agent --gui | head -3)" 'not a bla session'
    echo v6only > "${T}/ss.mode"
    check 'an IPv6-only listener is not in the way' lacks "$(agent --gui | head -3)" 'not a bla session'
    echo dualstack > "${T}/ss.mode"
    check 'a dual-stack listener is' contains "$(agent --gui)" 'not a bla session'
    echo other > "${T}/ss.mode"
    check '--stop does not touch a port held by another program' contains "$(agent --stop)" 'cannot be stopped from here'
fi

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
