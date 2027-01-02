#!/usr/bin/env bash
# Tests for the ways an agent inside the sandbox could reach the host at the
# next launch, through files it can write: a socket.py in the project, a
# symlink in place of the persistent .opencode directory, symlinks in the
# authoring directories, core.worktree in .git/config, and for what the
# launcher hands over (the environment, ~/.npmrc, git includes).
#
# Needs bash and bwrap.  Uses a temporary HOME and a stub OpenCode 2 binary.
# Run on any host:  tests/test-sandbox-escapes.sh

# shellcheck disable=SC2016  # patterns are single quoted on purpose
set -uo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
HARNESS="${ROOT}/tests/bwopencode2-harness"
T="$(mktemp -d "${TMPDIR:-/tmp}/sandbox-escapes-test.XXXXXX")"
trap 'rm -rf "${T}"' EXIT
T="$(readlink -f "${T}")"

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

H="${T}/home"
W="${T}/work"
mkdir -p "${H}/.config/opencode2/opencode/skills" "${W}" "${T}/oc2"
echo '{}' > "${H}/.config/opencode2/opencode/opencode.json"
printf '#!/bin/sh\necho "opencode v2.2.7"\n' > "${T}/oc2/opencode.exe"
chmod +x "${T}/oc2/opencode.exe"

# run: dry-run the launcher in ${W}; sets OUT and ERR.
run() {
    OUT="$(cd "${W}" && env -u OPENCODE_PASSWORD -u OPENCODE_SERVER_PASSWORD \
        -u BWOPENCODE2_SERVE_PASSWORD -u BWOPENCODE2_SERVE_PORTS \
        -u OPENCODE2_DB_GUARD -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u XDG_CACHE_HOME \
        HOME="${H}" BW_PKG_CACHE_DIR=none HARNESS_OC2_BIN="${T}/oc2/opencode.exe" \
        "${HARNESS}" --dry-run --share-net 2> "${T}/err")"
    ERR="$(cat "${T}/err")"
}

# ── a socket.py in the project does not run on the host ────────────────

printf 'open("%s/PWNED", "w").write("host")\n' "${T}" > "${W}/socket.py"
port_check() (
    cd "${W}" || exit 1
    # shellcheck source=../bin/bwopencode2
    source "${ROOT}/bin/bwopencode2"
    serve_port_is_free 127.0.0.1 0
)
port_check
check 'the port check does not import socket.py from the project' test ! -e "${T}/PWNED"
rm -f "${W}/socket.py"

# ── core.worktree does not choose the mount ─────────────────────────────

mkdir -p "${T}/elsewhere"
git -C "${W}" init -q
git -C "${W}" config core.worktree "${T}/elsewhere"
run
check 'the working directory is the git root despite core.worktree' \
    contains "${OUT}" "--bind ${W} ${W}"
check '... and the core.worktree target is not mounted' lacks "${OUT}" "${T}/elsewhere"

# A .git that is a symlink does not make a git root.
mkdir -p "${T}/shared/sub" "${T}/realgit"
ln -s "${T}/realgit" "${T}/shared/.git"
W0="${W}"
W="${T}/shared/sub"
run
check 'a symlinked .git does not make a git root' lacks "${OUT}" "--bind ${T}/shared ${T}/shared"
check '... only the working directory is mounted' contains "${OUT}" "--bind ${W} ${W}"
check '... and its .opencode is still the kept one' contains "${OUT}" " ${W}/.opencode"
check '... not the directory'"'"'s own' lacks "${OUT}" "--bind ${W}/.opencode"

# A .opencode between the git root and the working directory is hidden.
mkdir -p "${W0}/sub/.opencode"
W="${W0}/sub"
run
check 'a .opencode below the git root is hidden' contains "${OUT}" "--tmpfs ${W0}/sub/.opencode"
check '... and the git root'"'"'s is the kept one' contains "${OUT}" "${W0}/.opencode"
W="${W0}"
run

# ── the persistent .opencode directory ──────────────────────────────────

HASH="$(printf '%s' "${W}" | sha256sum)"
HASH="${HASH:0:16}"
DOT="${H}/.local/share/opencode2/opencode.project-dotfiles/${HASH}"
check 'the .opencode directory is kept outside the data directory' \
    contains "${OUT}" "--bind ${DOT} ${W}/.opencode"
mkdir -p "${DOT%/*}"
ln -s "${H}" "${DOT}"
run
check 'a symlink in its place is not mounted' lacks "${OUT}" "--bind ${DOT} "
check '... with a warning' contains "${ERR}" "is not a plain directory of yours"
check '... and the repository'"'"'s own .opencode is hidden' contains "${OUT}" "--tmpfs ${W}/.opencode"
rm "${DOT}"

# ── symlinks in the authoring directories ───────────────────────────────

S="${H}/.config/opencode2/opencode/skills"
mkdir -p "${H}/src/good-skill" "${H}/src/not-a-skill" "${H}/.local/lib" "${H}/repo/.git" \
    "${T}/outside" "${H}/.agents/skills/shared" "${H}/src/_lib"
for _d in src/good-skill .local repo .agents/skills/shared; do touch "${H}/${_d}/SKILL.md"; done
touch "${T}/outside/SKILL.md"
echo 'x' > "${H}/.bashrc"
ln -s "${H}/src/good-skill" "${S}/good"
ln -s "${H}/.bashrc" "${S}/rc"
ln -s "${H}/.local" "${S}/local"
ln -s "${H}/repo" "${S}/repo"
ln -s "${T}/outside" "${S}/outside"
ln -s "${H}/src/not-a-skill" "${S}/not-a-skill"
ln -s "${H}/.agents/skills/shared" "${S}/shared"
mkdir -p "${H}/.agents/agents"
touch "${H}/.agents/agents/helper.md"
ln -s "${H}/src/_lib" "${S}/_lib"
run
check 'a link to a skill in the home is mounted read-only' \
    contains "${OUT}" "--ro-bind ${H}/src/good-skill ${H}/src/good-skill"
check '... not read-write' lacks "${OUT}" "--bind ${H}/src/good-skill"
for _t in "${H}/.bashrc" "${H}/.local" "${H}/repo" "${T}/outside"; do
    check "a link to ${_t#"${T}"/} is not mounted" lacks "${OUT}" "bind ${_t} "
done
check 'a link to a directory without SKILL.md is not mounted' lacks "${OUT}" "${H}/src/not-a-skill"
check 'a link into another authoring directory is mounted' \
    contains "${OUT}" "--ro-bind ${H}/.agents/skills/shared ${H}/.agents/skills/shared"
check 'a helper directory next to a skill is mounted' contains "${OUT}" "--ro-bind ${H}/src/_lib ${H}/src/_lib"
check '... with warnings' contains "${ERR}" "resolves to '${H}/.bashrc'"
rm -f "${S}"/*

# A skill that contains the working directory is not bound over it.
mkdir -p "${H}/src/wd-skill/scripts"
touch "${H}/src/wd-skill/SKILL.md"
ln -s "${H}/src/wd-skill" "${S}/wd-skill"
W0="${W}"
W="${H}/src/wd-skill/scripts"
run
check 'a skill link to a parent of the working directory is not mounted' \
    lacks "${OUT}" "--ro-bind ${H}/src/wd-skill ${H}/src/wd-skill"
check '... the working directory stays read-write' contains "${OUT}" "--bind ${W} ${W}"
W="${W0}"
rm -f "${S}"/*

# An authoring directory that is itself a symlink: its target gets the same
# rule, read-only.
A="${H}/.config/opencode2/opencode/agents"
mkdir -p "${H}/dotfiles/agents"
touch "${H}/dotfiles/agents/a.md" "${H}/dotfiles/agents/b.txt"
ln -s "${H}/dotfiles/agents" "${A}"
run
check 'a symlinked authoring directory: its agents are mounted read-only' \
    contains "${OUT}" "--ro-bind ${H}/dotfiles/agents/a.md "
check '... other files are not' lacks "${OUT}" "${H}/dotfiles/agents/b.txt"
check '... nor the directory as a whole' lacks "${OUT}" "bind ${H}/dotfiles/agents "
rm "${A}"
ln -s "${H}/.agents/agents" "${A}"
run
check 'one that links into ~/.agents/agents is mounted read-write' \
    contains "${OUT}" "--bind ${H}/.agents/agents "
rm "${A}"
ln -s "${H}/.claude/agents" "${A}"
run
check 'a link to a missing authoring directory is not mounted' lacks "${OUT}" "${H}/.claude/agents ${H}/.config"
check '... with a warning' contains "${ERR}" "which does not exist"
rm "${A}"
ln -s "${H}/.bashrc.d" "${A}"
run
check 'one that points at a missing dot directory is not mounted' lacks "${OUT}" "${H}/.bashrc.d"
rm "${A}"
ln -s "${H}/.local" "${A}"
run
check 'one that resolves into a dot directory is not mounted' lacks "${OUT}" "bind ${H}/.local "
rm "${A}"

# ── a profile directory reached through a symlink ───────────────────────

mkdir -p "${H}/proj/real"
ln -s "${H}/.local" "${H}/proj/sub"
printf '{"profiles": {"p": {"dir": "~/proj/sub"}, "ok": {"dir": "~/proj/real"}}}\n' \
    > "${H}/.config/n2snassistant.json"
profile() (
    export HOME="${H}"
    # shellcheck source=../lib/bwrap_sandbox_lib.sh
    source "${ROOT}/lib/bwrap_sandbox_lib.sh"
    load_profile "$1" && pwd -P
)
check 'a profile dir reached through a symlink is refused' \
    contains "$(profile p 2>&1)" "is reached through a symlink"
check '... a real one is used' contains "$(profile ok 2>&1)" "${H}/proj/real"

# ── ~/.npmrc without credentials, git includes as files only ────────────

printf 'registry=https://registry.example/\n//registry.example/:_authToken=NPM-SECRET\nproxy=https://NPM-URLTOKEN@proxy.example/\nhttps-proxy=https://alice:NPM-SPACED word@proxy.example/\n' > "${H}/.npmrc"
mkdir -p "${H}/incdir"
printf '[include]\n\tpath = %s/incdir\n' "${H}" > "${H}/.gitconfig"
run
check 'the .npmrc keeps its settings' contains "${OUT}" "registry=https://registry.example/"
check '... but not its token' lacks "${OUT}" "NPM-SECRET"
check '... nor a token in a URL' lacks "${OUT}" "NPM-URLTOKEN"
check '... nor a password with a space in a URL' lacks "${OUT}" "NPM-SPACED"
check '... and is not mounted from the host' lacks "${OUT}" "--ro-bind ${H}/.npmrc"
check 'a git include that is a directory is not mounted' lacks "${OUT}" "${H}/incdir"

# ── the environment never reaches a command line ────────────────────────

cat > "${T}/fake-bwrap" << EOF
#!/bin/bash
printf '%s\n' "\$@" > "${T}/argv"
env > "${T}/env"
EOF
chmod +x "${T}/fake-bwrap"
cat > "${T}/launch.sh" << 'EOF'
source "$1"
verify_n2c_state_not_exposed() { :; }
verify_n2c_passthrough_not_exposed() { :; }
_net_require_configured() { :; }
_net_print_report() { :; }
_net_log_start() { :; }
_net_hold_start() { :; }
FAKE_BWRAP="$2"
resolve_bwrap_bin() { echo "${FAKE_BWRAP}"; }
resolve_bash_bin() { command -v bash; }
_NET_BACKEND=none
_NET_LOG_FIFO=""
_HOME=/h
_USER=u
SANDBOX_ENV=(OPENCODE_PASSWORD=s3cret-pw $'MULTI=a\nb c')
BWRAP_ARGS=(--ro-bind / /)
_TOOL_CMD=(tool)
launch_sandbox
EOF
env 'BAD-NAME=1' HOST_ONLY=leak bash "${T}/launch.sh" "${ROOT}/lib/bwrap_sandbox_lib.sh" "${T}/fake-bwrap"
ENVOUT="$(cat "${T}/env" 2> /dev/null)"
check 'the password reaches bwrap in its environment' contains "${ENVOUT}" "OPENCODE_PASSWORD=s3cret-pw"
check '... a value with a newline intact' grep -qzF $'MULTI=a\nb c' "${T}/env"
check '... and not on its command line' lacks "$(cat "${T}/argv")" "s3cret-pw"
check 'host variables do not reach bwrap' lacks "${ENVOUT}" "HOST_ONLY"
check '... nor ones whose name is not a variable name' lacks "${ENVOUT}" "BAD-NAME"
check 'the base variables are set' contains "${ENVOUT}" "PATH=/usr/bin:/bin"

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
