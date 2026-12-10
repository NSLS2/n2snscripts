#!/usr/bin/env bash
# Tests for the package cache that the launchers mount on local disk and point
# pixi, uv and pip at (BW_PKG_CACHE_DIR, resolve_pkg_cache_paths and
# build_pkg_cache_mounts), and for the --dry-run output that shows it.
#
# Sources the library for the functions, and dry-runs bwopencode2 through its
# harness for the whole launch, so it needs no sandbox and no bwrap.  Needs bash 4
# or newer.
# Run on any host:  tests/test-pkg-cache.sh

# BW_PKG_CACHE_DIR is set inside subshells on purpose, so that a setting does not leak
# into the next check, and in the main shell where a check needs it to stay.
# shellcheck disable=SC2030,SC2031
set -uo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
HARNESS="${ROOT}/tests/bwopencode2-harness"

# shellcheck source=../lib/bwrap_sandbox_lib.sh
source "${ROOT}/lib/bwrap_sandbox_lib.sh"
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
contains() { [[ "$1" == *"$2"* ]]; }
absent() { [[ "$1" != *"$2"* ]]; }
matches() { [[ "$1" =~ $2 ]]; }
equals() { [[ "$1" == "$2" ]]; }
rc_is() { [[ "${RC}" -eq "$1" ]]; }
missing() { [[ ! -e "$1" ]]; }
all_dirs() {
    local _d
    for _d in "$@"; do [[ -d "${_d}" ]] || return 1; done
}
failed() { [[ "$1" -ne 0 ]]; }

# A private directory (mode 0700) for the home, the working directory and the
# caches.  It is not inside the checkout: a launcher takes the enclosing git
# repository as the working directory, and that must not contain the home.
T="$(mktemp -d "${TMPDIR:-/tmp}/pkg-cache-test.XXXXXX")"
trap 'rm -rf "${T}"' EXIT
mkdir -p "${T}/home" "${T}/work"
export HOME="${T}/home" XDG_CONFIG_HOME="${T}/home/.config" XDG_DATA_HOME="${T}/home/.local/share" \
    XDG_RUNTIME_DIR="${T}/run"
_HOME="${HOME}"
_UID="$(id -u)"

# fresh: clear what the functions append to
fresh() {
    BWRAP_ARGS=()
    SANDBOX_ENV=()
    DRY_RUN=0
}
bound() { # bound DIR: DIR is bound read-write at its own path
    local _i
    for ((_i = 0; _i + 2 < ${#BWRAP_ARGS[@]}; _i++)); do
        [[ "${BWRAP_ARGS[_i]}" == --bind && "${BWRAP_ARGS[_i + 1]}" == "$1" && "${BWRAP_ARGS[_i + 2]}" == "$1" ]] && return 0
    done
    return 1
}
env_has() { # env_has ENTRY: SANDBOX_ENV holds exactly this NAME=VALUE
    local _e
    for _e in ${SANDBOX_ENV[@]+"${SANDBOX_ENV[@]}"}; do [[ "${_e}" == "$1" ]] && return 0; done
    return 1
}
nothing_set() { [[ -z "${PKG_CACHE_DIR}" && "${#BWRAP_ARGS[@]}" -eq 0 && "${#SANDBOX_ENV[@]}" -eq 0 ]]; }
mode_of() { stat -c '%a' -- "$1"; }
# warns_unused DIR: with BW_PKG_CACHE_DIR=DIR the launch says that the cache is
# not used, and mounts and sets nothing.  It runs in a subshell so that the
# setting does not leak into the other checks.
warns_unused() {
    local _err
    fresh
    _err="$( (
        BW_PKG_CACHE_DIR="$1"
        resolve_pkg_cache_paths
        build_pkg_cache_mounts
        [[ -z "${PKG_CACHE_DIR}" || "${#BWRAP_ARGS[@]}" -eq 0 ]] || echo "STILL MOUNTED" >&2
    ) 2>&1 > /dev/null)"
    [[ "${_err}" == *"package cache not used"* && "${_err}" != *"STILL MOUNTED"* ]]
}

# ── the default location ─────────────────────────────────────────────────
unset BW_PKG_CACHE_DIR
resolve_pkg_cache_paths
check 'the default base is /var/tmp/bw-cache-UID' equals "${PKG_CACHE_BASE}" "/var/tmp/bw-cache-${_UID}"
check 'the cache is a numbered generation below it' matches "${PKG_CACHE_DIR}" "^/var/tmp/bw-cache-${_UID}/g[0-9]+\$"
check 'a generation lasts two weeks' equals "${PKG_CACHE_GENERATION_SECONDS}" 1209600
BW_PKG_CACHE_DIR='' resolve_pkg_cache_paths
check 'an empty BW_PKG_CACHE_DIR is the default' equals "${PKG_CACHE_BASE}" "/var/tmp/bw-cache-${_UID}"

# ── a chosen location, a real launch ─────────────────────────────────────
export BW_PKG_CACHE_DIR="${T}/cache"
fresh
resolve_pkg_cache_paths
check 'resolving creates nothing' missing "${T}/cache"
build_pkg_cache_mounts
GEN="${PKG_CACHE_DIR}"
check 'the base is created with mode 0700' equals "$(mode_of "${T}/cache")" 700
check 'the generation is created with mode 0700' equals "$(mode_of "${GEN}")" 700
check 'the pixi, uv and pip directories are created' all_dirs "${GEN}/pixi" "${GEN}/uv" "${GEN}/pip"
check 'the generation is bound read-write at its own path' bound "${GEN}"
check 'PIXI_CACHE_DIR points into it' env_has "PIXI_CACHE_DIR=${GEN}/pixi"
check 'UV_CACHE_DIR points into it' env_has "UV_CACHE_DIR=${GEN}/uv"
check 'PIP_CACHE_DIR points into it' env_has "PIP_CACHE_DIR=${GEN}/pip"
check 'only the generation is bound, not the base' equals "${#BWRAP_ARGS[@]}" 3
touch "${GEN}/pixi/kept"
fresh
resolve_pkg_cache_paths
build_pkg_cache_mounts
check 'a second launch uses the same directory' bound "${GEN}"
check 'and does not empty it' [ -e "${GEN}/pixi/kept" ]

# the host's own cache settings are not used: the sandbox gets its own
fresh
resolve_pkg_cache_paths
PIXI_CACHE_DIR=/tmp/pixi-cache-host UV_CACHE_DIR=/tmp/uv-host PIP_CACHE_DIR=/tmp/pip-host build_pkg_cache_mounts
check "the host's PIXI_CACHE_DIR is not passed on" env_has "PIXI_CACHE_DIR=${GEN}/pixi"
check "the host's UV_CACHE_DIR is not passed on" env_has "UV_CACHE_DIR=${GEN}/uv"

# ── a dry run changes nothing on the host ────────────────────────────────
export BW_PKG_CACHE_DIR="${T}/dry/cache"
fresh
resolve_pkg_cache_paths
# shellcheck disable=SC2034  # read by build_pkg_cache_mounts
DRY_RUN=1
build_pkg_cache_mounts
check 'a dry run creates no directory' missing "${T}/dry"
check 'a dry run still shows the mount' bound "${PKG_CACHE_DIR}"
check 'a dry run still shows the variables' env_has "PIXI_CACHE_DIR=${PKG_CACHE_DIR}/pixi"

# ── off, and refusals ────────────────────────────────────────────────────
fresh
BW_PKG_CACHE_DIR=none resolve_pkg_cache_paths
build_pkg_cache_mounts
check 'BW_PKG_CACHE_DIR=none mounts and sets nothing' nothing_set

( BW_PKG_CACHE_DIR=relative/dir resolve_pkg_cache_paths ) > /dev/null 2>&1
check 'a relative BW_PKG_CACHE_DIR is refused' failed $?
mkdir -p "${T}/home/.ssh"
( BW_PKG_CACHE_DIR="${T}/home/.ssh" resolve_pkg_cache_paths ) > /dev/null 2>&1
check 'a credential directory is refused' failed $?
( BW_PKG_CACHE_DIR="${T}/home/.ssh/cache" resolve_pkg_cache_paths ) > /dev/null 2>&1
check 'and so is one inside it' failed $?

mkdir -m 0755 "${T}/loose"
check 'a base with mode 0755 is not used' warns_unused "${T}/loose"
check 'and is not changed' equals "$(mode_of "${T}/loose")" 755
mkdir "${T}/target"
ln -s "${T}/target" "${T}/linked"
check 'a base that is a symlink is not used' warns_unused "${T}/linked"
check 'and nothing is created behind it' equals "$(ls -A "${T}/target")" ''
mkdir -m 0777 "${T}/open"
check 'a base in a directory that others can write to is not used' warns_unused "${T}/open/cache"
check 'and is not created there' missing "${T}/open/cache"
check 'a base whose parent is missing is not used' warns_unused "${T}/missing/cache"
check 'and the parent is not created' missing "${T}/missing"

# ── the whole launch (dry run of bwopencode2) ────────────────────────────
run() { # run [env VAR=VALUE ...] -- ARGS...: dry-run the launcher; sets OUT, RC
    local -a _env=()
    while [[ $# -gt 0 && "$1" != -- ]]; do
        _env+=("$1")
        shift
    done
    shift
    OUT="$(cd "${T}/work" && env -u XDG_CACHE_HOME -u PIXI_HOME -u PIXI_CACHE_DIR -u UV_CACHE_DIR \
        -u PIP_CACHE_DIR -u BW_PKG_CACHE_DIR HOME="${T}/home" HARNESS_OC2_BIN=/bin/true \
        ${_env[@]+"${_env[@]}"} "${HARNESS}" --dry-run --share-net "$@" 2> /dev/null)"
    RC=$?
}
run BW_PKG_CACHE_DIR="${T}/launch" --
check 'a launch succeeds' rc_is 0
check 'the launch binds a generation of the chosen cache' contains "${OUT}" "--bind ${T}/launch/g"
check 'the launch sets PIXI_CACHE_DIR' contains "${OUT}" "PIXI_CACHE_DIR=${T}/launch/g"
check 'the launch sets UV_CACHE_DIR' contains "${OUT}" "UV_CACHE_DIR=${T}/launch/g"
check 'the launch sets PIP_CACHE_DIR' contains "${OUT}" "PIP_CACHE_DIR=${T}/launch/g"
check 'a dry run of the launch creates no cache' missing "${T}/launch"
check 'the pixi home is not mounted inside the cache' absent "${OUT}" ".pixi ${T}/launch/g"
check 'the sandbox context says the cache is on local disk' contains "${OUT}" "on the host's local disk"
check 'the sandbox context gives the remedy for a damaged package' contains "${OUT}" 'pixi clean cache'
check 'the sandbox context says that HOME is RAM' contains "${OUT}" 'It is backed by RAM'
# shellcheck disable=SC2016  # the backticks are in the text that is looked for
check 'the sandbox context lists the variable names' contains "${OUT}" '`PIXI_CACHE_DIR`'
run BW_PKG_CACHE_DIR=none --
check 'with the cache off the launch succeeds' rc_is 0
check 'with the cache off PIXI_CACHE_DIR is not set' absent "${OUT}" 'PIXI_CACHE_DIR='
check 'with the cache off the context has no cache paragraph' absent "${OUT}" 'Package caches:'
run --
check 'the default launch uses /var/tmp/bw-cache-UID' contains "${OUT}" "--bind /var/tmp/bw-cache-${_UID}/g"

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
