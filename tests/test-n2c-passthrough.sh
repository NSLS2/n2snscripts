#!/usr/bin/env bash
# Tests for --n2c-passthrough: add_n2c_passthrough and build_n2c_passthrough of lib/bwrap_sandbox_lib.sh, with
# the real helper (lib/bwrap_passthrough.py) but no bubblewrap and no sandbox.
#
# Sources bin/bwopencode2 (main is not run).  Needs bash 4 or newer and python3.
# Run on any host:  tests/test-n2c-passthrough.sh

# shellcheck disable=SC2016,SC2034  # patterns are single quoted on purpose; globals are read by the sourced script
set -uo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=../bin/bwopencode2
source "${ROOT}/bin/bwopencode2"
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

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT
mkdir -p "${TMP}/creds/observability" "${TMP}/creds/github" "${TMP}/creds/docs" "${TMP}/skills/_lib" "${TMP}/work" "${TMP}/run"
chmod 700 "${TMP}/creds" "${TMP}/creds"/*
for n in observability github docs; do
    printf 'made-up-token' > "${TMP}/creds/${n}/token"
    chmod 600 "${TMP}/creds/${n}/token"
done
mkdir -p "${TMP}/skills/demo/scripts"
printf 'print(1)\n' > "${TMP}/skills/demo/scripts/x.py"
printf '{"version": 1, "skills": {"demo": ["observability", "github"]}}\n' > "${TMP}/skills/_lib/passthrough.json"

# The checks on the credentials directory are tested with --n2c-token; a temporary directory cannot pass them.
_n2c_require_plain_path() { :; }
_n2c_require_sealed_ancestors() { :; }
_n2c_require_private_dir() { :; }
# bwrap and uv are resolved by the launcher (root-owned, never from PATH); a temporary directory cannot pass that.
resolve_trusted_bin() { printf '/usr/bin/%s\n' "$1"; }
_trusted_python() { command -v python3; }
export N2SN_CREDS_DIR="${TMP}/creds" XDG_RUNTIME_DIR="${TMP}/run"
# resolve_common_paths sets these in a real launch, before any path is validated; the launcher's own shell may not
# have them (a host shell often has no XDG_DATA_HOME), and the library runs with set -u.
export XDG_CONFIG_HOME="${TMP}/xdg-config" XDG_DATA_HOME="${TMP}/xdg-data"
export N2C_PASSTHROUGH_SKILLS="${TMP}/skills"

# one_case [ARGS...]: a fresh state, then the args as --n2c-passthrough NAME / --n2c-token NAME pairs, then the build.
one_case() {
    N2C_TOKENS=()
    N2C_PASSTHROUGH=()
    BWRAP_ARGS=()
    SANDBOX_ENV=()
    EXTRA_RW_PATHS=()
    _BIND_DIR="${TMP}/work"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            p) add_n2c_passthrough "$2" ;;
            t) add_n2c_token "$2" ;;
        esac
        shift 2
    done
    build_n2c_passthrough 2>&1
    printf 'ARGS %s\n' "${BWRAP_ARGS[*]-}"
    printf 'ENV %s\n' "${SANDBOX_ENV[*]-}"
}

# ── argument checks ────────────────────────────────────────────────────

out="$( (add_n2c_passthrough 'Bad Name') 2>&1)"
check 'a bad name is refused' contains "${out}" "--n2c-passthrough 'Bad Name'"
out="$( (
         add_n2c_passthrough all
                                  printf '%s\n' "${N2C_PASSTHROUGH[*]}"
)                                                                        2>&1)"
check 'all is accepted' contains "${out}" 'all'

# ── nothing requested ──────────────────────────────────────────────────

out="$(one_case)"
check 'nothing requested: nothing added' contains "${out}" 'ARGS '
check 'nothing requested: no socket variable' lacks "${out}" 'N2SN_PASSTHROUGH'

# ── dry run: the mount and the variable, but no helper ─────────────────

DRY_RUN=1
out="$(one_case p observability)"
check 'dry run: the socket is bound into the sandbox' contains "${out}" "--bind ${TMP}/run/nsls2/passthrough/session."
check 'dry run: the variable names the socket' contains "${out}" 'N2SN_PASSTHROUGH='
check 'dry run: no helper is started, so no directory is made' test ! -e "${TMP}/run/nsls2/passthrough"
check 'dry run: the token is not mounted' lacks "${out}" "${TMP}/creds/observability/token"

out="$(one_case t observability p observability)"
check 'a name given to --n2c-token is not passed through' lacks "${out}" 'N2SN_PASSTHROUGH'
check '... and says there is nothing to pass through' contains "${out}" 'no tokens to pass through'

out="$(one_case t all p observability)"
check '--n2c-token all leaves nothing to pass through' contains "${out}" 'mounts every token'

out="$(one_case t docs p all)"
check 'all passes through the others' contains "${out}" 'N2SN_PASSTHROUGH='

out="$(
       N2C_PASSTHROUGH_TABLE=${TMP}/missing.json one_case p observability
                                                                           echo "exit=$?"
)"
check 'a missing table is an error' contains "${out}" 'needs the skills'

rm -rf "${TMP}/nowhere"
out="$( (N2SN_CREDS_DIR="${TMP}/nowhere" one_case p observability) 2>&1)"
check 'a missing credentials directory only warns' contains "${out}" 'does not exist'

# ── a symbolic link in place of a token directory ──────────────────────

ln -s "${TMP}/creds/github" "${TMP}/creds/observability-link"
out="$(one_case p observability-link)"
check 'a token directory that is a symbolic link is refused' contains "${out}" 'is a symbolic link'
out="$(one_case p all)"
check 'all skips a symbolic link instead of following it' lacks "${out}" 'observability-link'
rm -f "${TMP}/creds/observability-link"

out="$(one_case p nosuchtoken p docs)"
check 'a token without a directory only warns' contains "${out}" "no N2C token 'nosuchtoken'"
check '... and the others go on' contains "${out}" 'N2SN_PASSTHROUGH='

# ── a token file that others could write, the programs the helper starts ─

chmod 660 "${TMP}/creds/observability/token"
out="$(one_case p observability)"
check 'a group-writable token file is refused' contains "${out}" 'must not be writable by its group'
chmod 600 "${TMP}/creds/observability/token"
out="$(
    eval '_trusted_python() { return 1; }'
    one_case p observability
)"
check 'no root-owned python is an error' contains "${out}" 'needs a root-owned Python 3'
out="$(
    eval 'resolve_trusted_bin() { [[ "$1" != setsid ]] && printf "/usr/bin/%s\n" "$1"; }'
    one_case p observability
)"
check 'setsid that is not trusted stops the launch, like bwrap and uv' lacks "${out}" 'ARGS '

# ── another mount that would bring a passed-through token back ─────────

exposed() { # exposed BIND_FLAG SOURCE [N2C ARGS...]: does verify stop the launch?  Run it in $(...): verify exits.
    local flag="$1" src="$2"
    shift 2
    DRY_RUN=1
    one_case "$@" > /dev/null
    BWRAP_ARGS+=("${flag}" "${src}" "${src}")
    verify_n2c_passthrough_not_exposed 2>&1
}
out="$(exposed --bind "${TMP}/creds" p all)"
check 'a mount of the credentials directory is refused' contains "${out}" 'keeps out of the sandbox'
out="$(exposed --bind "${TMP}" p all)"
check 'a mount of a directory above it is refused' contains "${out}" 'keeps out of the sandbox'
out="$(exposed --ro-bind "${TMP}/creds/observability/token" p all)"
check 'a mount of one of the tokens is refused' contains "${out}" "${TMP}/creds/observability"
out="$(exposed --bind "${TMP}/run/nsls2/passthrough/cache" p all)"
check "a mount of the helper's cache is refused" contains "${out}" "passthrough/cache"
out="$(XDG_RUNTIME_DIR="${TMP}/run/" exposed --bind "${TMP}/run/nsls2/passthrough/cache" p all)"
check "the cache is found when XDG_RUNTIME_DIR has a trailing slash" contains "${out}" 'keeps out of the sandbox'
ln -s "${TMP}/run/nsls2/passthrough/cache" "${TMP}/cache-alias"
out="$(exposed --bind "${TMP}/cache-alias" p all)"
check "... and through a symbolic link to it" contains "${out}" 'keeps out of the sandbox'
rm -f "${TMP}/cache-alias"
out="$(exposed --bind "${TMP}/run/nsls2/passthrough/cache")"
check "the cache is kept out even when the launch asks for no passthrough" contains "${out}" 'keeps out of the sandbox'
out="$(exposed --bind "${TMP}/run/nsls2")"
check "... and so is a directory above it" contains "${out}" 'keeps out of the sandbox'
out="$(exposed --bind "${TMP}/work")"
check "... while an unrelated mount is fine without passthrough" lacks "${out}" 'Error'
out="$(exposed --bind "${TMP}/run/nsls2" p all)"
check "a mount of a directory above the helper's cache is refused" contains "${out}" 'keeps out of the sandbox'
out="$(exposed --bind "${TMP}/work" p all)"
check 'an unrelated mount is fine' lacks "${out}" 'Error'
out="$(exposed --ro-bind "${TMP}/creds/docs/token" t docs p all)"
check 'a token asked for with --n2c-token may be mounted' lacks "${out}" 'Error'
out="$(exposed --bind "${TMP}/creds" t all p all)"
check '... and with nothing passed through nothing is checked' lacks "${out}" 'Error'

# ── a real launch of the helper ────────────────────────────────────────

DRY_RUN=0
N2C_TOKENS=()
N2C_PASSTHROUGH=()
BWRAP_ARGS=()
SANDBOX_ENV=()
EXTRA_RW_PATHS=()
_BIND_DIR="${TMP}/work"
add_n2c_passthrough all
mkdir -p "${TMP}/home/scratch"
EXTRA_RW_PATHS=("${TMP}/home/scratch/../scratch")
LD_LIBRARY_PATH=/nonexistent-loader PYTHONPATH=/nonexistent-python HTTPS_PROXY=http://proxy.example:3128 build_n2c_passthrough
SOCK=""
for kv in "${SANDBOX_ENV[@]}"; do
    [[ "${kv}" == N2SN_PASSTHROUGH=* ]] && SOCK="${kv#N2SN_PASSTHROUGH=}"
done
check 'the helper started and made its socket' test -S "${SOCK}"
check 'the socket is private' test "$(stat -c %a "${SOCK}" 2> /dev/null)" = 600
check 'the session directory is private' test "$(stat -c %a "${SOCK%/*}" 2> /dev/null)" = 700
check 'the bind mount names the socket' contains "${BWRAP_ARGS[*]}" "--bind ${SOCK} ${SOCK}"
HELPER_ARGS="$(pgrep -af -- "bwrap_passthrough.py serve --socket ${SOCK}" | head -1)"
HELPER_PID="$(pgrep -f -- "bwrap_passthrough.py serve --socket ${SOCK}" | head -1)"
HELPER_ENV="$(tr '\0' '\n' < "/proc/${HELPER_PID}/environ" 2> /dev/null)"
check 'the helper does not inherit loader or Python variables' lacks "${HELPER_ENV}" 'nonexistent'
check 'the proxy setting is not in the helper environment' lacks "${HELPER_ENV}" 'proxy.example'
HELPER_CMD="$(tr '\0' ' ' < "/proc/${HELPER_PID}/cmdline" 2> /dev/null)"
check '... or on its command line (a proxy URL can hold a password)' lacks "${HELPER_CMD}" 'proxy.example'
check 'the helper was told to read its settings from descriptor 4' contains "${HELPER_CMD}" '--env-fd 4'
FD4="$(readlink "/proc/${HELPER_PID}/fd/4" 2> /dev/null || true)"
check '... and has closed that pipe again' lacks "${FD4}" 'pipe:'
check 'the helper got the launcher resolved bwrap' contains "${HELPER_ARGS}" '--bwrap /usr/bin/bwrap'
check 'the helper got the launcher resolved uv' contains "${HELPER_ARGS}" '--uv /usr/bin/uv'
check 'the working directory is an allowed directory' contains "${HELPER_ARGS}" "--allow-dir ${TMP}/work"
check 'an extra read-write path is given as the mounts resolved it' contains "${HELPER_ARGS}" "--allow-dir ${TMP}/home/scratch"
check '... not as written' lacks "${HELPER_ARGS}" '/scratch/../scratch'
out="$(N2SN_PASSTHROUGH="${SOCK}" python3 "${ROOT}/lib/bwrap_passthrough.py" tokens 2>&1)"
check 'the helper answers and lists the three tokens' contains "${out}" '"observability"'
check '... github too' contains "${out}" '"github"'
check '... but not docs, which no skill uses' lacks "${out}" '"docs"'
check '... and never a token value' lacks "${out}" 'made-up-token'
out="$(N2SN_PASSTHROUGH="${SOCK}" python3 "${ROOT}/lib/bwrap_passthrough.py" call demo/scripts/x.py 2>&1)"
check 'a run from outside the allowed directories is refused' contains "${out}" 'cwd is not inside'

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
