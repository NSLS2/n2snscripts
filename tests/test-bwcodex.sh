#!/usr/bin/env bash
# Tests for bin/bwcodex telemetry (the Codex options and environment it builds
# from the host's standard OTEL_* variables), through --dry-run.
#
# Needs bash, bwrap and python3 (for the fake pasta).  Uses a temporary HOME
# and a stub codex, so it touches no real data and needs no Codex installed.
# The fake pasta in tests/fakes/pasta-bin stands in for the private network.
# tests/bwcodex-harness accepts the development machine's bwrap; the library's
# owner check is not weakened for real runs.
# Run on any host:  tests/test-bwcodex.sh
#
# What it cannot show: a real launch, Codex reading the options, or telemetry
# reaching a collector.  See docs/bw-wrappers.md ("bwcodex", Telemetry).

# shellcheck disable=SC2016  # patterns are single quoted on purpose
set -uo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
HARNESS="${ROOT}/tests/bwcodex-harness"
T="$(mktemp -d "${TMPDIR:-/tmp}/bwcodex-test.XXXXXX")"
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

mkdir -p "${T}/home/.codex" "${T}/work" "${T}/bin"
printf 'model = "stub"\n' > "${T}/home/.codex/config.toml"
printf '#!/bin/sh\necho codex-stub\n' > "${T}/bin/codex"
chmod +x "${T}/bin/codex"

# Any OTEL_* variable of the machine running the tests is removed first.
mapfile -t HOST_OTEL < <(compgen -e | grep '^OTEL_' || true)
UNSET=()
for v in ${HOST_OTEL[@]+"${HOST_OTEL[@]}"}; do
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

# The codex command line: the bwrap argument after "-- <codex path>".
codex_line() { grep -F -- "-- ${T}/bin/codex" <<< "${OUT}"; }

EP=OTEL_EXPORTER_OTLP_ENDPOINT
C=https://otel.example.org:4318

# ── no OTEL settings: every exporter off ─────────────────────────────────

run --
check 'a plain launch succeeds' rc_is 0
check 'no OTEL variables' lacks "${OUT}" 'OTEL_'
check 'the logs exporter is off, whatever config.toml says' contains "$(codex_line)" '-c otel.exporter=\"none\"'
check '... and the trace exporter' contains "$(codex_line)" '-c otel.trace_exporter=\"none\"'
check '... and the metrics exporter' contains "$(codex_line)" '-c otel.metrics_exporter=\"none\"'
check '... and no exporter is configured' lacks "${OUT}" '={otlp-'
check '... nor delta filter' lacks "${OUT}" 'otel.log_sse_deltas'
check 'analytics are set once, by the vendor overrides' [ "$(grep -o 'analytics.enabled' <<< "$(codex_line)" | wc -l)" -eq 1 ]
check 'no forward is added' contains "${OUT}" "BWRAP_NET_HOST_PORTS=''"
check 'the --otel option is gone' lacks "$(
                                           run -- --otel
                                                          echo "${OUT}${ERR}"
)"                                                                              'otel.exporter=\{'

# ── one general endpoint ─────────────────────────────────────────────────

run "${EP}=${C}" --
check 'a launch with an endpoint succeeds' rc_is 0
line="$(codex_line)"
check 'analytics to OpenAI are off' contains "${line}" '-c analytics.enabled=false'
check 'streaming fragments are not logged' contains "${line}" '-c otel.log_sse_deltas=false'
check 'logs go to <endpoint>/v1/logs' contains "${line}" 'otel.exporter=\{otlp-http=\{endpoint=\"https://otel.example.org:4318/v1/logs\"'
check 'traces go to <endpoint>/v1/traces' contains "${line}" 'otel.trace_exporter=\{otlp-http=\{endpoint=\"https://otel.example.org:4318/v1/traces\"'
check 'metrics go to <endpoint>/v1/metrics' contains "${line}" 'otel.metrics_exporter=\{otlp-http=\{endpoint=\"https://otel.example.org:4318/v1/metrics\"'
check 'all three use protobuf (the default protocol)' count_is "${line}" 'protocol=\"binary\"' 3
check 'no port is forwarded' contains "${OUT}" "BWRAP_NET_HOST_PORTS=''"
check 'resource attributes carry the session' contains "${OUT}" 'OTEL_RESOURCE_ATTRIBUTES service.instance.id='
session="$(sed -n 's/^  BWRAP_SESSION=\([0-9a-f]*\).*/\1/p' <<< "${OUT}")"
check '... the same id as BWRAP_SESSION' contains "${OUT}" "bwrap.session=${session}"
check '... and the launcher' contains "${OUT}" 'bwrap.launcher=bwcodex'
check 'metrics are cumulative by default' contains "${OUT}" 'OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE cumulative'
check 'exports are bounded by default' contains "${OUT}" 'OTEL_EXPORTER_OTLP_TIMEOUT 5000'
check 'the agent is told where telemetry goes' contains "${OUT}" 'Codex sends its OpenTelemetry telemetry'
check 'no warning for a remote endpoint' lacks "${ERR}" 'Warning: bwcodex'

run "${EP}=${C}" --
line="$(codex_line)"
check 'an explicit metrics exporter comes after the vendor overrides, so it wins' \
    contains "${line%%otel.metrics_exporter=\\\{*}" 'otel.metrics_exporter=\"none\"'

run "${EP}=${C}/" --
check 'a trailing slash on the endpoint is not doubled' contains "$(codex_line)" 'https://otel.example.org:4318/v1/logs\"'

# ── per-signal endpoints and exporters ───────────────────────────────────

run "${EP}=${C}" OTEL_EXPORTER_OTLP_TRACES_ENDPOINT=https://traces.example.org/custom --
check 'a signal endpoint is used as it is' contains "$(codex_line)" 'endpoint=\"https://traces.example.org/custom\"'
check '... the others still use the general one' contains "$(codex_line)" 'https://otel.example.org:4318/v1/logs'

run OTEL_EXPORTER_OTLP_LOGS_ENDPOINT=https://logs.example.org/v1/logs --
line="$(codex_line)"
check 'a single signal endpoint turns telemetry on' contains "${line}" 'otel.exporter=\{otlp-http=\{endpoint=\"https://logs.example.org/v1/logs\"'
check '... other signals are off, whatever config.toml says' contains "${line}" 'otel.trace_exporter=\"none\"'
check '... metrics too' contains "${line##*otel.trace_exporter=}" 'otel.metrics_exporter=\"none\"'
check '... and no exporter is set for them' lacks "${line}" 'otel.metrics_exporter=\{'

run "${EP}=${C}" OTEL_TRACES_EXPORTER=none --
check 'OTEL_TRACES_EXPORTER=none turns traces off' contains "$(codex_line)" 'otel.trace_exporter=\"none\"'

run "${EP}=${C}" OTEL_SDK_DISABLED=true --
check 'OTEL_SDK_DISABLED=true turns telemetry off' contains "$(codex_line)" '-c otel.exporter=\"none\"'
check '... and no exporter is configured' lacks "${OUT}" '={otlp-'
check '... and the delta filter is not added' lacks "${OUT}" 'otel.log_sse_deltas'

# ── protocols ────────────────────────────────────────────────────────────

run "${EP}=https://otel.example.org:4317" OTEL_EXPORTER_OTLP_PROTOCOL=grpc --
line="$(codex_line)"
check 'grpc uses otlp-grpc' contains "${line}" 'otel.exporter=\{otlp-grpc=\{endpoint=\"https://otel.example.org:4317\"'
check '... with the endpoint as it is (no path)' lacks "${line}" '4317/v1/'

run "${EP}=${C}" OTEL_EXPORTER_OTLP_PROTOCOL=http/json --
check 'http/json uses the json protocol' count_is "$(codex_line)" 'protocol=\"json\"' 3

run "${EP}=${C}" OTEL_EXPORTER_OTLP_PROTOCOL=carrier-pigeon --
check 'an unknown protocol is refused with a warning' contains "${ERR}" "unknown OTLP protocol 'carrier-pigeon'"
check '... and telemetry stays off' lacks "${OUT}" '={otlp-'
check '... the logs exporter is none' contains "$(codex_line)" '-c otel.exporter=\"none\"'
check '... and the trace exporter' contains "$(codex_line)" '-c otel.trace_exporter=\"none\"'

run "${EP}=https://otel.example.org/\"bad" --
check 'an endpoint that is not a plain URL is refused' contains "${ERR}" 'is not an http(s) URL'
check '... and nothing is passed to Codex' lacks "${OUT}" 'bad'

# ── host settings are kept ───────────────────────────────────────────────

run "${EP}=${C}" OTEL_RESOURCE_ATTRIBUTES=deployment.environment=prod OTEL_EXPORTER_OTLP_TIMEOUT=2000 \
    OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE=delta --
check 'host resource attributes come first' contains "${OUT}" 'OTEL_RESOURCE_ATTRIBUTES deployment.environment=prod\,service.instance.id='
check 'the host timeout is kept' contains "${OUT}" 'OTEL_EXPORTER_OTLP_TIMEOUT 2000'
check 'the host temporality is kept' contains "${OUT}" 'OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE delta'

# ── credentials stay outside ─────────────────────────────────────────────

run "${EP}=${C}" OTEL_EXPORTER_OTLP_HEADERS=authorization=Bearer%20secret-value --
check 'headers are not passed in' lacks "${OUT}" 'secret-value'
check '... and the user is told' contains "${ERR}" 'OTEL_EXPORTER_OTLP_HEADERS is not passed into the sandbox'

run "${EP}=${C}" OTEL_EXPORTER_OTLP_CLIENT_KEY=/etc/pki/otel.key --
check 'a client key is not passed in' lacks "${OUT}" 'otel.key'
check '... and the user is told' contains "${ERR}" 'OTEL_EXPORTER_OTLP_CLIENT_KEY is not passed into the sandbox'

# ── a collector on the host's loopback ───────────────────────────────────

run "${EP}=http://127.0.0.1:4318" --
check 'a loopback endpoint without --host-port warns' contains "${ERR}" 'add --host-port 4318'
check '... and adds no forward itself' lacks "${OUT}" '-T 4318'

run "${EP}=http://[::1]:4318" --host-port 4318 --
check 'with --host-port there is no warning' lacks "${ERR}" 'add --host-port'

run "${EP}=http://localhost:4318" --host-port 4300-4320 --
check 'a --host-port range covers it' lacks "${ERR}" 'add --host-port'

run "${EP}=http://127.0.0.1:4318" --share-net --
check 'with --share-net there is no warning' lacks "${ERR}" 'add --host-port'

# ── --exec gets the environment but no codex options ─────────────────────

run "${EP}=${C}" -- --exec env
check 'a --exec launch succeeds' rc_is 0
check 'the environment is set for the command' contains "${OUT}" 'OTEL_RESOURCE_ATTRIBUTES service.instance.id='
check 'no codex options on another command' lacks "${OUT}" 'otel.exporter='

# ── the user name cannot add attributes ──────────────────────────────────

run "${EP}=${C}" USER='a,b=c' --
check 'a launch with an odd user name succeeds' rc_is 0
check 'the user name is percent-encoded' contains "${OUT}" 'user.name=a%2Cb%3Dc'

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
