#!/usr/bin/env bash
# Tests for how bwclaude treats Claude Code's own sandbox: the managed settings
# are bound read-only and a drop-in turns the inner sandbox off.
#
# Sources bin/bwclaude for build_managed_claude_paths (main is not run), so it
# needs no sandbox, no bwrap and no claude.  Needs bash 4 or newer.
# Run on any host:  tests/test-bwclaude-managed-settings.sh

# shellcheck disable=SC2016,SC2034  # the bash -c script is single quoted on purpose; globals are read by the sourced script
set -uo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=../bin/bwclaude
source "${ROOT}/bin/bwclaude"
# bwclaude turns these on for itself; a failing check must not end the tests.
set +o errexit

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

# The launcher finds its library from its own path, not from the caller's $0,
# so it can be sourced from any directory and by a script elsewhere.
check 'bwclaude can be sourced from another directory' \
    bash -c 'cd / && source "$1" && declare -F validate_extra_path > /dev/null' _ "${ROOT}/bin/bwclaude"

MANAGED="$(mktemp -d "${ROOT}/.managed-test.XXXXXX")"
trap 'rm -rf "${MANAGED}"' EXIT
CLAUDE_MANAGED_DIR="${MANAGED}"
DROPIN="${MANAGED}/managed-settings.d/99-bwclaude.json"

BWRAP_ARGS=()
build_managed_claude_paths
check 'no managed settings: no drop-in' lacks "${BWRAP_ARGS[*]-}" 'managed-settings.d'

printf '{"sandbox":{"enabled":true,"failIfUnavailable":true}}\n' > "${MANAGED}/managed-settings.json"
BWRAP_ARGS=()
build_managed_claude_paths
check 'managed settings are bound read-only' \
    contains "${BWRAP_ARGS[*]}" "--ro-bind ${MANAGED}/managed-settings.json ${MANAGED}/managed-settings.json"
check 'a drop-in is bound after them' \
    contains "${BWRAP_ARGS[*]}" "${MANAGED}/managed-settings.d --ro-bind-data "
check '... at 99-bwclaude.json' contains "${BWRAP_ARGS[*]}" "${DROPIN}"
JOINED="${BWRAP_ARGS[*]}"
FD="${JOINED#*--ro-bind-data }"
FD="${FD%% *}"
check 'the drop-in turns the inner sandbox off' \
    contains "${_BWRAP_FD_DATA[${FD}]}" '"enabled":false,"failIfUnavailable":false'
check 'the drop-in sets nothing else' \
    lacks "${_BWRAP_FD_DATA[${FD}]}" 'allowUnsandboxedCommands'
if command -v python3 > /dev/null; then
    check 'the drop-in is valid JSON' \
        python3 -c 'import json,sys; json.loads(sys.argv[1])' "${_BWRAP_FD_DATA[${FD}]}"
fi

# The directory is a tmpfs of its own, read-only once everything is bound into
# it, so a command cannot add a drop-in of its own.
check 'the directory is a tmpfs, made before anything is bound into it' \
    contains "${BWRAP_ARGS[*]}" "--tmpfs ${MANAGED} --ro-bind ${MANAGED}/managed-settings.json"
check 'it is remounted read-only' contains "${BWRAP_ARGS[*]}" "--remount-ro ${MANAGED}"
check '... after the last bind (the drop-in)' \
    test "${BWRAP_ARGS[$((${#BWRAP_ARGS[@]} - 2))]}" = --remount-ro

mkdir -p "${MANAGED}/.claude/skills"
BWRAP_ARGS=()
build_managed_claude_paths
check 'skills: the tmpfs is made once' \
    test "$(grep -o -- "--tmpfs ${MANAGED} " <<< "${BWRAP_ARGS[*]} " | wc -l)" -eq 1
check '... and remounted read-only last' test "${BWRAP_ARGS[$((${#BWRAP_ARGS[@]} - 2))]}" = --remount-ro

rm -f "${MANAGED}/managed-settings.json"
BWRAP_ARGS=()
build_managed_claude_paths
check 'skills only: its own tmpfs, read-only' \
    contains "${BWRAP_ARGS[*]}" "--tmpfs ${MANAGED} --dir ${MANAGED}/.claude"
check '... remounted read-only' contains "${BWRAP_ARGS[*]}" "--remount-ro ${MANAGED}"
rmdir "${MANAGED}/.claude/skills" "${MANAGED}/.claude"
BWRAP_ARGS=()
build_managed_claude_paths
check 'nothing managed: no tmpfs and no remount' lacks "${BWRAP_ARGS[*]-}" "${MANAGED}"

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
