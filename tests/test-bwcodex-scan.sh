#!/usr/bin/env bash
# Tests for bwcodex-scan with a fake bwcodex next to a copy of the script: the
# arguments codex gets, the model option, the report path and the exit status.
# Needs no sandbox, no bwrap and no codex.
# Run on any host:  tests/test-bwcodex-scan.sh

set -uo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

mkdir -p "${WORK}/bin" "${WORK}/home/.codex" "${WORK}/repo/myrepo"
cp "${ROOT}/bin/bwcodex-scan" "${WORK}/bin/"
cat > "${WORK}/bin/bwcodex" << 'FAKE'
#!/usr/bin/env bash
printf '%s\n' "N2C_GATEWAY=${N2C_GATEWAY:-}" "PWD=${PWD}" "$@" > "${FAKE_ARGS}"
dir="${HOME}/.codex/state/plugins/codex-security/scans/myrepo/scan1"
mkdir -p "${dir}" && : > "${dir}/report.md"
exit "${FAKE_RC:-0}"
FAKE
chmod +x "${WORK}/bin/bwcodex"

PASS=0
FAIL=0
check() {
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
has() { grep -qxF -- "$2" "$1"; }
has_text() { grep -qF -- "$2" <<< "$1"; }

run() { HOME="${WORK}/home" FAKE_ARGS="${WORK}/args" "${WORK}/bin/bwcodex-scan" "$@"; }

out="$(run "${WORK}/repo/myrepo" 2>&1)"
rc=$?
check "exits 0 when codex does" test "${rc}" -eq 0
check "runs in the repository" has "${WORK}/args" "PWD=${WORK}/repo/myrepo"
check "turns the gateway off" has "${WORK}/args" "N2C_GATEWAY=off"
check "keeps the ChatGPT sign-in" has "${WORK}/args" "--init-auth"
check "runs codex exec" has "${WORK}/args" "exec"
check "uses the ChatGPT provider" has "${WORK}/args" "model_provider=openai"
check "defaults to gpt-6-sol" has "${WORK}/args" "gpt-6-sol"
check "prints the report path" has_text "${out}" "scans/myrepo/scan1/report.md"

run --model other-model "${WORK}/repo/myrepo" > /dev/null 2>&1
check "--model replaces the model" has "${WORK}/args" "other-model"

rm -rf "${WORK}/home/.codex/state"
out="$(FAKE_RC=3 run "${WORK}/repo/myrepo" 2>&1)"
rc=$?
check "passes codex's exit status on" test "${rc}" -eq 3

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
