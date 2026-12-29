#!/usr/bin/env bash
# Tests for what bla starts: opencode2 only, and the gateway needs the token
# alone (no key file, no AIFAPIM_API_KEY, no N2C_GATEWAY).
#
# Runs main of a copy of bin/bla next to a fake bwopencode2 that prints its
# arguments and environment. The copy has the agent account changed to the
# current user and the home lookups and paths changed to a temporary directory,
# so it needs no sudo, no agent account and no /run/nsls2. Needs bash 4 or
# newer and logger.
# Run on any host:  tests/test-bla-agent.sh

# shellcheck disable=SC2016  # patterns are single quoted on purpose
set -uo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/bla-agent-test.XXXXXX")"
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
lacks() { ! grep -qF -- "$2" <<< "$1"; }

USER_NAME="$(id -un)"
mkdir -p "${T}/bin" "${T}/home/agent" "${T}/base"
printf '#!/bin/sh\necho "args: $*"\nenv\n' > "${T}/bin/bwopencode2"
chmod +x "${T}/bin/bwopencode2"
sed -e "s|^readonly AGENT_ACCOUNT=.*|readonly AGENT_ACCOUNT=${USER_NAME}|" \
    -e "s|^readonly AGENT_HOME_BASE=.*|readonly AGENT_HOME_BASE=${T}/base|" \
    -e "s|^readonly AGENT_CREDS_DIR=.*|readonly AGENT_CREDS_DIR=${T}/creds|" \
    -e "s|^readonly AIFAPIM_HOST_PATH=.*|readonly AIFAPIM_HOST_PATH=${T}/no-host-file|" \
    -e 's|home="$(getent passwd "${user}" .*|home="'"${T}"'/home"|' \
    -e 's|account_home="$(getent passwd .*|account_home=""|' \
    "${ROOT}/bin/bla" > "${T}/bin/bla"
chmod +x "${T}/bin/bla"

# The caller is a made-up name: bla refuses root, and the home lookups are replaced above.
# A key and N2C_GATEWAY are set on purpose: bla must drop them.
run() {
    env -u AIFAPIM_HOST -u AIFAPIM_TOKEN_FILE -u DISPLAY AIFAPIM_API_KEY=inherited-key N2C_GATEWAY=off \
        SUDO_USER=bla-test-caller "${T}/bin/bla" "$@" 2>&1
}

OUT="$(run)"
check 'no agent argument starts bwopencode2' contains "${OUT}" 'args: --n2c-token all'
check 'no key file is needed' lacks "${OUT}" 'gateway key'
check 'an inherited AIFAPIM_API_KEY is not passed on' lacks "${OUT}" 'AIFAPIM_API_KEY='
check 'an inherited N2C_GATEWAY is not passed on' lacks "${OUT}" 'N2C_GATEWAY='
check 'the token file is named' contains "${OUT}" "AIFAPIM_TOKEN_FILE=${T}/creds/aifapim/token"
check 'the gateway host is the default' contains "${OUT}" 'AIFAPIM_HOST=aigw.nsls2.bnl.gov'
check 'opencode2 is accepted' contains "$(run opencode2)" 'args: --n2c-token all'

# ── what is refused ─────────────────────────────────────────────────────

for AGENT_NAME in claude opencode codex; do
    check "${AGENT_NAME} is refused" contains "$(run "${AGENT_NAME}")" 'runs opencode2 only'
done
check 'claude is refused with --gui too' contains "$(run --gui claude)" 'runs opencode2 only'

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
