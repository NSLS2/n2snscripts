#!/usr/bin/env bash
# Tests for the alternate-screen switch that keeps OpenTUI's capability
# queries off the shell's screen (see "OpenTUI capability probes" in
# lib/bwrap_sandbox_lib.sh): when opentui_altscreen_prepare asks for it, and
# that launch_sandbox sends the switch after its own messages and before the
# tool starts.
#
# Sources the library. A terminal is needed for some cases, so they run in a
# pseudo-terminal made with python3's pty module; no bwrap, no network, no
# agent account. Needs bash and python3.
# Run on any host:  tests/test-opentui-altscreen.sh

# shellcheck disable=SC2016  # patterns are single quoted on purpose
set -uo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="${ROOT}/lib/bwrap_sandbox_lib.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/opentui-altscreen-test.XXXXXX")"
trap 'rm -rf "${T}"' EXIT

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
is() { [[ "$1" == "$2" ]]; }

ALT_ON=$'\033[?1049h'

# on_tty SCRIPT [ARG...]: run SCRIPT with bash on a pseudo-terminal (stdin and
# stdout are the terminal); sets OUT to what it printed, without the carriage
# returns the terminal adds.
on_tty() {
    OUT="$(
           python3 - "$@" << 'PY'
import os, pty, sys

script, args = sys.argv[1], sys.argv[2:]
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", "-c", script, "bash"] + args)
chunks = []
while True:
    try:
        data = os.read(fd, 4096)
    except OSError:
        break
    if not data:
        break
    chunks.append(data)
os.waitpid(pid, 0)
sys.stdout.buffer.write(b"".join(chunks).replace(b"\r\n", b"\n"))
PY
    )"
}

# decide [ARG...]: what opentui_altscreen_prepare decides on a terminal.
# Variables the caller sets before it (BWRAP_OPENTUI_ALTSCREEN) are exported.
decide() {
    on_tty 'source "$1"; shift; opentui_altscreen_prepare "$@"; echo "[${OPENTUI_ALTSCREEN}]"' "${LIB}" "$@"
    sed -n 's/^\[\(.\)\]$/\1/p' <<< "${OUT}"
}

# ── when the switch is made ─────────────────────────────────────────────

check 'no arguments: the TUI starts, so switch' is "$(decide)" 1
check 'flags with values: still the TUI' is "$(decide -s ses_abc --model x/y)" 1
check 'a subcommand keeps the main screen' is "$(decide run 'say hi')" 0
check 'a bare word (a project directory) keeps the main screen' is "$(decide /srv/proj)" 0
check '--help prints text' is "$(decide --help)" 0
check '-h prints text' is "$(decide -h)" 0
check '--version prints text' is "$(decide --version)" 0
check 'a flag that starts with h or v is still the TUI' is "$(decide --hostname x)" 1
check 'BWRAP_OPENTUI_ALTSCREEN=0 turns it off' is "$(BWRAP_OPENTUI_ALTSCREEN=0 decide)" 0
check 'BWRAP_OPENTUI_ALTSCREEN=1 leaves it on' is "$(BWRAP_OPENTUI_ALTSCREEN=1 decide)" 1

# stdout is not a terminal
NOTTY="$(bash -c 'source "$1"; opentui_altscreen_prepare; echo "${OPENTUI_ALTSCREEN}"' _ "${LIB}" < /dev/null)"
check 'stdin and stdout not a terminal: no switch' is "${NOTTY}" 0
NOTTY_OUT="$(
             on_tty 'source "$1"; opentui_altscreen_prepare > /dev/null; echo "[${OPENTUI_ALTSCREEN}]"' "${LIB}"
                                                                                                                  sed -n 's/^\[\(.\)\]$/\1/p' <<< "${OUT}"
)"
check 'stdout piped: no switch' is "${NOTTY_OUT}" 0

# ── what launch_sandbox does ────────────────────────────────────────────
# Everything launch_sandbox calls before its exec is replaced, and the
# program it execs is a script that prints a marker, so the order of the
# output shows where the switch is.

cat > "${T}/launch.sh" << 'EOF'
source "$1"
verify_n2c_state_not_exposed() { :; }
_net_require_configured() { :; }
_net_print_report() { echo "net report"; }
_net_log_start() { :; }
_net_hold_start() { :; }
_bwrap_fd_data_numbers() { :; }
FAKE_BWRAP="$2"
resolve_bwrap_bin() { echo "${FAKE_BWRAP}"; }
resolve_env_bin() { echo /usr/bin/env; }
resolve_bash_bin() { echo "$(command -v bash)"; }
_NET_BACKEND=none
_NET_LOG_FIFO=""
BWRAP_ARGS=()
_TOOL_CMD=(tool)
[[ "$3" != on ]] || OPENTUI_ALTSCREEN=1
launch_sandbox
EOF
printf '#!/bin/sh\necho "tool started"\n' > "${T}/fake-bwrap"
chmod +x "${T}/fake-bwrap"

on_tty 'bash "$@"' "${T}/launch.sh" "${LIB}" "${T}/fake-bwrap" on
WITH="${OUT}"
on_tty 'bash "$@"' "${T}/launch.sh" "${LIB}" "${T}/fake-bwrap" off
WITHOUT="${OUT}"

check 'launch_sandbox ran the stub tool (test fixture works)' grep -qF 'tool started' <<< "${WITH}"
check 'the switch is sent when asked for' grep -qF "${ALT_ON}" <<< "${WITH}"
check 'the switch is not sent otherwise' bash -c '! grep -qF "$1" <<< "$2"' _ "${ALT_ON}" "${WITHOUT}"
in_order() { [[ "$1" == *"$2"*"$3"*"$4"* ]]; }
check 'the switch comes after launch_sandbox'"'"'s own messages and before the tool' \
    in_order "${WITH}" 'net report' "${ALT_ON}" 'tool started'

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
