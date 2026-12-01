#!/usr/bin/env bash
# Tests that bwopencode, bwopencode2, bwclaude and bwcodex turn off the tools'
# own calls to their vendors (docs/bw-wrappers.md, "Vendor traffic"), through
# --dry-run.  bwopenchamber is covered in tests/test-bwopenchamber.sh.
#
# Needs bash, bwrap and python3.  Uses a temporary HOME and stub tool binaries,
# so it touches no real data and needs none of the tools installed.
# --share-net keeps it independent of pasta and slirp4netns.  The harnesses
# accept the development machine's bwrap; the library's owner check is not
# weakened for real runs.
# Run on any host:  tests/test-vendor-traffic.sh
#
# What it cannot show: that the tools honour the switches.  That is checked on
# a host with the network log (docs/bw-wrappers.md, "Vendor traffic").

# shellcheck disable=SC2016  # patterns are single quoted on purpose
set -uo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
HARNESS="${ROOT}/tests/bw-launcher-harness"
OC2_HARNESS="${ROOT}/tests/bwopencode2-harness"
T="$(mktemp -d "${TMPDIR:-/tmp}/vendor-traffic-test.XXXXXX")"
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
rc_is() { [[ "${RC}" -eq "$1" ]]; }
ends_with() { [[ "$1" == *"$2" ]]; }
# Lines of --dry-run output that put variable $2 into the sandbox environment.
env_lines() { grep -c "^  $2=" <<< "$1"; }
# The value of OPENCODE_CONFIG_CONTENT, unquoted, as the shell would see it.
config_content() {
    local _line
    _line="$(grep '^  OPENCODE_CONFIG_CONTENT=' <<< "$1" | tail -n 1)"
    _line="${_line#  }"
    _line="${_line% \\}"
    eval "printf '%s' ${_line#OPENCODE_CONFIG_CONTENT=}"
}
json_has() { # json_has JSON PYTHON-EXPRESSION-ON-d
    python3 -c 'import json,sys; d=json.loads(sys.argv[1]); sys.exit(0 if eval(sys.argv[2]) else 1)' "$1" "$2"
}

# ── fixtures ────────────────────────────────────────────────────────────

mkdir -p "${T}/home/.codex" "${T}/home/.config/opencode" "${T}/home/.config/opencode2/opencode" \
    "${T}/work" "${T}/bin" "${T}/oc2"
echo 'model = "stub"' > "${T}/home/.codex/config.toml"
# A user config for each OpenCode, so the tests do not depend on the host's
# managed /etc/opencode config (bwopencode refuses to start without one).
echo '{}' > "${T}/home/.config/opencode/opencode.json"
echo '{}' > "${T}/home/.config/opencode2/opencode/opencode.json"
# The managed settings ansible deploys for bwclaude (/etc/claude-code/bwclaude/managed-settings.json
# on a host); a stub here, its content is checked in the ansible repository.
echo '{"env": {"CLAUDE_CODE_USE_FOUNDRY": "1"}}' > "${T}/claude-vendor-settings.json"
for _t in claude codex opencode; do
    printf '#!/bin/sh\n' > "${T}/bin/${_t}"
    chmod 755 "${T}/bin/${_t}"
done
printf '#!/bin/sh\necho "opencode v2.4.1"\n' > "${T}/oc2/opencode.exe"
chmod +x "${T}/oc2/opencode.exe"

# Any OTEL_* variable of the machine running the tests is removed first: with
# one, the launchers turn telemetry on and the command lines change.
mapfile -t HOST_OTEL < <(compgen -e | grep '^OTEL_' || true)
UNSET=()
for _v in ${HOST_OTEL[@]+"${HOST_OTEL[@]}"}; do
    UNSET+=(-u "${_v}")
done

# run LAUNCHER [VAR=VALUE ...] -- ARGS...: dry-run LAUNCHER (bwopencode2 through
# its own harness); sets OUT, ERR, RC.
run() {
    local _launcher="$1"
    shift
    local -a _env=() _cmd=()
    while [[ $# -gt 0 && "$1" != -- ]]; do
        _env+=("$1")
        shift
    done
    shift
    if [[ "${_launcher}" == bwopencode2 ]]; then
        _cmd=("${OC2_HARNESS}")
    else
        _cmd=("${HARNESS}" "${_launcher}")
    fi
    OUT="$(cd "${T}/work" && env ${UNSET[@]+"${UNSET[@]}"} -u OPENCODE_CONFIG_CONTENT -u OPENCODE_PASSWORD \
        -u OPENCODE_SERVER_PASSWORD -u OPENCODE2_DB_GUARD \
        -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u XDG_CACHE_HOME -u CODEX_HOME -u CLAUDE_CONFIG_DIR \
        HOME="${T}/home" PATH="${T}/bin:${PATH}" AIFAPIM_HOST=gateway.invalid AIFAPIM_API_KEY=stub-key \
        HARNESS_OC2_BIN="${T}/oc2/opencode.exe" ${_env[@]+"${_env[@]}"} \
        "${_cmd[@]}" --dry-run --share-net "$@" 2> "${T}/err")"
    RC=$?
    ERR="$(cat "${T}/err")"
}

# ── bwopencode (OpenCode 1) ─────────────────────────────────────────────

run bwopencode OPENCODE_DISABLE_MODELS_FETCH=0 OPENCODE_DISABLE_AUTOUPDATE=false \
    OPENCODE_EXPERIMENTAL=1 OPENCODE_ENABLE_EXA=1 OPENCODE_EXPERIMENTAL_EXA=1 \
    OPENCODE_ENABLE_PARALLEL=1 OPENCODE_EXPERIMENTAL_PARALLEL=1 OPENCODE_ALWAYS_NOTIFY_UPDATE=1 \
    OPENCODE_DISABLE_LSP_DOWNLOAD=1 --
check 'bwopencode: a launch succeeds' rc_is 0
check 'bwopencode: the model catalogue fetch is off' contains "${OUT}" '  OPENCODE_DISABLE_MODELS_FETCH=1 '
check 'bwopencode: ... and a host value cannot turn it on' [ "$(env_lines "${OUT}" OPENCODE_DISABLE_MODELS_FETCH)" -eq 1 ]
check 'bwopencode: the update check is off' contains "${OUT}" '  OPENCODE_DISABLE_AUTOUPDATE=1 '
check 'bwopencode: ... and a host value cannot turn it on' [ "$(env_lines "${OUT}" OPENCODE_DISABLE_AUTOUPDATE)" -eq 1 ]
for _v in OPENCODE_EXPERIMENTAL OPENCODE_ENABLE_EXA OPENCODE_EXPERIMENTAL_EXA OPENCODE_ENABLE_PARALLEL \
    OPENCODE_EXPERIMENTAL_PARALLEL OPENCODE_ALWAYS_NOTIFY_UPDATE; do
    check "bwopencode: host ${_v} is dropped" [ "$(env_lines "${OUT}" "${_v}")" -eq 0 ]
done
check 'bwopencode: LSP downloads (GitHub) stay the user choice' contains "${OUT}" '  OPENCODE_DISABLE_LSP_DOWNLOAD=1 '
CC="$(config_content "${OUT}")"
check 'bwopencode: OPENCODE_CONFIG_CONTENT is JSON' json_has "${CC}" 'True'
check 'bwopencode: ... denies the hosted opencode provider' json_has "${CC}" 'd["disabled_providers"] == ["opencode"]'
check 'bwopencode: ... turns sharing and updates off' json_has "${CC}" 'd["share"] == "disabled" and d["autoupdate"] is False'
check 'bwopencode: ... and loads the sandbox context' json_has "${CC}" 'len(d["instructions"]) == 1'
check 'bwopencode: the agent is told' contains "${OUT}" 'turns off OpenCode'"'"'s own calls to its vendor'

run bwopencode -- --exec 'env'
check 'bwopencode --exec: the vendor-off config is still set' json_has "$(config_content "${OUT}")" '"instructions" not in d and d["disabled_providers"] == ["opencode"]'

# ── bwopencode2 (OpenCode 2) ────────────────────────────────────────────

run bwopencode2 OPENCODE_DISABLE_MODELS_FETCH=0 OPENCODE_DISABLE_AUTOUPDATE=0 OPENCODE_DISABLE_FREE_MODELS=0 --
check 'bwopencode2: a launch succeeds' rc_is 0
for _v in OPENCODE_DISABLE_MODELS_FETCH OPENCODE_DISABLE_AUTOUPDATE OPENCODE_DISABLE_FREE_MODELS; do
    check "bwopencode2: ${_v}=1 is forced" contains "${OUT}" "  ${_v}=1 "
    check "bwopencode2: ... and the host value is dropped" [ "$(env_lines "${OUT}" "${_v}")" -eq 1 ]
done
CC="$(config_content "${OUT}")"
check 'bwopencode2: OPENCODE_CONFIG_CONTENT denies the hosted opencode provider' json_has "${CC}" 'd["disabled_providers"] == ["opencode"]'
check 'bwopencode2: ... turns sharing and updates off' json_has "${CC}" 'd["share"] == "disabled" and d["autoupdate"] is False'
check 'bwopencode2: ... and loads the sandbox context' json_has "${CC}" 'len(d["instructions"]) == 1'
check 'bwopencode2: the agent is told' contains "${OUT}" 'turns off OpenCode'"'"'s own calls to its vendor'

run bwopencode2 -- --exec 'env'
check 'bwopencode2 --exec: the vendor-off config is still set' json_has "$(config_content "${OUT}")" '"instructions" not in d and d["disabled_providers"] == ["opencode"]'

# ── bwclaude (Claude Code) ──────────────────────────────────────────────

run bwclaude HARNESS_CLAUDE_VENDOR_SETTINGS="${T}/claude-vendor-settings.json" \
    CLAUDE_CODE_USE_BEDROCK=1 CLAUDE_CODE_USE_VERTEX=1 CLAUDE_CODE_USE_GATEWAY=1 \
    CLAUDE_CODE_USE_MANTLE=1 CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST=1 CLAUDE_CODE_ENABLE_TELEMETRY=1 \
    CLAUDE_CODE_MANAGED_SETTINGS_PATH=/tmp/x CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC= \
    CLAUDE_CODE_SOMETHING_ELSE=1 --
check 'bwclaude: a launch succeeds' rc_is 0
for _v in CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_GATEWAY CLAUDE_CODE_USE_MANTLE \
    CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST CLAUDE_CODE_ENABLE_TELEMETRY; do
    check "bwclaude: host ${_v}=1 is replaced by the forced 0" lacks "${OUT}" "  ${_v}=1 "
done
check 'bwclaude: host CLAUDE_CODE_MANAGED_SETTINGS_PATH is dropped' \
    [ "$(env_lines "${OUT}" CLAUDE_CODE_MANAGED_SETTINGS_PATH)" -eq 0 ]
check 'bwclaude: an empty host CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC does not stay beside the forced one' \
    [ "$(env_lines "${OUT}" CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC)" -eq 1 ]
check 'bwclaude: other host CLAUDE_* variables are still forwarded' contains "${OUT}" '  CLAUDE_CODE_SOMETHING_ELSE=1 '
check 'bwclaude: --dry-run names the dropped variables' contains "${ERR}" 'CLAUDE_CODE_USE_BEDROCK'
for _s in 'CLAUDE_CODE_USE_FOUNDRY 1' 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC 1' 'DISABLE_TELEMETRY 1' \
    'DISABLE_ERROR_REPORTING 1' 'CLAUDE_CODE_DISABLE_FEATURE_FLAGS 1' 'DISABLE_UPDATES 1' \
    'CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL 1' 'CLAUDE_CODE_MODEL_CATALOG 0' \
    'ENABLE_CLAUDEAI_MCP_SERVERS false' 'DISABLE_LOGIN_COMMAND 1'; do
    check "bwclaude: ${_s%% *}=${_s#* } is forced" contains "${OUT}" "  ${_s%% *}=${_s#* } "
done
check 'bwclaude: the managed settings from the host are mounted read-only in the sandbox' \
    contains "${OUT}" "--ro-bind ${T}/claude-vendor-settings.json /etc/claude-code/managed-settings.d/50-bwclaude.json "
check 'bwclaude: the launcher'"'"'s own managed settings are mounted read-only from a descriptor' \
    grep -qE -- '--ro-bind-data [0-9]+ /etc/claude-code/managed-settings.d/40-bwclaude-launcher.json' <<< "${OUT}"
LAUNCHER_SETTINGS="$(sed -n '/filled by the relay with the Claude Code managed settings/,/^$/p' <<< "${OUT}" | sed -n 's/^# //p' | grep -E '^ *[{}"]')"
check 'bwclaude: ... are valid JSON' json_has "${LAUNCHER_SETTINGS}" 'True'
check 'bwclaude: ... skip the WebFetch domain check and hide the plugin directory, nothing else' \
    json_has "${LAUNCHER_SETTINGS}" 'd == {"skipWebFetchPreflight": True, "disablePluginDirectory": True}'
for _v in CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_GATEWAY CLAUDE_CODE_USE_MANTLE \
    CLAUDE_CODE_USE_ANTHROPIC_AWS CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD \
    CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST CLAUDE_CODE_ENABLE_TELEMETRY; do
    check "bwclaude: ${_v}=0 is forced in the environment" contains "${OUT}" "  ${_v}=0 "
    check "bwclaude: ... once" [ "$(env_lines "${OUT}" "${_v}")" -eq 1 ]
done
check 'bwclaude: the agent is told' contains "${OUT}" 'turns off Claude Code'"'"'s own calls to Anthropic'

run bwclaude HARNESS_CLAUDE_VENDOR_SETTINGS="${T}/no-such-file.json" --
check 'bwclaude without the host settings file: the launch still succeeds' rc_is 0
check '... without a warning' lacks "${ERR}" 'no-such-file.json'
check '... and mounts nothing in its place' \
    bash -c '! grep -qE -- "--ro-bind\S* .* /etc/claude-code/managed-settings.d/50-bwclaude.json" <<< "$1"' _ "${OUT}"
check '... but still mounts the launcher'"'"'s own file' \
    grep -qE -- '--ro-bind-data [0-9]+ /etc/claude-code/managed-settings.d/40-bwclaude-launcher.json' <<< "${OUT}"
check '... and still forces the variables' contains "${OUT}" '  CLAUDE_CODE_USE_FOUNDRY=1 '

# ── bwcodex (Codex) ─────────────────────────────────────────────────────

run bwcodex CODEX_APP_SERVER_DISABLE_MANAGED_CONFIG=1 CODEX_SOMETHING_ELSE=1 -- exec hello
check 'bwcodex: a launch succeeds' rc_is 0
CMDLINE="$(grep -E '^ +-- .*/codex ' <<< "${OUT}")"
for _c in 'analytics.enabled=false' 'otel.metrics_exporter=\"none\"' 'feedback.enabled=false' \
    'check_for_update_on_startup=false' 'features.daemon_auto_start=false' 'features.plugins=false' \
    'features.remote_plugin=false' 'features.apps=false'; do
    check "bwcodex: -c ${_c}" contains "${CMDLINE}" "-c ${_c} "
done
check 'bwcodex: the overrides come before the user arguments' \
    bash -c '[[ "$1" =~ -c\ features.apps=false\ (-c\ [^\ ]+\ )*-c\ developer_instructions= ]]' _ "${CMDLINE}"
check 'bwcodex: the user arguments are kept, at the end' ends_with "${CMDLINE}" ' exec hello'
check 'bwcodex: host CODEX_APP_SERVER_DISABLE_MANAGED_CONFIG is dropped' \
    [ "$(env_lines "${OUT}" CODEX_APP_SERVER_DISABLE_MANAGED_CONFIG)" -eq 0 ]
check 'bwcodex: other host CODEX_* variables are still forwarded' contains "${OUT}" '  CODEX_SOMETHING_ELSE=1 '
check 'bwcodex: login and API keys are untouched (OPENAI_API_KEY still set)' contains "${OUT}" 'OPENAI_API_KEY'
check 'bwcodex: the agent is told' contains "${OUT}" 'turns off Codex'"'"'s own calls to OpenAI'

run bwcodex -- --exec 'env'
check 'bwcodex --exec: no -c overrides on another command' lacks "${OUT}" 'analytics.enabled=false'

# ── the harness itself ──────────────────────────────────────────────────

HOUT="$("${HARNESS}" bwclaude --share-net 2>&1)"
RC=$?
check 'harness: refuses to run without --dry-run' rc_is 2
check '... and says why' contains "${HOUT}" 'must be --dry-run'

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
