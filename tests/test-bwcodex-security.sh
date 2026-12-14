#!/usr/bin/env bash
# Tests for bwcodex-security: the options it puts after the subcommand, that it
# needs your own gateway token, and the read-only repository and Codex home
# mounts.
#
# Sources bin/bwcodex-security for its functions (main is not run), so it needs
# no sandbox, no bwrap and no codex-security.  Needs bash 4 or newer.
# Run on any host:  tests/test-bwcodex-security.sh

# shellcheck disable=SC2016,SC2034  # patterns are single quoted on purpose; globals are read by the sourced script
set -uo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=../bin/bwcodex-security
source "${ROOT}/bin/bwcodex-security"
set +o errexit
unset N2C_GATEWAY AIFAPIM_HOST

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

readonly TOKEN=/run/user/1000/nsls2/creds/aifapim/token
readonly KEY=not-a-real-key-AAAA

# args_body [ARG...]: build_codex_security_args with TOOL_ARGS set to the
# arguments; prints the result and the exit code.  N2C_TOKEN_FILES is set by
# the caller, as build_n2c_token_mounts would.  Run it in a subshell: it can
# exit.
args_body() {
    TOOL_ARGS=("$@")
    trap 'printf "exit=%s\n" "$?"' EXIT
    build_codex_security_args 2>&1
    printf 'ARGS %s\n' "${TOOL_ARGS[*]-}"
}
run_args() { (args_body "$@"); }
args_line() { grep '^ARGS' <<< "$1"; }

N2C_TOKEN_FILES=("${TOKEN}")
TEST_CMD=""

OUT="$(run_args scan . --headless)"
ARGS="$(args_line "${OUT}")"
check 'scan: options right after the subcommand' contains "${ARGS}" 'ARGS scan --auth api-key --codex model_provider="nsls2-hermes-token"'
check 'scan: your arguments come last' contains "${ARGS}" 'approval_policy="never" . --headless'
check 'scan: the provider reads the token file' contains "${ARGS}" "auth={command=\"cat\", args=[\"${TOKEN}\"]}"
check 'scan: retries are built in' contains "${ARGS}" 'request_max_retries=10, stream_max_retries=10'
check 'scan: one thread, no subagents' contains "${ARGS}" 'features.multi_agent_v2.max_concurrent_threads_per_session=1'
check 'scan: no escalation is granted' contains "${ARGS}" 'approval_policy="never"'
check 'scan: analytics off' contains "${ARGS}" 'analytics.enabled=false'
check 'scan: base URL defaults to aigw' contains "${ARGS}" 'base_url="https://aigw.nsls2.bnl.gov/openai/v1"'
check 'scan: exit 0' contains "${OUT}" 'exit=0'

OUT="$(AIFAPIM_HOST=gateway.example.org run_args scan .)"
check 'AIFAPIM_HOST picks the gateway' contains "${OUT}" 'base_url="https://gateway.example.org/openai/v1"'

for SUB in scan-components policy; do
    OUT="$(run_args "${SUB}" .)"
    check "${SUB}: gets the scan options" contains "${OUT}" 'approval_policy="never"'
done

for SUB in validate verify-fix patch; do
    OUT="$(run_args "${SUB}" findings.json)"
    ARGS="$(args_line "${OUT}")"
    check "${SUB}: gets the provider" contains "${ARGS}" "ARGS ${SUB} --auth api-key --codex model_provider="
    check "${SUB}: no key a skill command refuses" lacks "${ARGS}" 'approval_policy'
    check "${SUB}: ... nor the thread limit" lacks "${ARGS}" 'max_concurrent_threads'
done

OUT="$(run_args scan import --csv findings.csv)"
check 'scan import: nothing is added' contains "${OUT}" 'ARGS scan import --csv findings.csv'

for SUB in info scans export bulk-scan; do
    OUT="$(run_args "${SUB}" x)"
    check "${SUB}: nothing is added" contains "${OUT}" "ARGS ${SUB} x"
done

OUT="$(run_args)"
check 'no subcommand: nothing is added' lacks "${OUT}" '--auth'

OUT="$(TEST_CMD=bash run_args -c true)"
check '--exec: nothing is added' contains "${OUT}" 'ARGS -c true'

OUT="$(AIFAPIM_API_KEY="${KEY}" OPENAI_API_KEY="${KEY}" run_args scan .)"
check 'a key on the host is not used' lacks "${OUT}" "${KEY}"

# ── no token ────────────────────────────────────────────────────────────

N2C_TOKEN_FILES=()
OUT="$(run_args scan .)"
check 'no token: the launch stops' contains "${OUT}" 'exit=2'
check '... and says how to get one' contains "${OUT}" 'n2c-token login'

N2C_TOKEN_FILES=("${TOKEN}")
OUT="$(N2C_GATEWAY=off run_args scan .)"
check 'N2C_GATEWAY=off: the launch stops' contains "${OUT}" 'exit=2'

N2C_TOKEN_FILES=('/run/user/1000/nsls2/creds/aifapim/x y/../aifapim/token')
OUT="$(run_args scan .)"
check 'a token path that needs quoting is refused' contains "${OUT}" 'may only contain'
check '... and stops the launch' contains "${OUT}" 'exit=1'

# ── mounts ──────────────────────────────────────────────────────────────

T="$(mktemp -d "${TMPDIR:-/tmp}/bwcodex-security-test.XXXXXX")"
trap 'rm -rf "${T}"' EXIT
mkdir -p "${T}/home" "${T}/repo"
# The blocked-path list reads them; a real launch sets them in
# resolve_common_paths.
XDG_CONFIG_HOME="${T}/home/.config"
XDG_DATA_HOME="${T}/home/.local/share"

# mounts: the repository and Codex home mounts for a home in ${T}
mounts() (
    _HOME="${T}/home"
    _PWD="${T}/repo"
    unset CODEX_HOME
    BWRAP_ARGS=()
    resolve_codex_security_paths
    build_workdir_mount ro
    build_codex_security_home_mount
    printf '%s\n' "${BWRAP_ARGS[*]}"
)
M="$(mounts)"
check 'the repository is read-only' contains "${M}" "--ro-bind ${T}/repo ${T}/repo"
check '... and not read-write' lacks "${M}" "--bind ${T}/repo"
check 'the Codex home is a tmpfs' contains "${M}" "--tmpfs ${T}/home/.codex"
check 'the scanner state is read-write' \
    contains "${M}" "--bind ${T}/home/.codex/state/plugins/codex-security ${T}/home/.codex/state/plugins/codex-security"
check 'no auth.json' lacks "${M}" 'auth.json'
check 'no config.toml of yours' lacks "${M}" "${T}/home/.codex/config.toml"

# resolve_in HOME: resolve_codex_security_paths for that home; prints the
# exit code.
resolve_in() (
    _HOME="$1"
    unset CODEX_HOME
    trap 'printf "exit=%s\n" "$?"' EXIT
    resolve_codex_security_paths 2>&1
)
mkdir -p "${T}/h1/.codex/state/plugins/codex-security"
check 'a real state directory is accepted' contains "$(resolve_in "${T}/h1")" 'exit=0'
check 'a state directory not made yet is accepted' contains "$(resolve_in "${T}/h0")" 'exit=0'
mkdir -p "${T}/h2/.ssh" "${T}/h2/.codex/state/plugins"
ln -s "${T}/h2/.ssh" "${T}/h2/.codex/state/plugins/codex-security"
OUT="$(resolve_in "${T}/h2")"
check 'a symlinked state directory is refused' contains "${OUT}" 'exit=1'
check '... and says where it points' contains "${OUT}" "resolves to ${T}/h2/.ssh"
mkdir -p "${T}/h3/.codex" "${T}/h3/elsewhere/plugins/codex-security"
ln -s "${T}/h3/elsewhere" "${T}/h3/.codex/state"
check 'a symlink higher up is refused too' contains "$(resolve_in "${T}/h3")" 'exit=1'
OUT="$(
    # shellcheck disable=SC2329  # called by _check_bind_safe in the library
    _bwrap_load_blocked_prefixes() {
        _BWRAP_BLOCKED_LIST=("${T}/h1/.codex/state/plugins/codex-security/secret")
    }
    mkdir -p "${T}/h1/.codex/state/plugins/codex-security/secret"
    resolve_in "${T}/h1"
)"
check 'a state directory holding a blocked path is refused' contains "${OUT}" 'contains the blocked path'

M="$(
    _PWD="${T}/repo"
    BWRAP_ARGS=()
    build_workdir_mount
    printf '%s\n' "${BWRAP_ARGS[*]}"
)"
check 'build_workdir_mount without ro is still read-write' contains "${M}" "--bind ${T}/repo ${T}/repo"

check 'bwcs is a symlink to bwcodex-security' test "$(readlink "${ROOT}/bin/bwcs")" = bwcodex-security

printf '\n%s passed, %s failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
