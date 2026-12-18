#!/usr/bin/env bash
# Tests for the package cache that the launchers mount on local disk and point
# pixi, uv, pip and ruff at (BW_PKG_CACHE_DIR, resolve_pkg_cache_paths and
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
# The modes of the directories made below decide which parents are "private", so the
# tests must not depend on the umask of whoever runs them (002 is common on hosts).
umask 022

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
mkdir -p "${T}/home" "${T}/work" "${T}/home/.config/opencode2/opencode"
# bwopencode2 needs a minimal OpenCode config; a host without
# /etc/opencode/opencode.json{,c} has none, so the dry runs below bring their own
echo '{}' > "${T}/home/.config/opencode2/opencode/opencode.json"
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
# refuses DIR [DRY]: with BW_PKG_CACHE_DIR=DIR the launch stops (exit 1) with an error
# that names both ways out, and nothing continues; DRY=1 is a --dry-run.  It runs in a
# subshell so that the exit and the setting do not reach the other checks.
refuses() {
    local _err _rc
    fresh
    _err="$( (
        BW_PKG_CACHE_DIR="$1"
        DRY_RUN="${2:-0}"
        resolve_pkg_cache_paths
        build_pkg_cache_mounts
        echo "CONTINUED" >&2
    ) 2>&1 > /dev/null)"
    _rc=$?
    [[ "${_rc}" -eq 1 ]] || return 1
    [[ "${_err}" == *"Error: the package cache cannot be used"* && "${_err}" == *"BW_PKG_CACHE_DIR=none"* &&
        "${_err}" != *CONTINUED* ]]
}

refuses_dry_loose() { refuses "${T}/loose-dry" 1; }
refuses_dry_linked() { refuses "${T}/linked-dry" 1; }
refuses_dry_missing() { refuses "${T}/missing-dry/cache" 1; }
mkdir -m 0755 "${T}/loose-dry"
mkdir "${T}/target-dry"
ln -s "${T}/target-dry" "${T}/linked-dry"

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
check 'the pixi, uv, pip and ruff directories are created' all_dirs "${GEN}/pixi" "${GEN}/uv" "${GEN}/pip" "${GEN}/ruff"
check 'the generation is bound read-write at its own path' bound "${GEN}"
check 'PIXI_CACHE_DIR points into it' env_has "PIXI_CACHE_DIR=${GEN}/pixi"
check 'UV_CACHE_DIR points into it' env_has "UV_CACHE_DIR=${GEN}/uv"
check 'PIP_CACHE_DIR points into it' env_has "PIP_CACHE_DIR=${GEN}/pip"
check 'RUFF_CACHE_DIR points into it' env_has "RUFF_CACHE_DIR=${GEN}/ruff"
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
PIXI_CACHE_DIR=/tmp/pixi-cache-host UV_CACHE_DIR=/tmp/uv-host PIP_CACHE_DIR=/tmp/pip-host \
    RUFF_CACHE_DIR=/tmp/ruff-host build_pkg_cache_mounts
check "the host's PIXI_CACHE_DIR is not passed on" env_has "PIXI_CACHE_DIR=${GEN}/pixi"
check "the host's UV_CACHE_DIR is not passed on" env_has "UV_CACHE_DIR=${GEN}/uv"
check "the host's RUFF_CACHE_DIR is not passed on" env_has "RUFF_CACHE_DIR=${GEN}/ruff"

# ── a dry run changes nothing on the host ────────────────────────────────
mkdir -m 0700 "${T}/dry"
export BW_PKG_CACHE_DIR="${T}/dry/cache"
fresh
resolve_pkg_cache_paths
# shellcheck disable=SC2034  # read by build_pkg_cache_mounts
DRY_RUN=1
build_pkg_cache_mounts
check 'a dry run creates no directory' missing "${T}/dry/cache"
check 'a dry run still shows the mount' bound "${PKG_CACHE_DIR}"
check 'a dry run still shows the variables' env_has "PIXI_CACHE_DIR=${PKG_CACHE_DIR}/pixi"

# a dry run does not report a launch as fine that the real one stops
check 'a dry run stops for a base with mode 0755 that exists' refuses_dry_loose
check 'a dry run stops for a base that is a symlink' refuses_dry_linked
check 'a dry run stops for a missing parent' refuses_dry_missing

# a session can leave a symlink or a file where a directory belongs
refuses_gen_symlink() { # the generation itself is a symlink, DRY=$1
    BW_PKG_CACHE_DIR="${T}/gen-link" resolve_pkg_cache_paths
    rm -rf "${T}/gen-link"
    mkdir -m 0700 "${T}/gen-link"
    mkdir -p "${T}/gen-target"
    ln -s "${T}/gen-target" "${PKG_CACHE_DIR}"
    refuses "${T}/gen-link" "$1"
}
refuses_sub_file() { # a subdirectory is a regular file, DRY=$1
    BW_PKG_CACHE_DIR="${T}/sub-file" resolve_pkg_cache_paths
    rm -rf "${T}/sub-file"
    mkdir -m 0700 "${T}/sub-file"
    mkdir -m 0700 "${PKG_CACHE_DIR}"
    : > "${PKG_CACHE_DIR}/pixi"
    refuses "${T}/sub-file" "$1"
}
refuses_sub_link() { # a subdirectory is a symlink, DRY=$1
    BW_PKG_CACHE_DIR="${T}/sub-link" resolve_pkg_cache_paths
    rm -rf "${T}/sub-link"
    mkdir -m 0700 "${T}/sub-link"
    mkdir -m 0700 "${PKG_CACHE_DIR}"
    ln -s "${T}/gen-target" "${PKG_CACHE_DIR}/uv"
    refuses "${T}/sub-link" "$1"
}
check 'a generation that is a symlink stops a dry run' refuses_gen_symlink 1
check 'and a real launch' refuses_gen_symlink 0
check 'a subdirectory that is a file stops a dry run' refuses_sub_file 1
check 'and a real launch' refuses_sub_file 0
check 'a subdirectory that is a symlink stops a dry run' refuses_sub_link 1
check 'and a real launch' refuses_sub_link 0

# the pixi home is read-only in the sandbox, so a cache inside it could not be written to
mkdir -m 0755 "${T}/pixi-home"
refuses_in_pixi_home() { PIXI_HOME_DIR="${T}/pixi-home" refuses "${T}/pixi-home/cache" "$1"; }
check 'a cache inside the pixi home stops a dry run' refuses_in_pixi_home 1
check 'and a real launch' refuses_in_pixi_home 0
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
check 'a base with mode 0755 stops the launch' refuses "${T}/loose"
check 'and is not changed' equals "$(mode_of "${T}/loose")" 755
mkdir "${T}/target"
ln -s "${T}/target" "${T}/linked"
check 'a base that is a symlink stops the launch' refuses "${T}/linked"
check 'and nothing is created behind it' equals "$(ls -A "${T}/target")" ''
mkdir -m 0777 "${T}/open"
check 'a base whose parent is missing stops the launch' refuses "${T}/missing/cache"
check 'and the parent is not created' missing "${T}/missing"

# how much is checked depends on who chose the directory
mounted() { # mounted DIR: with BW_PKG_CACHE_DIR=DIR the cache is created and mounted
    fresh
    BW_PKG_CACHE_DIR="$1" resolve_pkg_cache_paths
    build_pkg_cache_mounts 2> /dev/null
    bound "${PKG_CACHE_DIR}"
}
warns_open_parent() { # a chosen path in an open directory: used, and the launch says what it means
    local _err
    fresh
    _err="$( (
        BW_PKG_CACHE_DIR="$1"
        resolve_pkg_cache_paths
        build_pkg_cache_mounts
        bound "${PKG_CACHE_DIR}" || echo "NOT MOUNTED" >&2
    ) 2>&1 > /dev/null)"
    [[ "${_err}" == *"can be written to by other users"* && "${_err}" == *"can run code in this sandbox"* && "${_err}" != *"NOT MOUNTED"* ]]
}
check 'a chosen base in a directory that others can write to is used, with a warning' warns_open_parent "${T}/open/cache"
check 'and it is created there, mode 0700' equals "$(mode_of "${T}/open/cache")" 700
ln -s "${T}/open" "${T}/open-link"
check 'a chosen base below a symlinked parent is used, with a warning' warns_open_parent "${T}/open-link/cache2"
silent_mount() { # silent_mount DIR: created and mounted, and the launch says nothing
    local _err
    fresh
    BW_PKG_CACHE_DIR="$1" resolve_pkg_cache_paths
    _err="$(build_pkg_cache_mounts 2>&1 > /dev/null)"
    [[ -z "${_err}" ]]
}
check 'a chosen base in a private directory is used without a warning' silent_mount "${T}/cache-plain"
check 'and the cache is there' [ -d "${T}/cache-plain" ]
cache_beside_pixi_home() { ( PIXI_HOME_DIR="${T}/pixi-home" silent_mount "${T}/beside-pixi-home" ); }
check 'a cache beside the pixi home is used' cache_beside_pixi_home
# shellcheck disable=SC2034  # PIXI_HOME_DIR and EXTRA_RW_PATHS are read by the library
cache_in_writable_pixi_home() {
    local PIXI_HOME_DIR="${T}/pixi-home"
    local -a EXTRA_RW_PATHS=("${T}/pixi-home")
    silent_mount "${T}/pixi-home/cache-rw"
}
check 'a cache inside a pixi home made writable with --rw-path is used' cache_in_writable_pixi_home
# the default is refused in the same place: make the resolved default point there
default_in_open_dir() {
    local _err _rc
    _err="$( (
        fresh
        unset BW_PKG_CACHE_DIR
        resolve_pkg_cache_paths
        PKG_CACHE_BASE="${T}/open/default-cache"
        PKG_CACHE_DIR="${PKG_CACHE_BASE}/g1"
        build_pkg_cache_mounts
        echo "CONTINUED" >&2
    ) 2>&1 > /dev/null)"
    _rc=$?
    [[ "${_rc}" -eq 1 ]] || return 1
    [[ "${_err}" == *"is not a private or sticky directory"* && "${_err}" != *CONTINUED* ]]
}
check 'the default location stops the launch in a directory that others can write to' default_in_open_dir
check 'and is not created there' missing "${T}/open/default-cache"

# a generation that is, or contains, a blocked location is not mounted
BW_PKG_CACHE_DIR="${T}/blocked" resolve_pkg_cache_paths
mkdir -m 0700 "${T}/blocked"
mkdir -p "${PKG_CACHE_DIR}/store"
rmdir "${T}/home/.ssh"
ln -s "${PKG_CACHE_DIR}/store" "${T}/home/.ssh"
check 'a generation that contains the target of ~/.ssh stops the launch' refuses "${T}/blocked"
# The launchers run under set -e.  This runs in a fresh bash, because bash ignores set -e
# inside a function that was called as the condition of an if (as check does), even in a
# subshell that sets it again.
errexit_run() { # errexit_run DIR: build under set -e; sets EOUT and ERC
    EOUT="$(BW_PKG_CACHE_DIR="$1" bash -c '
        set -euo pipefail
        source "$1/lib/bwrap_sandbox_lib.sh"
        _HOME="${HOME}"
        BWRAP_ARGS=()
        SANDBOX_ENV=()
        DRY_RUN=0
        resolve_pkg_cache_paths
        build_pkg_cache_mounts
        echo "CONTINUED binds=${#BWRAP_ARGS[@]} env=${#SANDBOX_ENV[@]}"
    ' _ "${ROOT}" 2>&1)"
    ERC=$?
}
errexit_run "${T}/errexit-good"
check 'a usable cache goes on under set -e' equals "${EOUT}" "CONTINUED binds=3 env=4"
errexit_run "${T}/blocked"
check 'a refused generation stops a launch that runs under set -e, with the error' \
    contains "${EOUT}" "Error: the package cache cannot be used"
check 'and does not go on' absent "${EOUT}" CONTINUED
check 'with exit status 1' equals "${ERC}" 1
rm "${T}/home/.ssh"

# ── the whole launch (dry run of bwopencode2) ────────────────────────────
run() { # run [env VAR=VALUE ...] -- ARGS...: dry-run the launcher; sets OUT, RC
    local -a _env=()
    while [[ $# -gt 0 && "$1" != -- ]]; do
        _env+=("$1")
        shift
    done
    shift
    OUT="$(cd "${T}/work" && env -u XDG_CACHE_HOME -u PIXI_HOME -u PIXI_CACHE_DIR -u UV_CACHE_DIR \
        -u PIP_CACHE_DIR -u RUFF_CACHE_DIR -u BW_PKG_CACHE_DIR HOME="${T}/home" HARNESS_OC2_BIN=/bin/true \
        ${_env[@]+"${_env[@]}"} "${HARNESS}" --dry-run --share-net "$@" 2> "${T}/err")"
    RC=$?
    ERR="$(cat "${T}/err")"
}
run BW_PKG_CACHE_DIR="${T}/launch" --
check 'a launch succeeds' rc_is 0
check 'the launch binds a generation of the chosen cache' contains "${OUT}" "--bind ${T}/launch/g"
check 'the launch sets PIXI_CACHE_DIR' contains "${OUT}" "PIXI_CACHE_DIR=${T}/launch/g"
check 'the launch sets UV_CACHE_DIR' contains "${OUT}" "UV_CACHE_DIR=${T}/launch/g"
check 'the launch sets PIP_CACHE_DIR' contains "${OUT}" "PIP_CACHE_DIR=${T}/launch/g"
check 'the launch sets RUFF_CACHE_DIR' contains "${OUT}" "RUFF_CACHE_DIR=${T}/launch/g"
check 'a dry run of the launch creates no cache' missing "${T}/launch"
check 'the pixi home is not mounted inside the cache' absent "${OUT}" ".pixi ${T}/launch/g"
check 'the sandbox context says the cache is on local disk' contains "${OUT}" "on the host's local disk"
check 'the sandbox context gives the remedy for a damaged package' contains "${OUT}" 'pixi clean cache'
check 'the sandbox context says that HOME is RAM' contains "${OUT}" 'It is backed by RAM'
# shellcheck disable=SC2016  # the backticks are in the text that is looked for
check 'the sandbox context lists the variable names' contains "${OUT}" '`PIXI_CACHE_DIR`'
BW_PKG_CACHE_DIR="${T}/launch-blocked" resolve_pkg_cache_paths
mkdir -m 0700 "${T}/launch-blocked"
mkdir -p "${PKG_CACHE_DIR}/store"
ln -s "${PKG_CACHE_DIR}/store" "${T}/home/.ssh"
run BW_PKG_CACHE_DIR="${T}/launch-blocked" --
rm "${T}/home/.ssh"
check 'a launch with a generation that holds a blocked path stops' rc_is 1
check 'with the error that names the way out' contains "${ERR}" 'BW_PKG_CACHE_DIR=none'
check 'and starts nothing' absent "${OUT}" 'PIXI_CACHE_DIR='
run BW_PKG_CACHE_DIR="${T}/loose-dry" --
check 'a dry run of a launch stops for a base with mode 0755' rc_is 1
check 'with the error that names the way out' contains "${ERR}" 'BW_PKG_CACHE_DIR=none'
# a path in the sandbox context goes through the same cleaning as the others
run BW_PKG_CACHE_DIR="${T}/we\`ird" --
CTXLINE="$(grep -F 'Package caches:' <<< "${OUT}")"
check 'a launch with a backtick in the cache path succeeds' rc_is 0
check 'the sandbox context shows it with the backtick replaced' contains "${CTXLINE}" "${T}/we?ird"
check 'and not as it is, which would end the code span' absent "${CTXLINE}" 'we`ird'
run PIXI_HOME="${T}/pixi-home" BW_PKG_CACHE_DIR="${T}/pixi-home/cache" --
check 'a launch with the cache inside the pixi home stops' rc_is 1
check 'and says why' contains "${ERR}" 'inside the pixi home'
run BW_PKG_CACHE_DIR=none --
check 'with the cache off the launch succeeds' rc_is 0
check 'with the cache off PIXI_CACHE_DIR is not set' absent "${OUT}" 'PIXI_CACHE_DIR='
check 'with the cache off the context has no cache paragraph' absent "${OUT}" 'Package caches:'
# the default base is under /var/tmp, which the launch checks (even in a dry run): a host
# without a usable one (a minimal container, a sandbox) stops the launch, as it should
if _net_dir_is_trusted_parent /var/tmp; then
    run --
    check 'the default launch uses /var/tmp/bw-cache-UID' contains "${OUT}" "--bind /var/tmp/bw-cache-${_UID}/g"
else
    run --
    check 'without a usable /var/tmp the default launch stops, with the way out' rc_is 1
    check 'and says why' contains "${ERR}" 'BW_PKG_CACHE_DIR=none'
fi

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
