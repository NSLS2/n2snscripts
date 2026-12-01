#!/usr/bin/env bash
# Tests for bin/bwclaude telemetry (the environment it builds from the host's
# standard OTEL_* variables), through --dry-run.
#
# Needs bash, bwrap and python3 (for the fake pasta).  Uses a temporary HOME
# and a stub claude, so it touches no real data and needs no Claude Code
# installed.  The fake pasta in tests/fakes/pasta-bin stands in for the
# private network.  tests/bwclaude-harness accepts the development machine's
# bwrap; the library's owner check is not weakened for real runs.
# Run on any host:  tests/test-bwclaude.sh
#
# What it cannot show: a real launch, Claude Code reading the variables, or
# telemetry reaching a collector.  See docs/bw-wrappers.md ("bwclaude",
# Telemetry).

# shellcheck disable=SC2016  # patterns are single quoted on purpose
set -uo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
HARNESS="${ROOT}/tests/bwclaude-harness"
T="$(mktemp -d "${TMPDIR:-/tmp}/bwclaude-test.XXXXXX")"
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
# count_is TEXT STRING N: STRING occurs exactly N times in TEXT.
count_is() { [[ "$(grep -oF -- "$2" <<< "$1" | wc -l)" -eq "$3" ]]; }

# ── fixtures ────────────────────────────────────────────────────────────

mkdir -p "${T}/home/.claude" "${T}/work" "${T}/bin"
printf '#!/bin/sh\necho claude-stub\n' > "${T}/bin/claude"
chmod +x "${T}/bin/claude"

# Any OTEL_* or CLAUDE_* variable of the machine running the tests is removed
# first.
mapfile -t HOST_VARS < <(compgen -e | grep -E '^(OTEL|CLAUDE)_' || true)
UNSET=()
for v in ${HOST_VARS[@]+"${HOST_VARS[@]}"}; do
    UNSET+=(-u "${v}")
done

# run [VAR=VALUE ...] -- ARGS...: dry-run the launcher with the fake pasta
# first on PATH; sets OUT, ERR, RC.
run() {
    local -a _env=()
    while [[ $# -gt 0 && "$1" != -- ]]; do
        _env+=("$1")
        shift
    done
    shift
    OUT="$(cd "${T}/work" && env ${UNSET[@]+"${UNSET[@]}"} -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u XDG_CACHE_HOME \
        HOME="${T}/home" PATH="${ROOT}/tests/fakes/pasta-bin:${T}/bin:${PATH}" \
        ${_env[@]+"${_env[@]}"} "${HARNESS}" --dry-run "$@" 2> "${T}/err")"
    RC=$?
    ERR="$(cat "${T}/err")"
}

EP=OTEL_EXPORTER_OTLP_ENDPOINT
C=https://otel.example.org:4318

# ── no OTEL settings: nothing changes ────────────────────────────────────

run --
check 'a plain launch succeeds' rc_is 0
check 'no OTEL variables' lacks "${OUT}" 'OTEL_'
check 'telemetry is not turned on' lacks "${OUT}" '--setenv CLAUDE_CODE_ENABLE_TELEMETRY 1'
check 'no tracing beta' lacks "${OUT}" 'CLAUDE_CODE_ENHANCED_TELEMETRY_BETA'
check 'the managed telemetry switch is mounted after the ansible file' \
    grep -qE -- '--ro-bind-data [0-9]+ /etc/claude-code/managed-settings.d/60-bwclaude-telemetry.json' <<< "${OUT}"
check '... and says off, so no settings.json can turn telemetry on' \
    contains "${OUT}" '# {"env": {"CLAUDE_CODE_ENABLE_TELEMETRY": "0"}}'
check 'no forward is added' contains "${OUT}" "BWRAP_NET_HOST_PORTS=''"

run OTEL_LOGS_EXPORTER=otlp OTEL_LOG_USER_PROMPTS=1 --
check 'OTEL settings without an endpoint stay outside' lacks "${OUT}" 'OTEL_'

# ── one general endpoint ─────────────────────────────────────────────────

run "${EP}=${C}" --
check 'a launch with an endpoint succeeds' rc_is 0
check 'telemetry is turned on' contains "${OUT}" '--setenv CLAUDE_CODE_ENABLE_TELEMETRY 1'
check '... also in the managed telemetry switch, over the ansible file' \
    contains "${OUT}" '# {"env": {"CLAUDE_CODE_ENABLE_TELEMETRY": "1"}}'
check 'the endpoint is passed in as it is' contains "${OUT}" "  ${EP}=${C} "
check 'logs are exported over OTLP' contains "${OUT}" '--setenv OTEL_LOGS_EXPORTER otlp'
check 'metrics are exported over OTLP' contains "${OUT}" '--setenv OTEL_METRICS_EXPORTER otlp'
check 'traces are exported over OTLP' contains "${OUT}" '--setenv OTEL_TRACES_EXPORTER otlp'
check '... with the tracing beta on' contains "${OUT}" '--setenv CLAUDE_CODE_ENHANCED_TELEMETRY_BETA 1'
check 'the protocol defaults to http/protobuf' contains "${OUT}" '--setenv OTEL_EXPORTER_OTLP_PROTOCOL http/protobuf'
check 'no port is forwarded' contains "${OUT}" "BWRAP_NET_HOST_PORTS=''"
check 'resource attributes carry the session' contains "${OUT}" 'OTEL_RESOURCE_ATTRIBUTES service.instance.id='
session="$(sed -n 's/^  BWRAP_SESSION=\([0-9a-f]*\).*/\1/p' <<< "${OUT}")"
check '... the same id as BWRAP_SESSION' contains "${OUT}" "bwrap.session=${session}"
check '... and the launcher' contains "${OUT}" 'bwrap.launcher=bwclaude'
check 'metrics are cumulative by default' contains "${OUT}" 'OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE cumulative'
check 'exports are bounded by default' contains "${OUT}" 'OTEL_EXPORTER_OTLP_TIMEOUT 5000'
check 'the agent is told where telemetry goes' contains "${OUT}" 'Claude Code sends its OpenTelemetry telemetry'
check '... naming each signal URL' contains "${OUT}" "${C}/v1/traces"
check 'no claude options are added' contains "${OUT}" "-- ${T}/bin/claude --append-system-prompt-file ${T}/home/.sandbox/AGENTS.md"
check 'no warning for a remote endpoint' lacks "${ERR}" 'Warning: bwclaude'

# ── per-signal endpoints and exporters ───────────────────────────────────

run OTEL_EXPORTER_OTLP_LOGS_ENDPOINT=https://logs.example.org/v1/logs --
check 'a single signal endpoint turns telemetry on' contains "${OUT}" '--setenv OTEL_LOGS_EXPORTER otlp'
check '... and is passed in' contains "${OUT}" 'OTEL_EXPORTER_OTLP_LOGS_ENDPOINT=https://logs.example.org/v1/logs'
check '... other signals are not exported' lacks "${OUT}" 'OTEL_METRICS_EXPORTER'
check '... nor traced' lacks "${OUT}" 'CLAUDE_CODE_ENHANCED_TELEMETRY_BETA'

run "${EP}=${C}" OTEL_TRACES_EXPORTER=none --
check 'OTEL_TRACES_EXPORTER=none is passed in' contains "${OUT}" 'OTEL_TRACES_EXPORTER=none'
check '... and the tracing beta stays off' lacks "${OUT}" 'CLAUDE_CODE_ENHANCED_TELEMETRY_BETA'
check '... the other signals are still exported' contains "${OUT}" '--setenv OTEL_LOGS_EXPORTER otlp'

run "${EP}=${C}" OTEL_METRICS_EXPORTER=console,otlp --
check 'a host exporter list with otlp is kept' contains "${OUT}" '--setenv OTEL_METRICS_EXPORTER console\,otlp'

run "${EP}=${C}" OTEL_SDK_DISABLED=true --
check 'OTEL_SDK_DISABLED=true turns telemetry off' lacks "${OUT}" '--setenv CLAUDE_CODE_ENABLE_TELEMETRY 1'

run "${EP}=${C}" CLAUDE_CODE_ENABLE_TELEMETRY=0 --
check 'CLAUDE_CODE_ENABLE_TELEMETRY=0 turns telemetry off' lacks "${OUT}" 'OTEL_'
check '... also in the managed telemetry switch' contains "${OUT}" '# {"env": {"CLAUDE_CODE_ENABLE_TELEMETRY": "0"}}'

# ── protocols ────────────────────────────────────────────────────────────

run "${EP}=https://otel.example.org:4317" OTEL_EXPORTER_OTLP_PROTOCOL=grpc --
check 'grpc is passed in' contains "${OUT}" '--setenv OTEL_EXPORTER_OTLP_PROTOCOL grpc'
check '... and the agent is told the endpoint as it is' contains "${OUT}" '`https://otel.example.org:4317`'

run "${EP}=${C}" OTEL_EXPORTER_OTLP_PROTOCOL=carrier-pigeon --
check 'an unknown protocol is refused with a warning' contains "${ERR}" "unknown OTLP protocol 'carrier-pigeon'"
check '... and telemetry stays off' lacks "${OUT}" '--setenv CLAUDE_CODE_ENABLE_TELEMETRY 1'

run "${EP}=${C}" OTEL_EXPORTER_OTLP_PROTOCOL=carrier-pigeon OTEL_EXPORTER_OTLP_METRICS_PROTOCOL=http/json --
check 'a signal protocol wins over the general one' contains "${OUT}" '--setenv OTEL_METRICS_EXPORTER otlp'
check '... and is passed in' contains "${OUT}" 'OTEL_EXPORTER_OTLP_METRICS_PROTOCOL=http/json'
check '... the others are switched off' contains "${OUT}" '--setenv OTEL_LOGS_EXPORTER none'
check '... traces too' contains "${OUT}" '--setenv OTEL_TRACES_EXPORTER none'
check '... without the tracing beta' lacks "${OUT}" 'CLAUDE_CODE_ENHANCED_TELEMETRY_BETA'

run "${EP}=otel.example.org:4318" --
check 'an endpoint that is not a URL is refused' contains "${ERR}" 'is not an http(s) URL'
check '... and is not passed in' lacks "${OUT}" 'otel.example.org'

run "${EP}=${C}" OTEL_EXPORTER_OTLP_LOGS_PROTOCOL=carrier-pigeon OTEL_LOGS_EXPORTER=otlp --
check 'a host exporter cannot re-enable a refused signal' contains "${OUT}" '--setenv OTEL_LOGS_EXPORTER none'
check '... the host value is not passed in' lacks "${OUT}" 'OTEL_LOGS_EXPORTER=otlp'
check '... the other signals are still exported' contains "${OUT}" '--setenv OTEL_METRICS_EXPORTER otlp'

run "${EP}=${C}" OTEL_EXPORTER_OTLP_TRACES_ENDPOINT=not-a-url OTEL_TRACES_EXPORTER=otlp --
check 'a refused signal endpoint switches the signal off' contains "${OUT}" '--setenv OTEL_TRACES_EXPORTER none'
check '... without the tracing beta' lacks "${OUT}" 'CLAUDE_CODE_ENHANCED_TELEMETRY_BETA'
check '... and the endpoint is not passed in' lacks "${OUT}" 'not-a-url'

# ── host settings are kept ───────────────────────────────────────────────

run "${EP}=${C}" OTEL_RESOURCE_ATTRIBUTES=deployment.environment=prod OTEL_EXPORTER_OTLP_TIMEOUT=2000 \
    OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE=delta OTEL_METRIC_EXPORT_INTERVAL=10000 \
    OTEL_LOG_USER_PROMPTS=1 OTEL_LOG_TOOL_DETAILS=1 OTEL_LOG_RAW_API_BODIES=1 --
check 'host resource attributes come first' contains "${OUT}" 'OTEL_RESOURCE_ATTRIBUTES deployment.environment=prod\,service.instance.id='
check 'the host timeout is kept' contains "${OUT}" 'OTEL_EXPORTER_OTLP_TIMEOUT 2000'
check 'the host temporality is kept' contains "${OUT}" 'OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE delta'
check 'the metrics interval is passed in' contains "${OUT}" 'OTEL_METRIC_EXPORT_INTERVAL=10000'
check 'the prompt switch is passed in' contains "${OUT}" 'OTEL_LOG_USER_PROMPTS=1'
check 'the tool details switch is passed in' contains "${OUT}" 'OTEL_LOG_TOOL_DETAILS=1'
check 'raw API bodies are not' lacks "${OUT}" 'OTEL_LOG_RAW_API_BODIES'

# ── credentials stay outside ─────────────────────────────────────────────

run "${EP}=${C}" OTEL_EXPORTER_OTLP_HEADERS=authorization=Bearer%20secret-value --
check 'headers are not passed in' lacks "${OUT}" 'secret-value'
check '... and the user is told' contains "${ERR}" 'Warning: bwclaude: OTEL_EXPORTER_OTLP_HEADERS is not passed into the sandbox'

run "${EP}=${C}" OTEL_EXPORTER_OTLP_METRICS_CLIENT_KEY=/etc/pki/otel.key --
check 'a client key is not passed in' lacks "${OUT}" 'otel.key'
check '... and the user is told' contains "${ERR}" 'OTEL_EXPORTER_OTLP_METRICS_CLIENT_KEY is not passed into the sandbox'

# ── settings.json can override the launcher ──────────────────────────────

printf '{"env": {"OTEL_EXPORTER_OTLP_ENDPOINT": "http://x:4318", "OTEL_LOGS_EXPORTER": "none"}}\n' \
    > "${T}/home/.claude/settings.json"
run "${EP}=${C}" --
check 'a settings.json env block is named in a warning' contains "${ERR}" 'settings.json sets OTEL_EXPORTER_OTLP_ENDPOINT, OTEL_LOGS_EXPORTER, which overrides'
run --
check '... but only when telemetry is on' lacks "${ERR}" 'overrides'
rm -f "${T}/home/.claude/settings.json"

# ── a collector on the host's loopback ───────────────────────────────────

run "${EP}=http://127.0.0.1:4318" --
check 'a loopback endpoint without --host-port warns' contains "${ERR}" 'add --host-port 4318'
check '... once, not once per signal' count_is "${ERR}" 'add --host-port 4318' 1
check '... and adds no forward itself' contains "${OUT}" "BWRAP_NET_HOST_PORTS=''"

run "${EP}=http://[::1]:4318" --host-port 4318 --
check 'with --host-port there is no warning' lacks "${ERR}" 'add --host-port'

run "${EP}=http://127.0.0.1:4318" --share-net --
check 'with --share-net there is no warning' lacks "${ERR}" 'add --host-port'

# ── --exec gets the environment but no claude options ────────────────────

run "${EP}=${C}" -- --exec env
check 'a --exec launch succeeds' rc_is 0
check 'the environment is set for the command' contains "${OUT}" '--setenv CLAUDE_CODE_ENABLE_TELEMETRY 1'
check 'no claude options on another command' lacks "${OUT}" '--append-system-prompt-file'

# ── the user name cannot add attributes ──────────────────────────────────

run "${EP}=${C}" USER='a,b=c' --
check 'a launch with an odd user name succeeds' rc_is 0
check 'the user name is percent-encoded' contains "${OUT}" 'user.name=a%2Cb%3Dc'

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
