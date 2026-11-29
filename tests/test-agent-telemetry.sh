#!/usr/bin/env bash
# Tests for the telemetry opt-outs of the launchers: the variables every
# sandbox gets, the ones bwclaude adds, the option bwcopilot adds to copilot and
# the one bwcodex adds to codex.
#
# Sources bin/bwclaude, bin/bwcodex and bin/bwcopilot for their functions (main
# is not run),
# so it needs no sandbox, no bwrap and no agent installed.  Needs bash 4 or
# newer.
# Run on any host:  tests/test-agent-telemetry.sh

# shellcheck disable=SC2016,SC2034  # patterns are single quoted on purpose; globals are read by the sourced scripts
set -uo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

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
equals() { [[ "$1" == "$2" ]]; }

# ── Every launcher: the library's environment ──────────────────────────

# shellcheck source=../bin/bwcopilot
source "${ROOT}/bin/bwcopilot"
set +o errexit

BWRAP_ARGS=()
build_telemetry_env
ARGS="${BWRAP_ARGS[*]}"
check 'DO_NOT_TRACK is set' contains "${ARGS}" '--setenv DO_NOT_TRACK 1'
check 'GH_TELEMETRY is off' contains "${ARGS}" '--setenv GH_TELEMETRY false'
check 'the Azure CLI telemetry is off' contains "${ARGS}" '--setenv AZURE_CORE_COLLECT_TELEMETRY false'
check 'OpenTelemetry metrics are cumulative (Codex sends delta otherwise)' \
    contains "${ARGS}" '--setenv OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE cumulative'

check 'build_env_vars sets them' grep -qF 'build_telemetry_env' <(declare -f build_env_vars)

# ── bwcopilot: the option goes right after the binary ──────────────────

_TOOL_CMD=(/usr/local/bin/copilot)
add_copilot_telemetry_flag
check 'copilot gets --disable-client-telemetry' equals "${_TOOL_CMD[*]}" '/usr/local/bin/copilot --disable-client-telemetry'

_TOOL_CMD=(copilot -p 'a b' -- --disable-client-telemetry)
add_copilot_telemetry_flag
check 'it comes before every other argument' \
    equals "${_TOOL_CMD[*]}" 'copilot --disable-client-telemetry -p a b -- --disable-client-telemetry'

_TOOL_CMD=(/usr/bin/bash -c 'copilot --version')
add_copilot_telemetry_flag
check '--exec of another command is left alone' equals "${_TOOL_CMD[*]}" '/usr/bin/bash -c copilot --version'

_TOOL_CMD=(/usr/local/bin/not-copilot)
add_copilot_telemetry_flag
check 'a name that only ends in copilot is left alone' equals "${_TOOL_CMD[*]}" '/usr/local/bin/not-copilot'

_TOOL_CMD=()
add_copilot_telemetry_flag
check 'no command: nothing added' equals "${#_TOOL_CMD[@]}" 0

# ── bwcodex: the override goes right after the binary ──────────────────

# codex_cmd COMMAND...: what add_codex_telemetry_flag makes of a command.  Call
# it inside $(...): it sources bwcodex, which must not replace bwcopilot's
# functions.
codex_cmd() {
    # shellcheck source=../bin/bwcodex
    source "${ROOT}/bin/bwcodex"
    set +o errexit
    _TOOL_CMD=("$@")
    add_codex_telemetry_flag
    echo "${_TOOL_CMD[*]}"
}
check 'codex gets -c analytics.enabled=false' equals "$(codex_cmd /usr/local/bin/codex)" '/usr/local/bin/codex -c analytics.enabled=false'
check 'it goes before a "--" and the arguments' \
    equals "$(codex_cmd codex exec 'a b' -- -c analytics.enabled=true)" 'codex -c analytics.enabled=false exec a b -- -c analytics.enabled=true'
check '--exec of another command is left alone' equals "$(codex_cmd /usr/bin/bash -c 'codex --version')" '/usr/bin/bash -c codex --version'
check 'a name that only ends in codex is left alone' equals "$(codex_cmd /usr/local/bin/not-codex)" '/usr/local/bin/not-codex'
check 'build_codex_env adds it' grep -qF add_codex_telemetry_flag <(source "${ROOT}/bin/bwcodex" && declare -f build_codex_env)

# ── bwclaude: Claude Code's own opt-outs, after the host's CLAUDE_* ────

# claude_env MODE: build_claude_env in key mode (Foundry) or token mode (the
# aifapim token of n2c-token, which sends telemetry to Anthropic's logging
# service unless told not to), with a host that sets the opposite.  Call it
# inside $(...): it sets variables.
claude_env() {
    # shellcheck source=../bin/bwclaude
    source "${ROOT}/bin/bwclaude"
    set +o errexit
    unset N2C_GATEWAY
    export AIFAPIM_HOST=gateway.example.org AIFAPIM_API_KEY=not-a-real-key-AAAA
    export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=0 DISABLE_TELEMETRY=0 CLAUDE_CODE_ENABLE_TELEMETRY=1
    BWRAP_ARGS=()
    SANDBOX_ENV=()
    TOOL_ARGS=()
    TEST_CMD=
    N2C_TOKEN_FILES=()
    [[ "$1" == token ]] && N2C_TOKEN_FILES=(/run/user/1000/nsls2/creds/aifapim/token)
    build_claude_env
    printf 'ARGS %s\n' "${BWRAP_ARGS[*]}"
    printf 'ENV %s\n' "${SANDBOX_ENV[*]}"
}
for mode in key token; do
    OUT="$(claude_env "${mode}")"
    for v in CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC DISABLE_TELEMETRY DISABLE_ERROR_REPORTING \
        DISABLE_FEEDBACK_COMMAND CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY \
        CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL CLAUDE_CODE_IDE_SKIP_AUTO_INSTALL; do
        check "${mode}: ${v} is 1" contains "${OUT}" "--setenv ${v} 1"
    done
    check "${mode}: the launcher leaves the OpenTelemetry export to the managed settings" \
        lacks "${OUT}" '--setenv CLAUDE_CODE_ENABLE_TELEMETRY'
    check "${mode}: a host value is forwarded, and the --setenv above wins" \
        contains "${OUT}" 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=0'
done
check 'token mode is really the gateway route' contains "$(claude_env token)" '--setenv ANTHROPIC_BASE_URL https://gateway.example.org/anthropic'
check 'key mode is Foundry' contains "$(claude_env key)" '--setenv CLAUDE_CODE_USE_FOUNDRY 1'

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
