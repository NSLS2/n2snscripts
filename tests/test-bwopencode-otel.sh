#!/usr/bin/env bash
# Tests for the telemetry of bin/bwopencode and bin/bwopencode2 (the
# environment they build from the host's standard OTEL_* variables), through
# --dry-run.  Both launchers share resolve_opencode_otel and
# build_opencode_otel_env from the library, so every check runs for both.
#
# Needs bash, bwrap and python3 (for the fake pasta).  Uses a temporary HOME
# and stub OpenCode binaries, so it touches no real data and needs no OpenCode
# installed.  The fake pasta in tests/fakes/pasta-bin stands in for the
# private network.  The harnesses accept the development machine's bwrap; the
# library's owner check is not weakened for real runs.
# Run on any host:  tests/test-bwopencode-otel.sh
#
# What it cannot show: a real launch, OpenCode reading the variables, or
# telemetry reaching a collector.  See docs/bw-wrappers.md ("OpenCode
# telemetry").

# shellcheck disable=SC2016  # patterns are single quoted on purpose
set -uo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/bwopencode-otel-test.XXXXXX")"
trap 'rm -rf "${T}"' EXIT

PASS=0
FAIL=0
check() { # check DESCRIPTION CONDITION-COMMAND...
    local _desc="$1"
    shift
    if "$@"; then
        PASS=$((PASS + 1))
        printf 'ok    %s: %s\n' "${L}" "${_desc}"
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL  %s: %s\n' "${L}" "${_desc}"
    fi
}
contains() { grep -qF -- "$2" <<< "$1"; }
lacks() { ! grep -qF -- "$2" <<< "$1"; }
rc_is() { [[ "${RC}" -eq "$1" ]]; }
# count_is TEXT STRING N: STRING occurs exactly N times in TEXT.
count_is() { [[ "$(grep -oF -- "$2" <<< "$1" | wc -l)" -eq "$3" ]]; }

# ── fixtures ────────────────────────────────────────────────────────────

mkdir -p "${T}/home/.config/opencode" "${T}/home/.config/opencode2/opencode" \
    "${T}/work" "${T}/bin" "${T}/oc2"
echo '{}' > "${T}/home/.config/opencode/opencode.json"
echo '{}' > "${T}/home/.config/opencode2/opencode/opencode.json"
for _b in "${T}/bin/opencode" "${T}/bin/opencode2" "${T}/oc2/opencode.exe"; do
    printf '#!/bin/sh\necho opencode-stub\n' > "${_b}"
    chmod +x "${_b}"
done

# Any OTEL_* or OPENCODE_* variable of the machine running the tests is
# removed first.
mapfile -t HOST_VARS < <(compgen -e | grep -E '^(OTEL|OPENCODE)_' || true)
UNSET=()
for v in ${HOST_VARS[@]+"${HOST_VARS[@]}"}; do
    UNSET+=(-u "${v}")
done

# run [VAR=VALUE ...] -- ARGS...: dry-run launcher L with the fake pasta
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
        HARNESS_OC2_BIN="${T}/oc2/opencode.exe" \
        ${_env[@]+"${_env[@]}"} "${ROOT}/tests/${L}-harness" --dry-run "$@" 2> "${T}/err")"
    RC=$?
    ERR="$(cat "${T}/err")"
}

EP=OTEL_EXPORTER_OTLP_ENDPOINT
C=https://otel.example.org:4318

for L in bwopencode bwopencode2; do
    W="Warning: ${L}:"

    # ── no OTEL settings: nothing changes ────────────────────────────────

    run --
    check 'a plain launch succeeds' rc_is 0
    check 'no OTEL variables' lacks "${OUT}" 'OTEL_'
    check 'no telemetry note' lacks "${OUT}" 'OpenTelemetry'

    run OTEL_LOGS_EXPORTER=otlp OTEL_EXPORTER_OTLP_PROTOCOL=grpc --
    check 'OTEL settings without an endpoint stay outside' lacks "${OUT}" 'OTEL_'
    check '... silently' lacks "${ERR}" "${W}"

    # ── the general endpoint ─────────────────────────────────────────────

    run "${EP}=${C}" --
    check 'a launch with an endpoint succeeds' rc_is 0
    check 'the endpoint is passed in' contains "${OUT}" "--setenv ${EP} ${C} "
    check 'resource attributes carry the session' contains "${OUT}" 'OTEL_RESOURCE_ATTRIBUTES service.instance.id='
    session="$(sed -n 's/^  BWRAP_SESSION=\([0-9a-f]*\).*/\1/p' <<< "${OUT}")"
    check '... the same id as BWRAP_SESSION' contains "${OUT}" "bwrap.session=${session}"
    check '... and the launcher' contains "${OUT}" "bwrap.launcher=${L}"
    check 'exports are bounded by default' contains "${OUT}" 'OTEL_EXPORTER_OTLP_TIMEOUT 5000'
    check 'no port is forwarded' contains "${OUT}" "BWRAP_NET_HOST_PORTS=''"
    check 'the agent is told where telemetry goes' contains "${OUT}" "OpenCode sends its OpenTelemetry logs and traces"
    check '... naming the logs URL' contains "${OUT}" "\`${C}/v1/logs\`"
    check '... and the traces URL' contains "${OUT}" "\`${C}/v1/traces\`"
    check 'no warning for a remote endpoint' lacks "${ERR}" "${W}"

    run "${EP}=${C}//" --
    check 'trailing slashes are removed' contains "${OUT}" "--setenv ${EP} ${C} "

    run "${EP}=${C}" OTEL_EXPORTER_OTLP_METRICS_ENDPOINT=https://m.example.org/v1/metrics --
    check 'a metrics endpoint does not stop the export' contains "${OUT}" "--setenv ${EP} ${C} "

    run "${EP}=${C}" OTEL_EXPORTER_OTLP_PROTOCOL=http/json OTEL_EXPORTER_OTLP_LOGS_PROTOCOL=http/protobuf --
    check 'OTLP/HTTP protocols are accepted' contains "${OUT}" "--setenv ${EP} ${C} "

    run "${EP}=${C}" OTEL_EXPORTER_OTLP_LOGS_ENDPOINT="${C}/v1/logs" --
    check 'a per-signal endpoint OpenCode would use anyway is accepted' contains "${OUT}" "--setenv ${EP} ${C} "
    check '... silently' lacks "${ERR}" "${W}"

    # ── settings OpenCode cannot follow ──────────────────────────────────

    run "${EP}=${C}" OTEL_SDK_DISABLED=true --
    check 'OTEL_SDK_DISABLED=true turns telemetry off' lacks "${OUT}" 'OTEL_'

    run OTEL_EXPORTER_OTLP_TRACES_ENDPOINT="${C}/v1/traces" --
    check 'a per-signal endpoint alone is refused' contains "${ERR}" 'a per-signal endpoint alone leaves its telemetry off'
    check '... and telemetry stays off' lacks "${OUT}" 'OTEL_'

    run "${EP}=${C}" OTEL_EXPORTER_OTLP_LOGS_ENDPOINT=https://logs.example.org/v1/logs --
    check 'a different per-signal endpoint is refused' contains "${ERR}" "OpenCode would send logs to '${C}/v1/logs'"
    check '... and telemetry stays off' lacks "${OUT}" 'OTEL_'

    run "${EP}=${C}" OTEL_TRACES_EXPORTER=none --
    check 'one signal switched off is refused' contains "${ERR}" 'cannot export logs and traces separately'
    check '... and telemetry stays off' lacks "${OUT}" 'OTEL_'

    run "${EP}=${C}" OTEL_TRACES_EXPORTER=none OTEL_LOGS_EXPORTER=console --
    check 'both signals switched off: telemetry off' lacks "${OUT}" 'OTEL_'
    check '... without a warning' lacks "${ERR}" "${W}"

    run "${EP}=${C}" OTEL_LOGS_EXPORTER=console,otlp --
    check 'an exporter list with otlp is accepted' contains "${OUT}" "--setenv ${EP} ${C} "

    run "${EP}=https://otel.example.org:4317" OTEL_EXPORTER_OTLP_TRACES_PROTOCOL=grpc --
    check 'grpc is refused' contains "${ERR}" 'OTEL_EXPORTER_OTLP_TRACES_PROTOCOL=grpc, but OpenCode sends only OTLP/HTTP'
    check '... and telemetry stays off' lacks "${OUT}" 'OTEL_'

    run "${EP}=${C}" OTEL_EXPORTER_OTLP_PROTOCOL=carrier-pigeon --
    check 'an unknown protocol is refused' contains "${ERR}" "unknown OTLP protocol 'carrier-pigeon'"
    check '... and telemetry stays off' lacks "${OUT}" 'OTEL_'

    run "${EP}=otel.example.org:4318" --
    check 'an endpoint that is not a URL is refused' contains "${ERR}" 'is not an http(s) URL'
    check '... and is not passed in' lacks "${OUT}" 'otel.example.org'

    # ── host settings ────────────────────────────────────────────────────

    run "${EP}=${C}" OTEL_RESOURCE_ATTRIBUTES=deployment.environment=prod OTEL_EXPORTER_OTLP_TIMEOUT=2000 --
    check 'host resource attributes come first' contains "${OUT}" 'OTEL_RESOURCE_ATTRIBUTES deployment.environment=prod\,service.instance.id='
    check 'the host timeout is kept' contains "${OUT}" 'OTEL_EXPORTER_OTLP_TIMEOUT 2000'

    run "${EP}=${C}" OTEL_RESOURCE_ATTRIBUTES='team=a%2Cb,site=nsls%zz' --
    check 'unparseable host attributes are warned about' contains "${ERR}" 'OpenCode cannot parse OTEL_RESOURCE_ATTRIBUTES'
    check '... and left out' lacks "${OUT}" 'team=a'
    check '... the session tags are kept' contains "${OUT}" 'OTEL_RESOURCE_ATTRIBUTES service.instance.id='

    run "${EP}=${C}" OTEL_RESOURCE_ATTRIBUTES='a=1,' --
    check 'a trailing comma is unparseable' contains "${ERR}" 'OpenCode cannot parse OTEL_RESOURCE_ATTRIBUTES'

    run "${EP}=${C}" OTEL_RESOURCE_ATTRIBUTES='team=a%2Cb' --
    check 'escaped host attributes are kept' contains "${OUT}" 'team=a%2Cb\,service.instance.id='

    # ── credentials stay outside ─────────────────────────────────────────

    run "${EP}=${C}" OTEL_EXPORTER_OTLP_HEADERS=authorization=Bearer%20secret-value --
    check 'headers are not passed in' lacks "${OUT}" 'secret-value'
    check '... and the user is told' contains "${ERR}" "${W} OTEL_EXPORTER_OTLP_HEADERS is not passed into the sandbox"

    # ── a collector on the host's loopback ───────────────────────────────

    run "${EP}=http://127.0.0.1:4318" --
    check 'a loopback endpoint without --host-port warns' contains "${ERR}" 'add --host-port 4318'
    check '... once' count_is "${ERR}" 'add --host-port 4318' 1
    check '... and adds no forward itself' contains "${OUT}" "BWRAP_NET_HOST_PORTS=''"

    run "${EP}=http://localhost:4318" --host-port 4318 --
    check 'with --host-port there is no warning' lacks "${ERR}" 'add --host-port'

    # ── --exec gets the environment ──────────────────────────────────────

    run "${EP}=${C}" -- --exec env
    check 'a --exec launch succeeds' rc_is 0
    check 'the environment is set for the command' contains "${OUT}" "--setenv ${EP} ${C} "

    # ── the user name cannot add attributes ──────────────────────────────

    run "${EP}=${C}" USER='a,b=c' --
    check 'the user name is percent-encoded' contains "${OUT}" 'user.name=a%2Cb%3Dc'
done

# ── bwopencode: AI SDK spans ─────────────────────────────────────────────

L=bwopencode
echo '{"experimental": {"openTelemetry": true}}' > "${T}/home/.config/opencode/opencode.json"
run "${EP}=${C}" --
check 'experimental.openTelemetry is warned about' contains "${ERR}" 'sets experimental.openTelemetry, so the traces'
run --
check '... only when telemetry is on' lacks "${ERR}" 'experimental.openTelemetry'
echo '{}' > "${T}/home/.config/opencode/opencode.json"
echo '{"experimental":{"openTelemetry":true}}' > "${T}/work/opencode.json"
run "${EP}=${C}" --
check '... in a project config too' contains "${ERR}" "${T}/work/opencode.json sets experimental.openTelemetry"
rm -f "${T}/work/opencode.json"

# ── bwopencode2: --serve ─────────────────────────────────────────────────

L=bwopencode2
run "${EP}=${C}" -- --serve --share-net
check '--serve gets the endpoint' contains "${OUT}" "--setenv ${EP} ${C} "

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
