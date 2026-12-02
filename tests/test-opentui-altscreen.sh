#!/usr/bin/env bash
# Tests for the alternate-screen switch that keeps OpenTUI's capability
# queries off the shell's screen (see "OpenTUI capability probes" in
# lib/bwrap_sandbox_lib.sh): which bwopencode2 arguments start the TUI (the
# decision is made on the arguments after guard_tool_args has rewritten them),
# when opentui_altscreen_prepare switches, and that launch_sandbox sends the
# switch after its own messages and before the tool starts.
#
# Sources bin/bwopencode2 and the library. A terminal is needed for some cases, so they run in a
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

# prepare: what opentui_altscreen_prepare decides on a terminal.  Variables
# the caller sets before it (BWRAP_OPENTUI_ALTSCREEN) are exported.
prepare() {
    on_tty 'source "$1"; opentui_altscreen_prepare; echo "[${OPENTUI_ALTSCREEN}]"' "${LIB}"
    sed -n 's/^\[\(.\)\]$/\1/p' <<< "${OUT}"
}

# starts_tui [ARG...]: whether bwopencode2 treats these tool arguments as the
# start of its TUI, after guard_tool_args has rewritten them (it adds
# --standalone in front of a TUI and after run, so what it sees is not what the
# user typed).  Prints TOOL_STARTS_TUI.
starts_tui() {
    bash -c 'source "$1"; set +o errexit; shift; TOOL_ARGS=("$@"); guard_tool_args; echo "${TOOL_STARTS_TUI}"' _ "${ROOT}/bin/bwopencode2" "$@"
}

# ── bwopencode2: which arguments start the TUI ──────────────────────────

check 'no arguments: the TUI' is "$(starts_tui)" 1
check 'flags with values: still the TUI' is "$(starts_tui -s ses_abc --prompt hi --log-level info)" 1
check '--continue is the TUI' is "$(starts_tui --continue)" 1
check 'a directory argument is the TUI' is "$(starts_tui /srv/proj)" 1
check 'a prompt that reads --help is still the TUI' is "$(starts_tui --prompt --help)" 1
check 'a subcommand is not' is "$(starts_tui run 'say hi')" 0
check 'an option before the subcommand does not make it the TUI' is "$(starts_tui --log-level info run hello)" 0
check 'a subcommand without --standalone is not' is "$(starts_tui auth login)" 0
check '--help is not' is "$(starts_tui --help)" 0
check '-h is not' is "$(starts_tui -h)" 0
check '--version is not' is "$(starts_tui --version)" 0
check '-v is not' is "$(starts_tui -v)" 0
check '--version after other flags is not' is "$(starts_tui -s ses_abc --version)" 0
check '--completions is not' is "$(starts_tui --completions bash)" 0
check '--completions=SHELL is not' is "$(starts_tui --completions=bash)" 0
check 'options written with = are still the TUI' is "$(starts_tui --session=ses_abc --prompt=--help)" 1
check '--wizard is not' is "$(starts_tui --wizard)" 0
check 'the wrapper adds --standalone, so --standalone alone is the TUI' is "$(starts_tui --standalone)" 1
check '--standalone --version is not' is "$(starts_tui --standalone --version)" 0

# ── what opentui_altscreen_prepare adds ─────────────────────────────────

check 'on a terminal: switch' is "$(prepare)" 1
check 'BWRAP_OPENTUI_ALTSCREEN=0 turns it off' is "$(BWRAP_OPENTUI_ALTSCREEN=0 prepare)" 0
check 'BWRAP_OPENTUI_ALTSCREEN=1 leaves it on' is "$(BWRAP_OPENTUI_ALTSCREEN=1 prepare)" 1

NOTTY="$(bash -c 'source "$1"; opentui_altscreen_prepare; echo "${OPENTUI_ALTSCREEN}"' _ "${LIB}" < /dev/null)"
check 'stdin and stdout not a terminal: no switch' is "${NOTTY}" 0
on_tty 'source "$1"; opentui_altscreen_prepare > /dev/null; echo "[${OPENTUI_ALTSCREEN}]"' "${LIB}"
NOTTY_OUT="$(sed -n 's/^\[\(.\)\]$/\1/p' <<< "${OUT}")"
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
