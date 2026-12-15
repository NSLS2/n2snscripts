#!/usr/bin/env bash
# Tests for bwclaude --peers and for the session registry without it: sessions/
# is not shared unless --peers is given; with it, a slot is locked, stale files
# of the slot are removed, the shared registry and socket directory are
# mounted, and the pid shim starts the command as the slot's pid.
#
# Sources bin/bwclaude for its functions (main is not run), so it needs no
# claude.  The shim checks need bwrap with unprivileged user namespaces and are
# skipped without them.  Needs bash 4 or newer and flock.
# Run on any host:  tests/test-bwclaude-peers.sh

# shellcheck disable=SC2016,SC2034  # the bash -c scripts are single quoted on purpose; globals are read by the sourced script
set -uo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=../bin/bwclaude
source "${ROOT}/bin/bwclaude"
# bwclaude turns these on for itself; a failing check must not end the tests.
set +o errexit

PASS=0
FAIL=0
SKIP=0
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
skip() {
    SKIP=$((SKIP + 1))
    printf 'skip  %s\n' "$1"
}
contains() { grep -qF -- "$2" <<< "$1"; }
lacks() { ! grep -qF -- "$2" <<< "$1"; }

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
chmod 0700 "${WORK}"
mkdir -m 0700 "${WORK}/run" "${WORK}/home"
_HOME="${WORK}/home"
CLAUDE_HOME_DIR="${_HOME}/.claude"
CLAUDE_STATE_FILE="${_HOME}/.claude.json"
CLAUDE_CREDENTIALS_FILE="${CLAUDE_HOME_DIR}/.credentials.json"
mkdir -p "${CLAUDE_HOME_DIR}"
export XDG_RUNTIME_DIR="${WORK}/run"

# ── Without --peers ─────────────────────────────────────────────
PEERS=0
BWRAP_ARGS=()
build_claude_home_mount
build_claude_peers_mounts
check 'without --peers: sessions/ is not bound (stays in the tmpfs)' \
    lacks "${BWRAP_ARGS[*]}" "${CLAUDE_HOME_DIR}/sessions"
check 'without --peers: no socket directory is bound' lacks "${BWRAP_ARGS[*]}" cc-socks
check '... the other persistent directories still are' \
    contains "${BWRAP_ARGS[*]}" "--bind ${CLAUDE_HOME_DIR}/projects ${CLAUDE_HOME_DIR}/projects"
resolve_claude_peers
check 'without --peers: no peer directory' test -z "${PEERS_DIR}"
_TOOL_CMD=(/usr/bin/claude)
wrap_peer_pid_shim
check 'without --peers: the command is not wrapped' test "${_TOOL_CMD[*]}" = /usr/bin/claude

# ── With --peers ────────────────────────────────────────────────
PEERS=1
DRY_RUN=0
resolve_claude_peers
check 'the peer directory is under XDG_RUNTIME_DIR/bwclaude-peers' \
    contains "${PEERS_DIR}" "${WORK}/run/bwclaude-peers/"

# A session that ended without cleaning up left files in slot 2; another
# session's files (slot 20) must survive.
mkdir -p "${PEERS_DIR}/sessions" "${PEERS_DIR}/socks"
chmod 0700 "${WORK}/run/bwclaude-peers" "${PEERS_DIR}" "${PEERS_DIR}/sessions" "${PEERS_DIR}/socks"
touch "${PEERS_DIR}/sessions/2.json" "${PEERS_DIR}/sessions/2.$(printf '%064d' 0).key" \
    "${PEERS_DIR}/socks/2.sock" "${PEERS_DIR}/sessions/20.json" "${PEERS_DIR}/socks/20.sock"

NET_HOLD_FDS=()
PEERS_SLOT=""
claim_peer_slot
check 'the first slot is 2' test "${PEERS_SLOT}" = 2
check 'the slot lock is held on the fixed descriptor' test -e "/proc/$$/fd/${PEERS_LOCK_FD}"
check '... and registered with net_hold_fd' contains " ${NET_HOLD_FDS[*]} " " ${PEERS_LOCK_FD} "
check 'stale registry files of the slot are removed' \
    test ! -e "${PEERS_DIR}/sessions/2.json" -a ! -e "${PEERS_DIR}/sessions/2.$(printf '%064d' 0).key"
check 'a stale socket of the slot is removed' test ! -e "${PEERS_DIR}/socks/2.sock"
check "another slot's files are kept" \
    test -e "${PEERS_DIR}/sessions/20.json" -a -e "${PEERS_DIR}/socks/20.sock"
for _d in "${PEERS_DIR}" "${PEERS_DIR}/slots" "${PEERS_DIR}/sessions" "${PEERS_DIR}/socks"; do
    check "${_d#"${WORK}"/} is private (0700)" test "$(stat -c %a "${_d}")" = 700
done

# A second launch while this one holds slot 2 gets slot 3.
SECOND="$(bash -c 'source "$1" && set +e && PEERS=1 DRY_RUN=0 CLAUDE_HOME_DIR="$2" &&
    resolve_claude_peers && claim_peer_slot && echo "${PEERS_SLOT}"' _ "${ROOT}/bin/bwclaude" "${CLAUDE_HOME_DIR}")"
check 'a second session gets the next slot' test "${SECOND}" = 3
# Once this one lets go, slot 2 is free again.
eval "exec ${PEERS_LOCK_FD}>&-"
THIRD="$(bash -c 'source "$1" && set +e && PEERS=1 DRY_RUN=0 CLAUDE_HOME_DIR="$2" &&
    resolve_claude_peers && claim_peer_slot && echo "${PEERS_SLOT}"' _ "${ROOT}/bin/bwclaude" "${CLAUDE_HOME_DIR}")"
check 'a released slot is reused' test "${THIRD}" = 2

# Another Claude home has its own peers.
OTHER="$(bash -c 'source "$1" && PEERS=1 CLAUDE_HOME_DIR="$2/other" && resolve_claude_peers && echo "${PEERS_DIR}"' \
    _ "${ROOT}/bin/bwclaude" "${WORK}")"
check 'another Claude home has another peer directory' test "${OTHER}" != "${PEERS_DIR}"

# A runtime directory that is not private is refused.
chmod 0755 "${WORK}/run"
check 'a runtime directory that is not 0700 is refused' \
    bash -c '! (source "$1" && PEERS=1 CLAUDE_HOME_DIR=/x resolve_claude_peers) 2> /dev/null' _ "${ROOT}/bin/bwclaude"
chmod 0700 "${WORK}/run"

# The dry run takes no slot.
DRY_RUN=1
PEERS_SLOT=""
NET_HOLD_FDS=()
claim_peer_slot
check '--dry-run takes no slot' test -z "${PEERS_SLOT}" -a "${#NET_HOLD_FDS[@]}" -eq 0
DRY_RUN=0

BWRAP_ARGS=()
build_claude_home_mount
build_claude_peers_mounts
check 'the shared registry is bound at sessions/' \
    contains "${BWRAP_ARGS[*]}" "--bind ${PEERS_DIR}/sessions ${CLAUDE_HOME_DIR}/sessions"
check 'the shared socket directory is bound at /tmp/cc-socks' \
    contains "${BWRAP_ARGS[*]}" "--bind ${PEERS_DIR}/socks /tmp/cc-socks"

PEERS_SLOT=5
_TOOL_CMD=(/usr/bin/claude --settings '{}')
wrap_peer_pid_shim
check 'the shim comes first' test "${_TOOL_CMD[1]}" = -c
check '... with the slot, then the original command' \
    test "${_TOOL_CMD[*]:3}" = "bwclaude-peers 5 /usr/bin/claude --settings {}"

# ── The pid shim, in a pid namespace of its own ─────────────────
BW=(bwrap --ro-bind / / --dev /dev --proc /proc --unshare-pid --unshare-user --)
if command -v bwrap > /dev/null && "${BW[@]}" true 2> /dev/null; then
    run_shim() { "${BW[@]}" /usr/bin/bash -c "${_PEERS_PID_SHIM}" bwclaude-peers "$@"; }
    for _t in 2 3 9 64; do
        check "the shim starts the command as pid ${_t}" \
            test "$(run_shim "${_t}" /usr/bin/bash -c 'echo $$')" = "${_t}"
    done
    run_shim 7 /usr/bin/bash -c 'exit 7'
    check 'the exit status is passed on' test $? -eq 7
    check 'standard input reaches the command' test "$(echo hi | run_shim 4 /usr/bin/cat)" = hi
    check 'arguments are passed as they are' \
        test "$(run_shim 3 /usr/bin/printf '%s|' 'a b' '' c)" = 'a b||c|'
    run_shim 1 true 2> /dev/null
    check 'a pid below the shell'"'"'s own is refused' test $? -eq 126
    run_shim x true 2> /dev/null
    check 'a slot that is not a number is refused' test $? -eq 126
else
    skip 'the pid shim (bwrap cannot make a user namespace here)'
fi

printf '\n%d passed, %d failed, %d skipped\n' "${PASS}" "${FAIL}" "${SKIP}"
[[ "${FAIL}" -eq 0 ]]
