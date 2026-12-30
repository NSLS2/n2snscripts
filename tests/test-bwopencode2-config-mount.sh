#!/usr/bin/env bash
# Tests for how bwopencode2 mounts the OpenCode 2 config files (the entries of
# ~/.config/opencode2/opencode, usually links into a dotfiles repository):
# a file in a directory that the working-directory mount shows is reached
# through a read-only view of that directory and a symlink, so a host rename
# or checkout does not leave the sandbox with a mount of a deleted file; any
# other file is mounted by itself, as before.
#
# Needs bash and bwrap.  Uses a temporary HOME and a stub OpenCode 2 binary,
# through --dry-run; the last test runs bwrap itself and is skipped when
# bwrap cannot start in a sandbox of its own.
# Run on any host:  tests/test-bwopencode2-config-mount.sh

# shellcheck disable=SC2016  # patterns are single quoted on purpose
set -uo pipefail
umask 022 # --opencode2-dir and the stub binary check modes

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
HARNESS="${ROOT}/tests/bwopencode2-harness"
T="$(mktemp -d "${TMPDIR:-/tmp}/bwopencode2-config-mount-test.XXXXXX")"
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
contains() { grep -qF -- "$2" <<< "$1"; }
no_symlink_at() { ! grep -qE -- "--symlink [^ ]+ $2( |$)" <<< "$1"; }
lacks() { ! grep -qF -- "$2" <<< "$1"; }
rc_is() { [[ "${RC}" -eq "$1" ]]; }

HOME_DIR="${T}/home"
CONF="${HOME_DIR}/.config/opencode2/opencode"
WORK="${T}/work"
DOTS="${WORK}/dotfiles/config/opencode2"
SANDBOX_CONF="${HOME_DIR}/.config/opencode"
VIEW_ROOT="${HOME_DIR}/.config/.bw-config-src"

mkdir -p "${CONF}" "${DOTS}/plugins" "${WORK}/.opencode" "${T}/oc2" "${T}/outside"
echo '{}' > "${DOTS}/opencode.json"
echo '{}' > "${DOTS}/cli.json"
echo '{}' > "${T}/outside/other.json"
echo '{}' > "${WORK}/.opencode/hidden.json"
printf '#!/bin/sh\necho "opencode v2.2.7"\n' > "${T}/oc2/opencode.exe"
chmod +x "${T}/oc2/opencode.exe"
ln -s "${DOTS}/opencode.json" "${CONF}/opencode.json"
ln -s "${DOTS}/cli.json" "${CONF}/cli.json"
ln -s "${DOTS}/plugins" "${CONF}/plugins"
ln -s "${T}/outside/other.json" "${CONF}/other.json"
ln -s "${WORK}/.opencode/hidden.json" "${CONF}/hidden.json"
mkdir -p "${WORK}/.opencode/sub"
echo '{}' > "${WORK}/.opencode/sub/deep.json"
ln -s "${WORK}/.opencode/sub/deep.json" "${CONF}/deep.json"
echo '{}' > "${WORK}/root.json"
ln -s "${WORK}/root.json" "${CONF}/root.json"
ln -s "${DOTS}/opencode.json" "${CONF}/settings.json"

# run: dry-run the launcher from the working directory; sets OUT and RC.
run() {
    OUT="$(cd "${WORK}" && env -u OPENCODE_PASSWORD -u OPENCODE_SERVER_PASSWORD \
        -u OPENCODE2_DB_GUARD -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u XDG_CACHE_HOME \
        HOME="${HOME_DIR}" BW_PKG_CACHE_DIR=none HARNESS_OC2_BIN="${T}/oc2/opencode.exe" \
        ${RUN_ENV[@]+"${RUN_ENV[@]}"} \
        "${HARNESS}" --dry-run --share-net ${RUN_ARGS[@]+"${RUN_ARGS[@]}"} 2> "${T}/err")"
    RC=$?
}
RUN_ENV=()
RUN_ARGS=()

# The launcher prints the bwrap command one argument group per line; squeeze
# the line breaks so a group can be searched for as one string.
flat() { tr -s ' \\\n' ' ' <<< "$1"; }

run
check 'the dry run succeeds' rc_is 0
CMD="$(flat "${OUT}")"
HASH_DIR="$(grep -o -- "--ro-bind ${DOTS} ${VIEW_ROOT}/[0-9a-f]\{16\}" <<< "${CMD}" | awk '{print $3}')"

# ── a file in the working tree: directory view and symlink ───────────────

check 'its directory is mounted read-only in a private place' test -n "${HASH_DIR}"
check '... once, for two files' test "$(grep -o -- "--ro-bind ${DOTS} " <<< "${CMD}" | wc -l)" -eq 1
check 'opencode.json is a symlink into that view' \
    contains "${CMD}" "--symlink ${HASH_DIR}/opencode.json ${SANDBOX_CONF}/opencode.json"
check 'cli.json is a symlink into the same view' \
    contains "${CMD}" "--symlink ${HASH_DIR}/cli.json ${SANDBOX_CONF}/cli.json"
check 'neither file is mounted by itself' lacks "${CMD}" "--ro-bind ${DOTS}/opencode.json"
check '... nor the other' lacks "${CMD}" "--ro-bind ${DOTS}/cli.json"
check 'the view is made after the config directory exists' \
    test "$(grep -bo -- "--dir ${SANDBOX_CONF} " <<< "${CMD}" | head -1 | cut -d: -f1)" -lt \
    "$(grep -bo -- "--symlink ${HASH_DIR}/opencode.json" <<< "${CMD}" | head -1 | cut -d: -f1)"

# ── everything else is as before ─────────────────────────────────────────

check 'a file outside the working tree is mounted by itself' \
    contains "${CMD}" "--ro-bind ${T}/outside/other.json ${SANDBOX_CONF}/other.json"
check '... with no symlink' no_symlink_at "${CMD}" "${SANDBOX_CONF}/other.json"
check 'a directory entry is mounted by itself' \
    contains "${CMD}" "--ro-bind ${DOTS}/plugins ${SANDBOX_CONF}/plugins"
check 'a file in a directory the launcher replaces is mounted by itself' \
    contains "${CMD}" "--ro-bind ${WORK}/.opencode/hidden.json ${SANDBOX_CONF}/hidden.json"
check '... and that directory is not shown a second time' lacks "${CMD}" "--ro-bind ${WORK}/.opencode ${VIEW_ROOT}"
check 'a file deeper inside such a directory is mounted by itself too' \
    contains "${CMD}" "--ro-bind ${WORK}/.opencode/sub/deep.json ${SANDBOX_CONF}/deep.json"
check 'a file at the root of the working-directory mount is mounted by itself' \
    contains "${CMD}" "--ro-bind ${WORK}/root.json ${SANDBOX_CONF}/root.json"
check 'a link named differently from its file uses the file name in the view' \
    contains "${CMD}" "--symlink ${HASH_DIR}/opencode.json ${SANDBOX_CONF}/settings.json"

# A config directory inside the working tree: a symlink cannot replace what is
# there, so the files are mounted by themselves.
mkdir -p "${WORK}/xdg/opencode2/opencode"
ln -s "${DOTS}/opencode.json" "${WORK}/xdg/opencode2/opencode/opencode.json"
RUN_ENV=("XDG_CONFIG_HOME=${WORK}/xdg")
run
RUN_ENV=()
CMD_XDG="$(flat "${OUT}")"
check 'a config directory inside the working tree: the file is mounted by itself' \
    contains "${CMD_XDG}" "--ro-bind ${DOTS}/opencode.json ${WORK}/xdg/opencode/opencode.json"
check '... with no symlink' no_symlink_at "${CMD_XDG}" "${WORK}/xdg/opencode/opencode.json"
rm -rf "${WORK}/xdg"
run

# ── with no file in the working tree there is no view ────────────────────

rm "${CONF}/opencode.json" "${CONF}/cli.json" "${CONF}/settings.json"
ln -s "${T}/outside/other.json" "${CONF}/opencode.json"
run
CMD="$(flat "${OUT}")"
check 'without a file in the working tree no view is made' lacks "${CMD}" "${VIEW_ROOT}"
check '... and the files are mounted as before' \
    contains "${CMD}" "--ro-bind ${T}/outside/other.json ${SANDBOX_CONF}/opencode.json"

# ── a link on the host at the config file's place in the sandbox ─────────

# On the host ~/.config/opencode/opencode.json can be a dotfiles link into the
# working tree (the OpenCode 1 config).  The sandbox's config directory is
# fresh, so that link is not there: the place must not be resolved through it.
mkdir -p "${SANDBOX_CONF}"
echo '{}' > "${WORK}/v1.json"
ln -s "${WORK}/v1.json" "${SANDBOX_CONF}/opencode.json"
ln -sf "${DOTS}/opencode.json" "${CONF}/opencode.json"
run
CMD_HL="$(flat "${OUT}")"
check 'a link on the host at the place does not stop the view' \
    contains "${CMD_HL}" "--symlink ${HASH_DIR}/opencode.json ${SANDBOX_CONF}/opencode.json"
check '... and the file is not mounted by itself' lacks "${CMD_HL}" "--ro-bind ${DOTS}/opencode.json"
rm -rf "${SANDBOX_CONF}" "${WORK}/v1.json"
ln -sf "${T}/outside/other.json" "${CONF}/opencode.json"

# ── a mount made after the config mount is seen ──────────────────────────

# The view is decided once every other mount is known: a --ro-path of
# something inside the directory (a later mount there) sends the files back to
# the mounts by themselves.
ln -sf "${DOTS}/opencode.json" "${CONF}/opencode.json"
ln -s "${DOTS}/cli.json" "${CONF}/cli.json"
RUN_ARGS=(--ro-path "${DOTS}/plugins")
run
RUN_ARGS=()
CMD_LATE="$(flat "${OUT}")"
check 'with a later mount inside the directory the file is mounted by itself' \
    contains "${CMD_LATE}" "--ro-bind ${DOTS}/opencode.json ${SANDBOX_CONF}/opencode.json"
check '... and no view is made' lacks "${CMD_LATE}" "${VIEW_ROOT}"
run
CMD="$(flat "${OUT}")"
check 'without it the view is made again' contains "${CMD}" "--symlink ${HASH_DIR}/opencode.json ${SANDBOX_CONF}/opencode.json"
# The context shows the home directory as ~.
# shellcheck disable=SC2088  # a literal ~ is what is looked for
check 'the sandbox context lists the view' contains "${OUT}" '~/.config/.bw-config-src/'
rm "${CONF}/opencode.json" "${CONF}/cli.json"
ln -s "${T}/outside/other.json" "${CONF}/opencode.json"

# ── an explicit mount of the config file or its directory wins ───────────

# A --rw-path (or --ro-path) of the file, or of the directory above it, is made
# after the config mounts and replaces them, as it always did: the file is then
# not mounted from the config, and nothing is made inside the host directory.
ln -sf "${DOTS}/opencode.json" "${CONF}/opencode.json"
mkdir -p "${SANDBOX_CONF}"
echo '{"own":true}' > "${SANDBOX_CONF}/opencode.json"
no_bind_at() { ! grep -qE -- "--ro-bind [^ ]+ $2( |$)" <<< "$1"; }
for _what in "${SANDBOX_CONF}" "${SANDBOX_CONF}/opencode.json"; do
    RUN_ARGS=(--rw-path "${_what}")
    run
    RUN_ARGS=()
    CMD_RW="$(flat "${OUT}")"
    check "with --rw-path ${_what#"${T}/"} the dry run succeeds" rc_is 0
    check '... it is mounted read-write as given' contains "${CMD_RW}" "--bind ${_what} ${_what}"
    check '... the config file is not made a link' no_symlink_at "${CMD_RW}" "${SANDBOX_CONF}/opencode.json"
    check '... nor mounted over it' no_bind_at "${CMD_RW}" "${SANDBOX_CONF}/opencode.json"
done
# The same when the config directory is written with ".." and a trailing slash
# (XDG_CONFIG_HOME): the mount's destination is canonical, the link's place is not.
RUN_ARGS=(--rw-path "${SANDBOX_CONF}")
RUN_ENV=("XDG_CONFIG_HOME=${HOME_DIR}/x/../.config/")
run
RUN_ARGS=()
RUN_ENV=()
CMD_RW="$(flat "${OUT}")"
check 'with a config directory written with ".." the --rw-path still wins' rc_is 0
check '... the config file is not made a link' \
    no_symlink_at "${CMD_RW}" "${HOME_DIR}/x/../.config//opencode/opencode.json"
check '... nor mounted over it' \
    no_bind_at "${CMD_RW}" "${HOME_DIR}/x/../.config//opencode/opencode.json"
rm -rf "${SANDBOX_CONF}"
rm "${CONF}/opencode.json"
ln -s "${T}/outside/other.json" "${CONF}/opencode.json"
run

# mounted_over SETUP PATH: run _config_mounted_over for PATH after SETUP.
mounted_over_rc() {
    bash -c 'source "$1/bin/bwopencode2"; set +eu; eval "$2"; _config_mounted_over "$3"' \
        sh "${ROOT}" "$1" "$2" > /dev/null 2>&1
}
mounted_over() { mounted_over_rc "$@"; }
not_mounted_over() {
    local _rc=0
    mounted_over_rc "$@" || _rc=$?
    [[ "${_rc}" -eq 1 ]]
}
check 'a later mount at the place covers it' \
    mounted_over 'OC2_CONFIG_MOUNT_MARK=0; BWRAP_ARGS=(--bind /x /h/.config/opencode/a.json)' /h/.config/opencode/a.json
check 'a later mount at a directory above covers it' \
    mounted_over 'OC2_CONFIG_MOUNT_MARK=0; BWRAP_ARGS=(--bind /x /h/.config/opencode)' /h/.config/opencode/a.json
check 'a mount made before the config mount does not' \
    not_mounted_over 'BWRAP_ARGS=(--bind /x /h/.config/opencode --dir /y); OC2_CONFIG_MOUNT_MARK=3' /h/.config/opencode/a.json
check 'a --dir does not replace anything' \
    not_mounted_over 'OC2_CONFIG_MOUNT_MARK=0; BWRAP_ARGS=(--dir /h/.config/opencode)' /h/.config/opencode/a.json
check 'the source of a bind does not count' \
    not_mounted_over 'OC2_CONFIG_MOUNT_MARK=0; BWRAP_ARGS=(--bind /h/.config/opencode /z)' /h/.config/opencode/a.json
check 'a mount of a sibling does not' \
    not_mounted_over 'OC2_CONFIG_MOUNT_MARK=0; BWRAP_ARGS=(--bind /x /h/.config/opencode/b.json)' /h/.config/opencode/a.json

# ── where a symlink cannot go ────────────────────────────────────────────

# fits SETUP DEST: run _config_link_fits for DEST in a shell that has sourced
# the launcher, with the working-directory mount at /w, after SETUP.
fits_rc() {
    bash -c 'source "$1/bin/bwopencode2"; set +eu; _BIND_DIR=/w; eval "$2"; _config_link_fits "$3"' \
        sh "${ROOT}" "$1" "$2" > /dev/null 2>&1
}
# Status 0 is a yes and 1 the function's no; a missing function is neither.
fits() { fits_rc "$@"; }
not_fits() {
    local _rc=0
    fits_rc "$@" || _rc=$?
    [[ "${_rc}" -eq 1 ]]
}
check 'a free place fits a symlink' fits ':' /h/.config/opencode/y.json
check 'a place that is already a mount destination does not' \
    not_fits 'BWRAP_ARGS=(--ro-bind /a /h/.config/opencode/x.json)' /h/.config/opencode/x.json
check 'a place with a mount below it does not' \
    not_fits 'BWRAP_ARGS=(--tmpfs /h/.config/opencode/x.json/sub)' /h/.config/opencode/x.json
check 'a place in the working tree does not' not_fits ':' /w/c/opencode/y.json
check 'a place in the working tree written with ".." does not' not_fits ':' /h/../w/c/y.json
check 'a place that is a --ro-path does not' \
    not_fits 'EXTRA_RO_PATHS=(/h/.config/opencode/z.json)' /h/.config/opencode/z.json
check 'a place that is a --rw-path does not' \
    not_fits 'EXTRA_RW_PATHS=(/h/.config/opencode/z.json)' /h/.config/opencode/z.json
check 'a --ro-path of another file does not matter' \
    fits 'EXTRA_RO_PATHS=(/h/.config/opencode/other.json)' /h/.config/opencode/z.json

# plain_rc SETUP DIR: run _config_dir_is_plain_workdir_tree for DIR (working
# directory /w) after SETUP.  Status 0 is a yes and 1 the function's no.
plain_rc() {
    bash -c 'source "$1/bin/bwopencode2"; set +eu; _BIND_DIR=/w; eval "$2"; _config_dir_is_plain_workdir_tree "$3"' \
        sh "${ROOT}" "$1" "$2" > /dev/null 2>&1
}
plain() { plain_rc "$@"; }
not_plain() {
    local _rc=0
    plain_rc "$@" || _rc=$?
    [[ "${_rc}" -eq 1 ]]
}
check 'a directory in the working tree is plain' plain ':' /w/d
check 'the working-directory root itself is not used' not_plain ':' /w
check 'a directory outside the working tree is not plain' not_plain ':' /x/d
check 'the source of a bind at the directory does not count' \
    plain 'BWRAP_ARGS=(--ro-bind /w/d/plugins /h/.config/opencode/plugins)' /w/d
check 'a mount below the directory does not make it plain' \
    not_plain 'BWRAP_ARGS=(--tmpfs /w/d/sub)' /w/d
check 'a mount at the directory does not make it plain' \
    not_plain 'BWRAP_ARGS=(--ro-bind /a /w/d)' /w/d
check 'a directory above it that is replaced does not make it plain' \
    not_plain 'BWRAP_ARGS=(--tmpfs /w/d)' /w/d/e
check 'a mount at a directory beside it does not matter' \
    plain 'BWRAP_ARGS=(--tmpfs /w/other)' /w/d/e

# ── the mounts themselves ────────────────────────────────────────────────

if ! (cd "${T}" && /usr/bin/bwrap --ro-bind / / --dev /dev true) > /dev/null 2>&1; then
    printf 'skip  a rename on the host is seen through the view (bwrap cannot start here)\n'
else
    PV="${T}/real"
    mkdir -p "${PV}/dir" "${PV}/conf" "${PV}/view"
    echo '{"v":1}' > "${PV}/dir/opencode.json"
    # The two ways side by side: a file mounted by itself, and the view.
    RESULT="$(/usr/bin/bwrap --ro-bind / / --dev /dev --bind "${PV}" "${PV}" \
        --ro-bind "${PV}/dir/opencode.json" "${PV}/conf/by-file.json" \
        --ro-bind "${PV}/dir" "${PV}/view" \
        --symlink "${PV}/view/opencode.json" "${PV}/conf/by-view.json" \
        /bin/sh -c '
            echo "{\"v\":2}" > "$1/dir/new.tmp" && mv "$1/dir/new.tmp" "$1/dir/opencode.json"
            printf "file=%s view=%s " "$(cat "$1/conf/by-file.json")" "$(cat "$1/conf/by-view.json")"
            if echo x > "$1/conf/by-view.json" 2> /dev/null; then echo writable; else echo read-only; fi' \
        sh "${PV}" 2>&1)"
    check 'after a rename on the host the view shows the new file' contains "${RESULT}" 'view={"v":2}'
    check '... and a file mounted by itself still shows the old one' contains "${RESULT}" 'file={"v":1}'
    check 'the view cannot be written through' contains "${RESULT}" 'read-only'
fi

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
