#!/usr/bin/env bash
# Tests for --bwprofile (load_profile and lib/bwrap_profile.py): the start
# directory, the extra paths, the older "dirs" form, and the errors.
#
# Sources the library, so it needs no sandbox and no bwrap.  Needs bash 4.4
# or newer and python3.
# Run on any host:  tests/test-profile.sh

set -uo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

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

# A home of its own beside the checkout (see test-blocked-paths.sh for why not /tmp).
_T="$(mktemp -d "${ROOT}/.profile-test.XXXXXX")"
_T="$(readlink -f "${_T}")"
trap 'rm -rf "${_T}"' EXIT
export HOME="${_T}" XDG_CONFIG_HOME="${_T}/.config" \
    XDG_DATA_HOME="${_T}/.local/share" XDG_RUNTIME_DIR="${_T}/run"
mkdir -p "${_T}/.config" "${_T}/.ssh" "${_T}/work/sub" "${_T}/data" "${_T}/scratch"
SETTINGS="${_T}/.config/n2snassistant.json"

# load NAME: run load_profile in a subshell and print the working directory,
# the extra paths and the ports, one per line; the exit code and stderr are
# load_profile's.
load() (
    EXTRA_RO_PATHS=(/given/ro)
    EXTRA_RW_PATHS=()
    cd / && load_profile "$1" || exit
    printf 'cwd=%s\n' "$(pwd -P)"
    printf 'ro=%s\n' "${EXTRA_RO_PATHS[@]}"
    printf 'rw=%s\n' "${EXTRA_RW_PATHS[@]+"${EXTRA_RW_PATHS[@]}"}"
    printf 'publish=%s\n' "${NET_PUBLISH[@]+"${NET_PUBLISH[@]}"}"
    printf 'host_port=%s\n' "${NET_HOST_PORTS[@]+"${NET_HOST_PORTS[@]}"}"
)
has() { [[ "$1" == *"$2"* ]]; }
lacks() { [[ "$1" != *"$2"* ]]; }

cat > "${SETTINGS}" << 'EOF'
{
  "default": "xpd",
  "profiles": {
    "xpd": {"dir": "~/work", "ro": ["~/data", "/usr/share"], "rw": ["~/scratch"]},
    "bare": {},
    "secret": {"ro": ["~/.ssh"]},
    "missing": {"dir": "~/nowhere"},
    "badro": {"ro": "~/data"},
    "nulro": {"ro": ["/usr\u0000rw\u0000/tmp"]},
    "nuldir": {"dir": "~/work\u0000rw\u0000/tmp"},
    "reldir": {"dir": "sub"},
    "ports": {"publish": [8888, "9000-9001:8000-8001"], "host_port": ["5432:15432"]},
    "badport": {"publish": ["http"]},
    "boolport": {"publish": [true]},
    "denied": {"host_port": [2375]},
    "clash": {"publish": ["8888"], "host_port": ["7000:8888"]}
  }
}
EOF

out="$(load xpd 2>&1)"
check 'dir is the working directory' has "${out}" "cwd=${_T}/work"
check 'ro paths are added after the ones given' has "${out}" $'ro=/given/ro\nro=~/data\nro=/usr/share'
check 'rw paths are added' has "${out}" "rw=~/scratch"

out="$(load bare 2>&1)"
check 'a profile without dir stays where it is' has "${out}" "cwd=/"

out="$(load nosuch 2>&1)"
check 'an unknown profile fails' test $? -ne 0
check '... and lists the profiles' has "${out}" "no profile 'nosuch' (profiles: badport, badro, bare, boolport, clash, denied, missing, nuldir, nulro, ports, reldir, secret, xpd)"

out="$(load missing 2>&1)"
check 'a dir that does not exist fails' test $? -ne 0
check '... and says which' has "${out}" "cannot change to '${_T}/nowhere'"

out="$(load badro 2>&1)"
check 'ro that is not a list fails' test $? -ne 0
check '... and says why' has "${out}" "'ro' must be a list of paths"

out="$(load nulro 2>&1)"
check 'a NUL in an ro path fails (it would end the field)' test $? -ne 0
check '... and says why' has "${out}" "'ro' must be a list of paths"
check '... and adds no rw path' lacks "${out}" "rw="

out="$(load nuldir 2>&1)"
check 'a NUL in dir fails' test $? -ne 0
check '... and says why' has "${out}" "'dir' must be a path"

# CDPATH would make `cd sub` land in ~/work/sub, which is then mounted read-write.
out="$(CDPATH="${_T}/work" load reldir 2>&1)"
check 'a relative dir fails (cd would search CDPATH)' test $? -ne 0
check '... and says why' has "${out}" "'dir' must be an absolute path or start with ~"
check '... and does not change to the CDPATH match' lacks "${out}" "cwd="

out="$(load ports 2>&1)"
check 'publish ports are added, a number as well as a string' has "${out}" $'publish=8888\npublish=9000-9001:8000-8001'
check 'host_port ports are added' has "${out}" "host_port=5432:15432"

out="$(load badport 2>&1)"
check 'a publish entry that is not a port fails' test $? -ne 0
check '... with the --publish check' has "${out}" "--publish"

out="$(load boolport 2>&1)"
check 'true is not a port' test $? -ne 0
check '... and says why' has "${out}" "'publish' must be a list of PORT[:SANDBOXPORT]"

out="$(load denied 2>&1)"
check 'a host_port on the deny list is refused' test $? -ne 0
check '... as --host-port refuses it' has "${out}" "host port 2375 is refused"

out="$(load clash 2>&1)"
check 'one sandbox port for publish and host_port is refused' test $? -ne 0
check '... as with the options' has "${out}" "used by both --publish and --host-port"

# A profile path gets the --ro-path checks when the mounts are built.
mount_profile() (
    EXTRA_RO_PATHS=()
    EXTRA_RW_PATHS=()
    # shellcheck disable=SC2034  # read by build_extra_path_mounts
    BWRAP_ARGS=()
    load_profile "$1"
    resolve_common_paths
    build_extra_path_mounts
)
out="$(mount_profile secret 2>&1)"
check 'a blocked path in a profile is refused' test $? -ne 0
check '... by the blocked list' has "${out}" "is inside the blocked path"

printf '{"dirs": ["~/work", "~/data/"]}' > "${SETTINGS}"
out="$(load work 2>&1)"
check 'the older dirs form gives a profile per directory' has "${out}" "cwd=${_T}/work"
out="$(load data 2>&1)"
check '... named after its last part, trailing / or not' has "${out}" "cwd=${_T}/data"

printf '{"cwd": "~/work"}' > "${SETTINGS}"
out="$(load work 2>&1)"
check 'the older cwd form works' has "${out}" "cwd=${_T}/work"

printf '{"profiles": ' > "${SETTINGS}"
out="$(load xpd 2>&1)"
check 'a file that is not JSON fails' test $? -ne 0
check '... and names the file' has "${out}" "${SETTINGS}:"

rm -f "${SETTINGS}"
out="$(load xpd 2>&1)"
check 'no settings file fails' test $? -ne 0
check '... and says so' has "${out}" "No such file or directory"

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
