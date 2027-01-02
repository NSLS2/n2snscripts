#!/usr/bin/env bash
# bwrap_sandbox_lib.sh — Shared library for bubblewrap sandbox wrappers.
#
# Provides the common infrastructure for sandboxing CLI tools with bwrap:
#   - bwrap version detection and capability flags
#   - Dynamic mount helpers (deduplication, symlink resolution, npm detection)
#   - Git config include-path parsing
#   - Sandbox PATH construction
#   - Shell detection
#   - All shared bwrap mounts: base system, binary masking, /sys (cpu +
#     node topology, read-only), /etc, home tmpfs,
#     working directory, git config, pixi, ccache, npm, user bin, NSLS-II,
#     dynamic tool mounts, user-supplied extra paths (--ro-path / --rw-path)
#   - Environment variable framework (clean env + passthrough)
#   - Private network namespace via pasta, with opt-in port forwards
#   - Launch logic (dry-run printing and pasta + fd relay + bwrap exec)
#
# Tool-specific wrapper scripts source this file and provide:
#   - Argument parsing (parse_wrapper_args) — must handle --ro-path/--rw-path
#     and accumulate values into the shared EXTRA_RO_PATHS/EXTRA_RW_PATHS arrays
#   - Binary resolution: call bwrap_resolve_tool NAME [HINT] (sets _TOOL_BIN and _TOOL_CMD)
#   - Help text (show_help)
#   - Tool-specific path resolution, host directory creation, mounts, and env vars
#   - main() orchestrating the build sequence — must call build_extra_path_mounts
#     after build_dynamic_tool_mounts, detect_net_capabilities after
#     detect_kernel_capabilities, and build_net_isolation after build_etc_mounts
#   - --publish / --publish-addr / --host-port / --share-net / --net-backend /
#     --net-allow-all in parse_wrapper_args, through net_add_publish,
#     net_set_publish_addr, net_add_host_port, net_set_share, net_set_backend
#     and net_set_allow_all; net_print_help in show_help
#
# Usage (in tool wrapper scripts):
#   SCRIPT_DIR="$(dirname "$(readlink -f "$0")")"
#   source "${SCRIPT_DIR}/bwrap_sandbox_lib.sh"
#
# Requires: bwrap >= 0.4.0 (RHEL 8)
#   Binary masking is verified on RHEL 8.10 (bubblewrap-0.4.0-3.el8_10) and EL9 (0.6.3).
# Network: a private network namespace from pasta (package passt, RHEL 9+),
#   else slirp4netns (RHEL 8) with python3; both need /dev/net/tun
#   and unprivileged user namespaces.  Without either the launch stops
#   (exit 3) unless --share-net is given (see "Network isolation").

# Guard against double-sourcing.
[[ -n "${_BWRAP_SANDBOX_LIB_SOURCED:-}" ]] && return 0
_BWRAP_SANDBOX_LIB_SOURCED=1

# ═══════════════════════════════════════════════════════════════════
# Global state
# ═══════════════════════════════════════════════════════════════════

# Wrapper control flags (set by tool-specific parse_wrapper_args)
# shellcheck disable=SC2034  # used by tool wrappers that source this library
DRY_RUN=0
# shellcheck disable=SC2034  # used by tool wrappers that source this library
TEST_CMD=""
# shellcheck disable=SC2034  # used by tool wrappers that source this library
SHOW_HELP=0
# shellcheck disable=SC2034  # used by print_dry_run and launch_sandbox
TOOL_ARGS=()
# shellcheck disable=SC2034  # set by tool wrappers when --new-session is requested
FORCE_NEW_SESSION=0

# Extra user-supplied paths to mount into the sandbox.
# Populated by tool-specific parse_wrapper_args via --ro-path / --rw-path.
# Validated and mounted by build_extra_path_mounts.
# shellcheck disable=SC2034  # used by tool wrappers that source this library
EXTRA_RO_PATHS=()
# shellcheck disable=SC2034  # used by tool wrappers that source this library
EXTRA_RW_PATHS=()

# Private network namespace (see "Network isolation").  Filled by the
# launchers' parse_wrapper_args through net_add_publish, net_add_host_port,
# net_set_publish_addr and net_set_share; turned into pasta
# arguments by build_net_isolation.  NET_SHARE=1 (--share-net) keeps the
# sandbox on the host network; NET_BACKEND_FORCE (--net-backend) restricts the
# choice to one backend.  NET_PUBLISH and NET_HOST_PORTS hold validated specs
# "PORTS[:SANDBOXPORTS]" (PORTS is N or LOW-HIGH).  NET_FILTER=0
# (--net-allow-all) lifts the outbound port filter (see "Outbound filter").
NET_PUBLISH=()
NET_PUBLISH_ADDR=""
# Set (to the option's name) when a launcher fixes NET_PUBLISH_ADDR itself
# (bwopencode2 --serve): the address must then not move, and errors say why.
NET_PUBLISH_ADDR_FIXED_BY=""
NET_HOST_PORTS=()
NET_SHARE=0
NET_BACKEND_FORCE=""
NET_FILTER=1
PASTA_ARGS=()

# N2C access tokens requested with --n2c-token (names, or "all").
# Populated by add_n2c_token; mounted by build_n2c_token_mounts.
N2C_TOKENS=()
# Token names requested with --n2c-passthrough (names, or "all").  Their tokens
# are not mounted: build_n2c_passthrough starts a helper outside the sandbox.
N2C_PASSTHROUGH=()
# What build_n2c_passthrough keeps out of the sandbox (canonical paths): the token
# directories it passes through and the helper's cache.  verify_n2c_passthrough_not_exposed
# checks that no mount reaches them.
N2C_PASSTHROUGH_RESERVED=()
# The token files build_n2c_token_mounts mounted (canonical paths).
# shellcheck disable=SC2034  # read by the launchers (bwclaude)
N2C_TOKEN_FILES=()

# Sandbox context file (see "Sandbox context" below).  The launchers set
# SANDBOX_CONTEXT_ENABLED=0 for --no-sandbox-context and fill
# SANDBOX_CONTEXT_NOTES with tool-specific markdown lines before calling
# build_sandbox_context.  SANDBOX_CONTEXT_PATH is the path of the file inside
# the sandbox once build_sandbox_context has emitted it (empty otherwise).
# shellcheck disable=SC2034  # used by tool wrappers that source this library
SANDBOX_CONTEXT_ENABLED=1
# shellcheck disable=SC2034  # used by tool wrappers that source this library
SANDBOX_CONTEXT_NOTES=()
SANDBOX_CONTEXT_PATH=""
_SANDBOX_CONTEXT_TEXT=""

# Tool binary (set by bwrap_resolve_tool)
_TOOL_BIN=""
_TOOL_CMD=()

# bwrap construction
BWRAP_ARGS=()
declare -A _MOUNTED_PREFIXES=()
_EXTRA_PATH_DIRS=()

# Descriptors that bwrap reads (--file, --ro-bind-data), opened by the fd
# relay just before bwrap starts (see "File descriptor relay").
_BWRAP_FD=""
_BWRAP_FD_NEXT=10
_BWRAP_FD_RELAY=()
declare -A _BWRAP_FD_DATA=()
declare -A _BWRAP_FD_LABEL=()

# Cached result of `npm prefix -g` (resolved at most once per run).
# _NPM_PREFIX_RESOLVED flips to 1 after the first lookup; _NPM_PREFIX holds
# the value (empty string if npm is absent or the lookup failed).
_NPM_PREFIX=""
_NPM_PREFIX_RESOLVED=0

# Sandbox environment
SANDBOX_PATH=""
SANDBOX_SHELL=""
# NAME=VALUE entries for variables forwarded from the host (pass_through_if_set,
# forward_env_by_prefix) and other values that may be secret.  They are given
# to bwrap through the environment loader (see launch_sandbox) rather than as
# --setenv arguments, so they never appear on any command line.
SANDBOX_ENV=()

# Kernel capability flags (set by detect_kernel_capabilities)
KERNEL_HAS_TIOCSTI_CAP_GUARD=0

# Git include tracking (used by parse_git_includes).
# GIT_INCLUDE_PATHS holds the CANONICAL (realpath) include files;
# GIT_INCLUDE_VISIBLE holds, at the same index, the path git itself will
# open once every symlinked directory that precedes a ".." has been
# resolved physically (see _bwrap_include_visible_path).  They differ when a
# parent directory of the include is a symlink; build_git_mounts then mounts
# the content at both paths.
# _GIT_INCLUDE_SEEN is keyed by the RAW include path (as git computes it), not
# by (canonical, visible): two raw paths that reach the same file can need
# different directories to exist in the sandbox (GIT_INCLUDE_PREDIRS), so each
# distinct raw path is its own record; build_git_mounts de-duplicates the
# resulting binds and directories.
declare -A _GIT_INCLUDE_SEEN=()
# _GIT_INCLUDE_PARSED: config files already read by parse_git_includes, keyed
# by the path AS OPENED (not the canonical path: two symlinks to one file each
# need their own traversal, because their relative includes resolve against
# different directories).  Include loops end at the depth limit.
declare -A _GIT_INCLUDE_PARSED=()
# Maximum include nesting followed (git's own limit is 10).
_GIT_INCLUDE_MAX_DEPTH=10
GIT_INCLUDE_PATHS=()
GIT_INCLUDE_VISIBLE=()
# GIT_INCLUDE_PREDIRS: at the same index, a newline-separated list of
# directories that must exist in the sandbox so git can resolve ".." in the
# include path it opens (see _bwrap_include_visible_path).
GIT_INCLUDE_PREDIRS=()
# GIT_INCLUDE_LINKS: at the same index, a newline-separated list of symlinked
# directories that precede a ".." in the include path.  The sandbox $HOME is
# a tmpfs, so build_git_mounts recreates them with --symlink; the kernel then
# resolves ".." against the symlink target exactly as it does on the host.
GIT_INCLUDE_LINKS=()
# GIT_INCLUDE_RAW: at the same index, the include path exactly as git computes
# it (not normalised); used to find where git looks for the file when a
# symlinked directory could not be recreated (see _bwrap_include_lexical_path).
GIT_INCLUDE_RAW=()

# Results of _bwrap_canonicalize_safe / _bwrap_include_visible_path /
# _bwrap_path_blocked (globals, because _check_path_safe calls exit and must
# not run in a subshell).
_BWRAP_CANON=""
_BWRAP_INC_VISIBLE=""
_BWRAP_GIT_VALUE=""
_BWRAP_INC_PREDIRS=""
_BWRAP_INC_LINKS=""
_BWRAP_INC_LEXICAL=""
_BWRAP_INC_LEXDIRS=""
_BWRAP_LEX_DEST=""
_BWRAP_BLOCKED_KIND=""
_BWRAP_BLOCKED_PREFIX=""

# Symlinks already handled by _bwrap_git_recreate_link: path -> 0 (present or
# recreated in the sandbox) / 1 (could not be recreated).
declare -A _GIT_LINK_STATUS=()
# Subset of the failed symlinks above: LINK -> 1 when LINK exists in the
# sandbox as a plain directory (see _bwrap_git_recreate_link).
declare -A _GIT_LINK_CONFLICT=()

# Working directory state (set by build_workdir_mount)
_BIND_DIR=""
_GIT_ROOT=""

# Common paths (set by resolve_common_paths).  _HOME is the logical $HOME;
# _HOME_CANON is its readlink -f form.  They differ when home is reached
# through a symlink (NFS/automount), and the $HOME-or-ancestor check must
# consult both because candidate paths are canonicalized before it runs.
# _PWD is the physical (pwd -P) working directory.  _USER is $USER, which can
# be unset under `set -u` (cron/CI), with a fallback to bwrap_account_name.
_HOME=""
_HOME_CANON=""
_PWD=""
_USER=""

# ═══════════════════════════════════════════════════════════════════
# Shared helper functions
# ═══════════════════════════════════════════════════════════════════

# _version_ge A B
#   Return 0 (true) if dotted version A is greater than or equal to B.
#   Uses `sort -V` (GNU coreutils, bash 4.1-era and later) so that
#   multi-component versions like 0.11.0 sort correctly against 0.5.0 —
#   a plain string/integer comparison would mis-order 0.11 vs 0.5.
_version_ge() {
    local a="$1" b="$2"
    [[ "${a}" == "${b}" ]] && return 0
    # If the lexicographically-smallest version (per sort -V) is B, then A > B.
    [[ "$(printf '%s\n%s\n' "${a}" "${b}" | sort -V | head -n1)" == "${b}" ]]
}

# Detect kernel-level security features that affect bwrap argument choice.
#
# TIOCSTI capability guard (Linux 5.14+):
#   On kernels >= 5.14, the TIOCSTI ioctl requires CAP_SYS_ADMIN on any
#   tty that is not the process's own controlling terminal.  bwrap drops
#   all capabilities unconditionally, so TIOCSTI is already blocked at
#   the kernel level — making --new-session redundant for that threat.
#
#   On older kernels (e.g. RHEL 8 / 4.18), --new-session is the only
#   guard against TIOCSTI injection and must be kept.
#
#   We omit --new-session when this guard is present so that SIGWINCH
#   (terminal resize) is delivered correctly from tmux and other
#   multiplexers to the sandboxed process.
detect_kernel_capabilities() {
    local _kver
    _kver="$(uname -r)"
    _kver="${_kver%%-*}"            # strip suffix e.g. "5.14.0-427.el9" -> "5.14.0"

    KERNEL_HAS_TIOCSTI_CAP_GUARD=0
    if _version_ge "${_kver}" "5.14"; then KERNEL_HAS_TIOCSTI_CAP_GUARD=1; fi
}

detect_shell() {
    SANDBOX_SHELL="$(command -v bash 2> /dev/null || echo /bin/sh)"
}

# bwrap_check_account
#   Refuse to run for root and shared/service accounts.  The check itself is
#   /opt/nsls2/libexec/agent-account-check, deployed by ansible: it prints a
#   boxed refusal to stderr and exits non-zero for those accounts, and exits
#   0 silently otherwise.  Every launcher calls this first in main().
#   The path is deliberately hard-coded (not overridable from the environment,
#   which would let a user point it at /bin/true).  When the script is not
#   installed this is a no-op: hosts without the ansible deploy are still
#   protected by the filesystem ACLs on the agent installs.
bwrap_check_account() {
    local _checker="/opt/nsls2/libexec/agent-account-check"
    if [[ -f "${_checker}" && -x "${_checker}" ]]; then
        "${_checker}" || exit $?
    fi
}

# _bwrap_filter_path
#   Set _BWRAP_FILTERED_PATH to PATH with exact, non-empty entries from
#   N2SNSCRIPTS_TOOL_EXCLUDE_PATH removed.  Returns 1 when every PATH entry
#   was excluded (PATH="" would make command -v search the current dir).
#   A no-op for callers when N2SNSCRIPTS_TOOL_EXCLUDE_PATH is unset: they
#   should skip this function in that case.
_BWRAP_FILTERED_PATH=""
_bwrap_filter_path() {
    local _excluded_dir _path_dir _remaining_path="${PATH-}" _remaining_exclusions
    local _has_separator _has_exclusion_separator _is_excluded _retained_count=0
    local -a _excluded_dirs=() _filtered_dirs=()
    local IFS=:

    # Split manually rather than with read: read stops at the first newline,
    # while exclusion entries may themselves contain newlines.
    _remaining_exclusions="${N2SNSCRIPTS_TOOL_EXCLUDE_PATH}"
    while :; do
        if [[ "${_remaining_exclusions}" == *:* ]]; then
            _has_exclusion_separator=1
            _excluded_dir="${_remaining_exclusions%%:*}"
            _remaining_exclusions="${_remaining_exclusions#*:}"
        else
            _has_exclusion_separator=0
            _excluded_dir="${_remaining_exclusions}"
        fi
        [[ -n "${_excluded_dir}" ]] && _excluded_dirs+=("${_excluded_dir}")
        [[ "${_has_exclusion_separator}" -eq 1 ]] || break
    done

    while :; do
        if [[ "${_remaining_path}" == *:* ]]; then
            _has_separator=1
            _path_dir="${_remaining_path%%:*}"
            _remaining_path="${_remaining_path#*:}"
        else
            _has_separator=0
            _path_dir="${_remaining_path}"
        fi

        _is_excluded=0
        for _excluded_dir in "${_excluded_dirs[@]}"; do
            if [[ -n "${_excluded_dir}" && "${_path_dir}" == "${_excluded_dir}" ]]; then
                _is_excluded=1
                break
            fi
        done
        if [[ "${_is_excluded}" -eq 0 ]]; then
            _filtered_dirs+=("${_path_dir}")
            ((_retained_count += 1))
        fi

        [[ "${_has_separator}" -eq 1 ]] || break
    done

    # An empty retained entry is meaningful (it searches the current
    # directory), but an entirely filtered PATH must not become PATH="".
    [[ "${_retained_count}" -gt 0 ]] || return 1

    _BWRAP_FILTERED_PATH="${_filtered_dirs[*]}"
}

# bwrap_find_tool TOOL
#   Locate TOOL using PATH with exact, non-empty entries from
#   N2SNSCRIPTS_TOOL_EXCLUDE_PATH removed.  This affects lookup only.
bwrap_find_tool() {
    if [[ -z "${N2SNSCRIPTS_TOOL_EXCLUDE_PATH:-}" ]]; then
        command -v -- "$1"
        return
    fi

    _bwrap_filter_path || return 1
    local PATH="${_BWRAP_FILTERED_PATH}"
    command -v -- "$1"
}

# ── Agent binary resolution and the "restricted" box ─────────────
# NOTE: bwrap_account_name and bwrap_print_banner mirror the box drawing in
# the ansible template roles/base/templates/agent-account-check.sh.j2 in
# NSLS2/ansible (same UTF-8/ASCII glyphs, 78-column border, 76-column panel,
# colour rules and padding arithmetic).  The two copies must be kept in step:
# a change to the look of one box must be made in the other.

# bwrap_account_name
#   Print the current account name, or the numeric uid when the uid has no
#   name.  `id -un` can print the number and still fail for an unnamed uid,
#   so its exit status is ignored and an empty result falls back to `id -u`.
bwrap_account_name() {
    local _name
    _name="$(/usr/bin/id -un 2> /dev/null || true)"
    printf '%s\n' "${_name:-$(/usr/bin/id -u)}"
}

# _bwrap_banner_panel VERTICAL CONTENT STYLE RESET
#   One left-aligned panel line (76 columns of content between the borders).
_bwrap_banner_panel() {
    local _vertical="$1" _content="$2" _style="$3" _reset="$4"
    local _padding=$((76 - ${#_content}))

    printf '%s %s%s%s%*s %s\n' \
        "${_vertical}" "${_style}" "${_content}" "${_reset}" "${_padding}" '' "${_vertical}" >&2
}

# _bwrap_banner_centered VERTICAL CONTENT STYLE RESET
#   One centred panel line.
_bwrap_banner_centered() {
    local _vertical="$1" _content="$2" _style="$3" _reset="$4"
    local _padding=$((76 - ${#_content}))
    local _left_padding=$((_padding / 2))
    local _right_padding=$((_padding - _left_padding))

    printf '%s %*s%s%s%s%*s %s\n' \
        "${_vertical}" "${_left_padding}" '' "${_style}" "${_content}" "${_reset}" \
        "${_right_padding}" '' "${_vertical}" >&2
}

# bwrap_print_banner TITLE LINE...
#   Draw a boxed message on STDERR (never /dev/tty, so it works without a
#   terminal): blank line, box, blank line.  Layout: blank panel line,
#   centred bold-red TITLE between warning markers, blank panel line, each
#   LINE left-aligned (longer than 76 columns => truncated with an ellipsis
#   so the border stays aligned), blank panel line.  UTF-8 locales get
#   box-drawing glyphs; others get ASCII.  Colour only when stderr is a tty,
#   NO_COLOR is unset and TERM is set and not "dumb".
#   Mirrors agent-account-check.sh.j2 in NSLS2/ansible -- keep in step.
bwrap_print_banner() {
    local _title="$1"
    shift
    local _top_left _top_right _bottom_left _bottom_right
    local _horizontal _vertical _warning_marker _ellipsis
    local _style_reset='' _style_bold_red='' _border='' _column _line

    if [[ "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" =~ [Uu][Tt][Ff]-?8 ]]; then
        _top_left='┌'
        _top_right='┐'
        _bottom_left='└'
        _bottom_right='┘'
        _horizontal='─'
        _vertical='│'
        _warning_marker='⚠'
        _ellipsis='…'
    else
        _top_left='+'
        _top_right='+'
        _bottom_left='+'
        _bottom_right='+'
        _horizontal='-'
        _vertical='|'
        _warning_marker='[!]'
        _ellipsis='...'
    fi

    if [[ -t 2 && -z "${NO_COLOR:-}" && -n "${TERM:-}" && "${TERM}" != dumb ]]; then
        _style_reset=$'\033[0m'
        _style_bold_red=$'\033[1;31m'
    fi

    # tr is byte-oriented and corrupts multibyte box-drawing characters.
    for ((_column = 0; _column < 78; _column++)); do
        _border+="${_horizontal}"
    done

    printf '\n%s%s%s\n' "${_top_left}" "${_border}" "${_top_right}" >&2
    _bwrap_banner_panel "${_vertical}" '' '' "${_style_reset}"
    _bwrap_banner_centered "${_vertical}" "${_warning_marker}  ${_title}  ${_warning_marker}" \
        "${_style_bold_red}" "${_style_reset}"
    _bwrap_banner_panel "${_vertical}" '' '' "${_style_reset}"
    for _line in "$@"; do
        if ((${#_line} > 76)); then
            _line="${_line:0:76-${#_ellipsis}}${_ellipsis}"
        fi
        _bwrap_banner_panel "${_vertical}" "${_line}" '' "${_style_reset}"
    done
    _bwrap_banner_panel "${_vertical}" '' '' "${_style_reset}"
    printf '%s%s%s\n\n' "${_bottom_left}" "${_border}" "${_bottom_right}" >&2
}

# _bwrap_first_candidate NAME
#   Set _BWRAP_CANDIDATE to the first PATH entry (exclusion-filtered by
#   N2SNSCRIPTS_TOOL_EXCLUDE_PATH, like bwrap_find_tool) called NAME that
#   exists as a path or as a symlink -- even when it is not usable.  Returns
#   1 (and leaves it empty) when there is none.
_BWRAP_CANDIDATE=""
_bwrap_first_candidate() {
    local _name="$1" _search_path="${PATH-}" _dir _candidate _has_separator
    _BWRAP_CANDIDATE=""
    if [[ -n "${N2SNSCRIPTS_TOOL_EXCLUDE_PATH:-}" ]]; then
        _bwrap_filter_path || return 1
        _search_path="${_BWRAP_FILTERED_PATH}"
    fi

    while :; do
        if [[ "${_search_path}" == *:* ]]; then
            _has_separator=1
            _dir="${_search_path%%:*}"
            _search_path="${_search_path#*:}"
        else
            _has_separator=0
            _dir="${_search_path}"
        fi
        _candidate="${_dir:-.}/${_name}"
        if [[ -e "${_candidate}" || -L "${_candidate}" ]]; then
            _BWRAP_CANDIDATE="${_candidate}"
            return 0
        fi
        [[ "${_has_separator}" -eq 1 ]] || break
    done
    return 1
}

# _bwrap_symlink_is_restricted LINK
#   Return 0 when following the symlink LINK directory by directory from "/"
#   reaches a directory that exists but cannot be entered (`-d && ! -x`)
#   before the final file.  That is what an ansible ACL `group:<g>:---` on an
#   agent package directory looks like to a denied user: the symlink in
#   /usr/local/bin is visible but its target is `-e` false because a parent
#   directory cannot be traversed.  Returns 1 otherwise (including a
#   dangling link, where the missing component's parent IS enterable).
#   The raw `readlink` target is used (no -f); a relative target is resolved
#   against the link's directory; "." and ".." are handled lexically; a
#   component that is itself a symlink is resolved with `readlink -f` (a
#   failure counts as broken); at most 10 symlink hops are followed.
_bwrap_symlink_is_restricted() {
    local _link="$1" _hops=0 _target _resolved _next _comp _i _last
    local -a _parts

    while :; do
        ((_hops += 1))
        [[ "${_hops}" -le 10 ]] || return 1
        _target="$(readlink -- "${_link}")" || return 1
        [[ -n "${_target}" ]] || return 1
        if [[ "${_target}" != /* ]]; then
            [[ "${_link}" == /* ]] || _link="${PWD}/${_link}"
            _target="${_link%/*}/${_target}"
        fi

        _resolved="/"
        IFS='/' read -ra _parts <<< "${_target}"
        _last=$((${#_parts[@]} - 1))
        for ((_i = 0; _i <= _last; _i++)); do
            _comp="${_parts[_i]}"
            case "${_comp}" in
                '' | .) continue ;;
                ..)
                    _resolved="${_resolved%/*}"
                    [[ -n "${_resolved}" ]] || _resolved="/"
                    continue
                    ;;
            esac
            _next="${_resolved%/}/${_comp}"

            if [[ "${_i}" -eq "${_last}" ]]; then
                # Final component: another symlink hop, or the end of the road.
                if [[ -L "${_next}" ]]; then
                    _link="${_next}"
                    continue 2
                fi
                return 1
            fi

            if [[ -L "${_next}" ]]; then
                _next="$(readlink -f -- "${_next}")" || return 1
            fi
            [[ -e "${_next}" ]] || return 1
            [[ -d "${_next}" ]] || return 1
            if [[ ! -x "${_next}" ]]; then
                return 0
            fi
            _resolved="${_next}"
        done
        # Target ended in "/", "." or ".." (a directory): nothing more to follow.
        return 1
    done
}

# bwrap_show_tool_help NAME
#   Finish a launcher's --help after its own text has been printed.  When the
#   tool NAME is usable, re-exec the launcher as `--exec "NAME --help"` so the
#   tool's own help comes from inside the fully built sandbox.  Otherwise say
#   so and exit 0: the wrapper help must not depend on the tool being
#   installed.  Never returns.
bwrap_show_tool_help() {
    local _name="$1" _bin
    _bin="$(bwrap_find_tool "${_name}" 2> /dev/null || true)"
    if [[ -n "${_bin}" && -x "${_bin}" ]]; then
        exec "$0" --exec "${_bin} --help"
    fi
    echo "('${_name}' is not available here, so its own --help is not shown.)"
    exit 0
}

# bwrap_resolve_tool NAME [NOT_FOUND_HINT]
#   Resolve the agent binary NAME for a launcher, setting _TOOL_BIN and
#   _TOOL_CMD (TEST_CMD, split into words, overrides the command).  When NAME
#   cannot be used, exit 1 with a message that tells three cases apart:
#     restricted     NAME is a symlink whose target directory exists but
#                    cannot be entered (the ansible ACL on shared/service
#                    accounts): the same box as the ansible account check
#                    (without the docs links), naming the tool.
#     installed incorrectly
#                    a dangling symlink, or a file that is not executable.
#     not installed  nothing called NAME in PATH; NOT_FOUND_HINT (optional)
#                    is printed on a second line.
bwrap_resolve_tool() {
    local _name="$1" _hint="${2:-}" _account _max_name _suffix

    # `command -v` falls back to a non-executable file when no executable
    # NAME exists in PATH, so a result must also pass -x to count as found.
    _TOOL_BIN="$(bwrap_find_tool "${_name}" 2> /dev/null || true)"
    if [[ -n "${_TOOL_BIN}" && -x "${_TOOL_BIN}" ]]; then
        if [[ -n "${TEST_CMD}" ]]; then
            # Split TEST_CMD into array so multi-word commands work correctly.
            read -ra _TOOL_CMD <<< "${TEST_CMD}"
        else
            _TOOL_CMD=("${_TOOL_BIN}")
        fi
        return 0
    fi

    if ! _bwrap_first_candidate "${_name}"; then
        echo "Error: '${_name}' not found in PATH." >&2
        [[ -z "${_hint}" ]] || echo "${_hint}" >&2
        exit 1
    fi

    if [[ -L "${_BWRAP_CANDIDATE}" ]] && _bwrap_symlink_is_restricted "${_BWRAP_CANDIDATE}"; then
        _account="$(bwrap_account_name)"
        # Keep the line within the 76-column panel by truncating the account
        # name with the glyph set the box will use (same logic as the ansible
        # check).
        _suffix="' is a shared/service account."
        _max_name=$((76 - 1 - ${#_suffix}))
        if ((${#_account} > _max_name)); then
            if [[ "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" =~ [Uu][Tt][Ff]-?8 ]]; then
                _account="${_account:0:_max_name-1}…"
            else
                _account="${_account:0:_max_name-3}..."
            fi
        fi
        bwrap_print_banner 'AI coding agents cannot be run from this account' \
            "'${_account}${_suffix}" \
            "'${_name}' is not available to this account." \
            'Log in as yourself first:  su - YOUR-USERNAME'
        exit 1
    fi

    echo "Error: '${_name}' is installed incorrectly (${_BWRAP_CANDIDATE} points to a missing file or is not executable). Ask your system administrator." >&2
    exit 1
}

# _persist_bind_wanted PATH
#   True if PATH exists, or under --dry-run --init-auth: there a real run
#   would have created the stub file and bound it, so the bind is emitted for
#   an accurate dry-run even though the stub was not created.
_persist_bind_wanted() {
    [[ -e "$1" ]] || { [[ "${INIT_AUTH:-0}" -eq 1 ]] && [[ "${DRY_RUN}" -eq 1 ]]; }
}

# _expand_leading_tilde VALUE
#   Print VALUE with only a LEADING tilde expanded:
#     "~" / "~/path"        -> $HOME / $HOME/path
#     "~user" / "~user/p"   -> that user's home (getent passwd) [+ /p]
#     anything else         -> VALUE unchanged
#   Returns 1 (printing nothing) when a ~user reference cannot be resolved.
#   A blind ${VALUE/#\~/${_HOME}} substitution turns "~alice/foo" into
#   "${HOME}alice/foo", silently corrupting the path.
_expand_leading_tilde() {
    local value="$1" _rest _user _subpath="" _uhome
    # The patterns match a literal leading tilde (SC2088 false positive).
    # shellcheck disable=SC2088
    case "${value}" in
        "~")
            printf '%s' "${_HOME}"
            ;;
        "~/"*)
            printf '%s' "${_HOME}/${value#\~/}"
            ;;
        "~"*)
            _rest="${value#\~}"
            _user="${_rest%%/*}"
            [[ "${_rest}" == */* ]] && _subpath="/${_rest#*/}"
            _uhome="$(getent passwd "${_user}" 2> /dev/null | cut -d: -f6)"
            [[ -n "${_uhome}" ]] || return 1
            printf '%s' "${_uhome}${_subpath}"
            ;;
        *)
            printf '%s' "${value}"
            ;;
    esac
}

# ── Dynamic mount helpers ────────────────────────────────────────
# _MOUNTED_PREFIXES: tracks directory trees already covered by a bwrap
# bind so we never emit duplicate (or redundant sub-path) mounts.
# Keys are canonical paths; value is always 1.
# Pre-populated with unconditional mounts in build_dynamic_tool_mounts.

# _resolve_npm_prefix
#   Set _NPM_PREFIX to the npm global prefix (`npm prefix -g`), forking npm
#   at most once per run; empty if npm is absent or the lookup fails.
#   Must NOT be called inside $(...): the cache globals would be set in the
#   subshell and lost, so npm would run again on every lookup.  Callers invoke
#   it directly and then read ${_NPM_PREFIX}.
#   `npm prefix -g` writes a log under $npm_config_cache/_logs (default
#   ~/.npm/_logs); the cache is pointed at a throwaway directory so no run,
#   including --dry-run, leaves that behind on the host.
_resolve_npm_prefix() {
    [[ "${_NPM_PREFIX_RESOLVED}" -eq 1 ]] && return 0
    _NPM_PREFIX_RESOLVED=1
    _NPM_PREFIX=""
    command -v npm > /dev/null 2>&1 || return 0

    local _npm_tmp
    _npm_tmp="$(mktemp -d 2> /dev/null || true)"
    if [[ -n "${_npm_tmp}" ]]; then
        _NPM_PREFIX="$(npm_config_cache="${_npm_tmp}" npm prefix -g 2> /dev/null || true)"
        rm -rf -- "${_npm_tmp}"
    else
        _NPM_PREFIX="$(npm prefix -g 2> /dev/null || true)"
    fi
}

# _emit_home_intermediate_dirs DIR [MODE]
#   Emit `--dir` BWRAP_ARGS for the ancestor components of DIR that live
#   under $HOME, so the eventual bind mount point exists inside the tmpfs
#   $HOME (which starts out with no subdirectories).  No-op when DIR is not
#   under $HOME.
#
#   MODE:
#     "ancestors" (default) — emit --dir for every component strictly
#                  BETWEEN $HOME and DIR; DIR itself is left out because it
#                  will be the bind mount point.
#     "inclusive" — also emit --dir for DIR itself (use when DIR is a parent
#                  directory that must exist, e.g. the directory holding a
#                  file bind, or a read-write directory bind point).
_emit_home_intermediate_dirs() {
    local dir="$1" mode="${2:-ancestors}"
    # A canonicalized bind target can sit under _HOME_CANON rather than the
    # logical _HOME when home is symlinked; match against both.
    local _home_base
    if [[ "${dir}" == "${_HOME}"/* ]]; then
        _home_base="${_HOME}"
    elif [[ -n "${_HOME_CANON}" && "${dir}" == "${_HOME_CANON}"/* ]]; then
        _home_base="${_HOME_CANON}"
    else
        return 0
    fi
    local _rel="${dir#"${_home_base}"/}"
    local _accum="${_home_base}"
    local _parts _i _last
    IFS='/' read -ra _parts <<< "${_rel}"
    if [[ "${mode}" == "inclusive" ]]; then
        _last=${#_parts[@]}
    else
        _last=$((${#_parts[@]} - 1))
    fi
    for ((_i = 0; _i < _last; _i++)); do
        _accum="${_accum}/${_parts[$_i]}"
        BWRAP_ARGS+=(--dir "${_accum}")
    done
}

# _mount_ro_dir_if_needed DIR
#   Bind-mount DIR read-only into the sandbox, unless it (or a parent
#   tree) is already registered in _MOUNTED_PREFIXES.  If the bind is
#   actually emitted, DIR is added to _MOUNTED_PREFIXES so future calls
#   with the same path or a sub-path are no-ops.
#   Handles intermediate --dir entries for paths under $HOME.
#   Calls _check_bind_safe before emitting any mount — aborts if DIR
#   resolves into a blocked path (e.g. a tool binary that symlinks into
#   ~/.ssh or a misconfigured npm prefix pointing at $HOME) or contains one
#   (e.g. an on-PATH ~/.config holding ~/.config/gh).
_mount_ro_dir_if_needed() {
    local dir="$1"
    [[ -d "${dir}" ]] || return 0

    # Check whether dir is already covered by a registered prefix.  The walk
    # tests every ancestor including "/" itself so a (theoretical) registered
    # "/" prefix would de-duplicate correctly.
    local check="${dir}"
    while :; do
        if [[ -n "${_MOUNTED_PREFIXES["${check}"]:-}" ]]; then
            return 0  # already covered
        fi
        [[ "${check}" == "/" ]] && break
        check="${check%/*}"
        [[ -z "${check}" ]] && check="/"
    done

    # Safety check before emitting the mount, judged on the canonical target:
    # DIR can be a symlinked on-PATH directory (e.g. ~/bin2 -> ~/.ssh) and
    # bwrap follows the symlink when binding.  DIR itself is still the mount
    # point, so the tool stays reachable at the path it is invoked by.
    local _dir_canon
    _dir_canon="$(readlink -f -- "${dir}" 2> /dev/null || true)"
    [[ -n "${_dir_canon}" ]] || _dir_canon="${dir}"
    _check_bind_safe "${_dir_canon}" "dynamic mount"

    # Create intermediate --dir entries for paths under $HOME (the
    # tmpfs $HOME has no subdirectories yet).  DIR is the bind mount point,
    # so only its ancestors are pre-created.
    _emit_home_intermediate_dirs "${dir}"

    BWRAP_ARGS+=(--ro-bind "${dir}" "${dir}")
    _MOUNTED_PREFIXES["${dir}"]=1
}

# resolve_and_mount_tool BINARY_PATH
#   Given an absolute path to a binary (as returned by command -v),
#   mount its on-PATH directory AND — if it is a symlink — the real
#   binary's directory.  Both are passed through _mount_ro_dir_if_needed
#   so deduplication is automatic.
#   The on-PATH bin directory is added to _EXTRA_PATH_DIRS.
#   Special case: if the real binary resolves into the npm global prefix,
#   the entire prefix tree is mounted via _mount_npm_global_prefix (which
#   subsumes the narrow bin/ dir) rather than a narrow bind.
resolve_and_mount_tool() {
    local bin_path="$1"
    [[ -n "${bin_path}" ]] || return 0

    local cmd_dir real_path npm_prefix
    cmd_dir="$(dirname "${bin_path}")"

    # Record for SANDBOX_PATH even if the mount is skipped (dir already
    # covered): the path still needs to be on PATH inside the sandbox.
    _EXTRA_PATH_DIRS+=("${cmd_dir}")

    if [[ -L "${bin_path}" ]]; then
        real_path="$(readlink -f "${bin_path}")"
        _resolve_npm_prefix
        npm_prefix="${_NPM_PREFIX}"
        if [[ -n "${npm_prefix}" ]] && [[ "${real_path}" == "${npm_prefix}"/* ]]; then
            # npm-installed: mount the whole prefix so lib/node_modules is
            # reachable.  Also mount the on-PATH directory holding the symlink
            # (e.g. ~/.local/bin/claude -> npm prefix): otherwise the path the
            # tool is invoked by does not exist inside the sandbox.
            _mount_ro_dir_if_needed "${cmd_dir}"
            _mount_npm_global_prefix "${npm_prefix}"
            return 0
        fi
        _mount_ro_dir_if_needed "${cmd_dir}"
        _mount_ro_dir_if_needed "$(dirname "${real_path}")"
    else
        # Non-symlink binary: mount its directory.  _mount_ro_dir_if_needed
        # de-duplicates internally, so no prior prefix check is needed here.
        _mount_ro_dir_if_needed "${cmd_dir}"
    fi
}

# _mount_npm_global_prefix [PREFIX]
#   Mount the entire npm global prefix tree read-only and add its bin/
#   subdirectory to _EXTRA_PATH_DIRS.  PREFIX defaults to `npm prefix -g`.
#   Aborts if the resolved prefix is a blocked path — e.g. when npm has
#   been misconfigured with `npm config set prefix ~` (a common mistake
#   documented in npm's own install guide), which would expose the entire
#   home directory read-only inside the sandbox.
_mount_npm_global_prefix() {
    local npm_prefix="${1:-}"
    if [[ -z "${npm_prefix}" ]]; then
        _resolve_npm_prefix
        npm_prefix="${_NPM_PREFIX}"
    fi
    [[ -n "${npm_prefix}" ]] && [[ -d "${npm_prefix}" ]] || return 0

    # Canonicalise before the safety check so symlinks in the prefix path
    # are resolved (npm itself may return a non-canonical path on some systems).
    local npm_prefix_canon
    npm_prefix_canon="$(readlink -f "${npm_prefix}" 2> /dev/null || echo "${npm_prefix}")"
    _check_bind_safe "${npm_prefix_canon}" "npm global prefix"

    _mount_ro_dir_if_needed "${npm_prefix_canon}"
    _EXTRA_PATH_DIRS+=("${npm_prefix_canon}/bin")
}

# ── Git include parser ───────────────────────────────────────────

# _bwrap_git_decode_value RAW
#   Decode a git config value the way git does, so a quoted or commented
#   include path is recognised.  Result in _BWRAP_GIT_VALUE; returns 1 when the
#   value is not valid (unterminated quote, unknown escape).  Rules: leading
#   and trailing whitespace is dropped; a double quote toggles quoting; inside
#   or outside quotes the escapes \n \t \b \" \\ are decoded; outside quotes
#   an unescaped '#' or ';' starts a comment.  A trailing backslash (git's line
#   continuation) is not supported: such a value is treated as invalid and the
#   include is skipped.
_bwrap_git_decode_value() {
    local raw="$1" out="" c next i n=${#1} quoted=0 pending=""
    _BWRAP_GIT_VALUE=""
    for ((i = 0; i < n; i++)); do
        c="${raw:i:1}"
        if [[ "${c}" == "\\" ]]; then
            i=$((i + 1))
            [[ ${i} -lt ${n} ]] || return 1
            next="${raw:i:1}"
            case "${next}" in
                n) c=$'\n' ;;
                t) c=$'\t' ;;
                b) c=$'\b' ;;
                '"' | "\\") c="${next}" ;;
                *) return 1 ;;
            esac
            out+="${pending}${c}"
            pending=""
        elif [[ "${c}" == '"' ]]; then
            quoted=$((1 - quoted))
        elif [[ ${quoted} -eq 0 && ("${c}" == "#" || "${c}" == ";")   ]]; then
            break
        elif [[ ${quoted} -eq 0 && ("${c}" == " " || "${c}" == $'\t')   ]]; then
            # Whitespace outside quotes is kept only if more text follows.
            [[ -n "${out}" || -n "${pending}" ]] && pending+=" "
        else
            out+="${pending}${c}"
            pending=""
        fi
    done
    [[ ${quoted} -eq 0 ]] || return 1
    _BWRAP_GIT_VALUE="${out}"
}

# parse_git_includes CONFIG_FILE [DEPTH]
#   Record every [include] / [includeIf] "path =" target of CONFIG_FILE and
#   follow the included files recursively (DEPTH is the nesting level of
#   CONFIG_FILE: 0 for ~/.gitconfig and the XDG config; at most
#   _GIT_INCLUDE_MAX_DEPTH levels of includes are followed, like git).
#   CONFIG_FILE is the path as git opened it (not normalised): relative
#   includes resolve against its directory, and the kernel resolves any ".."
#   in it, exactly as for git.  A file is parsed once per path as opened, and
#   nesting stops at the depth limit, so include loops terminate; a canonical
#   path in a blocked location is never read (build_git_mounts refuses it at
#   mount time).  Conditions of
#   [includeIf] are not evaluated: every candidate is recorded.
parse_git_includes() {
    local config_file="$1" depth="${2:-0}" line
    [[ -f "${config_file}" && -r "${config_file}" ]] || return 0
    [[ "${depth}" -lt "${_GIT_INCLUDE_MAX_DEPTH}" ]] || return 0

    [[ -z "${_GIT_INCLUDE_PARSED["${config_file}"]:-}" ]] || return 0
    _GIT_INCLUDE_PARSED["${config_file}"]=1

    # Git resolves relative include paths relative to the location of
    # the config file (the symlink path, NOT the resolved target).
    local config_dir="${config_file%/*}"

    # Extract path values from [include] and [includeIf "..."] sections.
    # Matches lines like:  path = /some/path  or  path = ~/relative
    # Pure bash — no grep/sed/xargs subprocesses.
    #
    # `path` is only an include directive inside an include section: git's
    # parser is section-scoped, and a `path =` key elsewhere (for example
    # [difftool "x"] path = ...) must not be mounted, nor abort the launcher
    # when it points into a blocked location.  Section names are
    # case-insensitive; a key may follow the header on the same line.
    local _section_re='^[[:space:]]*\[[[:space:]]*([A-Za-z0-9.-]+)([[:space:]]+"([^"\\]|\\.)*")?[[:space:]]*\](.*)$'
    local _section_name in_include=0
    while IFS= read -r line || [[ -n "${line}" ]]; do
        if [[ "${line}" =~ ${_section_re} ]]; then
            _section_name="${BASH_REMATCH[1],,}"
            line="${BASH_REMATCH[4]}"
            if [[ "${_section_name}" == "include" || "${_section_name}" == "includeif" ]]; then
                in_include=1
            else
                in_include=0
            fi
        fi
        [[ "${in_include}" -eq 1 ]] || continue

        # git variable names are case-insensitive.  The value is decoded the
        # way git does (quotes, escapes, trailing comments) before anything is
        # derived from it; an undecodable value is skipped.
        [[ "${line}" =~ ^[[:space:]]*[Pp][Aa][Tt][Hh][[:space:]]*=[[:space:]]*(.*) ]] || continue
        _bwrap_git_decode_value "${BASH_REMATCH[1]}" || continue
        local path_val="${_BWRAP_GIT_VALUE}"
        [[ -z "${path_val}" ]] && continue

        # Expand a leading ~ or ~user (git does both); skip the include when
        # ~user cannot be resolved rather than corrupting the path.
        path_val="$(_expand_leading_tilde "${path_val}")" || continue

        # Resolve relative paths (relative to the config file's directory)
        if [[ "${path_val}" != /* ]]; then
            path_val="${config_dir}/${path_val}"
        fi

        # Canonicalize ALWAYS (realpath), not only when the last component is
        # a symlink: a symlinked parent directory would otherwise hide the real
        # target from _check_path_safe.  The path git itself will open (and
        # therefore where the sandbox must provide the file) is worked out by
        # _bwrap_include_visible_path, which also reports the symlinked
        # directories before a ".." that build_git_mounts must recreate.
        local visible resolved predirs links
        _bwrap_include_visible_path "${path_val}"
        visible="${_BWRAP_INC_VISIBLE}"
        predirs="${_BWRAP_INC_PREDIRS}"
        links="${_BWRAP_INC_LINKS}"
        resolved="$(readlink -f "${path_val}" 2> /dev/null || true)"
        [[ -n "${resolved}" ]] || resolved="${visible}"

        # Deduplicate on the raw path as written (see _GIT_INCLUDE_SEEN)
        # Regular files only: a directory named by an include would be mounted
        # whole.
        if [[ -f "${resolved}" ]] && [[ -z "${_GIT_INCLUDE_SEEN["${path_val}"]:-}" ]]; then
            _GIT_INCLUDE_SEEN["${path_val}"]=1
            GIT_INCLUDE_PATHS+=("${resolved}")
            GIT_INCLUDE_VISIBLE+=("${visible}")
            GIT_INCLUDE_PREDIRS+=("${predirs}")
            GIT_INCLUDE_LINKS+=("${links}")
            GIT_INCLUDE_RAW+=("${path_val}")
            # Nested includes: follow the included file unless it is blocked.
            if [[ -f "${resolved}" ]] && ! _bwrap_path_blocked "${resolved}"; then
                parse_git_includes "${path_val}" "$((depth + 1))"
            fi
        fi
    done < "${config_file}"
}

# Parse the standard git config files for include directives.
parse_all_git_includes() {
    if [[ -f "${_HOME}/.gitconfig" ]]; then
        parse_git_includes "${_HOME}/.gitconfig"
    fi
    if [[ -f "${XDG_CONFIG_HOME}/git/config" ]]; then
        # A config that resolves into a blocked location is not mounted
        # (see _bwrap_mount_xdg_git_files), so its includes are not followed.
        local _xdg_cfg_real
        _xdg_cfg_real="$(readlink -f "${XDG_CONFIG_HOME}/git/config" 2> /dev/null || true)"
        if [[ -z "${_xdg_cfg_real}" ]] || ! _bwrap_path_blocked "${_xdg_cfg_real}"; then
            parse_git_includes "${XDG_CONFIG_HOME}/git/config"
        fi
    fi
}

# ── Env var passthrough helper ───────────────────────────────────

# pass_through_if_set NAME
#   Forward the host variable NAME into the sandbox when it is non-empty.  The
#   value goes into SANDBOX_ENV (bwrap's environment), not onto bwrap's command
#   line.  A later `--setenv NAME` in BWRAP_ARGS still overrides it.
pass_through_if_set() {
    local var_name="$1"
    local var_val="${!var_name:-}"
    if [[ -n "${var_val}" ]]; then
        SANDBOX_ENV+=("${var_name}=${var_val}")
    fi
}

# forward_env_by_prefix PREFIX
#   Forward every exported environment variable whose name starts with PREFIX
#   (as NAME=VALUE entries in SANDBOX_ENV, like pass_through_if_set).  Uses
#   `while IFS= read -r` over `compgen -e`, so names are never word-split.
#   Values are passed as-is; print_dry_run redacts names that match
#   _is_secret_env_name.
#
#   Example:
#     forward_env_by_prefix GH_TOKEN_    # GH_TOKEN_NSLS2, GH_TOKEN_PERSONAL, ...
forward_env_by_prefix() {
    local _prefix="$1" _key
    while IFS= read -r _key; do
        if [[ "${_key}" == "${_prefix}"* ]]; then
            SANDBOX_ENV+=("${_key}=${!_key}")
        fi
    done < <(compgen -e)
}

# ── Path safety validation ───────────────────────────────────────

# _is_prefix_of A B
#   Returns 0 (true) if B == A or B starts with A/ (A is a parent of B).
#   Special-cases A="/" because the pattern "${A}/"* would become "//*"
#   which never matches any real path.
_is_prefix_of() {
    local a="$1" b="$2"
    # a="/" matches every absolute path; otherwise b must equal a or sit
    # directly beneath it (a/...).
    [[ "${a}" == "/" || "${b}" == "${a}" || "${b}" == "${a}/"* ]]
}

# _bwrap_load_blocked_prefixes
#   Fill the global array _BWRAP_BLOCKED_LIST with the sensitive locations
#   that are never mounted (see _check_path_safe for the rationale).
#   XDG_DATA_HOME is set by resolve_common_paths, which is always called
#   before any function that uses this list.
#   Callers compare CANONICAL paths, so each entry is listed both as written
#   and at its resolved target (readlink -f) when that differs: with
#   ~/.config/git -> ~/dotfiles/git the credentials file is matched as
#   ~/dotfiles/git/credentials too, and a symlinked ~/.git-credentials or ~/.ssh
#   is matched at its target.  readlink -f resolves a missing last component
#   against its (resolved) parent, so an entry that does not exist yet is
#   covered as well.  The list is built once per HOME/XDG combination.
_BWRAP_BLOCKED_LIST=()
_BWRAP_BLOCKED_KEY=""
_bwrap_load_blocked_prefixes() {
    local _key="${_HOME}|${XDG_CONFIG_HOME:-}|${XDG_DATA_HOME:-}|${XDG_RUNTIME_DIR:-}|${N2C_STATE_DIR:-}"
    [[ "${_key}" == "${_BWRAP_BLOCKED_KEY}" && ${#_BWRAP_BLOCKED_LIST[@]} -gt 0 ]] && return 0
    local -a _literal=(
        # SSH / GPG / cloud keys
        "${_HOME}/.ssh"
        "${_HOME}/.gnupg"
        "${_HOME}/.aws"
        "${_HOME}/.azure"
        "${_HOME}/.kube"
        "${_HOME}/.docker"
        # Package-manager credentials
        "${_HOME}/.netrc"
        "${_HOME}/.pypirc"
        "${_HOME}/.rattler"
        "${_HOME}/.yarnrc"
        "${_HOME}/.yarnrc.yml"
        "${_HOME}/.yarn"
        "${XDG_DATA_HOME}/uv/credentials"
        # Password managers
        "${_HOME}/.password-store"   # pass / gopass encrypted secret store
        "${_HOME}/.config/1Password" # 1Password CLI session/config
        "${_HOME}/.config/op"        # 1Password CLI (alternate path)
        # GitHub CLI tokens
        "${_HOME}/.config/gh"
        # n2c-token session: the MSAL cache holds the refresh token, which can
        # mint access tokens for every NSLS-II API.  Only the access-token files
        # are ever mounted (see build_n2c_token_mounts).
        "$(_n2c_state_dir)"
        # Default stores of git's "store" credential helper (plaintext).  Listing
        # them here makes the working-directory / --ro-path / --rw-path checks
        # refuse them, and refuse a directory that contains an existing one
        # (for example launching from ~/.config/git).
        "${_HOME}/.git-credentials"
        "${XDG_CONFIG_HOME}/git/credentials"
        # System
        "/root"
        "/etc/shadow"
        "/etc/sudoers"
        "/etc/sudoers.d"
    )
    # The launcher's network runtime directories (slirp4netns API sockets,
    # publish claims, network log pipes of every sandbox of this user).
    mapfile -t -O "${#_literal[@]}" _literal < <(_net_runtime_candidates)
    local _e _r
    _BWRAP_BLOCKED_LIST=()
    for _e in "${_literal[@]}"; do
        _BWRAP_BLOCKED_LIST+=("${_e}")
        _r="$(readlink -f -- "${_e}" 2> /dev/null || true)"
        if [[ -n "${_r}" && "${_r}" != "${_e}" ]]; then
            _BWRAP_BLOCKED_LIST+=("${_r}")
        fi
    done
    _BWRAP_BLOCKED_KEY="${_key}"
}

# _bwrap_path_blocked CANON
#   Non-exiting form of the check below: return 0 (true) when the canonical
#   path CANON is blocked, 1 otherwise.  On a hit, _BWRAP_BLOCKED_KIND is
#   "home" (CANON is $HOME or an ancestor of it) or "prefix" (CANON is inside
#   the sensitive subtree _BWRAP_BLOCKED_PREFIX).  Used directly where a
#   blocked entry is skipped with a warning instead of aborting the launcher,
#   and by _check_path_safe, which prints the error and exits.
_bwrap_path_blocked() {
    local canon="$1"
    _BWRAP_BLOCKED_KIND=""
    _BWRAP_BLOCKED_PREFIX=""

    # Reject if canon IS $HOME or is a directory that contains $HOME
    # (i.e. /, /home, the username's parent dir, etc.).
    # "_is_prefix_of canon _HOME" means: canon is a prefix of _HOME.  The
    # canonical home is checked too: with a symlinked home (/home/u ->
    # /nfs/home/u) a canonical candidate /nfs/home/u is not a prefix of _HOME.
    if _is_prefix_of "${canon}" "${_HOME}" ||
        { [[ -n "${_HOME_CANON}" ]] && _is_prefix_of "${canon}" "${_HOME_CANON}"; }; then
        _BWRAP_BLOCKED_KIND="home"
        return 0
    fi

    local _blocked_prefix
    _bwrap_load_blocked_prefixes
    for _blocked_prefix in "${_BWRAP_BLOCKED_LIST[@]}"; do
        if _is_prefix_of "${_blocked_prefix}" "${canon}"; then
            _BWRAP_BLOCKED_KIND="prefix"
            _BWRAP_BLOCKED_PREFIX="${_blocked_prefix}"
            return 0
        fi
    done
    return 1
}

# _check_path_safe CANON CONTEXT
#   Assert that the already-resolved canonical path CANON is safe to mount
#   into the sandbox.  Exits 1 with a descriptive error if it is not.
#
#   This only asks whether CANON is itself blocked.  Callers that bind a path
#   into the sandbox should use _check_bind_safe, which also refuses a
#   directory that CONTAINS a blocked location.
#
#   CANON   : absolute, symlink-free path (output of readlink -f).
#   CONTEXT : short label used in error messages, e.g. "--ro-path",
#             "--rw-path", or "working directory".
#
#   Must be called AFTER resolve_common_paths so that XDG_DATA_HOME is set.
#   All build_* and validate_* functions satisfy this — they are called from
#   main() after resolve_common_paths.
#
#   Blocked conditions (all checked against the canonical path):
#     - CANON is $HOME or an ancestor of $HOME (/, /home, etc.) — would
#       expose the entire home tree inside the sandbox.
#     - CANON is inside any of the following sensitive subtrees:
#
#       SSH / GPG / cloud keys
#         ~/.ssh/          private keys and known_hosts
#         ~/.gnupg/        GPG private keys and keyrings
#         ~/.aws/          AWS credentials and config
#         ~/.azure/        Azure CLI sign-in and tokens
#         ~/.kube/         Kubernetes cluster credentials (tokens, certs)
#         ~/.docker/       Docker registry auth (config.json with tokens)
#
#       Package-manager credentials
#         ~/.netrc         cleartext credentials for pip/git/curl/wget
#                          (used by pip, uv, curl, git-credential-netrc)
#         ~/.pypirc        twine/flit PyPI upload tokens and passwords
#         ~/.rattler/      pixi/rattler conda channel auth tokens
#                          (default path: ~/.rattler/credentials.json;
#                           can be overridden with RATTLER_AUTH_FILE)
#         ~/.yarnrc        yarn classic (v1) registry auth tokens
#         ~/.yarnrc.yml    yarn berry (v2+) per-user registry auth tokens
#         ~/.yarn/         yarn berry global config directory
#         $XDG_DATA_HOME/uv/credentials
#                          uv per-index auth tokens (`uv auth login`);
#                          default path ~/.local/share/uv/credentials
#                          (confirmed via `uv auth dir`)
#
#       Password managers
#         ~/.password-store    pass/gopass GPG-encrypted secret store
#         ~/.config/1Password  1Password CLI session and config
#         ~/.config/op         1Password CLI (alternate config path)
#
#       GitHub CLI
#         ~/.config/gh/    GitHub CLI auth tokens (hosts.yml, etc.)
#                          Note: bwcopilot intentionally mounts hosts.yml
#                          from this directory via build_gh_auth_mount,
#                          which bypasses this check by design — the block
#                          prevents USER-supplied paths (--ro-path) from
#                          reaching gh credentials in other wrappers.
#
#       System
#         /root            root's home directory
#         /etc/shadow      system password hashes
#         /etc/sudoers     sudo policy
#         /etc/sudoers.d/  sudo policy fragments
#
#   Does NOT check existence — the caller is responsible for that.
_check_path_safe() {
    local canon="$1"
    local context="$2"

    if _bwrap_path_blocked "${canon}"; then
        if [[ "${_BWRAP_BLOCKED_KIND}" == "home" ]]; then
            echo "Error: ${context} '${canon}' is \$HOME or an ancestor of \$HOME." >&2
            echo "       Refusing to mount — this would expose the entire home tree." >&2
        else
            echo "Error: ${context} '${canon}' is inside the blocked path '${_BWRAP_BLOCKED_PREFIX}'." >&2
            echo "       Refusing to mount." >&2
        fi
        exit 1
    fi
}

# EXTRA_BLOCKED_DIRS: launcher-specific locations that a mounted directory
# must not CONTAIN (they may be entered by other means, e.g. mounted file by
# file).  bwopencode2 sets it to its config directory, whose service.json is
# deliberately never mounted.  Existing paths only.
EXTRA_BLOCKED_DIRS=()

# _bwrap_contains_blocked CANON
#   Return 0 (true) when the canonical path CANON is, or is an ancestor of, a
#   blocked location that exists on disk (anything in the blocked list, a
#   symlink's target included, or an EXTRA_BLOCKED_DIRS entry); the offending
#   entry is left in _BWRAP_CONTAINED_BLOCKED.  Blocked locations that do not
#   exist are ignored.  Binding such a directory would expose the blocked
#   location through the parent mount (e.g. running from ~/.config would bind
#   ~/.config/gh read-write).  Does NOT check whether CANON itself is inside a
#   blocked tree: use _bwrap_bind_blocked or _check_bind_safe for that.
_bwrap_contains_blocked() {
    local canon="$1" _b _t
    _BWRAP_CONTAINED_BLOCKED=""
    _bwrap_load_blocked_prefixes
    for _b in "${_BWRAP_BLOCKED_LIST[@]}" "${EXTRA_BLOCKED_DIRS[@]+"${EXTRA_BLOCKED_DIRS[@]}"}"; do
        [[ -n "${_b}" ]] || continue
        [[ -e "${_b}" || -L "${_b}" ]] || continue
        _t="$(readlink -f -- "${_b}" 2> /dev/null || true)"
        if _is_prefix_of "${canon}" "${_b}" || { [[ -n "${_t}" ]] && _is_prefix_of "${canon}" "${_t}"; }; then
            _BWRAP_CONTAINED_BLOCKED="${_b}"
            return 0
        fi
    done
    return 1
}

# _bwrap_bind_blocked CANON
#   Non-exiting safety check for a path about to be bind-mounted: return 0
#   (true) when CANON is blocked (_bwrap_path_blocked) OR contains a blocked
#   location (_bwrap_contains_blocked).  Use where an unsafe candidate is
#   skipped with a warning instead of aborting the launcher.
_bwrap_bind_blocked() {
    _bwrap_path_blocked "$1" || _bwrap_contains_blocked "$1"
}

# _check_bind_safe CANON CONTEXT
#   The safety check for ANY path about to be bind-mounted: exit 1 with an
#   error when CANON is blocked (see _check_path_safe) or, for a directory
#   bound whole, contains a blocked location.  Use this at every bind-mount
#   site rather than _check_path_safe alone, which does not notice a
#   directory that contains a blocked path.
#
#   _check_path_safe on its own is for paths that are validated but not bound
#   whole: a tool-home directory that only has selected subpaths mounted
#   (see _check_dir_safe), or a symlink target about to be resolved.
_check_bind_safe() {
    local canon="$1" context="$2"
    _check_path_safe "${canon}" "${context}"
    if _bwrap_contains_blocked "${canon}"; then
        echo "Error: ${context} '${canon}' contains the blocked path '${_BWRAP_CONTAINED_BLOCKED}'. Refusing to mount." >&2
        exit 1
    fi
}

# bind_persistent_dotdir ROOT [OLD_ROOT]
#   Bind ROOT/<hash of the mounted working directory> at <that
#   directory>/.opencode (the git root, or the working directory outside a
#   repository): the project's OpenCode config lives on the host, so
#   repository content cannot inject config or plugins.  A .opencode in a
#   directory between it and the working directory, where OpenCode also looks,
#   is hidden by an empty tmpfs.  ROOT must be a directory the sandbox never
#   mounts: the sandbox writes <repo>/.opencode, and a symlink planted in place
#   of a directory under ROOT would be followed by bwrap at the next launch.  A
#   directory that is a symlink or not the user's own is not mounted; an empty
#   tmpfs hides the repository's own .opencode instead.  A copy under
#   OLD_ROOT, an earlier location the sandbox could write, is not used or
#   moved; a note says where it is.
bind_persistent_dotdir() {
    local _root="$1" _old_root="${2:-}" _top="${_BIND_DIR}" _hash _dir _up
    _up="${_PWD}"
    while [[ "${_up}" == "${_top}/"* ]]; do
        [[ ! -e "${_up}/.opencode" && ! -L "${_up}/.opencode" ]] ||
            BWRAP_ARGS+=(--tmpfs "${_up}/.opencode")
        _up="$(dirname -- "${_up}")"
    done
    _hash="$(printf '%s' "${_top}" | sha256sum)"
    _hash="${_hash:0:16}"
    _dir="${_root}/${_hash}"
    if [[ -L "${_root}" || -L "${_dir}" ]] ||
        { [[ -e "${_dir}" ]] && [[ ! -d "${_dir}" || ! -O "${_dir}" ]]; }; then
        echo "Warning: '${_dir}' is not a plain directory of yours; <repo>/.opencode is empty and not kept." >&2
        BWRAP_ARGS+=(--tmpfs "${_top}/.opencode")
        return 0
    fi
    if [[ -n "${_old_root}" && ! -e "${_dir}" && -e "${_old_root}/${_hash}" ]]; then
        echo "Note: <repo>/.opencode starts empty; an older copy, not used, is in '${_old_root}/${_hash}' (see bw-wrappers.md)." >&2
    fi
    # The host mkdir is skipped on --dry-run (no host-state changes).
    [[ "${DRY_RUN}" -ne 0 ]] || mkdir -p -- "${_dir}"
    BWRAP_ARGS+=(--bind "${_dir}" "${_top}/.opencode")
}

# _check_dir_safe PATH CONTEXT
#   Convenience wrapper around _check_path_safe for directory paths that may
#   or may not exist yet (e.g. tool-home dirs created later by ensure_host_dirs).
#
#   If PATH exists on the host, it is canonicalized via readlink -f first so
#   that symlinks in the path are resolved before the safety check.  If it does
#   not yet exist, the raw value is checked as-is; this still catches obviously
#   dangerous literals like $HOME, /root, or ~/.ssh even before the directory
#   is created.
#
#   PATH    : absolute path to check.
#   CONTEXT : short label for error messages (e.g. "PIXI_HOME", "CLAUDE_HOME").
_check_dir_safe() {
    local path="$1"
    local context="$2"
    local canon
    if [[ -e "${path}" ]]; then
        canon="$(readlink -f "${path}" 2> /dev/null || echo "${path}")"
    else
        canon="${path}"
    fi
    _check_path_safe "${canon}" "${context}"
}

# _bwrap_canonicalize_safe PATH CONTEXT
#   Canonicalize PATH with readlink -f (falls back to PATH itself when
#   readlink fails or PATH does not exist) and run _check_bind_safe on the
#   canonical result.  ALWAYS canonicalizes, so a symlinked parent directory
#   cannot hide a blocked target (bwrap's --ro-bind follows the symlink and
#   would mount the real file).
#
#   Pass "root" as MODE for a directory that is validated but NOT bound whole
#   (a tool-home directory that only has selected subpaths mounted): then only
#   _check_path_safe runs, as a contained blocked location is not exposed.
#
#   The canonical path is returned in the global _BWRAP_CANON, NOT on stdout:
#   the checks call exit 1, and inside $(...) that would only leave the
#   subshell and let the launcher carry on.
_bwrap_canonicalize_safe() {
    local path="$1"
    local context="$2"
    local mode="${3:-bind}"
    _BWRAP_CANON="$(readlink -f "${path}" 2> /dev/null || true)"
    [[ -n "${_BWRAP_CANON}" ]] || _BWRAP_CANON="${path}"
    if [[ "${mode}" == "root" ]]; then
        _check_path_safe "${_BWRAP_CANON}" "${context}"
    else
        _check_bind_safe "${_BWRAP_CANON}" "${context}"
    fi
}

# _bwrap_include_visible_path RAW
#   Work out where the sandbox must provide a git include so that git can open
#   the path it computed (RAW, not normalised).  Sets:
#     _BWRAP_INC_VISIBLE  the path as the kernel resolves it on the host:
#                         every component up to the LAST ".." is resolved
#                         physically (a symlinked directory is replaced by its
#                         target, so ".." means the parent of the TARGET, as
#                         on the host); components after it are kept as named
#     _BWRAP_INC_PREDIRS  newline-separated directories the kernel walks
#                         before the last ".." (they hold no data; they only
#                         have to exist in the sandbox)
#     _BWRAP_INC_LINKS    newline-separated symlinked directories met before
#                         the last ".."; the sandbox must provide them as
#                         symlinks (build_git_mounts recreates them) for the
#                         kernel to resolve ".." the same way there
#   Without a symlinked directory before a ".." this equals the lexical
#   normalisation of RAW and _BWRAP_INC_LINKS is empty.
_bwrap_include_visible_path() {
    local raw="$1" part cand phys="/" tail="" i last_dotdot=-1
    local -a parts=()
    local IFS=/
    _BWRAP_INC_PREDIRS=""
    _BWRAP_INC_LINKS=""
    read -r -a parts <<< "${raw}"
    for ((i = 0; i < ${#parts[@]}; i++)); do
        [[ "${parts[i]}" == ".." ]] && last_dotdot=${i}
    done
    for ((i = 0; i < ${#parts[@]}; i++)); do
        part="${parts[i]}"
        case "${part}" in
            '' | .) ;;
            ..)
                # phys is physical, so its parent is the physical parent
                [[ "${phys}" == "/" ]] || phys="${phys%/*}"
                [[ -n "${phys}" ]] || phys="/"
                ;;
            *)
                if [[ "${i}" -lt "${last_dotdot}" ]]; then
                    cand="${phys%/}/${part}"
                    if [[ -L "${cand}" ]]; then
                        _BWRAP_INC_LINKS+="${cand}"$'\n'
                        phys="$(readlink -f -- "${cand}" 2> /dev/null || true)"
                        [[ -n "${phys}" ]] || phys="${cand}"
                    else
                        phys="${cand}"
                    fi
                    _BWRAP_INC_PREDIRS+="${phys}"$'\n'
                else
                    tail+="/${part}"
                fi
                ;;
        esac
    done
    _BWRAP_INC_VISIBLE="${phys%/}${tail}"
}

# _bwrap_include_lexical_path RAW
#   Work out where git looks for an include in a sandbox where every symlinked
#   directory of RAW exists as a plain directory (so ".." is collapsed
#   lexically).  Sets:
#     _BWRAP_INC_LEXICAL  RAW normalised lexically
#     _BWRAP_INC_LEXDIRS  newline-separated directories the kernel walks
#                         before the last ".."
_bwrap_include_lexical_path() {
    local raw="$1" part cur="" i last_dotdot=-1
    local -a parts=()
    local IFS=/
    _BWRAP_INC_LEXDIRS=""
    read -r -a parts <<< "${raw}"
    for ((i = 0; i < ${#parts[@]}; i++)); do
        [[ "${parts[i]}" == ".." ]] && last_dotdot=${i}
    done
    for ((i = 0; i < ${#parts[@]}; i++)); do
        part="${parts[i]}"
        case "${part}" in
            '' | .) ;;
            ..) cur="${cur%/*}" ;;
            *)
                cur+="/${part}"
                [[ "${i}" -lt "${last_dotdot}" ]] && _BWRAP_INC_LEXDIRS+="${cur}"$'\n'
                ;;
        esac
    done
    _BWRAP_INC_LEXICAL="${cur:-/}"
}

# validate_extra_path RAW_PATH MODE
#   Validate a user-supplied path (from --ro-path or --rw-path) before
#   mounting it into the sandbox.
#
#   RAW_PATH : path string supplied by the user; may contain a leading ~/
#              or be relative — resolved via tilde expansion + readlink -f.
#   MODE     : "ro" or "rw" — used only in error messages.
#
#   On success: echoes the canonical resolved path to stdout.
#   On failure: prints an error to stderr and exits 1.
#
#   Steps:
#     1. Expand a leading ~ or ~user, then resolve to a canonical path via
#        readlink -f.
#     2. Verify the path exists on the host.
#     3. Delegate safety checks to _check_path_safe.
validate_extra_path() {
    local raw_path="$1"
    local mode="$2"

    # Expand a leading ~ or ~user (readlink -f won't do this for us).
    local expanded_path
    if ! expanded_path="$(_expand_leading_tilde "${raw_path}")"; then
        echo "Error: --${mode}-path '${raw_path}': cannot resolve the '~user' home directory." >&2
        exit 1
    fi

    # Resolve to canonical path (follows symlinks, removes . and ..).
    local canon
    canon="$(readlink -f "${expanded_path}" 2> /dev/null || true)"

    # ── Existence check ──────────────────────────────────────────
    if [[ -z "${canon}" ]] || ! [[ -e "${canon}" ]]; then
        echo "Error: --${mode}-path '${raw_path}': path does not exist." >&2
        exit 1
    fi

    # ── Safety check ─────────────────────────────────────────────
    _check_bind_safe "${canon}" "--${mode}-path"

    # All checks passed — return the canonical path.
    echo "${canon}"
}

# ── Profiles (--bwprofile) ───────────────────────────────────────

_PROFILE_HELPER="${BASH_SOURCE[0]%/*}/bwrap_profile.py"

# load_profile NAME
#   Apply the profile NAME from ~/.config/n2snassistant.json, the settings
#   file n2snassistant reads (format in lib/bwrap_profile.py): change to its
#   "dir", if it has one, add its "ro" and "rw" paths to EXTRA_RO_PATHS and
#   EXTRA_RW_PATHS, where they get the same checks as --ro-path and --rw-path,
#   and pass its "publish" and "host_port" ports to net_add_publish and
#   net_add_host_port, as --publish and --host-port do.
#   Called from parse_wrapper_args (--bwprofile), before
#   resolve_common_paths reads the working directory.  The order of the
#   options does not matter: a nested --ro-path or --rw-path overrides a
#   profile path either way.
load_profile() {
    local _name="$1" _file="${HOME}/.config/n2snassistant.json" _py _f _dir="" _i
    local -a _fields=()
    _py="$(_net_python)"
    if [[ -z "${_py}" ]]; then
        echo "Error: a profile needs python3 (or /usr/libexec/platform-python)." >&2
        exit 1
    fi
    while IFS= read -r -d '' _f; do
        _fields+=("${_f}")
    done < <("${_py}" -I "${_PROFILE_HELPER}" "${_file}" "${_name}")
    # The helper prints "ok" last only on success; its error is already on stderr.
    [[ "${_fields[*]+x}" && "${_fields[-1]}" == "ok" ]] || exit 1
    for ((_i = 0; _i < ${#_fields[@]} - 1; _i += 2)); do
        case "${_fields[_i]}" in
            dir) _dir="${_fields[_i + 1]}" ;;
            ro) EXTRA_RO_PATHS+=("${_fields[_i + 1]}") ;;
            rw) EXTRA_RW_PATHS+=("${_fields[_i + 1]}") ;;
            publish) net_add_publish "${_fields[_i + 1]}" ;;
            host_port) net_add_host_port "${_fields[_i + 1]}" ;;
        esac
    done
    [[ -n "${_dir}" ]] || return 0
    # A directory reached through a symlink is refused: a sandbox that can
    # write a parent of it could have replaced a component with a link, and
    # the walk up to the git root would then bind wherever it points.
    # (Runs while the arguments are parsed, before resolve_common_paths.)
    local _logical _real _home
    _logical="$(realpath -s -m -- "${_dir}")"
    _home="$(readlink -f -- "${HOME}" 2> /dev/null || true)"
    [[ -z "${_home}" || "${_logical}" != "${HOME}/"* ]] || _logical="${_home}/${_logical#"${HOME}/"}"
    if ! cd -- "${_dir}" 2> /dev/null; then
        echo "Error: profile '${_name}': cannot change to '${_dir}'." >&2
        exit 1
    fi
    _real="$(pwd -P)"
    if [[ "${_real}" != "${_logical}" ]]; then
        echo "Error: profile '${_name}': '${_dir}' is reached through a symlink (it resolves to '${_real}'); give the real path." >&2
        exit 1
    fi
}

# ── Extra user path mounts ───────────────────────────────────────

# build_extra_path_mounts
#   Mount all paths accumulated in EXTRA_RO_PATHS and EXTRA_RW_PATHS.
#   Each path is validated by validate_extra_path before mounting.
#
#   Binds are emitted ANCESTORS-FIRST across both modes: bwrap applies binds
#   in order and the last one covering a mount point wins, so a path nested
#   under another is emitted after its parent and overrides it.  This lets
#       --rw-path DIR --ro-path DIR/sub
#   keep DIR writable but DIR/sub read-only (and the reverse: a read-only
#   tree with one writable subdirectory).  A path given as both --ro-path and
#   --rw-path is rejected.
#
#   User paths are emitted DIRECTLY, not through the _MOUNTED_PREFIXES dedup
#   used for automatic mounts: that dedup would skip a child "covered" by a
#   parent bind (defeating the nesting, or a read-only subdirectory of the
#   read-write working directory), and would silently drop any path under a
#   pre-registered prefix such as /tmp, which is a tmpfs in the sandbox.
#
#   Must be called AFTER the automatic mount steps (working directory, tools,
#   system, home) so an explicit path overrides them, and AFTER
#   build_home_tmpfs (which creates the $HOME tmpfs that intermediate --dir
#   entries populate).
build_extra_path_mounts() {
    # Guarded expansion (not ${#arr[@]}): empty-array expansions are fragile
    # under `set -u` on bash < 4.4.
    [[ -z "${EXTRA_RO_PATHS[*]+x}${EXTRA_RW_PATHS[*]+x}" ]] && return 0

    local _raw_path _canon _mode
    local -A _mode_of=()

    # Validate everything up front.  validate_extra_path runs in a command
    # substitution, where its `exit 1` only leaves the subshell, so the
    # failure is propagated explicitly.
    for _raw_path in "${EXTRA_RO_PATHS[@]+"${EXTRA_RO_PATHS[@]}"}"; do
        _canon="$(validate_extra_path "${_raw_path}" "ro")" || exit 1
        _mode_of["${_canon}"]="ro"
    done
    for _raw_path in "${EXTRA_RW_PATHS[@]+"${EXTRA_RW_PATHS[@]}"}"; do
        _canon="$(validate_extra_path "${_raw_path}" "rw")" || exit 1
        if [[ "${_mode_of["${_canon}"]:-}" == "ro" ]]; then
            echo "Error: '${_canon}' was given as both --ro-path and --rw-path." >&2
            exit 1
        fi
        _mode_of["${_canon}"]="rw"
    done

    # Ancestors first: an ancestor is a byte prefix of its descendants, so a
    # plain LC_ALL=C sort orders it before them.  NUL-delimited end to end so a
    # path containing a newline stays one entry (mapfile -d needs bash 4.4, so
    # read in a loop).
    local -a _sorted=()
    local _sorted_path
    while IFS= read -r -d '' _sorted_path; do
        _sorted+=("${_sorted_path}")
    done < <(printf '%s\0' "${!_mode_of[@]}" | LC_ALL=C sort -z)

    # Destinations of every bind emitted so far.  A path with a bound
    # ancestor needs no intermediate --dir entries (the ancestor's host tree
    # already contains it), and a --dir there would clobber that bind.
    local -A _bound_dests=()
    local _bi=0 _bflag
    while [[ ${_bi} -lt ${#BWRAP_ARGS[@]} ]]; do
        _bflag="${BWRAP_ARGS[${_bi}]}"
        _bwrap_flag_arity "${_bflag}"
        case "${_bflag}" in
            --bind | --bind-try | --ro-bind | --ro-bind-try | --dev-bind | --dev-bind-try)
                _bound_dests["${BWRAP_ARGS[$((_bi + 2))]}"]=1
                ;;
        esac
        _bi=$((_bi + 1 + _BWRAP_FLAG_ARITY))
    done

    local _anc _has_bound_ancestor
    for _canon in "${_sorted[@]}"; do
        _mode="${_mode_of["${_canon}"]}"

        _has_bound_ancestor=0
        _anc="${_canon%/*}"
        [[ -n "${_anc}" ]] || _anc="/"
        while :; do
            if [[ -n "${_bound_dests["${_anc}"]:-}" ]]; then
                _has_bound_ancestor=1
                break
            fi
            [[ "${_anc}" == "/" ]] && break
            _anc="${_anc%/*}"
            [[ -n "${_anc}" ]] || _anc="/"
        done

        # Pre-create the intermediate --dir chain under $HOME.  A read-write
        # directory includes the target itself (the --bind lands on top of
        # that --dir); a read-only directory is its own mount point; a file
        # needs its parent chain.
        if [[ ${_has_bound_ancestor} -eq 0 ]]; then
            if [[ -d "${_canon}" && "${_mode}" == "rw" ]]; then
                _emit_home_intermediate_dirs "${_canon}" inclusive
            elif [[ -d "${_canon}" ]]; then
                _emit_home_intermediate_dirs "${_canon}"
            else
                _emit_home_intermediate_dirs "${_canon%/*}" inclusive
            fi
        fi

        if [[ "${_mode}" == "ro" ]]; then
            BWRAP_ARGS+=(--ro-bind "${_canon}" "${_canon}")
        else
            BWRAP_ARGS+=(--bind "${_canon}" "${_canon}")
        fi
        _bound_dests["${_canon}"]=1
    done
}

# ── N2C access tokens ────────────────────────────────────────────

# n2c-token (NSLS2/ansible roles/base) signs a user in once on the host and
# keeps a short-lived access token per API in
#   ${N2SN_CREDS_DIR:-${XDG_RUNTIME_DIR:-/run/user/UID}/nsls2/creds}/NAME/token
# It keeps the MSAL cache, which holds the refresh token, in
#   ${N2C_STATE_DIR:-${XDG_RUNTIME_DIR:-/run/user/UID}/nsls2/n2c}
# These helpers use the same defaults.  Only token files are ever mounted.
_n2c_runtime_dir() {
    printf '%s\n' "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
}

# _n2c_strip_slashes PATH
#   Print PATH without trailing slashes ("/" stays "/").  A trailing slash makes
#   `[[ -L ... ]]` follow the link, so a symlink given as "link/" would pass the
#   symlink checks below.
_n2c_strip_slashes() {
    local p="$1"
    while [[ "${p}" == */ && "${p}" != "/" ]]; do
        p="${p%/}"
    done
    printf '%s\n' "${p}"
}

_n2c_creds_root() {
    _n2c_strip_slashes "${N2SN_CREDS_DIR:-$(_n2c_runtime_dir)/nsls2/creds}"
}

_n2c_state_dir() {
    _n2c_strip_slashes "${N2C_STATE_DIR:-$(_n2c_runtime_dir)/nsls2/n2c}"
}

# add_n2c_token NAME
#   Record a --n2c-token argument.  NAME is "all" or a token name: lowercase
#   letters, digits and "-", starting and ending with a letter or digit.
add_n2c_token() {
    local name="$1"
    local name_re='^[a-z0-9]([a-z0-9-]*[a-z0-9])?$'
    if [[ ! "${name}" =~ ${name_re} ]]; then
        echo "Error: --n2c-token '${name}': expected 'all' or a token name (lowercase letters, digits and '-')." >&2
        exit 1
    fi
    N2C_TOKENS+=("${name}")
}

# add_n2c_passthrough NAME
#   Record a --n2c-passthrough argument; NAME is "all" or a token name, as for
#   --n2c-token.
add_n2c_passthrough() {
    local name="$1"
    local name_re='^[a-z0-9]([a-z0-9-]*[a-z0-9])?$'
    if [[ ! "${name}" =~ ${name_re} ]]; then
        echo "Error: --n2c-passthrough '${name}': expected 'all' or a token name (lowercase letters, digits and '-')." >&2
        exit 1
    fi
    N2C_PASSTHROUGH+=("${name}")
}

# n2c_auto_gateway_token
#   Ask for your own AI gateway token ("aifapim") without --n2c-token, when its
#   file exists, unless N2C_GATEWAY=off.  Adds nothing and says nothing when
#   the file is missing, so that someone without the gateway role sees no
#   warning at every launch.  An explicit --n2c-token aifapim is not affected:
#   it warns when the token is missing.  Call it before build_n2c_token_mounts.
n2c_auto_gateway_token() {
    [[ "${N2C_GATEWAY:-}" == off ]] && return 0
    if [[ -f "$(_n2c_creds_root)/aifapim/token" ]]; then
        N2C_TOKENS+=(aifapim)
    fi
    return 0
}

# The credentials are checked the way ssh checks a private key: a directory or
# token that someone else could read or replace is refused.  The credentials
# directory belongs to you (n2c-token keeps your own session tokens there) or
# to root (a root service, for example a timer that gets app-only tokens with a
# certificate, keeps them up to date for a service account that only reads
# them).

# _n2c_owner_mode PATH
#   Print "UID MODE" for PATH (MODE is the octal permission bits, for example
#   "0 750"), or nothing when PATH cannot be read.  A function of its own so
#   that the checks below can be tested without root-owned files.
_n2c_owner_mode() {
    stat -c '%u %a' -- "$1" 2> /dev/null || true
}

# _n2c_my_uid
#   Print the numeric user id (a function so tests can change it).
_n2c_my_uid() {
    id -u
}

# _n2c_require_plain_path DIR WHAT
#   Exit 1 unless DIR is an absolute path with no symlink, ".", ".." or doubled
#   slash in it.  The path is checked as written: a symlink anywhere in it could
#   be changed between this check and the mount, which resolves the path again.
_n2c_require_plain_path() {
    local p what="$2" canon
    p="$(_n2c_strip_slashes "$1")"
    if [[ "${p}" != /* ]]; then
        echo "Error: ${what} '${p}' must be an absolute path. Refusing to mount N2C tokens." >&2
        exit 1
    fi
    canon="$(readlink -f -- "${p}" 2> /dev/null || true)"
    if [[ "${canon}" != "${p}" ]]; then
        echo "Error: ${what} '${p}' goes through a symlink or has a '.', '..' or doubled '/' in it (it resolves to '${canon}'). Give the real path. Refusing to mount N2C tokens." >&2
        exit 1
    fi
}

# _n2c_require_strict PATH WHAT [UID]
#   Exit 1 unless PATH is owned by you or by root (or by UID, when given), is
#   not writable by its group and has no permission at all for others.  Read
#   and enter by the group are allowed: that is how a service account reads
#   tokens that root writes.
_n2c_require_strict() {
    local path="$1" what="$2" want_uid="${3:-}" om uid mode
    om="$(_n2c_owner_mode "${path}")"
    if [[ -z "${om}" ]]; then
        echo "Error: cannot read the owner and mode of ${what} '${path}'. Refusing to mount N2C tokens." >&2
        exit 1
    fi
    uid="${om%% *}"
    mode="${om##* }"
    if [[ -n "${want_uid}" ]]; then
        if [[ "${uid}" != "${want_uid}" ]]; then
            echo "Error: ${what} '${path}' must have the same owner as the credentials directory (uid ${want_uid}), not uid ${uid}. Refusing to mount N2C tokens." >&2
            exit 1
        fi
    elif [[ "${uid}" != "0" && "${uid}" != "$(_n2c_my_uid)" ]]; then
        echo "Error: ${what} '${path}' must be owned by you or by root. Refusing to mount N2C tokens." >&2
        exit 1
    fi
    if [[ ! "${mode}" =~ ^[0-7]+$ ]] || (($((8#${mode})) & 8#027)); then
        echo "Error: ${what} '${path}' has mode ${mode}: it must not be writable by its group or have any permission for others. Refusing to mount N2C tokens." >&2
        exit 1
    fi
}

# _n2c_require_private_dir DIR WHAT [UID]
#   Exit 1 unless DIR is a real directory (not a symlink) that passes
#   _n2c_require_strict (with UID, when given) and that you can enter.
_n2c_require_private_dir() {
    local dir="$1" what="$2" want_uid="${3:-}"
    if [[ -L "${dir}" ]] || [[ ! -d "${dir}" ]]; then
        echo "Error: ${what} '${dir}' must be a real directory (not a symlink). Refusing to mount N2C tokens." >&2
        exit 1
    fi
    _n2c_require_strict "${dir}" "${what}" "${want_uid}"
    if [[ ! -x "${dir}" ]]; then
        echo "Error: ${what} '${dir}' cannot be entered by you (check its group). Refusing to mount N2C tokens." >&2
        exit 1
    fi
}

# _n2c_require_sealed_ancestors DIR WHAT
#   Exit 1 unless every directory above DIR, up to "/", is owned by you or by
#   root and not writable by its group or others.  DIR must already have passed
#   _n2c_require_plain_path, so these are its real parents.  Otherwise someone
#   could rename a parent and put their own tree, and an unchecked token, in its
#   place before the mount resolves the path again.  A directory such as /tmp,
#   which others can write to (even with the sticky bit), is refused.
_n2c_require_sealed_ancestors() {
    local p="$1" what="$2" om uid mode me bad
    me="$(_n2c_my_uid)"
    while [[ "${p}" != "/" ]]; do
        p="${p%/*}"
        [[ -n "${p}" ]] || p="/"
        om="$(_n2c_owner_mode "${p}")"
        uid="${om%% *}"
        mode="${om##* }"
        bad=0
        [[ -n "${om}" && ("${uid}" == "0" || "${uid}" == "${me}") ]] || bad=1
        [[ "${mode}" =~ ^[0-7]+$ ]] || bad=1
        if [[ ${bad} -eq 0 ]] && (($((8#${mode})) & 8#022)); then
            bad=1
        fi
        if [[ ${bad} -eq 1 ]]; then
            echo "Error: '${p}' above ${what} must be owned by you or by root and not writable by its group or others. Refusing to mount N2C tokens." >&2
            exit 1
        fi
    done
}

# build_n2c_token_mounts
#   Add the token files requested with --n2c-token to EXTRA_RO_PATHS, so
#   build_extra_path_mounts validates and mounts each one read-only at its own
#   path.  Nothing is mounted unless --n2c-token was given.  "all" selects every
#   token directory under the credentials directory that you can enter.  A
#   token is rewritten in place (by n2c-token, or by the root service for a
#   service account), so a mounted file sees every refresh.  When at least one
#   token is mounted, N2SN_CREDS_DIR (the canonical credentials directory) is
#   set in the sandbox environment, because the host's location variables are
#   not passed in.
#
#   Checks, all errors that stop the launch:
#     - N2SN_CREDS_DIR is an absolute path with no symlink in it, and every
#       directory above it is owned by you or by root and not writable by
#       group or others;
#     - the credentials directory is owned by you or by root, and each token
#       directory and each token has the same owner;
#     - all of them are not writable by their group and have no permission
#       for others (like ssh and a private key); a token directory can be
#       entered by you, and a token read by you;
#     - the directories are real directories, and a token is a regular file,
#       not a symlink.
#
#   A token with no file yet only warns.  An empty token is mounted with a
#   warning: the file is filled in place, so it shows up as soon as it is
#   written.  The hint in the warnings depends on who owns the credentials
#   directory.
#
#   Must be called BEFORE build_extra_path_mounts.
build_n2c_token_mounts() {
    [[ -z "${N2C_TOKENS[*]+x}" ]] && return 0

    local root name tdir tfile want_all=0 hint om root_uid
    local -a names=() found=()
    local -A seen=()
    root="$(_n2c_creds_root)"

    for name in "${N2C_TOKENS[@]}"; do
        if [[ "${name}" == "all" ]]; then
            want_all=1
        elif [[ -z "${seen["${name}"]:-}" ]]; then
            seen["${name}"]=1
            names+=("${name}")
        fi
    done

    if [[ ! -e "${root}" && ! -L "${root}" ]]; then
        echo "Warning: N2C credentials directory '${root}' does not exist; no tokens mounted. Run: n2c-token login (or, for a service account, check that its token service has run)" >&2
        return 0
    fi
    _n2c_require_plain_path "${root}" "N2C credentials directory"
    _n2c_require_sealed_ancestors "${root}" "the N2C credentials directory"
    _n2c_require_private_dir "${root}" "N2C credentials directory"
    om="$(_n2c_owner_mode "${root}")"
    root_uid="${om%% *}"
    if [[ "${root_uid}" == "$(_n2c_my_uid)" ]]; then
        hint="Run: n2c-token login"
    else
        hint="These tokens are kept by a root service on this host; ask its administrator."
    fi

    if [[ ${want_all} -eq 1 ]]; then
        names=()
        for tdir in "${root}"/*/; do
            [[ -e "${tdir}" || -L "${tdir}" ]] || continue
            tdir="${tdir%/}"
            name="${tdir##*/}"
            [[ "${name}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || continue
            [[ -x "${tdir}" ]] || continue
            names+=("${name}")
        done
    fi

    for name in "${names[@]+"${names[@]}"}"; do
        tdir="${root}/${name}"
        tfile="${tdir}/token"
        if [[ ! -e "${tdir}" && ! -L "${tdir}" ]]; then
            echo "Warning: no N2C token '${name}' (${tdir} does not exist); not mounted." >&2
            continue
        fi
        _n2c_require_private_dir "${tdir}" "N2C token directory" "${root_uid}"
        if [[ -L "${tfile}" ]] || { [[ -e "${tfile}" ]] && [[ ! -f "${tfile}" ]]; }; then
            echo "Error: N2C token '${tfile}' must be a regular file, not a symlink. Refusing to mount N2C tokens." >&2
            exit 1
        fi
        if [[ ! -e "${tfile}" ]]; then
            echo "Warning: N2C token '${name}' has no file yet (${tfile}); not mounted. ${hint}" >&2
            continue
        fi
        _n2c_require_strict "${tfile}" "N2C token" "${root_uid}"
        if [[ ! -r "${tfile}" ]]; then
            echo "Error: N2C token '${tfile}' cannot be read by you (check its group). Refusing to mount N2C tokens." >&2
            exit 1
        fi
        if [[ ! -s "${tfile}" ]]; then
            echo "Warning: N2C token '${name}' is empty for now; mounted, it shows up when written. ${hint}" >&2
        fi
        found+=("${tfile}")
    done

    if [[ ${want_all} -eq 1 && ${#found[@]} -eq 0 ]]; then
        echo "Warning: no N2C tokens found in '${root}'; none mounted. ${hint}" >&2
    fi
    for tfile in "${found[@]+"${found[@]}"}"; do
        EXTRA_RO_PATHS+=("${tfile}")
        N2C_TOKEN_FILES+=("${tfile}")
    done

    # The sandbox environment is scrubbed (exec -c), so tell consumers where the
    # tokens are, as they would find them on the host.  The files are mounted
    # at their canonical paths, so give the canonical credentials directory.
    if [[ ${#found[@]} -gt 0 ]]; then
        local croot
        croot="$(readlink -f -- "${root}" 2> /dev/null || true)"
        [[ -n "${croot}" ]] || croot="${root}"
        SANDBOX_ENV+=("N2SN_CREDS_DIR=${croot}")
    fi
}

# _trusted_python
#   Echo the absolute path of a root-managed Python 3 for the passthrough
#   helper: /usr/libexec/platform-python (RHEL 8), else /usr/bin/python3, owned by
#   root and not writable by group or others.  Never PATH: an interpreter found
#   there could be a file the agent can write, and the helper runs on the host
#   outside the sandbox.  The checks use /usr/bin/readlink and /usr/bin/stat, as
#   resolve_trusted_bin does.  Returns 1 when there is none.
_trusted_python() {
    local _cand _real _om
    for _cand in /usr/libexec/platform-python /usr/bin/python3; do
        [[ -e "${_cand}" ]] || continue
        _real="$(/usr/bin/readlink -f "${_cand}")"
        [[ -n "${_real}" && -x "${_real}" ]] || continue
        _om="$(/usr/bin/stat -c '%u %a' "${_real}")"
        if [[ "${_om%% *}" == 0 ]] && (((8#${_om#* } & 8#022) == 0)); then
            echo "${_real}"
            return 0
        fi
    done
    return 1
}

# _n2c_reserve PATH
#   Add PATH to N2C_PASSTHROUGH_RESERVED as written and, when it differs, in its
#   canonical form (readlink -m: symlinks resolved, missing components allowed, so
#   it also works for a directory that a --dry-run has not made).  A mount is
#   compared with both, so a doubled or trailing slash in XDG_RUNTIME_DIR, or a
#   symlink on the way, does not hide a reserved path.
_n2c_reserve() {
    local _p="$1" _c
    N2C_PASSTHROUGH_RESERVED+=("${_p}")
    _c="$(readlink -m -- "${_p}" 2> /dev/null || true)"
    if [[ -n "${_c}" && "${_c}" != "${_p}" ]]; then
        N2C_PASSTHROUGH_RESERVED+=("${_c}")
    fi
}

# build_n2c_passthrough
#   Start the token passthrough helper (lib/bwrap_passthrough.py, see "N2C
#   token passthrough" in docs/bw-wrappers.md) for the tokens requested with
#   --n2c-passthrough, and give the sandbox its socket and N2SN_PASSTHROUGH.
#   The tokens themselves are not mounted.  A name also given to --n2c-token
#   stays mounted and is not passed through ("all" there means everything is
#   mounted).  The helper runs outside the sandbox, one per launch, and exits
#   when the launcher's process has gone.  Nothing is started for --dry-run.
#
#   Uses the host files N2C_PASSTHROUGH_SKILLS (default /etc/opencode/skills,
#   the deployed copy that the agent cannot write) and N2C_PASSTHROUGH_TABLE
#   (default <skills>/_lib/passthrough.json: which skill may use which token).
#
#   Must be called AFTER build_workdir_mount and build_extra_path_mounts: the
#   read-write directories of the sandbox are the only working directories the
#   helper accepts.
build_n2c_passthrough() {
    [[ -z "${N2C_PASSTHROUGH[*]+x}" ]] && return 0

    local root name tdir want_all=0 py helper base sockdir sock skills table ready fd dir om root_uid bwrap_bin uv_bin setsid_bin var
    local -a names=() kept=() allow=() cmd=() keep_env=()
    local -A mounted=() seen=()
    for name in "${N2C_TOKENS[@]+"${N2C_TOKENS[@]}"}"; do
        mounted["${name}"]=1
    done
    if [[ -n "${mounted[all]:-}" ]]; then
        echo "Warning: --n2c-token all mounts every token, so --n2c-passthrough has nothing left to pass through." >&2
        return 0
    fi
    for name in "${N2C_PASSTHROUGH[@]}"; do
        if [[ "${name}" == "all" ]]; then
            want_all=1
        elif [[ -z "${mounted[${name}]:-}" && -z "${seen[${name}]:-}" ]]; then
            seen["${name}"]=1
            names+=("${name}")
        fi
    done

    root="$(_n2c_creds_root)"
    if [[ ! -e "${root}" && ! -L "${root}" ]]; then
        echo "Warning: N2C credentials directory '${root}' does not exist; no tokens passed through. Run: n2c-token login" >&2
        return 0
    fi
    _n2c_require_plain_path "${root}" "N2C credentials directory"
    _n2c_require_sealed_ancestors "${root}" "the N2C credentials directory"
    _n2c_require_private_dir "${root}" "N2C credentials directory"
    if [[ ${want_all} -eq 1 ]]; then
        for tdir in "${root}"/*/; do
            [[ -d "${tdir}" && ! -L "${tdir%/}" ]] || continue
            name="${tdir%/}"
            name="${name##*/}"
            [[ "${name}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || continue
            if [[ -z "${mounted[${name}]:-}" && -z "${seen[${name}]:-}" ]]; then
                seen["${name}"]=1
                names+=("${name}")
            fi
        done
    fi
    # The same checks as --n2c-token: a token directory is a real directory with the
    # owner of the credentials directory, and a token a regular file.  A symbolic
    # link from one name to another token would pass the wrong token through.
    om="$(_n2c_owner_mode "${root}")"
    root_uid="${om%% *}"
    for name in "${names[@]+"${names[@]}"}"; do
        tdir="${root}/${name}"
        if [[ -L "${tdir}" || -L "${tdir}/token" ]]; then
            echo "Error: N2C token '${name}' in '${root}' is a symbolic link; refusing to pass it through." >&2
            exit 1
        fi
        if [[ ! -d "${tdir}" ]]; then
            echo "Warning: no N2C token '${name}' (${tdir} does not exist); not passed through." >&2
            continue
        fi
        _n2c_require_private_dir "${tdir}" "N2C token directory" "${root_uid}"
        if [[ -e "${tdir}/token" && ! -f "${tdir}/token" ]]; then
            echo "Error: N2C token '${tdir}/token' must be a regular file. Refusing to pass it through." >&2
            exit 1
        fi
        [[ ! -e "${tdir}/token" ]] || _n2c_require_strict "${tdir}/token" "N2C token" "${root_uid}"
        kept+=("${name}")
        _n2c_reserve "${tdir}"
    done
    names=("${kept[@]+"${kept[@]}"}")
    if [[ ${#names[@]} -eq 0 ]]; then
        echo "Warning: --n2c-passthrough: no tokens to pass through (none found in '${root}', or all are mounted)." >&2
        return 0
    fi

    skills="${N2C_PASSTHROUGH_SKILLS:-/etc/opencode/skills}"
    table="${N2C_PASSTHROUGH_TABLE:-${skills}/_lib/passthrough.json}"
    if [[ ! -d "${skills}" || ! -f "${table}" ]]; then
        echo "Error: --n2c-passthrough needs the skills in '${skills}' and the table '${table}' (which skill uses which token); one of them is missing." >&2
        exit 1
    fi
    py="$(_trusted_python)" || py=""
    helper="${BASH_SOURCE[0]%/*}/bwrap_passthrough.py"
    if [[ -z "${py}" || ! -f "${helper}" ]]; then
        echo "Error: --n2c-passthrough needs a root-owned Python 3 (/usr/libexec/platform-python or /usr/bin/python3) and ${helper}." >&2
        exit 1
    fi

    bwrap_bin="$(resolve_trusted_bin bwrap)" || exit 1
    uv_bin="$(resolve_trusted_bin uv)" || exit 1
    setsid_bin="$(resolve_trusted_bin setsid)" || exit 1

    base="$(_n2c_runtime_dir)/nsls2/passthrough"
    sockdir="${base}/session.$$"
    sock="${sockdir}/sock"
    _n2c_reserve "${base}/cache"
    if [[ "${DRY_RUN:-0}" -eq 0 ]]; then
        mkdir -p -- "${base}" && chmod 0700 -- "${base}"
        mkdir -m 0700 -- "${sockdir}" || {
            echo "Error: cannot create ${sockdir}." >&2
            exit 1
        }
        # The directories the sandbox has read-write, as the mounts resolved them (a quoted
        # ~ in --rw-path is expanded there too).
        allow+=(--allow-dir "${_BIND_DIR}")
        for dir in "${EXTRA_RW_PATHS[@]+"${EXTRA_RW_PATHS[@]}"}"; do
            dir="$(validate_extra_path "${dir}" rw)" || exit 1
            [[ -d "${dir}" ]] && allow+=(--allow-dir "${dir}")
        done
        cmd=("${py}" -I -S "${helper}" serve --socket "${sock}" --parent "$$" --skills "${skills}" --table "${table}"
            --creds "$(readlink -f -- "${root}")" --names "$(
                IFS=,
                echo "${names[*]}"
            )" --session "${BWRAP_SESSION:-$$}" --cache-dir "${base}/cache" --bwrap "${bwrap_bin}" --uv "${uv_bin}" --ready-fd 3 --env-fd 4
            "${allow[@]}")
        # The helper starts with an empty environment: an inherited LD_PRELOAD, LD_LIBRARY_PATH, PYTHON*
        # or the like cannot load code into it, and it runs outside the sandbox with access to the tokens.
        # The proxy and locale variables its scripts pass on reach it on descriptor 4 (NAME=VALUE, NUL
        # separated), never on a command line or in an environment: a proxy URL can hold a password.
        for var in LANG LC_ALL HTTPS_PROXY https_proxy HTTP_PROXY http_proxy NO_PROXY no_proxy; do
            [[ -z "${!var+x}" ]] || keep_env+=("${var}=${!var}")
        done
        exec {fd}< <(
                     _net_hold_close_fds
                                          exec -c "${setsid_bin}" "${cmd[@]}" 3>&1 4< <(printf '%s\0' "${keep_env[@]+"${keep_env[@]}"}") > /dev/null < /dev/null
        )
        IFS= read -r -t 30 ready <&"${fd}" || ready=""
        exec {fd}<&-
        if [[ "${ready}" != ready ]]; then
            rm -rf -- "${sockdir}"
            echo "Error: the token passthrough helper did not start (run it by hand: ${cmd[*]})." >&2
            exit 1
        fi
    fi
    BWRAP_ARGS+=(--bind "${sock}" "${sock}")
    SANDBOX_ENV+=("N2SN_PASSTHROUGH=${sock}")
}

# verify_n2c_state_not_exposed
#   Exit 1 when a bind mount in BWRAP_ARGS would expose the N2C session
#   directory, which holds the refresh token (see _n2c_state_dir).  The blocked
#   list refuses --ro-path and --rw-path, but the automatic whole-directory mounts
#   (npm and pixi caches, ccache, tool data and cache directories) are only
#   checked for being blocked themselves, so with N2C_STATE_DIR set inside one of
#   them the session directory would be mounted along with it.  This looks at the
#   finished mount list, so it covers every mount whatever added it.  A bind
#   counts when its source, as written or with symlinks resolved, is the session
#   directory, contains it or lies inside it, compared against the session
#   directory as written and resolved.  Nothing is checked while the directory
#   does not exist.
#
#   Called by print_dry_run and launch_sandbox, after all mounts are built.
verify_n2c_state_not_exposed() {
    local state state_canon src src_canon flag s t i=0
    state="$(_n2c_state_dir)"
    [[ -e "${state}" ]] || return 0
    state_canon="$(readlink -f -- "${state}" 2> /dev/null || true)"
    while [[ ${i} -lt ${#BWRAP_ARGS[@]} ]]; do
        flag="${BWRAP_ARGS[${i}]}"
        _bwrap_flag_arity "${flag}"
        case "${flag}" in
            --bind | --bind-try | --ro-bind | --ro-bind-try | --dev-bind | --dev-bind-try)
                src="${BWRAP_ARGS[$((i + 1))]}"
                src_canon="$(readlink -f -- "${src}" 2> /dev/null || true)"
                for s in "${src}" "${src_canon}"; do
                    [[ -n "${s}" ]] || continue
                    for t in "${state}" "${state_canon}"; do
                        [[ -n "${t}" ]] || continue
                        if _is_prefix_of "${s}" "${t}" || _is_prefix_of "${t}" "${s}"; then
                            echo "Error: the mount of '${src}' would expose the N2C session directory '${state}' (it holds the refresh token)." >&2
                            echo "       Move N2C_STATE_DIR out of directories that the launcher mounts (for example ~/.npm, ~/.pixi, ~/.ccache)." >&2
                            exit 1
                        fi
                    done
                done
                ;;
        esac
        i=$((i + 1 + _BWRAP_FLAG_ARITY))
    done
}

# verify_n2c_passthrough_not_exposed
#   Exit 1 when a bind mount in BWRAP_ARGS would put into the sandbox something
#   that passthrough keeps out (N2C_PASSTHROUGH_RESERVED: a passed-through token
#   directory, or the helper's cache, whose Python the helper runs with a token
#   mounted): its source is one of them, contains one (for example the
#   credentials directory, or a directory above it that a cache mount binds
#   read-write) or lies inside one.  Passing a token through only keeps it out of
#   the sandbox if no other mount brings it back.  A token asked for with
#   --n2c-token is not in that list: it is mounted on purpose.  The sources and
#   the reserved paths are compared as written and canonical (symlinks resolved,
#   missing components allowed).
#
#   The helper's cache is always reserved, with or without --n2c-passthrough (it is
#   kept between launches and run later with tokens mounted).
#
#   Called by print_dry_run and launch_sandbox, after all mounts are built.
verify_n2c_passthrough_not_exposed() {
    local src src_canon flag s t i=0 cache cache_canon
    local -a reserved=("${N2C_PASSTHROUGH_RESERVED[@]+"${N2C_PASSTHROUGH_RESERVED[@]}"}")
    # The helper's cache outlives a launch, and a later launch with --n2c-passthrough runs what is in it with
    # tokens mounted: every launch of every launcher keeps it out, whether or not it asked for passthrough.
    cache="$(_n2c_runtime_dir)/nsls2/passthrough/cache"
    reserved+=("${cache}")
    cache_canon="$(readlink -m -- "${cache}" 2> /dev/null || true)"
    [[ -z "${cache_canon}" || "${cache_canon}" == "${cache}" ]] || reserved+=("${cache_canon}")
    while [[ ${i} -lt ${#BWRAP_ARGS[@]} ]]; do
        flag="${BWRAP_ARGS[${i}]}"
        _bwrap_flag_arity "${flag}"
        case "${flag}" in
            --bind | --bind-try | --ro-bind | --ro-bind-try | --dev-bind | --dev-bind-try)
                src="${BWRAP_ARGS[$((i + 1))]}"
                src_canon="$(readlink -m -- "${src}" 2> /dev/null || true)"
                for s in "${src}" "${src_canon}"; do
                    [[ -n "${s}" ]] || continue
                    for t in "${reserved[@]}"; do
                        if _is_prefix_of "${s}" "${t}" || _is_prefix_of "${t}" "${s}"; then
                            echo "Error: the mount of '${src}' would expose '${t}', which --n2c-passthrough keeps out of the sandbox (a passed-through token, or the helper's cache)." >&2
                            echo "       Keep N2SN_CREDS_DIR and XDG_RUNTIME_DIR out of directories that the launcher mounts (for example ~/.cache, ~/Projects), or ask for the token with --n2c-token." >&2
                            exit 1
                        fi
                    done
                done
                ;;
        esac
        i=$((i + 1 + _BWRAP_FLAG_ARITY))
    done
}

# ── Path resolution ──────────────────────────────────────────────

resolve_common_paths() {
    _HOME="${HOME}"
    _HOME_CANON="$(readlink -f -- "${HOME}" 2> /dev/null || true)"
    [[ -n "${_HOME_CANON}" ]] || _HOME_CANON="${HOME}"
    # Physical working directory, so PWD in the sandbox agrees with the
    # canonical working-directory bind (the git root walk starts from it).
    _PWD="$(pwd -P 2> /dev/null || true)"
    [[ -n "${_PWD}" ]] || _PWD="${PWD}"
    _USER="${USER:-$(bwrap_account_name)}"

    # XDG defaults
    XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-${_HOME}/.config}"
    XDG_DATA_HOME="${XDG_DATA_HOME:-${_HOME}/.local/share}"
    XDG_CACHE_HOME="${XDG_CACHE_HOME:-${_HOME}/.cache}"

    # Pixi paths
    PIXI_HOME_DIR="${PIXI_HOME:-${_HOME}/.pixi}"

    # ccache paths
    # ccache cache: $CCACHE_DIR, else ~/.ccache if it exists (legacy), else $XDG_CACHE_HOME/ccache
    if [[ -n "${CCACHE_DIR:-}" ]]; then
        CCACHE_CACHE_DIR="${CCACHE_DIR}"
    elif [[ -d "${_HOME}/.ccache" ]]; then
        CCACHE_CACHE_DIR="${_HOME}/.ccache"
    else
        CCACHE_CACHE_DIR="${XDG_CACHE_HOME}/ccache"
    fi
    # ccache config: if legacy ~/.ccache dir exists, config is inside it;
    # otherwise $XDG_CONFIG_HOME/ccache
    if [[ -d "${_HOME}/.ccache" ]]; then
        CCACHE_CONFIG_DIR="${_HOME}/.ccache"
    else
        CCACHE_CONFIG_DIR="${XDG_CONFIG_HOME}/ccache"
    fi

    # npm paths
    NPM_CACHE_DIR="${NPM_CONFIG_CACHE:-${_HOME}/.npm}"

    # prek (pre-commit) cache: hook environments and the toolchains it
    # downloads to build them (Go, Node).
    PREK_CACHE_DIR="${PREK_HOME:-${XDG_CACHE_HOME}/prek}"

    # ── Safety checks on all user-controllable path roots ────────
    # These variables are set from env vars (XDG_*, PIXI_HOME, CCACHE_DIR,
    # NPM_CONFIG_CACHE, PREK_HOME) and control where entire directory trees are mounted
    # into the sandbox.  Validate each root once here so that every mount
    # derived from it is implicitly covered — no per-mount check needed for
    # sub-paths.  Paths that do not yet exist are checked against the blocked
    # list anyway (catches e.g. PIXI_HOME=~/.ssh before .pixi is created).
    _check_dir_safe "${XDG_CONFIG_HOME}"  "XDG_CONFIG_HOME"
    _check_dir_safe "${XDG_DATA_HOME}"    "XDG_DATA_HOME"
    _check_dir_safe "${XDG_CACHE_HOME}"   "XDG_CACHE_HOME"
    _check_dir_safe "${PIXI_HOME_DIR}"    "PIXI_HOME"
    _check_dir_safe "${CCACHE_CACHE_DIR}" "CCACHE_DIR (cache)"
    _check_dir_safe "${CCACHE_CONFIG_DIR}" "CCACHE_DIR (config)"
    _check_dir_safe "${NPM_CACHE_DIR}"    "NPM_CONFIG_CACHE"
    _check_dir_safe "${PREK_CACHE_DIR}"   "PREK_HOME"

    resolve_pkg_cache_paths
}

# ── Package cache path ───────────────────────────────────────────
# pixi (rattler), uv and pip keep what they download under $HOME/.cache, which
# is RAM in the sandbox (a tmpfs of up to half the host's memory), and an
# install of a few environments fills it.  The launchers give them a cache on
# the host's local disk instead, separate from the host's own caches.  ruff gets
# one there too, so that its cache is not written into the working directory,
# often on NFS (ruff keys each cache file by project, so they can share it).
#
#   BW_PKG_CACHE_DIR   unset or empty: /var/tmp/bw-cache-UID
#                      /absolute/path: that directory (mode 0700, created)
#                      none: no package cache is mounted (the old behaviour)
#
# How much is checked depends on who chose the directory.  The default is a
# predictable name in a directory every local user can write to, so it is used
# only when nobody else could have made it: the launch refuses what it cannot
# trust.  A directory named in BW_PKG_CACHE_DIR is the user's own choice, like
# NPM_CONFIG_CACHE or --rw-path: it must still be the user's own 0700 directory
# and must not be, or hold, a credential location, but when others can write to
# its parent the launch only warns.  Whoever can replace the cache can run code
# in the sandbox, because pixi uses cached packages without checking them.
# The cache is a directory per period of two weeks (gNNNN, NNNN = Unix time
# divided by the period), so that a sandbox only ever works in the current one.
# Nothing is deleted: the old directories are left for the system's cleanup of
# /var/tmp.  A cleanup that removes single files of a cached package leaves a
# package that pixi cannot link and uv installs incomplete, which is why a
# whole generation is abandoned and not trimmed.
PKG_CACHE_BASE=""
PKG_CACHE_DIR=""
PKG_CACHE_IS_DEFAULT=0
PKG_CACHE_GENERATION_SECONDS=$((14 * 24 * 3600))

# resolve_pkg_cache_paths
#   Set PKG_CACHE_BASE and PKG_CACHE_DIR (the current generation), or leave
#   PKG_CACHE_DIR empty when the cache is off.  Creates nothing.  Exits when
#   BW_PKG_CACHE_DIR is relative or names a blocked path.
resolve_pkg_cache_paths() {
    local _base _now
    PKG_CACHE_BASE=""
    PKG_CACHE_DIR=""
    PKG_CACHE_IS_DEFAULT=0
    _base="${BW_PKG_CACHE_DIR:-}"
    [[ "${_base}" != none ]] || return 0
    if [[ -z "${_base}" ]]; then
        _base="/var/tmp/bw-cache-$(id -u)"
        PKG_CACHE_IS_DEFAULT=1
    fi
    if [[ "${_base}" != /* ]]; then
        echo "Error: BW_PKG_CACHE_DIR must be an absolute path or 'none', not '${_base}'." >&2
        exit 1
    fi
    _base="${_base%/}"
    [[ -n "${_base}" ]] || _base=/
    _check_dir_safe "${_base}" "BW_PKG_CACHE_DIR"
    printf -v _now '%(%s)T' -1
    PKG_CACHE_BASE="${_base}"
    PKG_CACHE_DIR="${_base}/g$((_now / PKG_CACHE_GENERATION_SECONDS))"
}

# ── Sandbox PATH construction ────────────────────────────────────

init_sandbox_path() {
    SANDBOX_PATH="/usr/lib64/ccache:/usr/local/sbin:/usr/local/bin:/usr/bin"
    SANDBOX_PATH="${SANDBOX_PATH}:${PIXI_HOME_DIR}/bin"
    SANDBOX_PATH="${SANDBOX_PATH}:${_HOME}/bin"
    if [[ -d /nsls2/software/bin ]]; then
        SANDBOX_PATH="${SANDBOX_PATH}:/nsls2/software/bin"
    fi
    # Additional bin directories discovered during dynamic tool mounts are
    # appended to SANDBOX_PATH by finalize_sandbox_path.
}

# Append dynamically-discovered bin directories to SANDBOX_PATH.
# Deduplicates: the same dir can be recorded more than once (e.g. an npm bin
# dir added both as a tool's on-PATH dir and as the npm prefix's bin/), and a
# dir already present in the base SANDBOX_PATH need not be appended again.
finalize_sandbox_path() {
    local _extra_dir
    declare -A _path_seen=()
    # Seed with the base PATH entries so we don't re-append them.
    local _base_dir
    local -a _base_dirs=()
    IFS=':' read -ra _base_dirs <<< "${SANDBOX_PATH}"
    for _base_dir in "${_base_dirs[@]}"; do
        [[ -n "${_base_dir}" ]] && _path_seen["${_base_dir}"]=1
    done
    for _extra_dir in "${_EXTRA_PATH_DIRS[@]+"${_EXTRA_PATH_DIRS[@]}"}"; do
        [[ -z "${_extra_dir}" ]] && continue
        [[ -n "${_path_seen["${_extra_dir}"]:-}" ]] && continue
        _path_seen["${_extra_dir}"]=1
        SANDBOX_PATH="${SANDBOX_PATH}:${_extra_dir}"
    done
}

# ═══════════════════════════════════════════════════════════════════
# Shared sandbox construction functions
# ═══════════════════════════════════════════════════════════════════
# Each build_* function appends to the global BWRAP_ARGS array.
# They must be called in the correct order to produce valid bwrap
# arguments — see the tool wrapper's main() for the canonical sequence.

# ── Namespace isolation + base system (read-only) ────────────────
build_base_sandbox() {
    # --unshare-pid: Isolate the PID namespace so the sandbox cannot see
    #   or inspect host processes via /proc (prevents reading environ,
    #   cmdlines, and discovering services like ssh-agent).
    # --new-session: Calls setsid(2) — detaches the controlling terminal
    #   and creates a new session.  Originally added to block TIOCSTI
    #   ioctl keystroke injection into the parent terminal.  On kernels
    #   >= 5.14 TIOCSTI requires CAP_SYS_ADMIN (which bwrap drops), so
    #   the kernel guard subsumes the TIOCSTI side of this protection
    #   AND we want to omit --new-session so SIGWINCH (terminal resize)
    #   propagates correctly from tmux/screen to the sandboxed TUI.
    #
    #   Residual exposure when --new-session is omitted:
    #     - The sandbox keeps the controlling tty.  A direct
    #       open("/dev/tty") is mitigated in build_proc_dev_tmp by
    #       binding /dev/null over /dev/tty, but a malicious child can
    #       STILL reach the controlling tty via the inherited pty fds
    #       (fd 0/1/2), reachable as /proc/self/fd/0.  Closing the
    #       /proc/self/fd reopen path would require --unshare-user or
    #       hidepid=2 on /proc, neither of which we currently use.
    #     - Via that reopened fd, an attacker CAN:
    #         * write arbitrary bytes (display spoofing, escape
    #           sequences, fake TUI content)
    #         * call tcsetattr() to manipulate termios (disable echo)
    #     - Via that reopened fd, an attacker CANNOT
    #         * inject keystrokes via TIOCSTI — blocked by the 5.14
    #           kernel cap guard (returns EIO)
    #         * steal the foreground process group via tcsetpgrp —
    #           fails with ENOTTY (we have no controlling tty of our
    #           own, only an open fd to someone else's)
    #         * reliably read keystrokes — the TUI parent consumes
    #           them first, and the kernel gates this for non-CTTY fds
    #     - Escape-sequence-based attacks via stdout (OSC 52 clipboard
    #       hijack, terminal-response injection on legacy emulators)
    #       are NOT mitigated by --new-session either — stdout is
    #       already a direct path to the user's terminal.  These are
    #       the TUI's responsibility (filter tool output) and out of
    #       scope here.
    #
    #   Users can force --new-session via the wrapper's --new-session
    #   flag (which sets FORCE_NEW_SESSION=1), e.g. for non-interactive
    #   runs where SIGWINCH propagation is unimportant.  Note that
    #   --new-session does NOT close the /proc/self/fd reopen path — it
    #   only detaches the controlling terminal, not already-open fds
    #   held by other processes in the sandbox.
    # --die-with-parent: Kill the sandbox if the parent process exits, to
    #   prevent orphaned sandbox processes.
    # Network is shared so the tool can reach LLM APIs and GitHub OAuth.
    BWRAP_ARGS+=(
        --unshare-pid
        --die-with-parent
    )
    if [[ "${FORCE_NEW_SESSION}" -eq 1 ]] || [[ "${KERNEL_HAS_TIOCSTI_CAP_GUARD}" -eq 0 ]]; then
        BWRAP_ARGS+=(--new-session)
    fi

    # Base system (read-only)
    BWRAP_ARGS+=(
        --ro-bind /usr /usr
    )
    # /bin, /sbin, /lib, and /lib64 may be real directories (Debian-family)
    # or symlinks into /usr (Fedora/Arch).  Bind the real dir, or recreate
    # the symlink so tools expecting e.g. /bin/bash still work.
    local _dir
    for _dir in /bin /sbin /lib /lib64; do
        if [[ -L "${_dir}" ]]; then
            BWRAP_ARGS+=(--symlink "$(readlink "${_dir}")" "${_dir}")
        elif [[ -d "${_dir}" ]]; then
            BWRAP_ARGS+=(--ro-bind "${_dir}" "${_dir}")
        fi
    done
}

# ── Mask dangerous binaries ───────────────────────────────────────
# Bind /dev/null over security-sensitive binaries so attempts to
# execute them fail rather than silently working.
#
# Binding over a path inside an existing read-only bind mount works on every
# bwrap this library supports (verified on RHEL 8.10 with 0.4.0-3.el8_10 and on
# EL9 with 0.6.3).  Masking is therefore unconditional: if bwrap cannot apply a
# mask it fails before the tool starts, so a sandbox never runs unmasked.
#
# Must be the very last step of every launcher, after every other mount
# (user --ro-path / --rw-path included) and after the environment builders,
# some of which add binds (bwcodex binds SSL_CERT_FILE): a bind that covers a
# masked binary or its directory (e.g. --ro-path /usr or /usr/bin) emitted
# afterwards would hide the mask.
#
# Categories:
#   SSH           – lateral movement via remote shell / file transfer
#   Network       – arbitrary TCP/UDP connections, reverse shells
#   Kerberos      – ticket-based authentication to network services
#   Control system – EPICS Channel Access / PV Access command-line clients
#                   (they read and write PVs; Python EPICS libraries are not
#                   masked)
#   Keyring       – kernel keyring manipulation
#   Priv-escalation – sudo/su/pkexec
#   Namespace     – sandbox escape via nsenter/unshare/chroot
#
# _MASKED_BINS is also listed in the sandbox context file (see
# build_sandbox_context), so it lives at file scope.
_MASKED_BINS=(
    # SSH
    ssh scp sftp ssh-agent ssh-add ssh-keygen ssh-keyscan
    # Network
    telnet nc ncat netcat rsync rsh rlogin rexec
    # Kerberos
    kinit klist kdestroy kswitch
    # Control system
    caget caput camonitor cainfo casw caRepeater catime acctst caConnTest caEventRate
    pvget pvput pvmonitor pvinfo pvcall pvlist
    pvxget pvxput pvxmonitor pvxinfo pvxcall pvxlist
    caproto-get caproto-put caproto-monitor caproto-repeater
    # Keyring
    keyctl
    # Privilege escalation
    sudo su pkexec
    # Namespace / sandbox escape
    nsenter unshare chroot
)
build_binary_masks() {
    # Canonicalize + dedupe the search prefixes once.  On merged-/usr systems
    # /bin, /sbin, /usr/bin, /usr/sbin resolve to the same directory; collapsing
    # them here avoids re-checking (and re-resolving) the same candidate under
    # several aliases.  Search prefixes cover RHEL, Debian, and Arch layouts.
    declare -A _prefix_seen=()
    local -a _canon_prefixes=()
    local _p _pc
    for _p in /usr/local/bin /usr/local/sbin /usr/bin /usr/sbin /usr/lib/openssh /usr/libexec/openssh /bin /sbin; do
        [[ -d "${_p}" ]] || continue
        _pc="$(readlink -f "${_p}" 2> /dev/null || printf '%s' "${_p}")"
        [[ -n "${_prefix_seen["${_pc}"]:-}" ]] && continue
        _prefix_seen["${_pc}"]=1
        _canon_prefixes+=("${_pc}")
    done
    [[ ${#_canon_prefixes[@]} -gt 0 ]] || return 0

    # Collect every existing candidate binary across the unique prefixes.
    # -e follows symlinks: true only if the full chain resolves to a real file,
    # so dangling alternatives entries are skipped (correct — nothing to mask).
    local -a _candidates=()
    local _bin _candidate
    for _bin in "${_MASKED_BINS[@]}"; do
        for _pc in "${_canon_prefixes[@]}"; do
            _candidate="${_pc}/${_bin}"
            [[ -e "${_candidate}" ]] && _candidates+=("${_candidate}")
        done
    done
    [[ ${#_candidates[@]} -gt 0 ]] || return 0

    # On RHEL/Debian the binary is often a symlink:
    #   /usr/bin/nc -> /etc/alternatives/nc -> /usr/bin/ncat
    # bwrap processes --ro-bind arguments in order; at the point the bind is
    # applied /etc/alternatives is not yet mounted, so bwrap cannot resolve the
    # intermediate symlink ("Can't create file at /usr/bin/nc").  Resolve every
    # candidate to its canonical, symlink-free path (always reachable under /usr
    # once --ro-bind /usr /usr is applied) and mask *that*.  A single readlink
    # -f fork resolves all candidates at once (was one realpath fork each).
    declare -A _masked_real_seen=()
    local _real
    while IFS= read -r _real; do
        [[ -n "${_real}" ]] || continue
        [[ -n "${_masked_real_seen["${_real}"]:-}" ]] && continue
        _masked_real_seen["${_real}"]=1
        BWRAP_ARGS+=(--ro-bind /dev/null "${_real}")
    done < <(readlink -f "${_candidates[@]}")
}

build_proc_dev_tmp() {
    BWRAP_ARGS+=(
        --proc /proc
        --dev /dev
        --tmpfs /tmp
    )

    # Mask /dev/tty unless --new-session is active.
    #
    # With --new-session bwrap detaches the controlling terminal, so
    # open("/dev/tty") returns ENXIO inside the sandbox — there is no
    # tty to find.  Without --new-session (the default on kernels with
    # the TIOCSTI cap-guard, where we drop --new-session to let SIGWINCH
    # through), the sandboxed process inherits the controlling terminal
    # and can open /dev/tty as a direct, un-redirectable, un-loggable
    # channel to the user's terminal.  Binding /dev/null over /dev/tty
    # blocks the naïve open("/dev/tty") path.
    #
    # Scope of this mitigation: closes the obvious API path used by
    # legitimate tools (sudo, ssh-askpass, gpg-agent) and by naïve
    # malicious dependencies.  Does NOT close the procfs-fd-reopen
    # bypass — see the long comment in build_base_sandbox for the
    # threat-model details.  Closing that bypass needs a separate user
    # namespace or hidepid=2 on /proc.
    #
    # Programs typically use isatty(0/1/2) — which still works on the
    # inherited stdio fds — to detect interactivity, so masking
    # /dev/tty rarely breaks tools that aren't actively trying to
    # bypass stdio.
    if [[ "${FORCE_NEW_SESSION}" -ne 1 ]] && [[ "${KERNEL_HAS_TIOCSTI_CAP_GUARD}" -eq 1 ]]; then
        BWRAP_ARGS+=(--bind /dev/null /dev/tty)
    fi
}

# ── Selective /sys (read-only) ───────────────────────────────────
# Expose only CPU and NUMA-node topology so tools can size thread
# pools and place work sensibly (nproc/hwloc/OpenMP/BLAS, NUMA-aware
# allocators).  Everything else under /sys is deliberately omitted.
#
# Scope and rationale:
#   /sys/devices/system/cpu   — CPU topology, core/thread counts,
#                               online mask, cache layout.
#   /sys/devices/system/node  — NUMA node layout (cpulist, meminfo,
#                               distance); consulted by hwloc and
#                               NUMA-aware threading/BLAS libraries.
#
# Mounted read-only (--ro-bind), never --dev-bind: sysfs stays
# non-writable so the classic write vectors (changing hardware state,
# uevent helpers, cgroup/security nodes) are out of reach.  We do NOT
# bind all of /sys — that would pull in /sys/kernel, /sys/fs/cgroup,
# /sys/class, /sys/firmware, /sys/power, etc.  The only residual
# exposure from these two subtrees is host hardware fingerprinting
# (an info leak, largely redundant with /proc/cpuinfo which is already
# visible via --proc), not privilege escalation.
#
# --ro-bind-try so the sandbox still works on hosts/kernels where a
# node is absent (e.g. non-NUMA kernels lacking /sys/devices/system/node).
build_sys_mounts() {
    BWRAP_ARGS+=(
        --ro-bind-try /sys/devices/system/cpu /sys/devices/system/cpu
        --ro-bind-try /sys/devices/system/node /sys/devices/system/node
    )
}

# ── Selective /etc (read-only) ───────────────────────────────────
# Only expose what is needed for DNS, TLS, user identity, and NSS.
# /etc/resolv.conf and /etc/hosts are generated by build_net_isolation.
build_etc_mounts() {
    BWRAP_ARGS+=(
        --ro-bind-try /etc/nsswitch.conf /etc/nsswitch.conf
        --ro-bind /etc/passwd /etc/passwd
        --ro-bind /etc/group /etc/group
        --ro-bind-try /etc/ssl /etc/ssl
        --ro-bind-try /etc/pki /etc/pki
        --ro-bind-try /etc/crypto-policies /etc/crypto-policies
        --ro-bind-try /etc/ca-certificates /etc/ca-certificates
        --ro-bind-try /etc/alternatives /etc/alternatives
        --ro-bind-try /etc/ld.so.cache /etc/ld.so.cache
        --ro-bind-try /etc/ld.so.conf /etc/ld.so.conf
        --ro-bind-try /etc/ld.so.conf.d /etc/ld.so.conf.d
        --ro-bind-try /etc/localtime /etc/localtime
        --ro-bind-try /etc/gitconfig /etc/gitconfig
    )
}

# ═══════════════════════════════════════════════════════════════════
# Network isolation
# ═══════════════════════════════════════════════════════════════════
# The sandbox gets its own network namespace from the first usable backend:
# pasta (package passt), else slirp4netns (see "slirp4netns backend" below).
#
#   exec -c bash <env loader> pasta [PASTA_ARGS] -- bash <fd relay> -- bwrap [BWRAP_ARGS] -- tool
#
# pasta creates a user and a network namespace (plus mount, UTS and IPC, and
# a PID namespace unless --no-pidns), gives it one tap interface with the
# host's address and routes, and carries its traffic through ordinary host
# sockets.  Outbound connections therefore work and leave from the host's
# address, while the host's loopback services (127.0.0.1: opencode's server,
# CUPS, databases, other users' sessions) are out of reach, and the sandbox
# has its own port space.  Any crossing of that boundary is a per-port,
# per-launch opt-in:
#   --publish PORT[:SANDBOXPORT]    sandbox server -> host 127.H1.H2.S:PORT
#   --host-port PORT[:SANDBOXPORT]  host 127.0.0.1:PORT -> sandbox
#                                   127.0.0.1:SANDBOXPORT (pasta -T, which
#                                   always listens on the sandbox's loopback;
#                                   it takes no listening address)
# Without a usable backend (neither pasta nor slirp4netns installed, no
# /dev/net/tun, or no unprivileged user namespaces) the launch stops (exit 3).
# --net-backend NAME restricts the choice to one backend (for testing).
# Only --share-net makes the sandbox share the host network as before: no
# backend, the host's resolv.conf and hosts mounted, and no forwarding
# options (exit 1 with them).
#
# Points that are easy to get wrong:
#   - --no-map-gw: pasta's default maps the gateway address to the host's
#     loopback, which would re-expose every loopback service.
#   - -T none / -U none: pasta's default ("auto") forwards ports bound on the
#     host loopback INTO the namespace, a second path to the same services.
#   - pasta maps the caller to uid 0 in its user namespace.  bwrap therefore
#     gets --unshare-user --uid/--gid with the real ids; without them the
#     agent would run as root with a full capability set there.
#   - pasta renames the host (pasta-<name>) in its UTS namespace; bwrap's
#     --unshare-uts --hostname restores the real name.
#   - pasta closes inherited descriptors; see "File descriptor relay".
#   - The host resolver is usually on loopback (127.0.0.53), so DNS goes to
#     _NET_DNS_FORWARD_ADDR, which pasta forwards to the host's first
#     nameserver; resolv.conf is generated to match.

# Lustre clients (hosts with LNet loaded) and pasta.  Lustre 2.15's socket
# driver (ksocklnd) acts on the network-device events of every network
# namespace, not only its own, and recognises its interface by index and name
# (and, in one handler, address).  pasta's tap device has the host's interface
# name and address, and, being the first device after lo, often its index too,
# so creating or removing it (a launch, the test run, the end of a session)
# marked the host's LNet interface down.  It stayed down until someone ran
# `lnetctl net del --net tcp` and `lnetctl net add`, and every access to
# Lustre on the host hung meanwhile.  Fixed upstream in Lustre 2.17
# (LU-18644).  -I gives the tap device a name of its own (_NET_PASTA_IFNAME),
# so the events no longer match the host's interface.  Tested on a RHEL 9
# login node (Lustre 2.15.7): without -I the test run alone took LNet down, as
# did the start and the end of a session; with -I, 13 starts and ends and
# launches through this library left it up.  A pasta without --ns-ifname is
# therefore not used on a host with LNet loaded.  slirp4netns names its device
# tap0 and is not affected.
_PASTA_BIN=""
_PASTA_HAS_NO_PIDNS=0
_PASTA_HAS_NS_IFNAME=0
_NET_PASTA_IFNAME="sbx0"
# Set when pasta was refused for lacking --ns-ifname on a Lustre client.
_NET_PASTA_REFUSED_LNET=0
# Where the kernel lists the loaded modules (the tests point it elsewhere).
_NET_SYSFS_MODULE_DIR="/sys/module"
_NET_CONFIGURED=0
# _NET_BACKEND is the backend that provides the private network namespace,
# or none with --share-net; _NET_PRIVATE is 1 unless it is none.
_NET_PRIVATE=0
_NET_BACKEND=none
_NET_SHARED_REASON=""
_NET_PUBLISH_ADDR_EFFECTIVE=""
_NET_DNS_FORWARD_ADDR="169.254.1.1"
# The sandbox's nameserver address with the chosen backend.
_NET_DNS_EFFECTIVE=""
# Host loopback ports that --host-port refuses: services that trust loopback
# clients completely.  CUPS, Docker (plain and TLS), X11, the Tailscale local
# API, and the OpenCode 2 background service (runs tools outside any sandbox).
_NET_HOST_PORT_DENY=(631 2375 2376 6000-6063 41112 49374)
# Human-readable forward descriptions for the launch report and context file.
_NET_PUBLISH_DESC=()
_NET_HOST_DESC=()
# Low and high ends of the listening side of every accepted spec, per
# direction, for the overlap check, and of the sandbox side of --publish (a
# --host-port sandbox port is held by pasta, so a server cannot use it).
_NET_PUB_LO=()
_NET_PUB_HI=()
_NET_PUBSBX_LO=()
_NET_PUBSBX_HI=()
_NET_HP_LO=()
_NET_HP_HI=()

# net_print_help
#   Print the network options for a launcher's --help.
net_print_help() {
    cat << 'NET_HELP_EOF'
Network: the sandbox has its own network namespace (pasta, package passt,
or else slirp4netns).  On a host with Lustre networking loaded pasta is used
only if it has --ns-ifname (its tap device is then named sbx0, so that it
cannot take the host's Lustre network down); otherwise slirp4netns is.
Outbound connections reach DNS, TCP 80, 443 and 636 and UDP 443 (see
--net-allow-all below); services on the host's loopback
(127.0.0.1) are NOT reachable, and nothing the agent listens on is reachable
from the host, unless opened below.  If no private network namespace can be
set up, the launch stops (exit 3) unless --share-net is given.  Every session
(and with pasta every connection) is recorded in the host's system log, tag
bwrap-net (journalctl -t bwrap-net); this cannot be turned off.  Ports must be
in 1024-65535; N or LOW-HIGH ranges are accepted.
  --share-net     Share the host network instead (the behaviour before
                  private namespaces): host loopback services are reachable
                  from the sandbox and its listeners are reachable on the
                  host.  Cannot be combined with the options below.
  --net-backend pasta|slirp4netns
                  Use only this backend for the private namespace (normally
                  pasta, else slirp4netns).  slirp4netns supports --publish
                  but not --host-port.
  --publish PORT[:SANDBOXPORT]
                  Make a server inside the sandbox (port SANDBOXPORT, default
                  PORT) reachable on the host at http://127.H1.H2.S:PORT/, an
                  address derived from your uid and a free session index S
                  (printed at launch).  The server must bind 0.0.0.0, not
                  127.0.0.1.  May be repeated.  Any local user can connect to
                  it: this is not access control.
  --publish-addr ADDR
                  Use ADDR (in 127.0.0.0/8) instead of the derived address, for
                  example 127.0.0.1 for OAuth redirect URIs that require it.
  --host-port PORT[:SANDBOXPORT]
                  Make the host's 127.0.0.1:PORT reachable in the sandbox at
                  127.0.0.1:SANDBOXPORT (default PORT; pasta only).  That port
                  of the sandbox is then taken: use SANDBOXPORT to keep PORT
                  free for a server of the agent.  The host service sees a
                  loopback client and may trust it.  May be repeated.
                  Refused: 631 (CUPS), 2375-2376 (Docker), 6000-6063 (X11),
                  41112 (Tailscale), 49374 (OpenCode 2 service).
  --net-allow-all Lift the outbound port filter.  Without this option the
                  sandbox reaches only DNS (through the backend), TCP ports
                  80, 443 and 636 and UDP port 443; other connections fail at
                  once (TCP: "No route to host" over IPv4, "Permission
                  denied" over IPv6; UDP: "Operation not permitted").  The filter is an nftables ruleset in the
                  sandbox's network namespace, which the agent cannot change.

NET_HELP_EOF
}

# _net_baseline_args
#   Set PASTA_ARGS to the flags used with no forwards.
_net_baseline_args() {
    PASTA_ARGS=(
        --config-net
        --no-map-gw
        --dns-forward "${_NET_DNS_FORWARD_ADDR}"
        --search none
        -t none
        -u none
        -T none
        -U none
        --quiet
    )
    if [[ "${_PASTA_HAS_NO_PIDNS}" -eq 1 ]]; then
        PASTA_ARGS+=(--no-pidns)
    fi
    # Without -I pasta names the tap device after the host's interface (see
    # "Lustre clients" above).
    if [[ "${_PASTA_HAS_NS_IFNAME}" -eq 1 ]]; then
        PASTA_ARGS+=(-I "${_NET_PASTA_IFNAME}")
    fi
}

# _net_host_has_lnet
#   Return 0 when Lustre networking (LNet) is loaded on this host.  A normal
#   user can read /sys/module.
_net_host_has_lnet() {
    [[ -d "${_NET_SYSFS_MODULE_DIR}/lnet" ]]
}

# net_set_backend NAME
#   --net-backend: use only backend NAME (pasta or slirp4netns).
net_set_backend() {
    case "$1" in
        pasta | slirp4netns) NET_BACKEND_FORCE="$1" ;;
        *)
            echo "Error: --net-backend: '$1' is not a backend (pasta or slirp4netns)." >&2
            exit 1
            ;;
    esac
}

# net_set_share
#   --share-net: share the host network, without a private namespace.
net_set_share() {
    NET_SHARE=1
}

# net_set_allow_all
#   --net-allow-all: no outbound port filter.
net_set_allow_all() {
    NET_FILTER=0
}

# ── Outbound filter ──────────────────────────────────────────────
# Unless --net-allow-all is given, the sandbox's network namespace gets an
# nftables output chain that lets through only loopback, replies, DNS to the
# backend's DNS address and the ports below; the rest is dropped (TCP is
# rejected, so connect() fails at once instead of timing out).  The rules are
# loaded by a process that holds CAP_NET_ADMIN in the user namespace that owns
# the network namespace, before bwrap starts: with pasta the descriptor relay
# (uid 0 there, entry `2 nft NFT`), with slirp4netns the identity mapper
# (--nft NFT; its capabilities do not survive an exec, so it hands
# CAP_NET_ADMIN to the nft child as an ambient capability).  The sandbox runs
# in a user namespace nested below that one and has no capability over the
# network namespace, so it cannot change or remove the rules.  The ruleset
# travels in _BWRAP_NET_FILTER, which both remove before their exec.
_NET_FILTER_TCP="80, 443, 636"
_NET_FILTER_UDP="443"
_NFT_BIN=""
# Where nft may come from; never PATH, where a user (or an earlier sandbox)
# could put an nft that loads nothing.  The tests point it elsewhere.
_NFT_CANDIDATES=(/usr/sbin/nft /sbin/nft)

# _net_filter_rules DNS
#   Print the nftables ruleset for a sandbox whose DNS server is DNS.
_net_filter_rules() {
    cat << EOF
table inet bwrap_filter {
    chain output {
        type filter hook output priority filter; policy drop;
        oif "lo" accept
        ct state established,related accept
        icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } accept
        ip daddr $1 meta l4proto { tcp, udp } th dport 53 accept
        tcp dport { ${_NET_FILTER_TCP} } accept
        udp dport { ${_NET_FILTER_UDP} } accept
        meta l4proto tcp reject with icmpx admin-prohibited
    }
}
EOF
}

# _net_filter_setup DNS
#   With the filter on, find nft (exit 3 without a trusted one, outside
#   --dry-run), set _NET_FILTER_RULES and, with pasta, add the relay's nft
#   entry first.  Like resolve_bwrap_bin, nft must resolve to a file owned by
#   root and not writable by group or others.
_NET_FILTER_RULES=""
_net_filter_setup() {
    local _cand _real _st _why="not found (${_NFT_CANDIDATES[*]}; package nftables)"
    _NET_FILTER_RULES=""
    _NFT_BIN=""
    [[ "${NET_FILTER}" -eq 1 ]] || return 0
    for _cand in "${_NFT_CANDIDATES[@]}"; do
        [[ -e "${_cand}" ]] || continue
        _real="$(/usr/bin/readlink -f -- "${_cand}")"
        _st="$(/usr/bin/stat -c '%u %a' -- "${_real}" 2> /dev/null || true)"
        if [[ -f "${_real}" && -x "${_real}" && "${_st% *}" == 0 ]] && (((8#${_st#* } & 8#022) == 0)); then
            _NFT_BIN="${_real}"
            break
        fi
        _why="${_real} must be an executable owned by root and not writable by group or others"
    done
    if [[ -z "${_NFT_BIN}" ]]; then
        if [[ "${DRY_RUN}" -eq 0 ]]; then
            echo "Error: ${0##*/}: the outbound port filter needs nft: ${_why}; --net-allow-all starts without it." >&2
            exit 3
        fi
        _NFT_BIN=nft
    fi
    _NET_FILTER_RULES="$(_net_filter_rules "$1")"
    if [[ "${_NET_BACKEND}" == pasta ]]; then
        _BWRAP_FD_RELAY=(2 nft "${_NFT_BIN}" ${_BWRAP_FD_RELAY[@]+"${_BWRAP_FD_RELAY[@]}"})
    fi
}

# _net_filter_summary
#   Print what the filter lets out, or "all" with --net-allow-all.
_net_filter_summary() {
    if [[ "${NET_FILTER}" -eq 1 ]]; then
        printf 'DNS, TCP %s, UDP %s' "${_NET_FILTER_TCP}" "${_NET_FILTER_UDP}"
    else
        printf 'all (--net-allow-all)'
    fi
}

# _net_forward_options
#   Print the forward options given (--publish, --publish-addr, --host-port,
#   as a space-separated list), nothing when none.
_net_forward_options() {
    local -a _opts=()
    [[ ${#NET_PUBLISH[@]} -eq 0 ]] || _opts+=(--publish)
    [[ -z "${NET_PUBLISH_ADDR}" ]] || _opts+=(--publish-addr)
    [[ ${#NET_HOST_PORTS[@]} -eq 0 ]] || _opts+=(--host-port)
    printf '%s' "${_opts[*]}"
}

# detect_net_capabilities
#   Choose the network for the sandbox and set _NET_BACKEND: none with
#   --share-net (the forwarding options are then an error, exit 1); otherwise
#   the first usable backend.  With none usable, stop (exit 3): the sandbox
#   never shares the host network unless --share-net asks for it.
detect_net_capabilities() {
    local _fwd _want="${NET_BACKEND_FORCE}" _pasta_reason _slirp_reason
    _NET_PRIVATE=0
    _NET_BACKEND=none
    _NET_SHARED_REASON=""
    _NET_PASTA_REFUSED_LNET=0
    _fwd="$(_net_forward_options)"
    if [[ "${NET_SHARE}" -eq 1 ]]; then
        if [[ -n "${_fwd}" ]]; then
            echo "Error: --share-net cannot be combined with the forwarding options (${_fwd}): they need the private network namespace." >&2
            exit 1
        fi
        if [[ -n "${_want}" ]]; then
            echo "Error: --share-net cannot be combined with --net-backend." >&2
            exit 1
        fi
        _NET_SHARED_REASON="--share-net was given"
        return 0
    fi

    _pasta_reason="not tried (--net-backend ${_want})"
    if [[ -z "${_want}" || "${_want}" == pasta ]]; then
        if _net_try_pasta; then
            _NET_BACKEND=pasta
            _NET_PRIVATE=1
            return 0
        fi
        _pasta_reason="${_NET_TRY_REASON}"
        _PASTA_BIN=""
        PASTA_ARGS=()
    fi

    _slirp_reason="not tried (--net-backend ${_want})"
    if [[ -z "${_want}" || "${_want}" == slirp4netns ]]; then
        if [[ ${#NET_HOST_PORTS[@]} -gt 0 ]]; then
            _slirp_reason="does not support --host-port (pasta only)"
        elif _net_try_slirp; then
            _NET_BACKEND=slirp4netns
            _NET_PRIVATE=1
            return 0
        else
            _slirp_reason="${_NET_TRY_REASON}"
        fi
    fi

    printf 'Error: %s: no private network namespace is available, and the sandbox does not share\n' "${0##*/}" >&2
    printf '       the host network unless asked to.\n' >&2
    printf '         pasta:       %s\n' "${_pasta_reason}" >&2
    printf '         slirp4netns: %s\n' "${_slirp_reason}" >&2
    if [[ "${_NET_PASTA_REFUSED_LNET}" -eq 1 ]]; then
        printf '       This host has Lustre networking loaded, and a pasta without --ns-ifname can take\n' >&2
        printf '       the host'\''s Lustre network down.  Update passt, install a working slirp4netns,\n' >&2
        printf '       or run the sandbox on a host without Lustre.\n' >&2
    else
        printf '       Install passt (RHEL 9 and later) or slirp4netns (RHEL 8), or run with --share-net\n' >&2
        printf '       to share the host network (services on the host loopback are then reachable).\n' >&2
    fi
    exit 3
}

# _net_try_pasta
#   Return 0 when pasta can be used (set _PASTA_BIN and PASTA_ARGS), else 1
#   with the reason in _NET_TRY_REASON.  Under --dry-run an installed pasta is
#   assumed to work.
_NET_TRY_REASON=""
_net_try_pasta() {
    local _out _rc
    _NET_TRY_REASON=""
    _PASTA_BIN="$(command -v pasta 2> /dev/null || true)"
    if [[ -z "${_PASTA_BIN}" || ! -x "${_PASTA_BIN}" ]]; then
        _NET_TRY_REASON="not found on PATH (package passt)"
        return 1
    fi
    # --no-pidns (2026-09) is not in RHEL 9 / EPEL builds; without it pasta
    # adds a PID namespace, inside which bwrap nests its own.
    if _out="$(timeout --signal=TERM --kill-after=2s 5s "${_PASTA_BIN}" --help 2>&1)"; then
        [[ "${_out}" != *--no-pidns* ]] || _PASTA_HAS_NO_PIDNS=1
        [[ "${_out}" != *--ns-ifname* ]] || _PASTA_HAS_NS_IFNAME=1
    else
        _rc=$?
        if [[ ${_rc} -eq 124 || ${_rc} -eq 137 ]]; then
            _NET_TRY_REASON="'pasta --help' timed out after 5 seconds"
            return 1
        fi
    fi
    # On a Lustre client the tap device needs a name of its own; this check
    # comes before the test run below, which creates the device too.
    if [[ "${_PASTA_HAS_NS_IFNAME}" -eq 0 ]] && _net_host_has_lnet; then
        _NET_TRY_REASON="no --ns-ifname, so its tap device would take the host's interface name, which can take the Lustre network down (LNet is loaded)"
        _NET_PASTA_REFUSED_LNET=1
        return 1
    fi
    _net_baseline_args
    [[ "${DRY_RUN}" -eq 0 ]] || return 0
    if [[ ! -c /dev/net/tun ]]; then
        _NET_TRY_REASON="/dev/net/tun is missing on the host"
        return 1
    fi
    if _out="$(timeout --signal=TERM --kill-after=2s 10s \
        "${_PASTA_BIN}" "${PASTA_ARGS[@]}" -- /usr/bin/true 2>&1)"; then
        return 0
    else
        _rc=$?
        if [[ ${_rc} -eq 124 || ${_rc} -eq 137 ]]; then
            _NET_TRY_REASON="the test run timed out after 10 seconds"
        else
            _out="${_out%%$'\n'*}"
            _NET_TRY_REASON="a test run failed${_out:+: ${_out}} (are unprivileged user namespaces disabled?)"
        fi
        return 1
    fi
}

# ── Per-user runtime directory ───────────────────────────────────
# The launcher keeps its network files (slirp4netns pipes and API socket, the
# claims of publish addresses, the network log pipe) in one directory per
# user, outside every sandbox:
#
#   $XDG_RUNTIME_DIR/bwrap-net/   (else /tmp/bwrap-net-UID)    0700
#   ├── session.XXXXXXXX/          one per launch (mktemp -d)
#   └── ...
#
# Each launch works in its own session directory, so concurrent launches of
# one user do not meet there.  Only the launcher (outside the sandbox) uses
# the directory, and it is in _BWRAP_BLOCKED_LIST, so no sandbox can mount it
# (by working directory, --ro-path or --rw-path) and reach another sandbox's
# files.  TMPDIR is never used: its parent may be writable by other users, who
# could then swap the directory during the launch.

_NET_RUNTIME_BASE=""
_NET_SESSION_DIR=""

# _net_runtime_candidates
#   Print the base directory candidates, best first, one per line:
#   $XDG_RUNTIME_DIR/bwrap-net (when XDG_RUNTIME_DIR is set) and
#   /tmp/bwrap-net-UID.  Used by _net_runtime_base and the blocked list.
_net_runtime_candidates() {
    [[ -z "${XDG_RUNTIME_DIR:-}" ]] || printf '%s/bwrap-net\n' "${XDG_RUNTIME_DIR%/}"
    printf '/tmp/bwrap-net-%s\n' "$(id -u)"
}

# _net_dir_is_trusted_parent DIR
#   True when no other user can rename or replace entries of DIR: a real
#   directory (not a symlink) owned by this user or root, and either not
#   writable by group or others, or sticky (as /tmp is).
_net_dir_is_trusted_parent() {
    local _d="$1" _st _owner _mode
    [[ -d "${_d}" && ! -L "${_d}" ]] || return 1
    _st="$(stat -c '%u %a' -- "${_d}" 2> /dev/null)" || return 1
    _owner="${_st% *}"
    _mode=$((8#${_st#* }))
    [[ "${_owner}" == "$(id -u)" || "${_owner}" == 0 ]] || return 1
    ((!(_mode & 8#022) || (_mode & 8#1000)))
}

# _net_runtime_base
#   Set _NET_RUNTIME_BASE to this user's runtime directory, creating it
#   (mode 0700).  The first candidate whose parent is trusted is used, and
#   it must then be a real directory owned by this user with mode 0700.
#   Exit 3 when there is none.
_net_runtime_base() {
    [[ -z "${_NET_RUNTIME_BASE}" ]] || return 0
    local _c _st _why=""
    while IFS= read -r _c; do
        if ! _net_dir_is_trusted_parent "${_c%/*}"; then
            _why+="${_why:+; }${_c%/*} is not a private or sticky directory of this user or root"
            continue
        fi
        mkdir -m 0700 -- "${_c}" 2> /dev/null || true
        _st="$(stat -c '%u %a' -- "${_c}" 2> /dev/null || true)"
        if [[ -d "${_c}" && ! -L "${_c}" && "${_st}" == "$(id -u) 700" ]]; then
            _NET_RUNTIME_BASE="${_c}"
            return 0
        fi
        _why+="${_why:+; }${_c} exists but is not a directory of this user with mode 0700"
    done < <(_net_runtime_candidates)
    echo "Error: no private runtime directory for the network setup: ${_why}." >&2
    exit 3
}

# _net_session_dir
#   Set _NET_SESSION_DIR to a new private directory for this launch.
_net_session_dir() {
    [[ -z "${_NET_SESSION_DIR}" ]] || return 0
    _net_runtime_base
    if ! _NET_SESSION_DIR="$(mktemp -d "${_NET_RUNTIME_BASE}/session.XXXXXXXX")"; then
        echo "Error: cannot create a session directory in ${_NET_RUNTIME_BASE}." >&2
        exit 3
    fi
}

# ── Network log (system journal / syslog) ───────────────────────
# Every launch records its network session in the host's system log, and
# with pasta every connection too.  It is always on: there is no option to
# turn it off.  When no logging tool works, the launch warns and continues
# without the log.
#
#   tag (SYSLOG_IDENTIFIER)  bwrap-net
#   start record             event=start session=ID launcher=... backend=...
#   each pasta line          session=ID user=NAME <pasta debug line>
#   end record               event=end session=ID ...
#
# `journalctl -t bwrap-net` shows them; `journalctl -t bwrap-net -g ID` one
# session.  BWRAP_SESSION in the sandbox is the same ID.  The tool is
# systemd-cat when the journal's stream socket exists, else logger (util-
# linux; /dev/log, so journald or rsyslog).  The launch writes the start
# record itself, synchronously, which also checks that the tool works.
#
# pasta at debug level never uses syslog: without --log-file it writes every
# line, timestamped, to its stderr (log.c vlogmsg).  So with pasta:
#
#   launcher ─┬─ condenser (bwrap_netlog.py condense, background, outside the
#             │    sandbox): reads the netlog FIFO, writes one record per
#             │    connection to the tool; once the launcher (pasta) has gone
#             │    writes the end record and removes the session directory.
#             │    Without Python: _net_log_supervisor, which copies pasta's
#             │    lines as they are.
#             └─ exec -c bash <env loader> pasta --debug ... 2>>FIFO
#                  -- relay (prints a marker, reopens its stderr) -- bwrap ...
#
#   - pasta's stderr is the FIFO, opened by the launcher write-only, append.
#     pasta is not given --log-file: it opens that read-write (to rotate it),
#     and on SELinux hosts (Fedora, RHEL) pasta runs as pasta_t, which passt's
#     policy lets only append to user_tmp_t FIFOs, so the open is denied and
#     pasta exits.  An inherited append-only descriptor is allowed; a read-
#     write one (2<>) would be silently replaced with /dev/null at the exec
#     into pasta_t, and so would any other read-write descriptor on the FIFO
#     left open across the exec: the launcher closes its hold before it.
#   - The reader opens the FIFO first (the launcher waits for its "ready"),
#     so the launcher's write-only open does not block, and the reader
#     ignores end-of-file: it stops only when the launcher process is gone,
#     after draining what is left.  pasta keeps descriptors 0-2 across its
#     own sandboxing (it closes from 3 up).
#   - It never blocks pasta: if the tool dies, or stays alive but stops
#     reading, it goes on reading and drops the lines (a queue bounded in
#     bytes and a writer thread; the tool is killed at the end if it still has not taken
#     what is queued).  That is the condenser, with Python.  The bash
#     supervisor below writes to the tool synchronously, so a tool that stops
#     reading stalls it, and with it pasta.
#   - pasta's startup lines would otherwise print on the terminal; the relay
#     prints a marker on the FIFO and then reopens the user's stderr by path
#     (a terminal or a file), or through a second FIFO that the supervisor
#     copies to it (a pipe).  If pasta exits before the marker (a failed
#     start), the reader prints its lines on the terminal, so its errors are
#     not lost.
# slirp4netns has no flow log, so with it the records are the start, the end
# and the DNS relay's lookups -- which are then the only account of what the
# sandbox reached for, and the reason the relay is not left to pasta.  The
# FIFO, the reader and the marker work as above, with the identity mapper
# (_NET_NS_IDENTITY) in pasta's place as the launcher's exec and as the
# writer of whatever is said before the marker.  With --share-net there is
# no namespace to relay in: only start and end are written and the
# supervisor just waits for the end.

_NET_LOG_TAG="bwrap-net"
# Condenser and DNS relay (lib/bwrap_netlog.py), and the relay's address in
# the sandbox's network namespace.
_NET_LOG_HELPER="${BASH_SOURCE[0]%/*}/bwrap_netlog.py"
_NET_LOG_PY=""
_NET_DNS_RELAY=0
_NET_DNS_RELAY_ADDR="127.53.0.1"
_NET_DNS_RELAY_PORT=53
# The DNS relay's sockets when they must be bound before the exec chain (see
# _NET_NS_IDENTITY).  Fixed numbers just below the slirp4netns launch
# descriptors; _bwrap_fd_* allocates below them.
_NET_FD_DNS_UDP=88
_NET_FD_DNS_TCP=89
# 1 when the log needs the FIFO, the supervisor and the condenser: pasta's
# flow log, the DNS relay, or both.
_NET_LOG_PIPE=0
_NET_LOG_TOOL=""
_NET_LOG_TOOLS=()
_NET_LOG_SESSION=""
_NET_LOG_USER=""
_NET_LOG_FLOWS=0
_NET_LOG_FIFO=""
_NET_LOG_ERR_FIFO=""
_NET_LOG_MARKER=""
_NET_LOG_PASTA_VERSION=""

# _net_log_detect
#   List the usable logging tools, best first (_NET_LOG_TOOLS: systemd-cat
#   when the journal's stream socket exists, logger when /dev/log does), set
#   _NET_LOG_TOOL to the first (empty when none), choose
#   the session id, and export BWRAP_SESSION.  Called by build_net_isolation.
_net_log_detect() {
    _NET_LOG_SESSION="$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
    _NET_LOG_USER="$(_net_log_user)"
    _NET_LOG_TOOLS=()
    # A real launch also tries each tool without logging anything:
    # systemd-cat connects to the journal before running `true`, and logger
    # opens /dev/log before reading its (empty) input.
    if command -v systemd-cat > /dev/null 2>&1 && [[ -S /run/systemd/journal/stdout ]] &&
        { [[ "${DRY_RUN}" -eq 1 ]] || systemd-cat -t "${_NET_LOG_TAG}" true > /dev/null 2>&1; }; then
        _NET_LOG_TOOLS+=(systemd-cat)
    fi
    if command -v logger > /dev/null 2>&1 && [[ -S /dev/log ]] &&
        { [[ "${DRY_RUN}" -eq 1 ]] || logger --socket-errors=on -t "${_NET_LOG_TAG}" < /dev/null > /dev/null 2>&1; }; then
        _NET_LOG_TOOLS+=(logger)
    fi
    _NET_LOG_TOOL="${_NET_LOG_TOOLS[0]:-}"
    _NET_LOG_FLOWS=0
    [[ -z "${_NET_LOG_TOOL}" || "${_NET_BACKEND}" != pasta ]] || _NET_LOG_FLOWS=1
    # With Python the flow log is condensed (one line per open and close)
    # and the DNS relay names the destinations; without it pasta's lines go
    # to the log as they are.  The relay runs inside the sandbox's network
    # namespace and forwards to whatever DNS the backend provides, so it is
    # not pasta-only: with slirp4netns, which has no flow log, the lookups
    # are the only record of what the sandbox reached for.
    _NET_LOG_PY=""
    _NET_DNS_RELAY=0
    if [[ -n "${_NET_LOG_TOOL}" && "${_NET_PRIVATE}" -eq 1 && -r "${_NET_LOG_HELPER}" ]]; then
        _NET_LOG_PY="$(_net_python)"
        [[ -z "${_NET_LOG_PY}" ]] || _NET_DNS_RELAY=1
    fi
    _NET_LOG_PIPE=0
    [[ "${_NET_LOG_FLOWS}" -eq 0 && "${_NET_DNS_RELAY}" -eq 0 ]] || _NET_LOG_PIPE=1
    SANDBOX_ENV+=("BWRAP_SESSION=${_NET_LOG_SESSION}")
}

# _net_log_cmd
#   Fill the array _NET_LOG_CMD with the command that writes its standard
#   input to the system log, one record per line.
_NET_LOG_CMD=()
_net_log_cmd() {
    case "${_NET_LOG_TOOL}" in
        systemd-cat) _NET_LOG_CMD=(systemd-cat -t "${_NET_LOG_TAG}" -p info) ;;
        logger) _NET_LOG_CMD=(logger --socket-errors=on -t "${_NET_LOG_TAG}" -p user.info --id="$$") ;;
        *) _NET_LOG_CMD=() ;;
    esac
}

# _net_log_user
#   Print the name of the account that runs this launcher, for the user= field
#   of every record.  It is the account of the process (id -un), not $USER,
#   which the caller can set to anything; characters that would split or
#   forge a logfmt field are replaced.
_net_log_user() {
    local _n LC_ALL=C
    _n="$(bwrap_account_name)"
    printf '%s\n' "${_n//[^A-Za-z0-9._@-]/_}"
}

# _net_log_record EVENT
#   Print the session record for EVENT (start or end).
_net_log_record() {
    local _r _i _hp=""
    _r="event=$1 session=${_NET_LOG_SESSION} launcher=${0##*/} user=${_NET_LOG_USER} uid=$(id -u)"
    _r+=" pid=$$ backend=${_NET_BACKEND}"
    if [[ "$1" == start ]]; then
        if [[ "${_NET_LOG_FLOWS}" -eq 1 ]]; then
            _r+=" flows=logged"
        else
            _r+=" flows=unavailable"
        fi
        if [[ "${_NET_DNS_RELAY}" -eq 1 ]]; then
            _r+=" dns=logged"
        else
            _r+=" dns=unavailable"
        fi
        [[ -z "${_NET_LOG_PASTA_VERSION}" ]] || _r+=" pasta=${_NET_LOG_PASTA_VERSION}"
        if [[ "${_NET_PRIVATE}" -eq 1 && "${NET_FILTER}" -eq 1 ]]; then
            _r+=" filter=tcp:${_NET_FILTER_TCP//, /,}/udp:${_NET_FILTER_UDP//, /,}"
        elif [[ "${_NET_PRIVATE}" -eq 1 ]]; then
            _r+=" filter=off"
        fi
        [[ -z "${_NET_PUBLISH_ADDR_EFFECTIVE}" ]] || _r+=" publish=${_NET_PUBLISH_ADDR_EFFECTIVE}:$(_net_join ${NET_PUBLISH[@]+"${NET_PUBLISH[@]}"})"
        for _i in ${NET_HOST_PORTS[@]+"${NET_HOST_PORTS[@]}"}; do _hp+="${_hp:+,}${_i}"; done
        [[ -z "${_hp}" ]] || _r+=" host_ports=${_hp}"
        _r+=" dir=${PWD}"
    fi
    printf '%s\n' "${_r}"
}

# _net_log_start
#   Called by launch_sandbox just before it execs: write the start record
#   (which checks the tool; without one, warn and log nothing), then with
#   pasta add --debug and the stderr hand-over, and start the reader (the
#   condenser, or without Python the supervisor), waiting until it has the
#   FIFO open.
_net_log_start() {
    local _err _launcher="${0##*/}" _t _ready _rfd
    local -a _relay_orig=()
    _NET_LOG_TOOL=""
    if [[ "${_NET_BACKEND}" == pasta ]]; then
        _NET_LOG_PASTA_VERSION="$("${_PASTA_BIN}" --version 2> /dev/null | awk 'NR == 1 { print $2 }' || true)"
    fi
    for _t in ${_NET_LOG_TOOLS[@]+"${_NET_LOG_TOOLS[@]}"}; do
        _NET_LOG_TOOL="${_t}"
        _net_log_cmd
        if _net_log_record start | "${_NET_LOG_CMD[@]}" > /dev/null 2>&1; then
            break
        fi
        _NET_LOG_TOOL=""
    done
    if [[ -z "${_NET_LOG_TOOL}" ]]; then
        _NET_DNS_RELAY=0
        printf 'Warning: %s: neither systemd-cat (journal) nor logger (/dev/log) can write to the system log;\n' "${_launcher}" >&2
        printf '         this network session is not logged.\n' >&2
        _NET_LOG_TOOL=""
        _NET_LOG_FLOWS=0
        _NET_LOG_PY=""
        return 0
    fi
    if [[ -t 2 ]]; then
        printf '%s: network log: %s, tag %s, session %s\n' "${_launcher}" \
            "$([[ "${_NET_LOG_TOOL}" == systemd-cat ]] && echo journal || echo syslog)" \
            "${_NET_LOG_TAG}" "${_NET_LOG_SESSION}" >&2
    fi

    if [[ "${_NET_LOG_PIPE}" -eq 1 ]]; then
        _net_session_dir
        _NET_LOG_FIFO="${_NET_SESSION_DIR}/netlog"
        mkfifo -m 0600 "${_NET_LOG_FIFO}"
        _NET_LOG_MARKER="bwrap-net relay started ${_NET_LOG_SESSION}"
        if [[ "${_NET_LOG_FLOWS}" -eq 1 ]]; then
            local _i
            for _i in "${!PASTA_ARGS[@]}"; do
                [[ "${PASTA_ARGS[${_i}]}" != --quiet ]] || unset 'PASTA_ARGS[_i]'
            done
            PASTA_ARGS=("${PASTA_ARGS[@]}" --debug)
        fi
        # The relay restores the user's stderr: by path when it is a terminal
        # or a file, else through a FIFO the reader copies.
        _err="$(readlink "/proc/$$/fd/2" 2> /dev/null || true)"
        if [[ "${_err}" != /* || "${_err}" == *" (deleted)" ]] ||
            { [[ ! -c "${_err}" && ! -f "${_err}" ]]; }; then
            _NET_LOG_ERR_FIFO="${_NET_SESSION_DIR}/stderr"
            mkfifo -m 0600 "${_NET_LOG_ERR_FIFO}"
            _err="${_NET_LOG_ERR_FIFO}"
        fi
        # Kept so that a reader that fails to start can undo the hand-over.
        _relay_orig=(${_BWRAP_FD_RELAY[@]+"${_BWRAP_FD_RELAY[@]}"})
        local -a _pre=(2 note "${_NET_LOG_MARKER}")
        if [[ "${_NET_DNS_RELAY}" -eq 1 ]]; then
            # The DNS relay, started by the descriptor relay in the sandbox's
            # network namespace (outside bwrap), logs on the same FIFO and
            # forwards to the backend's own DNS address.  Under pasta it
            # binds port 53 itself; under slirp4netns the exec chain has no
            # capabilities, so it takes the sockets _NET_NS_IDENTITY bound.
            local _udp=- _tcp=-
            if [[ "${_NET_BACKEND}" == slirp4netns ]]; then
                _udp="${_NET_FD_DNS_UDP}"
                _tcp="${_NET_FD_DNS_TCP}"
            fi
            _pre+=(2 spawn "${_NET_LOG_PY}" "${_NET_LOG_HELPER}" "${_NET_DNS_RELAY_ADDR}" "${_NET_DNS_EFFECTIVE}" "${_udp}" "${_tcp}")
        fi
        _BWRAP_FD_RELAY=("${_pre[@]}" 2 append "${_err}" ${_BWRAP_FD_RELAY[@]+"${_BWRAP_FD_RELAY[@]}"})
    fi

    if [[ "${_NET_LOG_PIPE}" -eq 1 && -n "${_NET_LOG_PY}" ]]; then
        # The condenser reads the FIFO: pasta's flows, the DNS relay's
        # lookups, or both.  It says "ready" on descriptor 3 once it has it
        # open, so that nothing written to it is lost; its stderr is the
        # user's, for what the backend said if the start fails.
        local -a _cond=("${_NET_LOG_PY}" -I -S "${_NET_LOG_HELPER}" condense
            --session "${_NET_LOG_SESSION}" --user "${_NET_LOG_USER}" --dns-forward "${_NET_DNS_FORWARD_ADDR}"
            --fifo "${_NET_LOG_FIFO}" --parent "$$" --marker "${_NET_LOG_MARKER}"
            --end-record "$(_net_log_record end)" --session-dir "${_NET_SESSION_DIR}"
            --backend "${_NET_BACKEND}")
        [[ -z "${_NET_LOG_ERR_FIFO}" ]] || _cond+=(--stderr-fifo "${_NET_LOG_ERR_FIFO}")
        exec {_rfd}< <(
                       _net_hold_close_fds
                                            exec setsid "${_cond[@]}" -- "${_NET_LOG_CMD[@]}" 3>&1 > /dev/null < /dev/null
        )
        IFS= read -r -t 10 _ready <&"${_rfd}" || _ready=""
        exec {_rfd}<&-
        if [[ "${_ready}" != ready ]]; then
            printf 'Warning: %s: the network log condenser did not start; connections and\n' "${_launcher}" >&2
            printf '         lookups are not logged for this session.\n' >&2
            # Keep the backend's stderr off a FIFO no one reads, and take
            # back the relay's hand-over: with no FIFO its marker, and the
            # DNS relay's lines, would land on the user's terminal.
            _NET_LOG_FIFO=""
            _NET_LOG_FLOWS=0
            _NET_DNS_RELAY=0
            _NET_LOG_PIPE=0
            _BWRAP_FD_RELAY=(${_relay_orig[@]+"${_relay_orig[@]}"})
            # No reader is left to remove the session directory, and its
            # FIFOs would make it look owned (see _net_slirp_start): remove
            # it now; slirp4netns makes a fresh one if it needs one.
            rm -rf -- "${_NET_SESSION_DIR}"
            _NET_SESSION_DIR=""
            _NET_LOG_ERR_FIFO=""
        fi
        return 0
    fi
    _net_log_supervisor &
}

# _net_log_supervisor
#   The background half of the network log without Python (see "Network
#   log"): copies pasta's lines as they are, prefixed with the session and the
#   user, or
#   without pasta just waits for the end.  Runs in a subshell; $$ is still
#   the launcher, which is pasta (or bwrap) by then.
_net_log_supervisor() {
    local _sink _prefix _fifo _line="" _part="" _rc _started=0 _dead=0 _bridge="" _i
    local -a _early=()
    set +e
    # Signals meant for the session (Ctrl-C, a hangup, `kill` of its process
    # group) must not cost the end record: the supervisor ends by itself once
    # the launcher has gone.
    trap '' INT QUIT TSTP HUP TERM PIPE
    exec < /dev/null > /dev/null
    _net_hold_close_fds
    exec {_sink}> >(exec setsid "${_NET_LOG_CMD[@]}" > /dev/null 2>&1)
    _prefix="session=${_NET_LOG_SESSION} user=${_NET_LOG_USER} "

    if [[ "${_NET_LOG_PIPE}" -eq 1 ]]; then
        # Read-write, so end-of-file is never seen before pasta writes.  This
        # descriptor is the supervisor's alone; the launcher's own hold on
        # the FIFO is closed before it execs pasta (see launch_sandbox).
        # Without Python there is no DNS relay, so here the FIFO only ever
        # carries pasta's flows.
        exec {_fifo}<> "${_NET_LOG_FIFO}"
        if [[ -n "${_NET_LOG_ERR_FIFO}" ]]; then
            cat < "${_NET_LOG_ERR_FIFO}" >&2 &
            _bridge=$!
        fi
        while :; do
            # Poll faster until the sandbox has started, so a failed pasta
            # start is reported promptly.
            IFS= read -r -t "$([[ "${_started}" -eq 1 ]] && echo 1 || echo 0.1)" _line <&"${_fifo}"
            _rc=$?
            if ((_rc > 128)); then
                # Timeout; a partial line stays in _line.
                _part+="${_line}"
                _net_launcher_alive || break
                continue
            fi
            _line="${_part}${_line}"
            _part=""
            if [[ "${_started}" -eq 0 ]]; then
                if [[ "${_line}" == "${_NET_LOG_MARKER}" ]]; then
                    _started=1
                    _early=()
                    continue
                fi
                [[ ${#_early[@]} -ge 200 ]] || _early+=("${_line}")
            fi
            if [[ "${_dead}" -eq 0 ]] &&
                ! printf '%s%s\n' "${_prefix}" "${_line}" 1>&"${_sink}" 2> /dev/null; then
                _dead=1
            fi
        done
        # pasta has exited: drain what it left in the pipe.
        while IFS= read -r -t 0.2 _line <&"${_fifo}"; do
            [[ "${_dead}" -eq 1 ]] ||
                printf '%s%s\n' "${_prefix}" "${_part}${_line}" 1>&"${_sink}" 2> /dev/null || _dead=1
            _part=""
        done
        exec {_fifo}<&-
        if [[ "${_started}" -eq 0 ]]; then
            # The namespace stopped before starting the sandbox: show what it
            # said (pasta's own messages, or the descriptor relay's).
            for _line in ${_early[@]+"${_early[@]}"}; do
                printf '%s: %s: %s\n' "${0##*/}" "${_NET_BACKEND}" "${_line}" >&2
            done
        fi
        if [[ -n "${_bridge}" ]]; then
            for ((_i = 0; _i < 50; _i++)); do
                kill -0 "${_bridge}" 2> /dev/null || break
                sleep 0.1
            done
            kill "${_bridge}" 2> /dev/null
        fi
    else
        while _net_launcher_alive; do
            sleep 1
        done
    fi
    if [[ "${_dead}" -eq 0 ]]; then
        _net_log_record end 1>&"${_sink}" 2> /dev/null
    fi
    exec {_sink}>&-
    [[ -z "${_NET_SESSION_DIR}" ]] || rm -rf "${_NET_SESSION_DIR}"
    exit 0
}

# _net_log_context_text
#   Set _NET_LOG_CTX to the context file's paragraph about the network log,
#   empty when no logging tool is available.
_NET_LOG_CTX=""
_net_log_context_text() {
    _NET_LOG_CTX=""
    [[ -n "${_NET_LOG_TOOL}" ]] || return 0
    _NET_LOG_CTX="The host records this network session in its system log (tag \`${_NET_LOG_TAG}\`, session \`${_NET_LOG_SESSION}\`, also in \`BWRAP_SESSION\`)"
    if [[ "${_NET_LOG_FLOWS}" -eq 1 ]]; then
        _NET_LOG_CTX+=", with every connection pasta makes for it"
        [[ "${_NET_DNS_RELAY}" -ne 1 ]] || _NET_LOG_CTX+=" and every name it looks up"
    elif [[ "${_NET_DNS_RELAY}" -eq 1 ]]; then
        _NET_LOG_CTX+=", with every name it looks up (${_NET_BACKEND} has no flow log, so connections are not recorded)"
    fi
    _NET_LOG_CTX+=". The sandbox cannot read or change that log."$'\n\n'
}

# _net_log_print_dry_run
#   Describe the network log as comments for --dry-run.
_net_log_print_dry_run() {
    _net_log_cmd
    printf '\n# Network log: '
    if [[ -z "${_NET_LOG_TOOL}" ]]; then
        printf 'neither systemd-cat (journal) nor logger (/dev/log) is available;\n'
        printf '# a real launch warns and logs nothing.\n'
        return 0
    fi
    printf 'the launcher writes the start record (session %s) with\n#   %s\n' \
        "${_NET_LOG_SESSION}" "${_NET_LOG_CMD[*]}"
    if [[ "${_NET_LOG_FLOWS}" -eq 1 ]]; then
        printf '# and pasta gets --debug (not --quiet) with its stderr on <session dir>/netlog,\n'
        printf '# a FIFO; the relay first reopens your stderr.  The end record is written when\n'
        printf '# pasta exits.\n'
    elif [[ "${_NET_LOG_PIPE}" -eq 1 ]]; then
        printf '# and the launcher'"'"'s stderr goes to <session dir>/netlog, a FIFO, until the\n'
        printf '# relay reopens yours (%s has no flow log: the FIFO carries the DNS relay'"'"'s\n' "${_NET_BACKEND}"
        printf '# lines).  The end record is written when the sandbox exits.\n'
    else
        printf '# and a supervisor writes the end record when the sandbox exits (no flow log\n'
        printf '# with %s).\n' "${_NET_BACKEND}"
    fi
    if [[ "${_NET_LOG_PIPE}" -eq 1 && -n "${_NET_LOG_PY}" ]]; then
        printf '# The FIFO is read, and the lines condensed (one per connection opened and\n'
        printf '# closed, one per lookup), by\n'
        printf '#   %s -I %s condense --fifo <session dir>/netlog ...\n' "${_NET_LOG_PY}" "${_NET_LOG_HELPER}"
    elif [[ "${_NET_LOG_FLOWS}" -eq 1 ]]; then
        printf '# A supervisor copies each line to the log as it is.\n'
    fi
    if [[ "${_NET_DNS_RELAY}" -eq 1 ]]; then
        printf '# The descriptor relay starts the DNS relay on %s:%s in the namespace:\n' \
            "${_NET_DNS_RELAY_ADDR}" "${_NET_DNS_RELAY_PORT}"
        if [[ "${_NET_BACKEND}" == slirp4netns ]]; then
            printf '#   %s -I %s dns %s %s <relay pid> %s %s\n' "${_NET_LOG_PY}" "${_NET_LOG_HELPER}" \
                "${_NET_DNS_RELAY_ADDR}" "${_NET_DNS_EFFECTIVE}" "${_NET_FD_DNS_UDP}" "${_NET_FD_DNS_TCP}"
            printf '# on the sockets descriptors %s and %s already hold: the namespace maps your own\n' \
                "${_NET_FD_DNS_UDP}" "${_NET_FD_DNS_TCP}"
            printf '# uid, so nothing after the exec can bind port %s and they are bound before it.\n' "${_NET_DNS_RELAY_PORT}"
        else
            printf '#   %s -I %s dns %s %s <relay pid> - -\n' "${_NET_LOG_PY}" "${_NET_LOG_HELPER}" \
                "${_NET_DNS_RELAY_ADDR}" "${_NET_DNS_EFFECTIVE}"
        fi
    fi
}

# ── slirp4netns backend ──────────────────────────────────────────
# Used when pasta is not usable (RHEL 8 has slirp4netns but no passt).
# slirp4netns cannot start the command itself; it attaches to an existing
# network namespace.  The launch therefore has two steps, while the launcher
# still execs in the foreground (so the tty, job control, exit status and
# --die-with-parent are unchanged):
#
#   launcher ─┬─ helper (background subshell, _net_slirp_helper)
#             │    waits until the launcher's pid ($$) is in its new network
#             │    namespace, starts `setsid slirp4netns ... $$ tap0`, waits
#             │    for it to be ready, adds the --publish forwards through its
#             │    API socket, then releases the sandbox (--block-fd) and exits
#             └─ exec -c bash <env loader> python -I -c <_NET_NS_IDENTITY>
#                  [--dns 127.53.0.1 53 88 89] --
#                  bash <fd relay> -- bwrap --unshare-user --uid U --gid G
#                  --info-fd 90 --block-fd 91 --sync-fd 92 ... -- tool
#
# With the network log's DNS relay the mapper also raises loopback and binds
# the relay's sockets on descriptors 88 and 89 before it execs, because after
# the exec nothing holds the capability to bind port 53 (see
# _NET_NS_IDENTITY); the descriptor relay then starts the relay on them.
#
# On a failure the helper kills the still-blocked sandbox (its pid comes
# from --info-fd) and then bwrap: bwrap's --die-with-parent refers to the
# user's shell, so killing bwrap alone would leave the sandbox, which the
# closed --block-fd would then release.
#
# The namespaces come from the launcher itself (_NET_NS_IDENTITY), not from
# bwrap's --unshare-net: bwrap mounting /dev (devpts) puts the sandbox in a
# second user namespace nested in the one that owns the network namespace,
# and slirp4netns, which joins the target process's user namespace, would
# then have no rights over the network.  Unsharing in the launcher leaves its
# own process holding a single-level user namespace that owns the network
# namespace.  The real uid and gid are mapped to themselves there, so bwrap's
# --unshare-user --uid/--gid are the ids the sandbox already has.
#
# The tool does not start before the network is ready.  slirp4netns runs in
# its own session (Ctrl-C does not reach it) with a scrubbed environment, and
# its --exit-fd is the read end of bwrap's --sync-fd pipe, so it exits with
# the sandbox.  Settings:
#   --disable-host-loopback  mandatory: otherwise the gateway (.2) reaches the
#                            host's 127.0.0.1 on every port.
#   built-in DNS (.3)        forwarded to the host's first nameserver, port 53
#                            only (libslirp >= 4.3.0, checked), so a loopback
#                            resolver such as systemd-resolved keeps working.
#   --cidr                   192.168.254.0/24 (BNL uses 10/8, slirp's default
#                            range); sandbox .100, gateway .2, DNS .3.
#   --enable-seccomp         as podman does, when /etc/resolv.conf resolves
#                            inside /etc or /run (the condition this launcher
#                            set for --enable-sandbox and --enable-seccomp
#                            together, kept as it was).
#   --enable-sandbox         only when the namespace maps uid 0, which this
#                            launcher's does not; see _NET_NS_ROOT_MAPPED.
# --publish works through the API socket (add_hostfwd, IPv4 TCP, one port per
# request); --host-port has no slirp4netns equivalent.

_SLIRP_BIN=""
_SLIRP_ARGS=()
_NET_SLIRP_NET="192.168.254"
_NET_SLIRP_CIDR="${_NET_SLIRP_NET}.0/24"
_NET_SLIRP_DNS="${_NET_SLIRP_NET}.3"
# "HOSTADDR,HOSTPORT,SANDBOXPORT" for each published port; at most
# _NET_SLIRP_MAX_FWDS (one API request each).
_NET_SLIRP_FWDS=()
_NET_SLIRP_MAX_FWDS=64
_NET_SLIRP_DIR=""
_NET_PY_BIN=""
# Descriptors of the two-step launch.  bwrap gets 90-92; the helper keeps
# 93-99.  The descriptor relay's numbers stay below 90.
_NET_FD_INFO_W=90
_NET_FD_BLOCK_R=91
_NET_FD_SYNC_W=92
_NET_FD_INFO_R=93
_NET_FD_BLOCK_W=94
_NET_FD_SYNC_R=95
_NET_FD_READY_W=96
_NET_FD_READY_R=97
_NET_FD_LOG_W=98
_NET_FD_LOG_R=99

# The API client: one add_hostfwd request per argument "ADDR,HOSTPORT,PORT".
_NET_SLIRP_API_CLIENT='
import json, socket, sys
path = sys.argv[1]
for spec in sys.argv[2:]:
    addr, hport, gport = spec.split(",")
    req = {"execute": "add_hostfwd", "arguments": {"proto": "tcp",
           "host_addr": addr, "host_port": int(hport), "guest_port": int(gport)}}
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(path)
    s.sendall(json.dumps(req).encode())
    s.shutdown(socket.SHUT_WR)
    data = b""
    while True:
        chunk = s.recv(4096)
        if not chunk:
            break
        data += chunk
    s.close()
    try:
        reply = json.loads(data.decode() or "{}")
    except ValueError:
        reply = {"error": data.decode(errors="replace")}
    if "return" not in reply:
        sys.exit("%s:%s -> sandbox port %s: %s" % (addr, hport, gport, reply.get("error", reply)))
'

# Whether the namespace the launcher builds maps uid and gid 0.  It does not:
# it maps the real uid and gid to themselves (_NET_NS_IDENTITY).  Without
# privilege a process may write a single line to uid_map, mapping its own
# effective uid (user_namespaces(7)), so the map holds uid 0 or the real uid,
# not both.  Seen on RHEL 8.10 (bubblewrap 0.4.0, slirp4netns 1.2.3):
#
#   map 0 only          bwrap --unshare-user --uid <real uid> stops with
#                       "unable to drop root uid: Invalid argument" (0.4.0's
#                       drop_privs() calls setuid() when geteuid() == 0, and
#                       the real uid is not mapped: EINVAL)
#   map the real id     bwrap starts and the sandbox runs as the real uid;
#                       slirp4netns --enable-sandbox stops at setegid(0)
#                       ("parent failed"), so it is not passed
#
# --enable-sandbox is what slirp4netns describes as "create a new mount
# namespace (and drop all caps except CAP_NET_BIND_SERVICE if running as the
# root)".  --enable-seccomp is a separate option (slirp4netns.c applies the two
# independently) and is still passed; launches with it work under this map.
_NET_NS_ROOT_MAPPED=0

# The identity mapper, which replaces `unshare --user --map-root-user --net`:
# unshare a user and a network namespace, map the real uid and gid to
# themselves, then exec the rest of the argument list.  Writing a single-line
# map of one's own id needs no helper (no newuidmap, no /etc/subuid).  The
# unshare on these hosts documents --map-root-user and no option that maps
# one's own uid (its man page), so the launcher does this itself.
#
# It does not fork, so the launcher keeps its pid: $$ is what the helper waits
# for and what slirp4netns is pointed at.  slirp4netns joins this namespace
# and configures tap0 in it (seen: "sent tapfd=5 for tap0" after --configure).
#
# Both ids must be read before the unshare; afterwards the process is the
# overflow id (65534) and a map naming that id is refused with EPERM.
#
# With "--dns ADDR PORT UDPFD TCPFD" it also brings the namespace's loopback
# up and binds the DNS relay's sockets, leaving them at UDPFD and TCPFD for
# the relay that the descriptor relay spawns later.  That work has to happen
# HERE, in this process, between the unshare and the exec:
#
#   - after the unshare this process has a full capability set in the
#     namespace, including CAP_NET_ADMIN (loopback up) and
#     CAP_NET_BIND_SERVICE (port 53);
#   - after an execve the set was empty under this map (CapEff 0, bind to
#     port 53 refused), while under a map of uid 0 it was kept.  pasta writes
#     a map of uid 0 ("0 <uid> 1", pasta_start_ns), and there the relay binds
#     for itself.
#
# A new network namespace starts with lo down.  slirp4netns brings lo up too
# (configure_network), but only once it has started, after this exec.
#
# With "--nft NFT" it loads the outbound filter (see "Outbound filter") from
# _BWRAP_NET_FILTER, for the same reason here: the nft child gets
# CAP_NET_ADMIN as an ambient capability (inheritable, then raised), which
# this process keeps out of its own exec.
_NET_NS_IDENTITY='
import ctypes, fcntl, os, socket, struct, sys
CLONE_NEWUSER, CLONE_NEWNET = 0x10000000, 0x40000000
SIOCSIFFLAGS, IFF_UP, IFF_RUNNING = 0x8914, 0x1, 0x40
CAP_NET_ADMIN, PR_CAP_AMBIENT, PR_CAP_AMBIENT_RAISE = 12, 47, 2
argv = sys.argv[1:]
dns = nft = None
if argv[:1] == ["--dns"]:
    dns, argv = (argv[1], int(argv[2]), int(argv[3]), int(argv[4])), argv[5:]
if argv[:1] == ["--nft"]:
    nft, argv = argv[1], argv[2:]
rules = os.environ.pop("_BWRAP_NET_FILTER", "")
cmd = argv[1:] if argv[:1] == ["--"] else argv
uid, gid = os.getuid(), os.getgid()
libc = ctypes.CDLL(None, use_errno=True)
if libc.unshare(CLONE_NEWUSER | CLONE_NEWNET) != 0:
    sys.exit("netns: unshare failed: %s" % os.strerror(ctypes.get_errno()))
try:
    with open("/proc/self/setgroups", "w") as f:
        f.write("deny")
    with open("/proc/self/uid_map", "w") as f:
        f.write("%d %d 1" % (uid, uid))
    with open("/proc/self/gid_map", "w") as f:
        f.write("%d %d 1" % (gid, gid))
except OSError as e:
    sys.exit("netns: writing the id maps failed: %s" % e)
if dns is not None:
    addr, port, udp_fd, tcp_fd = dns
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as c:
            fcntl.ioctl(c, SIOCSIFFLAGS, struct.pack("16sh22x", b"lo", IFF_UP | IFF_RUNNING))
        udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        udp.bind((addr, port))
        tcp = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        tcp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        tcp.bind((addr, port))
        tcp.listen(16)
        os.dup2(udp.fileno(), udp_fd)  # dup2 inherits across the exec
        os.dup2(tcp.fileno(), tcp_fd)
    except OSError as e:
        sys.exit("netns: DNS relay sockets (%s:%d) failed: %s" % (addr, port, e))
if nft is not None:
    r, w = os.pipe()
    pid = os.fork()
    if pid == 0:
        try:
            os.close(w)
            os.dup2(r, 0)
            hdr = struct.pack("Ii", 0x20080522, 0)
            caps = ctypes.create_string_buffer(24)
            if libc.capget(hdr, caps) != 0:
                raise OSError(ctypes.get_errno(), "capget")
            c = list(struct.unpack("6I", caps.raw))
            c[2] |= 1 << CAP_NET_ADMIN
            if libc.capset(hdr, struct.pack("6I", *c)) != 0:
                raise OSError(ctypes.get_errno(), "capset")
            if libc.prctl(PR_CAP_AMBIENT, PR_CAP_AMBIENT_RAISE, CAP_NET_ADMIN, 0, 0) != 0:
                raise OSError(ctypes.get_errno(), "ambient capability")
            os.execv(nft, [nft, "-f", "-"])
        except OSError as e:
            sys.stderr.write("netns: running %s failed: %s\n" % (nft, e))
        os._exit(127)
    os.close(r)
    try:
        with os.fdopen(w, "w") as f:
            f.write(rules)
    except OSError:
        pass  # nft stopped reading; its exit status says why
    _, status = os.waitpid(pid, 0)
    if status != 0:
        sys.exit("netns: the outbound filter could not be loaded (%s); --net-allow-all starts without it" % nft)
os.execvp(cmd[0], cmd)
'

# _net_python
#   Print the Python used by the network helpers (RHEL 8's platform-python,
#   else python3), nothing when there is none.  They need the standard
#   library of Python 3.6 or later only.
_net_python() {
    local _p
    for _p in /usr/libexec/platform-python "$(command -v python3 2> /dev/null || true)"; do
        if [[ -n "${_p}" && -x "${_p}" ]]; then
            printf '%s' "${_p}"
            return 0
        fi
    done
}

# _net_try_slirp
#   Return 0 when slirp4netns can be used (set _SLIRP_BIN, _SLIRP_ARGS and
#   _NET_PY_BIN), else 1 with the reason in _NET_TRY_REASON.
#   There is no test run (it would need a second sandbox); a failure at
#   launch stops the sandbox before the tool starts (see _net_slirp_helper).
_net_try_slirp() {
    local _out _sver="" _lver="" _resolv _n
    _NET_TRY_REASON=""
    _SLIRP_BIN="$(command -v slirp4netns 2> /dev/null || true)"
    if [[ -z "${_SLIRP_BIN}" || ! -x "${_SLIRP_BIN}" ]]; then
        _NET_TRY_REASON="not found on PATH (package slirp4netns)"
        return 1
    fi
    # Python creates the namespaces (_NET_NS_IDENTITY) and, for --publish,
    # drives the API socket.  Needed for every launch, not only --publish.
    _NET_PY_BIN="$(_net_python)"
    if [[ -z "${_NET_PY_BIN}" ]]; then
        _NET_TRY_REASON="needs python3 (or /usr/libexec/platform-python) to create the namespaces"
        return 1
    fi
    if ! _out="$("${_SLIRP_BIN}" --version 2>&1)"; then
        _NET_TRY_REASON="'slirp4netns --version' failed"
        return 1
    fi
    [[ ! "${_out}" =~ slirp4netns\ version\ ([0-9][0-9.]*) ]] || _sver="${BASH_REMATCH[1]}"
    [[ ! "${_out}" =~ libslirp:\ ([0-9][0-9.]*) ]] || _lver="${BASH_REMATCH[1]}"
    if [[ -z "${_sver}" ]] || ! _version_ge "${_sver}" 0.4.0; then
        _NET_TRY_REASON="version ${_sver:-unknown} is too old (0.4.0 or later is needed)"
        return 1
    fi
    # Before libslirp 4.3.0 the DNS address forwarded every port to the host's
    # resolver address, which is often on loopback.
    if [[ -z "${_lver}" ]] || ! _version_ge "${_lver}" 4.3.0; then
        _NET_TRY_REASON="libslirp ${_lver:-version unknown} is too old (4.3.0 or later is needed)"
        return 1
    fi
    if [[ "${DRY_RUN}" -eq 0 ]]; then
        if [[ ! -c /dev/net/tun ]]; then
            _NET_TRY_REASON="/dev/net/tun is missing on the host"
            return 1
        fi
        _n="$(cat /proc/sys/user/max_user_namespaces 2> /dev/null || echo 1)"
        if [[ "${_n}" == 0 ]]; then
            _NET_TRY_REASON="unprivileged user namespaces are disabled (user.max_user_namespaces = 0)"
            return 1
        fi
    fi
    _SLIRP_ARGS=(
        --configure
        --mtu=65520
        --disable-host-loopback
        --cidr="${_NET_SLIRP_CIDR}"
    )
    _resolv="$(readlink -f /etc/resolv.conf 2> /dev/null || true)"
    if [[ "${_resolv}" == /etc/* || "${_resolv}" == /run/* ]]; then
        _SLIRP_ARGS+=(--enable-seccomp)
        # --enable-sandbox only with a namespace that maps uid 0; see
        # _NET_NS_ROOT_MAPPED.  --enable-seccomp has no such requirement
        # (slirp4netns.c: create_sandbox and enable_seccomp are independent).
        [[ "${_NET_NS_ROOT_MAPPED}" -ne 1 ]] || _SLIRP_ARGS+=(--enable-sandbox)
    fi
    return 0
}

# _net_slirp_publish_fwds
#   Fill _NET_SLIRP_FWDS from NET_PUBLISH and the publish address, one entry
#   per port.  Exit 1 above _NET_SLIRP_MAX_FWDS ports.
_net_slirp_publish_fwds() {
    local _spec _h _g _hlo _hhi _glo _p
    _NET_SLIRP_FWDS=()
    for _spec in ${NET_PUBLISH[@]+"${NET_PUBLISH[@]}"}; do
        _h="${_spec%%:*}"
        _g="${_spec#*:}"
        _hlo="${_h%-*}"
        _hhi="${_h#*-}"
        _glo="${_g%-*}"
        for ((_p = _hlo; _p <= _hhi; _p++)); do
            if [[ ${#_NET_SLIRP_FWDS[@]} -ge ${_NET_SLIRP_MAX_FWDS} ]]; then
                echo "Error: --publish: at most ${_NET_SLIRP_MAX_FWDS} ports can be published with slirp4netns." >&2
                exit 1
            fi
            _NET_SLIRP_FWDS+=("${_NET_PUBLISH_ADDR_EFFECTIVE},${_p},$((_glo + _p - _hlo))")
        done
    done
}

# _net_slirp_start
#   Called by launch_sandbox just before it execs bwrap: create the pipes
#   (FIFOs in a private session directory, removed once open), start the
#   helper in the background and close the helper's descriptors in the
#   launcher.
_net_slirp_start() {
    local _f
    _net_session_dir
    if [[ -n "${_NET_LOG_FIFO}" ]]; then
        # The network log owns the session directory (its FIFOs are there,
        # and its reader removes the directory when the session ends), so
        # the pipes get a directory of their own: the rmdir below and the
        # helper's rm -rf must not take the log's FIFOs with them.
        _NET_SLIRP_DIR="${_NET_SESSION_DIR}/slirp"
        mkdir -m 0700 -- "${_NET_SLIRP_DIR}"
    else
        _NET_SLIRP_DIR="${_NET_SESSION_DIR}"
    fi
    for _f in info block sync ready; do
        mkfifo -m 0600 "${_NET_SLIRP_DIR}/${_f}"
    done
    # Each FIFO is opened read-write first, so the read-only open after it
    # does not block.
    exec 90<> "${_NET_SLIRP_DIR}/info"
    exec 93< "${_NET_SLIRP_DIR}/info"
    exec 94<> "${_NET_SLIRP_DIR}/block"
    exec 91< "${_NET_SLIRP_DIR}/block"
    exec 92<> "${_NET_SLIRP_DIR}/sync"
    exec 95< "${_NET_SLIRP_DIR}/sync"
    exec 96<> "${_NET_SLIRP_DIR}/ready"
    exec 97< "${_NET_SLIRP_DIR}/ready"
    # noclobber: the log is a new file, never an existing one.
    set -o noclobber
    exec 98> "${_NET_SLIRP_DIR}/log"
    set +o noclobber
    exec 99< "${_NET_SLIRP_DIR}/log"
    rm -f "${_NET_SLIRP_DIR}/info" "${_NET_SLIRP_DIR}/block" "${_NET_SLIRP_DIR}/sync" \
        "${_NET_SLIRP_DIR}/ready" "${_NET_SLIRP_DIR}/log"
    if [[ ${#_NET_SLIRP_FWDS[@]} -eq 0 ]]; then
        rmdir "${_NET_SLIRP_DIR}"
    fi

    _net_slirp_helper &
    exec 93<&- 94>&- 95<&- 96>&- 97<&- 98>&- 99<&-
}

# _net_slirp_helper
#   The background half of the two-step launch (see "slirp4netns backend").
#   Runs in a subshell; $$ is still the launcher, which is bwrap by then.
#   _ENV_BIN is launch_sandbox's local (bash scoping is dynamic).
_net_slirp_helper() {
    local _own _ns="" _map="" _pid="$$" _r="" _rc _out _i
    local -a _api=()
    set +e
    exec 90>&- 91<&- 92>&-
    _net_hold_close_fds
    trap '' INT QUIT TSTP

    # Wait (up to 10 s) until the launcher process has run unshare: a network
    # namespace of its own, with the uid map written.
    _own="$(readlink /proc/self/ns/net)"
    for ((_i = 0; _i < 500; _i++)); do
        _net_launcher_alive || _net_slirp_quit
        _ns="$(readlink "/proc/${_pid}/ns/net" 2> /dev/null)"
        _map="$(cat "/proc/${_pid}/uid_map" 2> /dev/null)"
        [[ -z "${_ns}" || "${_ns}" == "${_own}" || -z "${_map}" ]] || break
        sleep 0.02
    done
    if [[ -z "${_ns}" || "${_ns}" == "${_own}" || -z "${_map}" ]]; then
        _net_slirp_fail "the sandbox did not get its network namespace"
    fi

    [[ ${#_NET_SLIRP_FWDS[@]} -eq 0 ]] || _api=(--api-socket="${_NET_SLIRP_DIR}/api.sock")
    _net_slirp_run "${_pid}" ${_api[@]+"${_api[@]}"} > /dev/null 2>&98 93<&- 94>&- 97<&- 99<&- &
    exec 95<&- 96>&- 98>&-

    # Wait (up to 30 s) for slirp4netns; stop waiting if the launcher is gone.
    for ((_i = 0; _i < 30; _i++)); do
        IFS= read -r -t 1 -n 1 _r <&97
        _rc=$?
        ((_rc > 128)) || break
        _net_launcher_alive || _net_slirp_quit
    done
    if [[ "${_r}" != 1 ]]; then
        _net_slirp_fail "slirp4netns did not become ready"
    fi
    if [[ ${#_NET_SLIRP_FWDS[@]} -gt 0 ]]; then
        if ! _out="$("${_NET_PY_BIN}" -I -c "${_NET_SLIRP_API_CLIENT}" \
            "${_NET_SLIRP_DIR}/api.sock" "${_NET_SLIRP_FWDS[@]}" 2>&1)"; then
            _net_slirp_fail "publishing a port failed: ${_out##*$'\n'}"
        fi
        rm -rf "${_NET_SLIRP_DIR}"
    fi
    printf 1 >&94
    exit 0
}

# _net_slirp_run PID [--api-socket=PATH]
#   Exec slirp4netns for the network namespace of PID, in its own session,
#   with a scrubbed environment and default signal handling.  Run by
#   _net_slirp_helper in the background.
_net_slirp_run() {
    local _pid="$1"
    shift
    trap - INT QUIT TSTP
    exec setsid "${_ENV_BIN}" -i PATH=/usr/bin:/bin \
        "${_SLIRP_BIN}" "${_SLIRP_ARGS[@]}" \
        --ready-fd=96 --exit-fd=95 "$@" "${_pid}" tap0
}

# _net_ppid PID
#   Print the parent pid of PID (from /proc/PID/stat; empty when PID is gone).
_net_ppid() {
    local _st _f
    IFS= read -r _st 2> /dev/null < "/proc/$1/stat" || return 0
    # Fields after the command name, which may contain spaces: state ppid ...
    read -r -a _f <<< "${_st##*) }"
    printf '%s' "${_f[1]}"
}

# _net_launcher_alive
#   True while the calling helper's parent is still the launcher process
#   ($$; it keeps that pid through exec).  While it is our parent the pid
#   cannot have been reused, so it is safe to signal.  Once it has gone, we
#   are re-parented and this is false.
_net_launcher_alive() {
    # BASHPID is read here: inside $(...) it would be the substitution's pid.
    local _me="${BASHPID}"
    [[ "$(_net_ppid "${_me}")" == "$$" ]]
}

# Descriptors the launcher must keep open for the life of the sandbox, which
# the `exec` into pasta would otherwise lose: pasta closes every inherited
# descriptor from 3 up.  The database guard's session lock (bwopencode2) is one:
# a lock lasts only as long as some process holds its descriptor, and without a
# private network the descriptor simply travels through `exec` to bwrap and
# OpenCode.  (The slirp4netns identity mapper does not close it, but the
# descriptor relay can reopen its number for a data file.)
NET_HOLD_FDS=()
_NET_HOLD_SLEEP=""
_NET_HOLD_WAIT_FD=""

# net_hold_fd FD...
#   Register descriptors for _net_hold_start.  Call before launch_sandbox.
net_hold_fd() {
    local _n
    for _n in "$@"; do
        [[ "${_n}" =~ ^[0-9]+$ && "${_n}" -gt 2 ]] || continue
        NET_HOLD_FDS+=("${_n}")
    done
}

# _net_hold_close_fds
#   Close the registered descriptors in the calling process.  The helpers that
#   launch_sandbox forks before the holder (the network log's reader or
#   supervisor and its log tool, the slirp4netns helper) call it first: they
#   have no use for the lock, and a copy kept by one of them (the supervisor,
#   blocked on a log tool that stopped reading) would hold the lock after the
#   sandbox has ended.
_net_hold_close_fds() {
    local _n
    for _n in ${NET_HOLD_FDS[@]+"${NET_HOLD_FDS[@]}"}; do
        eval "exec ${_n}>&-" 2> /dev/null || true
    done
}

# _net_hold_start
#   Just before the `exec`: start a background holder that keeps the registered
#   descriptors open until the launcher process (which is pasta, or the identity
#   mapper, after the exec) has gone, as the network log helper did by accident.
#   It does not depend on a log tool working.  Not used without a private
#   network: the descriptors then pass through `exec` themselves.
#
#   The holder runs on the host, outside the sandbox, for the whole session, so
#   it runs no external command: it waits with the shell's own `read -t` on a
#   private FIFO (opened here, then unlinked), where a `sleep` would be looked
#   up in a PATH the sandbox may be able to write to, load whatever LD_PRELOAD
#   names, and need a fork that can fail while the sandbox uses up the process
#   limit.  Only if the FIFO cannot be made does it fall back to the system's
#   own sleep, by full path.
_net_hold_start() {
    [[ "${#NET_HOLD_FDS[@]}" -gt 0 ]] || return 0
    [[ "${_NET_BACKEND}" == pasta || "${_NET_BACKEND}" == slirp4netns ]] || return 0
    local _dir=""
    _NET_HOLD_WAIT_FD=""
    _NET_HOLD_SLEEP=/usr/bin/sleep
    [[ -x "${_NET_HOLD_SLEEP}" ]] || _NET_HOLD_SLEEP=/bin/sleep
    [[ -x "${_NET_HOLD_SLEEP}" ]] || _NET_HOLD_SLEEP=""
    _net_runtime_base
    if _dir="$(mktemp -d "${_NET_RUNTIME_BASE}/hold.XXXXXXXX" 2> /dev/null)" &&
        mkfifo -m 0600 "${_dir}/wait" 2> /dev/null &&
        { exec {_NET_HOLD_WAIT_FD}<> "${_dir}/wait"; } 2> /dev/null; then
        :
    else
        _NET_HOLD_WAIT_FD=""
    fi
    [[ -z "${_dir}" ]] || rm -rf -- "${_dir}"
    if [[ -z "${_NET_HOLD_WAIT_FD}" && -z "${_NET_HOLD_SLEEP}" ]]; then
        printf 'Warning: %s: cannot wait without a FIFO or /usr/bin/sleep; the database lock is not held for this session.\n' "${0##*/}" >&2
        return 0
    fi
    _net_hold_run &
    # The launcher needs no copy: it goes into pasta, which would close it.
    [[ -z "${_NET_HOLD_WAIT_FD}" ]] || exec {_NET_HOLD_WAIT_FD}>&-
}

# _net_hold_run
#   The holder: runs in a subshell (it is started with `&`; $$ is still the
#   launcher).  It ignores the signals meant for the session, and closes every
#   descriptor it inherited except the registered ones and its wait FIFO, so
#   that it keeps nothing else alive (slirp4netns exits only when bwrap closes
#   the sync descriptor).  It ends when its parent is no longer the launcher,
#   which is read straight from /proc with builtins (no fork): anything but a
#   parent pid that is not the launcher's, an unreadable file for one, counts as
#   "still there", so a failure here can only keep the lock longer.
_net_hold_run() {
    local _f _n _keep _st _ppid _x _rc
    set +e
    trap '' INT QUIT TSTP HUP TERM PIPE
    exec < /dev/null > /dev/null 2>&1
    unset "${!LD_@}"
    for _f in /proc/self/fd/*; do
        _n="${_f##*/}"
        [[ "${_n}" =~ ^[0-9]+$ && "${_n}" -gt 2 ]] || continue
        [[ "${_n}" == "${_NET_HOLD_WAIT_FD}" ]] && continue
        for _keep in "${NET_HOLD_FDS[@]}"; do
            [[ "${_n}" == "${_keep}" ]] && continue 2
        done
        eval "exec ${_n}>&-" 2> /dev/null
    done
    while :; do
        _ppid=""
        if IFS= read -r _st < "/proc/${BASHPID}/stat"; then
            _st="${_st##*) }" # "STATE PPID ..." (the command name may hold spaces)
            _st="${_st#* }"
            _ppid="${_st%% *}"
        fi
        [[ -z "${_ppid}" || "${_ppid}" == "$$" ]] || break
        if [[ -n "${_NET_HOLD_WAIT_FD}" ]]; then
            # (No redirection here: bash keeps a descriptor open for it while the
            # read waits.  Standard error is /dev/null already.)
            read -r -t 1 -u "${_NET_HOLD_WAIT_FD}" _x
            _rc=$?
            # A timeout is the normal end of a wait.  Anything else (the FIFO is
            # not usable) means: wait another way, never spin.
            if ((_rc <= 128)); then
                _NET_HOLD_WAIT_FD=""
                [[ -n "${_NET_HOLD_SLEEP}" ]] || break
            fi
        else
            # A failed sleep (no fork, killed) only retries: ending would drop the lock.
            "${_NET_HOLD_SLEEP}" 1 || :
        fi
    done
    exit 0
}

# _net_slirp_quit
#   The launcher is gone (unshare or the relay failed and has said why):
#   clean up and exit without signalling anything.
_net_slirp_quit() {
    [[ -z "${_NET_SLIRP_DIR}" ]] || rm -rf "${_NET_SLIRP_DIR}"
    exit 0
}

# _net_slirp_fail MESSAGE
#   Report a failed network setup, kill the still-blocked sandbox (the tool
#   has not started; its pid is read from bwrap's --info-fd) and then the
#   launcher process ($$, by now bwrap), and exit the helper while it still
#   holds the --block-fd pipe.  slirp4netns, if started, exits with bwrap
#   (--exit-fd).  Only processes whose parent is checked are signalled: the
#   sandbox must be a child of the launcher, the launcher still ours;
#   otherwise (the launcher already gone) nothing is signalled.
_net_slirp_fail() {
    local _msg="$1" _info="" _line _child
    _net_launcher_alive || _net_slirp_quit
    printf '%s: network setup failed (slirp4netns): %s\n' "${0##*/}" "${_msg}" >&2
    tail -n 5 <&99 2> /dev/null | sed 's/^/    /' >&2
    printf '    The sandbox was stopped. Run with --share-net to start without network isolation.\n' >&2
    while IFS= read -r -t 5 _line <&93; do
        _info+="${_line}"
        [[ "${_line}" != *"}"* ]] || break
    done
    if [[ "${_info}" =~ \"child-pid\":\ *([0-9]+) ]]; then
        _child="${BASH_REMATCH[1]}"
        if [[ "$(_net_ppid "${_child}")" == "$$" ]]; then
            kill -KILL "${_child}" 2> /dev/null
        fi
    fi
    if _net_launcher_alive; then
        kill -KILL "$$" 2> /dev/null
    fi
    [[ -z "${_NET_SLIRP_DIR}" ]] || rm -rf "${_NET_SLIRP_DIR}"
    exit 1
}

# _net_slirp_print_dry_run
#   Describe the helper's part of the launch as comments for --dry-run.
_net_slirp_print_dry_run() {
    local _a _b _c _f
    printf '\n# Network (slirp4netns): before exec, the launcher starts a helper that waits\n'
    printf '# until the launcher pid is in the network namespace made by unshare, then runs\n'
    printf '#   setsid env -i PATH=/usr/bin:/bin %s' "${_SLIRP_BIN}"
    for _a in "${_SLIRP_ARGS[@]}"; do printf ' %s' "${_a}"; done
    printf ' --ready-fd=%s --exit-fd=%s' "${_NET_FD_READY_W}" "${_NET_FD_SYNC_R}"
    [[ ${#_NET_SLIRP_FWDS[@]} -eq 0 ]] || printf ' --api-socket=<private dir>/api.sock'
    printf ' <launcher pid> tap0\n'
    for _f in ${_NET_SLIRP_FWDS[@]+"${_NET_SLIRP_FWDS[@]}"}; do
        IFS=, read -r _a _b _c <<< "${_f}"
        printf '#   add_hostfwd tcp %s:%s -> sandbox port %s\n' "${_a}" "${_b}" "${_c}"
    done
    printf '# and writes to descriptor %s (bwrap --block-fd %s) to start the sandbox.\n' "${_NET_FD_BLOCK_W}" "${_NET_FD_BLOCK_R}"
    printf '# On a failure it kills the sandbox (pid from bwrap --info-fd %s) before it starts.\n' "${_NET_FD_INFO_W}"
    printf '# slirp4netns exits when bwrap closes descriptor %s (bwrap --sync-fd).\n' "${_NET_FD_SYNC_W}"
}

# _net_parse_range OPTION TEXT
#   Parse N or LOW-HIGH (ports 1024-65535) into _NET_LO and _NET_HI.  Exit 1
#   with a message naming OPTION otherwise.
_NET_LO=0
_NET_HI=0
_net_parse_range() {
    local _opt="$1" _t="$2"
    if [[ ! "${_t}" =~ ^([0-9]{1,5})(-([0-9]{1,5}))?$ ]]; then
        echo "Error: ${_opt}: '${_t}' is not a port or a LOW-HIGH port range." >&2
        exit 1
    fi
    _NET_LO=$((10#${BASH_REMATCH[1]}))
    _NET_HI="${_NET_LO}"
    [[ -z "${BASH_REMATCH[3]}" ]] || _NET_HI=$((10#${BASH_REMATCH[3]}))
    if [[ ${_NET_LO} -lt 1024 ]]; then
        echo "Error: ${_opt}: port ${_t} is below 1024 (those ports need privileges); use 1024-65535." >&2
        exit 1
    fi
    if [[ ${_NET_HI} -gt 65535 ]]; then
        echo "Error: ${_opt}: port ${_t} is above 65535." >&2
        exit 1
    fi
    if [[ ${_NET_HI} -lt ${_NET_LO} ]]; then
        echo "Error: ${_opt}: port range ${_t} is empty (LOW must not exceed HIGH)." >&2
        exit 1
    fi
}

# _net_check_port_spec OPTION SPEC
#   Validate PORTS[:SANDBOXPORTS].  Set _NET_SPEC to the normalised spec,
#   _NET_A_LO/_NET_A_HI to the first part and _NET_B_LO/_NET_B_HI to the
#   second (the same as the first when it is omitted).  Ranges on both sides
#   must have the same length.
_NET_SPEC=""
_net_check_port_spec() {
    local _opt="$1" _spec="$2" _a _b _na _nb
    if [[ "${_spec}" == *:*:* ]]; then
        echo "Error: ${_opt}: '${_spec}' has more than one ':' (expected PORT[:SANDBOXPORT])." >&2
        exit 1
    fi
    _a="${_spec%%:*}"
    _b="${_a}"
    [[ "${_spec}" != *:* ]] || _b="${_spec#*:}"
    _net_parse_range "${_opt}" "${_a}"
    _NET_A_LO=${_NET_LO}
    _NET_A_HI=${_NET_HI}
    _net_parse_range "${_opt}" "${_b}"
    _NET_B_LO=${_NET_LO}
    _NET_B_HI=${_NET_HI}
    if [[ $((_NET_A_HI - _NET_A_LO)) -ne $((_NET_B_HI - _NET_B_LO)) ]]; then
        echo "Error: ${_opt}: the ranges in '${_spec}' have different lengths." >&2
        exit 1
    fi
    _na="${_NET_A_LO}"
    [[ ${_NET_A_HI} -eq ${_NET_A_LO} ]] || _na+="-${_NET_A_HI}"
    _nb="${_NET_B_LO}"
    [[ ${_NET_B_HI} -eq ${_NET_B_LO} ]] || _nb+="-${_NET_B_HI}"
    _NET_SPEC="${_na}"
    [[ "${_na}" == "${_nb}" ]] || _NET_SPEC+=":${_nb}"
}

# _net_check_overlap OPTION WHAT LO HI LOS_ARRAY HIS_ARRAY
#   Exit 1 when LO-HI overlaps a range already accepted for OPTION.  WHAT
#   names the side checked ("host port", "sandbox port").
_net_check_overlap() {
    local _opt="$1" _what="$2" _lo="$3" _hi="$4" _i _r="$3"
    local -n _los="$5" _his="$6"
    [[ ${_hi} -eq ${_lo} ]] || _r+="-${_hi}"
    for _i in "${!_los[@]}"; do
        if [[ ${_lo} -le ${_his[${_i}]} && ${_hi} -ge ${_los[${_i}]} ]]; then
            echo "Error: ${_opt}: ${_what} ${_r} is given more than once." >&2
            exit 1
        fi
    done
}

# net_add_publish SPEC
#   --publish PORT[:SANDBOXPORT]: make sandbox port SANDBOXPORT (default PORT)
#   reachable on the host at the session's publish address, port PORT.
net_add_publish() {
    _net_check_port_spec --publish "$1"
    _net_check_overlap --publish "host port" "${_NET_A_LO}" "${_NET_A_HI}" _NET_PUB_LO _NET_PUB_HI
    _net_check_sandbox_ports "${_NET_B_LO}" "${_NET_B_HI}" _NET_HP_LO _NET_HP_HI
    _NET_PUB_LO+=("${_NET_A_LO}")
    _NET_PUB_HI+=("${_NET_A_HI}")
    _NET_PUBSBX_LO+=("${_NET_B_LO}")
    _NET_PUBSBX_HI+=("${_NET_B_HI}")
    NET_PUBLISH+=("${_NET_SPEC}")
}

# _net_check_sandbox_ports LO HI LOS HIS
#   Exit 1 when sandbox ports LO-HI overlap a range in the arrays LOS/HIS:
#   one sandbox port cannot both receive --publish and be held by pasta for
#   --host-port.
_net_check_sandbox_ports() {
    local _lo="$1" _hi="$2" _i _r="$1"
    local -n _los="$3" _his="$4"
    [[ ${_hi} -eq ${_lo} ]] || _r+="-${_hi}"
    for _i in "${!_los[@]}"; do
        if [[ ${_lo} -le ${_his[${_i}]} && ${_hi} -ge ${_los[${_i}]} ]]; then
            echo "Error: sandbox port ${_r} is used by both --publish and --host-port; give --host-port another sandbox port (PORT:SANDBOXPORT)." >&2
            exit 1
        fi
    done
}

# net_add_host_port SPEC
#   --host-port PORT[:SANDBOXPORT]: make the host's 127.0.0.1:PORT reachable in
#   the sandbox at 127.0.0.1:SANDBOXPORT (default PORT), where pasta then holds
#   the port.  Ports on the deny list (_NET_HOST_PORT_DENY) are refused.
net_add_host_port() {
    local _d _dlo _dhi
    _net_check_port_spec --host-port "$1"
    for _d in "${_NET_HOST_PORT_DENY[@]}"; do
        _dlo="${_d%-*}"
        _dhi="${_d#*-}"
        if [[ ${_NET_A_LO} -le ${_dhi} && ${_NET_A_HI} -ge ${_dlo} ]]; then
            echo "Error: --host-port: host port ${_d} is refused: the service there trusts every local client." >&2
            exit 1
        fi
    done
    _net_check_overlap --host-port "sandbox port" "${_NET_B_LO}" "${_NET_B_HI}" _NET_HP_LO _NET_HP_HI
    _net_check_sandbox_ports "${_NET_B_LO}" "${_NET_B_HI}" _NET_PUBSBX_LO _NET_PUBSBX_HI
    _NET_HP_LO+=("${_NET_B_LO}")
    _NET_HP_HI+=("${_NET_B_HI}")
    NET_HOST_PORTS+=("${_NET_SPEC}")
}

# _net_check_lo_addr OPTION ADDR
#   Exit 1 unless ADDR is a dotted-quad address in 127.0.0.0/8 (not the
#   network or broadcast address), written without leading zeros.
_net_check_lo_addr() {
    local _opt="$1" _addr="$2" _o='(0|[1-9][0-9]{0,2})' _i
    if [[ ! "${_addr}" =~ ^127\.${_o}\.${_o}\.${_o}$ ]]; then
        echo "Error: ${_opt}: '${_addr}' is not an IPv4 loopback address (127.x.y.z)." >&2
        exit 1
    fi
    for _i in 1 2 3; do
        if [[ ${BASH_REMATCH[${_i}]} -gt 255 ]]; then
            echo "Error: ${_opt}: '${_addr}' is not a valid address." >&2
            exit 1
        fi
    done
    if [[ "${_addr}" == 127.0.0.0 || "${_addr}" == 127.255.255.255 ]]; then
        echo "Error: ${_opt}: '${_addr}' cannot be used." >&2
        exit 1
    fi
}

# net_set_publish_addr ADDR
#   --publish-addr: use ADDR (in 127.0.0.0/8) on the host instead of the
#   derived per-user, per-session address, for example 127.0.0.1 for OAuth
#   redirect URIs that must name it.
net_set_publish_addr() {
    _net_check_lo_addr --publish-addr "$1"
    NET_PUBLISH_ADDR="$1"
}

# _net_listeners
#   Fill _NET_LISTEN ("ADDR PORT" lines) from the host's listening TCP sockets
#   (ss -Hltn).  Wildcard addresses (0.0.0.0, *, ::) are written as `*`, and
#   IPv4-mapped IPv6 addresses as plain IPv4.  Empty, with a warning, when ss
#   is missing: pasta's own bind then reports a busy port.
_NET_LISTEN=()
_net_listeners() {
    local _state _rq _sq _local _rest _addr _port
    _NET_LISTEN=()
    if ! command -v ss > /dev/null 2>&1; then
        echo "Warning: ss (iproute) not found: busy publish ports are not detected in advance." >&2
        return 0
    fi
    while read -r _state _rq _sq _local _rest; do
        [[ -n "${_local}" && "${_local}" == *:* ]] || continue
        _port="${_local##*:}"
        _addr="${_local%:*}"
        _addr="${_addr#[}"
        _addr="${_addr%]}"
        _addr="${_addr%%\%*}"
        _addr="${_addr#::ffff:}"
        case "${_addr}" in
            0.0.0.0 | '*' | ::) _addr='*' ;;
        esac
        _NET_LISTEN+=("${_addr} ${_port}")
    done < <(ss -Hltn 2> /dev/null || true)
}

# ── Publish claims ───────────────────────────────────────────────
# Choosing a publish address reads the listeners once (ss), and the backend
# binds the address only later, after the launcher has exec'd.  Two launches
# of one user at the same moment could therefore pick the same address and
# port.  So the choice is made under a lock, and each launch records what it
# chose in a claim file that later launches respect:
#
#   <runtime dir>/claims.lock          flock, held only while choosing
#   <runtime dir>/claims/ADDR.PID      pid=, start=, ports= (host ports)
#
# PID is the launcher's pid, which stays the pid of pasta (or of bwrap with
# slirp4netns) for the whole session; start= is its start time, so a reused
# pid does not keep a claim alive.  A claim whose process is gone is stale and
# is removed by the next launch.  Nothing is removed at exit (the launcher has
# exec'd).  Not covered: a program outside the launchers binding the address
# first; the backend then fails to bind and the launch stops.

_NET_CLAIMS_DIR=""
_NET_CLAIMS_LOCK_FD=""

# bwrap_proc_start_time PID
#   Print the start time of PID (field 22 of /proc/PID/stat, in clock ticks
#   since boot); empty when PID is gone.
bwrap_proc_start_time() {
    local _st _f
    IFS= read -r _st 2> /dev/null < "/proc/$1/stat" || return 0
    read -r -a _f <<< "${_st##*) }"
    printf '%s' "${_f[19]}"
}

# bwrap_proc_is PID START
#   True when PID runs and started at START (see bwrap_proc_start_time).
bwrap_proc_is() {
    [[ "$1" =~ ^[0-9]+$ && -n "$2" && "$(bwrap_proc_start_time "$1")" == "$2" ]]
}

# _net_claims_begin
#   Take the claims lock (waiting up to 10 s) and remove stale claims.
_net_claims_begin() {
    local _f _pid _start
    _net_runtime_base
    _NET_CLAIMS_DIR="${_NET_RUNTIME_BASE}/claims"
    [[ -d "${_NET_CLAIMS_DIR}" ]] || mkdir -m 0700 -- "${_NET_CLAIMS_DIR}"
    if command -v flock > /dev/null 2>&1; then
        exec {_NET_CLAIMS_LOCK_FD}>> "${_NET_RUNTIME_BASE}/claims.lock"
        if ! flock -w 10 "${_NET_CLAIMS_LOCK_FD}"; then
            echo "Error: --publish: another launch holds ${_NET_RUNTIME_BASE}/claims.lock." >&2
            exit 1
        fi
    else
        echo "Warning: flock (util-linux) not found: two launches at the same moment may pick the same publish address." >&2
    fi
    for _f in "${_NET_CLAIMS_DIR}"/*; do
        [[ -f "${_f}" ]] || continue
        _pid="$(sed -n 's/^pid=//p' "${_f}" 2> /dev/null)"
        _start="$(sed -n 's/^start=//p' "${_f}" 2> /dev/null)"
        bwrap_proc_is "${_pid}" "${_start}" || rm -f -- "${_f}"
    done
}

# _net_claimed_port ADDR
#   Set _NET_BUSY / _NET_BUSY_PID to the first published host port that a
#   live claim of another launch holds on ADDR (claims are pruned by
#   _net_claims_begin).  Does nothing outside _net_claims_begin/_end.
_net_claimed_port() {
    local _want="$1" _f _pid _ports _r _lo _hi _i
    [[ -n "${_NET_CLAIMS_DIR}" ]] || return 0
    for _f in "${_NET_CLAIMS_DIR}/${_want}".*; do
        [[ -f "${_f}" ]] || continue
        _pid="$(sed -n 's/^pid=//p' "${_f}" 2> /dev/null)"
        [[ "${_pid}" != "$$" ]] || continue
        _ports="$(sed -n 's/^ports=//p' "${_f}" 2> /dev/null)"
        for _r in ${_ports}; do
            _lo="${_r%-*}"
            _hi="${_r#*-}"
            for _i in "${!_NET_PUB_LO[@]}"; do
                if ((_lo <= _NET_PUB_HI[_i] && _hi >= _NET_PUB_LO[_i])); then
                    _NET_BUSY="$((_lo > _NET_PUB_LO[_i] ? _lo : _NET_PUB_LO[_i]))"
                    _NET_BUSY_PID="${_pid}"
                    return 0
                fi
            done
        done
    done
}

# net_publish_port_claimed ADDR PORT
#   True when a live claim of another launch holds host PORT on ADDR.  Read
#   without the lock (for an early choice, such as the --serve port); the
#   final check is made under the lock by _net_derive_publish_addr.
net_publish_port_claimed() {
    local _f _pid _start _ports _r
    _net_runtime_base
    for _f in "${_NET_RUNTIME_BASE}/claims/$1".*; do
        [[ -f "${_f}" ]] || continue
        _pid="$(sed -n 's/^pid=//p' "${_f}" 2> /dev/null)"
        _start="$(sed -n 's/^start=//p' "${_f}" 2> /dev/null)"
        if [[ "${_pid}" == "$$" ]] || ! bwrap_proc_is "${_pid}" "${_start}"; then
            continue
        fi
        _ports="$(sed -n 's/^ports=//p' "${_f}" 2> /dev/null)"
        for _r in ${_ports}; do
            ((${_r%-*} <= $2 && $2 <= ${_r#*-})) && return 0
        done
    done
    return 1
}

# _net_claims_write
#   Record this launch's claim on _NET_PUBLISH_ADDR_EFFECTIVE.
_net_claims_write() {
    local _i _ports=""
    for _i in "${!_NET_PUB_LO[@]}"; do
        _ports+="${_ports:+ }${_NET_PUB_LO[${_i}]}-${_NET_PUB_HI[${_i}]}"
    done
    printf 'pid=%s\nstart=%s\nports=%s\nlauncher=%s\ndir=%s\n' \
        "$$" "$(bwrap_proc_start_time "$$")" "${_ports}" "${0##*/}" "${PWD}" \
        > "${_NET_CLAIMS_DIR}/${_NET_PUBLISH_ADDR_EFFECTIVE}.$$"
}

# _net_claims_end
#   Release the claims lock.
_net_claims_end() {
    if [[ -n "${_NET_CLAIMS_LOCK_FD}" ]]; then
        exec {_NET_CLAIMS_LOCK_FD}>&-
        _NET_CLAIMS_LOCK_FD=""
    fi
    _NET_CLAIMS_DIR=""
}

# _net_busy_port ADDR
#   Set _NET_BUSY to the first published host port that a listener already
#   holds on ADDR (or on a wildcard address), or that a live claim of another
#   launch holds on ADDR; empty when none.  _NET_BUSY_WILD is 1 when that
#   listener is a wildcard one; _NET_BUSY_PID is the claiming launcher's pid
#   when it is a claim.
_NET_BUSY=""
_NET_BUSY_WILD=0
_NET_BUSY_PID=""
_net_busy_port() {
    local _want="$1" _l _a _p _i
    _NET_BUSY=""
    _NET_BUSY_WILD=0
    _NET_BUSY_PID=""
    _net_claimed_port "${_want}"
    [[ -z "${_NET_BUSY}" ]] || return 0
    for _l in ${_NET_LISTEN[@]+"${_NET_LISTEN[@]}"}; do
        _a="${_l% *}"
        _p="${_l##* }"
        [[ "${_a}" == "${_want}" || "${_a}" == '*' ]] || continue
        for _i in "${!_NET_PUB_LO[@]}"; do
            if [[ ${_p} -ge ${_NET_PUB_LO[${_i}]} && ${_p} -le ${_NET_PUB_HI[${_i}]} ]]; then
                _NET_BUSY="${_p}"
                [[ "${_a}" != '*' ]] || _NET_BUSY_WILD=1
                return 0
            fi
        done
    done
}

# net_publish_prefix
#   Print this user's publish prefix 127.H1.H2: H1.H2 from a hash of the uid
#   (H1 in 1-254, so 127.0.x.x, 127.0.0.53 and 127.0.1.1 are never used).
#   Session S of the user publishes on 127.H1.H2.S; S=1 is the usual one.
net_publish_prefix() {
    local _hex _v
    _hex="$(printf '%s' "$(id -u)" | sha256sum)"
    _v=$((16#${_hex:0:4}))
    printf '127.%s.%s' "$((1 + (_v >> 8) % 254))" "$((_v & 255))"
}

# _net_derive_publish_addr
#   Set _NET_PUBLISH_ADDR_EFFECTIVE for --publish.  Without --publish-addr the
#   address is 127.H1.H2.S (see net_publish_prefix), S the lowest session
#   index in 1-254 whose address has none of the requested ports in use.
#   With --publish-addr, that address must have them all free.  Exit 1 when
#   no address can be used.  --dry-run checks nothing and shows S=1.
_net_derive_publish_addr() {
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        _net_choose_publish_addr
        return 0
    fi
    _net_claims_begin
    _net_listeners
    _net_choose_publish_addr
    _net_claims_write
    _net_claims_end
}

# _net_choose_publish_addr
#   The choice for _net_derive_publish_addr, against the listeners and (on a
#   real run) the claims of the user's other launches.
_net_choose_publish_addr() {
    local _prefix _s _cand
    if [[ -n "${NET_PUBLISH_ADDR}" ]]; then
        _NET_PUBLISH_ADDR_EFFECTIVE="${NET_PUBLISH_ADDR}"
        [[ "${DRY_RUN}" -eq 0 ]] || return 0
        _net_busy_port "${NET_PUBLISH_ADDR}"
        if [[ -n "${_NET_BUSY_PID}" ]]; then
            echo "Error: --publish: port ${_NET_BUSY} on ${NET_PUBLISH_ADDR} is claimed by another of your sandboxes (launcher pid ${_NET_BUSY_PID})." >&2
        elif [[ -n "${_NET_BUSY}" ]]; then
            echo "Error: --publish: port ${_NET_BUSY} is already in use on ${NET_PUBLISH_ADDR} (see: ss -ltnp)." >&2
        fi
        if [[ -n "${_NET_BUSY}" ]]; then
            if [[ -n "${NET_PUBLISH_ADDR_FIXED_BY}" ]]; then
                echo "       ${NET_PUBLISH_ADDR_FIXED_BY} always publishes on ${NET_PUBLISH_ADDR}; choose other --publish ports, or run again." >&2
            fi
            exit 1
        fi
        return 0
    fi

    _prefix="$(net_publish_prefix)"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        _NET_PUBLISH_ADDR_EFFECTIVE="${_prefix}.1"
        echo "${0##*/}: dry-run: session index 1 shown for the publish address; a real run takes the first free one." >&2
        return 0
    fi
    for ((_s = 1; _s <= 254; _s++)); do
        _cand="${_prefix}.${_s}"
        _net_busy_port "${_cand}"
        if [[ -z "${_NET_BUSY}" ]]; then
            _NET_PUBLISH_ADDR_EFFECTIVE="${_cand}"
            return 0
        fi
        if [[ "${_NET_BUSY_WILD}" -eq 1 ]]; then
            echo "Error: --publish: port ${_NET_BUSY} is already in use on all host addresses (see: ss -ltnp); choose another port." >&2
            exit 1
        fi
    done
    echo "Error: --publish: all 254 publish addresses ${_prefix}.1-254 have a requested port in use." >&2
    echo "       This usually means leftover sandbox (pasta) processes; see: ss -ltnp 'src ${_prefix}.0/24'" >&2
    exit 1
}

# _net_join SPEC...
#   Print the specs joined with commas.
_net_join() {
    local IFS=,
    printf '%s' "$*"
}

# build_net_isolation
#   Finish PASTA_ARGS from the --publish / --host-port options,
#   add the bwrap namespace options pasta needs, generate /etc/resolv.conf and
#   /etc/hosts, and export BWRAP_NET_*.  On the host network (see
#   detect_net_capabilities) only mount the host's resolv.conf and hosts and
#   set BWRAP_NET_BACKEND=none.  Call after
#   detect_net_capabilities and build_etc_mounts, and before
#   build_sandbox_context (the context file describes the forwards).
build_net_isolation() {
    local _spec _host _sbx _i _hosts _resolv
    _NET_CONFIGURED=1
    _NET_PUBLISH_DESC=()
    _NET_HOST_DESC=()
    _NET_PUBLISH_ADDR_EFFECTIVE=""
    _net_log_detect

    # Host network (--share-net): the previous behaviour.
    if [[ "${_NET_PRIVATE}" -ne 1 ]]; then
        BWRAP_ARGS+=(
            --ro-bind-try /etc/resolv.conf /etc/resolv.conf
            --ro-bind-try /etc/hosts /etc/hosts
        )
        SANDBOX_ENV+=(
            "BWRAP_NET_BACKEND=none"
            "BWRAP_NET_PUBLISH="
            "BWRAP_NET_PUBLISH_ADDR="
            "BWRAP_NET_HOST_PORTS="
        )
        return 0
    fi
    local _dns="${_NET_DNS_FORWARD_ADDR}"
    if [[ "${_NET_BACKEND}" == pasta ]]; then
        [[ ${#PASTA_ARGS[@]} -gt 0 ]] || _net_baseline_args
        # pasta maps the caller to uid 0 in its user namespace: run the
        # sandbox as the real user in a nested one, and undo pasta's hostname
        # change.
        BWRAP_ARGS+=(
            --unshare-user
            --uid "$(id -u)"
            --gid "$(id -g)"
            --unshare-uts
            --hostname "$(uname -n)"
        )
    else
        # _NET_NS_IDENTITY creates the namespaces (mapping the real ids to
        # themselves) and slirp4netns attaches to them; the launch
        # descriptors are opened by _net_slirp_start.
        _dns="${_NET_SLIRP_DNS}"
        BWRAP_ARGS+=(
            --unshare-user
            --uid "$(id -u)"
            --gid "$(id -g)"
            --info-fd "${_NET_FD_INFO_W}"
            --block-fd "${_NET_FD_BLOCK_R}"
            --sync-fd "${_NET_FD_SYNC_W}"
        )
    fi

    if [[ -n "${NET_PUBLISH_ADDR}" && ${#NET_PUBLISH[@]} -eq 0 ]]; then
        echo "Warning: --publish-addr has no effect without --publish." >&2
    fi
    if [[ ${#NET_PUBLISH[@]} -gt 0 ]]; then
        _net_derive_publish_addr
        if [[ "${_NET_BACKEND}" == pasta ]]; then
            for _i in "${!PASTA_ARGS[@]}"; do
                if [[ "${PASTA_ARGS[${_i}]}" == -t ]]; then
                    PASTA_ARGS[_i + 1]="${_NET_PUBLISH_ADDR_EFFECTIVE}/$(_net_join "${NET_PUBLISH[@]}")"
                fi
            done
        else
            _net_slirp_publish_fwds
        fi
        for _spec in "${NET_PUBLISH[@]}"; do
            _host="${_spec%%:*}"
            _sbx="${_spec#*:}"
            if [[ "${_host}" == *-* ]]; then
                _NET_PUBLISH_DESC+=("${_NET_PUBLISH_ADDR_EFFECTIVE}:${_host}|${_sbx}")
            else
                _NET_PUBLISH_DESC+=("http://${_NET_PUBLISH_ADDR_EFFECTIVE}:${_host}/|${_sbx}")
            fi
        done
    fi

    if [[ ${#NET_HOST_PORTS[@]} -gt 0 ]]; then
        # pasta's -T takes NAMESPACE_PORT:HOST_PORT, the reverse of ours, and
        # no listening address: it always listens on the namespace's
        # loopback (127.0.0.1 and ::1).
        local -a _tspec=()
        for _spec in "${NET_HOST_PORTS[@]}"; do
            _host="${_spec%%:*}"
            _sbx="${_spec#*:}"
            if [[ "${_host}" == "${_sbx}" ]]; then
                _tspec+=("${_host}")
            else
                _tspec+=("${_sbx}:${_host}")
            fi
            _NET_HOST_DESC+=("127.0.0.1:${_host}|127.0.0.1:${_sbx}")
        done
        for _i in "${!PASTA_ARGS[@]}"; do
            if [[ "${PASTA_ARGS[${_i}]}" == -T ]]; then
                PASTA_ARGS[_i + 1]="$(_net_join "${_tspec[@]}")"
            fi
        done
    fi

    # DNS: pasta forwards queries for _NET_DNS_FORWARD_ADDR, slirp4netns for
    # _NET_SLIRP_DNS, to the host's first nameserver.  Only IPv4.
    if [[ -r /etc/resolv.conf ]] &&
        ! grep -Eq '^[[:space:]]*nameserver[[:space:]]+[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' /etc/resolv.conf; then
        echo "Warning: /etc/resolv.conf has no IPv4 nameserver: name resolution will not work in the sandbox." >&2
    fi
    _NET_DNS_EFFECTIVE="${_dns}"
    _net_filter_setup "${_dns}"
    _resolv="nameserver ${_dns}"$'\n'"options edns0"
    if [[ "${_NET_DNS_RELAY}" -eq 1 ]]; then
        # The DNS relay first (logged); the backend's address second, which a
        # resolver uses at once when the relay is not up (port closed).
        _resolv="nameserver ${_NET_DNS_RELAY_ADDR}"$'\n'"${_resolv}"
    fi
    bwrap_fd_from_data "generated /etc/resolv.conf" "${_resolv}"
    BWRAP_ARGS+=(--ro-bind-data "${_BWRAP_FD}" /etc/resolv.conf)

    if [[ -r /etc/hosts ]]; then
        _hosts="$(< /etc/hosts)"
    else
        _hosts="127.0.0.1   localhost"$'\n'"::1         localhost"
    fi
    bwrap_fd_from_data "generated /etc/hosts" "${_hosts}"
    BWRAP_ARGS+=(--ro-bind-data "${_BWRAP_FD}" /etc/hosts)

    SANDBOX_ENV+=(
        "BWRAP_NET_BACKEND=${_NET_BACKEND}"
        "BWRAP_NET_PUBLISH=$(_net_join ${NET_PUBLISH[@]+"${NET_PUBLISH[@]}"})"
        "BWRAP_NET_PUBLISH_ADDR=${_NET_PUBLISH_ADDR_EFFECTIVE}"
        "BWRAP_NET_HOST_PORTS=$(_net_join ${NET_HOST_PORTS[@]+"${NET_HOST_PORTS[@]}"})"
    )
}

# _net_print_report
#   Print the network setup and every forward to stderr, so it stays in the
#   scrollback above the TUI.  With no forwards only the first line, and only
#   when stderr is a terminal.  Called by launch_sandbox.
_net_print_report() {
    local _launcher="${0##*/}" _spec _line
    local _n_fwd=$((${#_NET_PUBLISH_DESC[@]} + ${#_NET_HOST_DESC[@]}))
    if [[ "${_NET_PRIVATE}" -ne 1 ]]; then
        if [[ "${NET_SHARE}" -eq 1 && -t 2 ]]; then
            printf '%s: network: shared with the host (--share-net)\n' "${_launcher}" >&2
        fi
        return 0
    fi
    if [[ ${_n_fwd} -gt 0 || -t 2 ]]; then
        _line="${_launcher}: network: private namespace (${_NET_BACKEND}); outbound: $(_net_filter_summary)"
        [[ -z "${_NET_PUBLISH_ADDR_EFFECTIVE}" ]] || _line+="; publish address ${_NET_PUBLISH_ADDR_EFFECTIVE}"
        printf '%s\n' "${_line}" >&2
    fi
    for _spec in ${_NET_PUBLISH_DESC[@]+"${_NET_PUBLISH_DESC[@]}"}; do
        printf '%s: publish    %s  ->  sandbox :%s  (bind 0.0.0.0 inside)\n' \
            "${_launcher}" "${_spec%%|*}" "${_spec#*|}" >&2
    done
    for _spec in ${_NET_HOST_DESC[@]+"${_NET_HOST_DESC[@]}"}; do
        printf '%s: host-port  host %s  ->  sandbox %s  (host service sees a loopback client)\n' \
            "${_launcher}" "${_spec%%|*}" "${_spec#*|}" >&2
    done
}

# _net_require_configured
#   Exit 1 unless detect_net_capabilities and build_net_isolation have run, so
#   the network mode is always a decision, never an accident.
_net_require_configured() {
    if [[ "${_NET_CONFIGURED}" -ne 1 ]] ||
        [[ "${_NET_BACKEND}" == pasta && -z "${_PASTA_BIN}" ]] ||
        [[ "${_NET_BACKEND}" == slirp4netns && -z "${_SLIRP_BIN}" ]]; then
        echo "Error: ${0##*/}: network isolation was not set up (detect_net_capabilities / build_net_isolation missing)." >&2
        exit 1
    fi
}

# ── OpenCode config requirement ───────────────────────────────────
# require_opencode_config WRAPPER USER_CONFIG_DIR
#   Exit 2 unless at least a minimal OpenCode config exists: a system-wide
#   /etc/opencode/opencode.json{,c} (deployed by ansible on managed hosts) or
#   a user opencode.json, opencode.jsonc or config.json in USER_CONFIG_DIR.
#   Either is sufficient; OpenCode layers the user config under the managed
#   one.  Without any, OpenCode starts with no provider or model and fails
#   with a confusing error of its own.  Only the files' presence is checked,
#   not their content.  OPENCODE_CONFIG* is not forwarded into the sandbox,
#   so it is no substitute.
require_opencode_config() {
    local _wrapper="$1" _user_dir="$2" _f
    for _f in /etc/opencode/opencode.json /etc/opencode/opencode.jsonc; do
        [[ -f "${_f}" && -r "${_f}" ]] && return 0
    done
    for _f in opencode.json opencode.jsonc config.json; do
        [[ -f "${_user_dir}/${_f}" && -r "${_user_dir}/${_f}" ]] && return 0
    done
    printf 'Error: %s needs at least a minimal OpenCode config to run.\n' "${_wrapper}" >&2
    printf '       No config was found in either place:\n' >&2
    printf '         /etc/opencode/opencode.json or opencode.jsonc  (system-wide; deployed by ansible)\n' >&2
    printf '         %s/opencode.json, opencode.jsonc or config.json  (user)\n' "${_user_dir}" >&2
    printf '       Create at least one.\n' >&2
    exit 2
}

# ── Managed system paths (read-only) ──────────────────────────────
# Bind a fixed, administrator-provided path only when it exists.  Resolve
# aliases before binding: the source can be an /etc symlink into the managed
# skills deployment, while the destination must remain the location the CLI
# discovers.  Callers provide literal paths; do not use this for user input.
build_managed_ro_bind() {
    local source="$1" target="$2" resolved
    [[ -e "${source}" ]] || return 0

    resolved="$(readlink -f "${source}")"
    [[ -e "${resolved}" ]] || return 0
    BWRAP_ARGS+=(--ro-bind "${resolved}" "${target}")
}

# ── Home directory (empty tmpfs, then selective mounts) ──────────
build_home_tmpfs() {
    BWRAP_ARGS+=(
        --tmpfs "${_HOME}"
    )

    # Create intermediate directories that are needed as mount points
    # inside the tmpfs $HOME.
    BWRAP_ARGS+=(
        --dir "${_HOME}/.config"
        --dir "${_HOME}/.local"
        --dir "${_HOME}/.local/share"
        --dir "${_HOME}/.cache"
        --dir "${_HOME}/bin"
    )
}

# ── Working directory (read-write) ────────────────────────────────
# If we are inside a git repo, bind the repo root so the tool can
# find .git and identify the project (sessions are keyed to the repo).
# Otherwise fall back to binding just $PWD.
# Sets globals: _BIND_DIR, _GIT_ROOT
build_workdir_mount() {
    _BIND_DIR="${_PWD}"
    # The nearest directory at or above the working directory that holds a
    # .git (directory or gitfile).  Not `git rev-parse --show-toplevel`: it
    # follows core.worktree in .git/config, which the sandbox can write, and
    # would let it choose the next launch's read-write mount.  The .git must
    # be the user's own, not a symlink, in a directory the user owns: in a
    # shared directory anyone could create one (git itself refuses another
    # user's repository); the walk stops there.
    _GIT_ROOT=""
    local _up="${_PWD}"
    while :; do
        if [[ -e "${_up}/.git" || -L "${_up}/.git" ]]; then
            [[ ! -L "${_up}/.git" && -O "${_up}/.git" && -O "${_up}" ]] && _GIT_ROOT="${_up}"
            break
        fi
        [[ "${_up}" == "/" ]] && break
        _up="$(dirname -- "${_up}")"
    done
    if [[ -n "${_GIT_ROOT}" ]]; then
        _BIND_DIR="${_GIT_ROOT}"
    fi

    # Canonicalize before the safety checks.  pwd -P already returns a
    # physical path, but resolving once more guarantees a symlinked
    # working directory (e.g. a symlink into ~/.ssh) cannot reach
    # _check_path_safe in its logical form.
    local _bind_canon
    _bind_canon="$(readlink -f -- "${_BIND_DIR}" 2> /dev/null || true)"
    [[ -n "${_bind_canon}" ]] && _BIND_DIR="${_bind_canon}"

    # Guard: reject dangerous working / git-root directories via the same
    # rules applied to --ro-path / --rw-path.  This catches $HOME itself,
    # ancestors of $HOME (/home, /), /root, ~/.ssh, and all other blocked
    # prefixes, and a directory that CONTAINS a blocked location (e.g.
    # ~/.config with ~/.config/gh): the whole tree is bound read-write.
    _check_bind_safe "${_BIND_DIR}" "working directory"

    # If the bind dir is under HOME, create intermediate directories in the
    # tmpfs so the bind mount point is reachable.  _BIND_DIR is itself the
    # bind mount point, so only its ancestors are pre-created.
    _emit_home_intermediate_dirs "${_BIND_DIR}"
    BWRAP_ARGS+=(
        --bind "${_BIND_DIR}" "${_BIND_DIR}"
    )
    # Register the read-write tree so a tool resolved from inside it (e.g.
    # node_modules/.bin or .pixi/envs/*/bin on PATH) does not get an --ro-bind
    # on top, which would make that subtree read-only (EROFS on install).
    # build_workdir_mount runs before build_dynamic_tool_mounts everywhere.
    _MOUNTED_PREFIXES["${_BIND_DIR}"]=1
}

# ── Git config (read-only) ──────────────────────────────────────

# _bwrap_already_mounted PATH
#   Return 0 when PATH lies inside a tree that is present in the sandbox with
#   its host content (symlinks included): the standard system trees, the /etc
#   DIRECTORY trees build_etc_mounts binds (never /etc itself: only selected
#   entries of it are bound, so e.g. /etc/xdg is NOT present), the working
#   directory, and the pixi / ccache / npm / ~/bin / registered mounts.
#   Anything else under the tmpfs $HOME is NOT present.
_bwrap_already_mounted() {
    local path="$1" _m
    for _m in /usr /bin /sbin /lib /lib64 \
            /etc/ssl /etc/pki /etc/crypto-policies /etc/ca-certificates \
            /etc/alternatives /etc/ld.so.conf.d /nsls2/software/bin \
            "${_BIND_DIR}" "${PIXI_HOME_DIR}" "${CCACHE_CONFIG_DIR}" \
            "${CCACHE_CACHE_DIR}" "${NPM_CACHE_DIR}" "${_HOME}/bin"; do
        [[ -n "${_m}" ]] || continue
        _is_prefix_of "${_m}" "${path}" && return 0
    done
    if [[ ${#_MOUNTED_PREFIXES[@]} -gt 0 ]]; then
        for _m in "${!_MOUNTED_PREFIXES[@]}"; do
            _is_prefix_of "${_m}" "${path}" && return 0
        done
    fi
    return 1
}

# _bwrap_is_bind_root PATH
#   Return 0 when PATH is EXACTLY the root of a directory the launcher binds
#   whole (the working directory, the pixi / ccache / npm / ~/bin trees, any
#   registered mount), other than the system trees /usr /bin /sbin /lib
#   /lib64 /proc /dev /tmp (those are real directories, or symlinks that
#   build_sys_mounts recreates as symlinks).  A bind's source is resolved, so
#   when PATH is a symlink the sandbox sees a plain directory at PATH; a
#   symlink strictly INSIDE a bound tree keeps its host form.
_bwrap_is_bind_root() {
    local path="$1" _m
    for _m in "${_BIND_DIR}" "${PIXI_HOME_DIR}" "${CCACHE_CONFIG_DIR}" \
            "${CCACHE_CACHE_DIR}" "${NPM_CACHE_DIR}" "${_HOME}/bin"; do
        [[ -n "${_m}" && "${_m}" == "${path}" ]] && return 0
    done
    if [[ ${#_MOUNTED_PREFIXES[@]} -gt 0 ]]; then
        for _m in "${!_MOUNTED_PREFIXES[@]}"; do
            case "${_m}" in
                /usr | /bin | /sbin | /lib | /lib64 | /proc | /dev | /tmp) continue ;;
            esac
            [[ "${_m}" == "${path}" ]] && return 0
        done
    fi
    return 1
}

# _bwrap_dest_in_args PATH
#   Return 0 when some element of BWRAP_ARGS equals PATH or lies below it
#   (--dir / --tmpfs / --bind / --ro-bind / --symlink destination, or a child
#   of PATH): PATH already exists in the sandbox as a directory (or other
#   object) or has been populated, so a --symlink at PATH would make bwrap
#   fail at startup.
_bwrap_dest_in_args() {
    local path="$1" _a
    for _a in "${BWRAP_ARGS[@]+"${BWRAP_ARGS[@]}"}"; do
        [[ "${_a}" == "${path}" || "${_a}" == "${path}"/* ]] && return 0
    done
    return 1
}

# _bwrap_git_recreate_link LINK
#   Make the symlinked directory LINK exist in the sandbox.  The sandbox
#   $HOME is a tmpfs, so a symlink under $HOME is lost; without it the kernel
#   resolves ".." in a git include path differently than on the host.  Emits
#   --symlink <real target> LINK (after the --dir ancestors) once per LINK.
#   Return 0 when LINK is present (already mounted, or recreated), 1 when it
#   cannot be: outside $HOME and not inside a mounted tree (symlinks outside
#   $HOME, e.g. under /etc, are never recreated), dangling, LINK or its target
#   inside a blocked location, LINK already present in BWRAP_ARGS, or LINK is
#   itself the root of a directory bind (_bwrap_is_bind_root; the last two are
#   warned about and never linked).
#   Ordering rule: bwrap fails at startup when --symlink's destination
#   exists.  build_home_tmpfs pre-creates ~/.config, ~/.local, ~/.local/share,
#   ~/.cache and ~/bin as directories and other mounts populate paths below
#   them before this runs, so a host symlink at such a path is NOT emitted;
#   the sandbox keeps the plain directory (_GIT_LINK_CONFLICT[LINK]=1).
_bwrap_git_recreate_link() {
    local link="$1" target
    if [[ -n "${_GIT_LINK_STATUS["${link}"]:-}" ]]; then
        return "${_GIT_LINK_STATUS["${link}"]}"
    fi
    _GIT_LINK_STATUS["${link}"]=1
    if _bwrap_is_bind_root "${link}"; then
        # The symlink IS the root of a directory bind (e.g. ~/bin -> dotfiles
        # with --ro-bind ~/bin ~/bin): the bind source is the symlink's
        # target, so the sandbox has a plain directory at LINK and ".."
        # through it resolves lexically.
        _GIT_LINK_CONFLICT["${link}"]=1
        printf 'Warning: %s is a symlink on the host but a plain directory in the sandbox\n' "${link}" >&2
        printf '         (it is the root of a directory mount); not recreated. Git includes that use ".."\n' >&2
        printf '         through it may not resolve.\n' >&2
        return 1
    fi
    if _bwrap_already_mounted "${link}"; then
        _GIT_LINK_STATUS["${link}"]=0
        return 0
    fi
    [[ "${link}" == "${_HOME}"/* ]] || return 1
    target="$(readlink -f -- "${link}" 2> /dev/null || true)"
    [[ -n "${target}" && -d "${target}" ]] || return 1
    if _bwrap_path_blocked "${link}" || _bwrap_path_blocked "${target}"; then
        echo "Warning: symlink ${link} resolves into a blocked location (${target}); not recreated." >&2
        return 1
    fi
    if _bwrap_dest_in_args "${link}"; then
        _GIT_LINK_CONFLICT["${link}"]=1
        printf 'Warning: %s is a symlink on the host but exists as a plain directory in the sandbox\n' "${link}" >&2
        printf '         (it is pre-created or already populated); not recreated. Git includes that use ".."\n' >&2
        printf '         through it may not resolve.\n' >&2
        return 1
    fi
    _emit_home_intermediate_dirs "${link}"
    BWRAP_ARGS+=(--symlink "${target}" "${link}")
    _GIT_LINK_STATUS["${link}"]=0
    return 0
}

# _bwrap_mount_xdg_git_files
#   Mount ONLY allowed_signers, config, ignore and attributes of
#   ${XDG_CONFIG_HOME}/git, each read-only and only when present.  The
#   directory itself is never bound: anything else in it (the "store"
#   credential helper's "credentials" file included) is never mounted, and a
#   file created on the host later never appears in the sandbox.  A file (or
#   the whole directory) that resolves into a blocked location is skipped
#   with a warning; a dangling symlink is skipped silently.  When the
#   directory is itself a symlink it is recreated as one and the files are
#   mounted at its real target, so ".." in includes resolves as on the host.
_bwrap_mount_xdg_git_files() {
    local gdir="${XDG_CONFIG_HOME}/git" gdir_real dest_dir name f f_real
    local -a names=() reals=()
    [[ -d "${gdir}" ]] || return 0
    gdir_real="$(readlink -f -- "${gdir}" 2> /dev/null || true)"
    [[ -n "${gdir_real}" ]] || return 0
    if _bwrap_path_blocked "${gdir_real}"; then
        echo "Warning: ${gdir} resolves into a blocked location (${gdir_real}); not mounted." >&2
        return 0
    fi
    for name in allowed_signers config ignore attributes; do
        f="${gdir}/${name}"
        [[ -e "${f}" ]] || continue
        f_real="$(readlink -f -- "${f}" 2> /dev/null || true)"
        [[ -n "${f_real}" && -f "${f_real}" ]] || continue
        if _bwrap_path_blocked "${f_real}"; then
            echo "Warning: ${f} resolves into a blocked location (${f_real}); not mounted." >&2
            continue
        fi
        names+=("${name}")
        reals+=("${f_real}")
    done
    [[ ${#names[@]} -gt 0 ]] || return 0

    dest_dir="${gdir}"
    if [[ -L "${gdir}" ]] && _bwrap_git_recreate_link "${gdir}"; then
        dest_dir="${gdir_real}"
    fi
    if [[ "${dest_dir}" == "${_HOME}"/* ]]; then
        _emit_home_intermediate_dirs "${dest_dir}" inclusive
    else
        BWRAP_ARGS+=(--dir "${dest_dir}")
    fi
    local _k
    for _k in "${!names[@]}"; do
        BWRAP_ARGS+=(--ro-bind "${reals[${_k}]}" "${dest_dir}/${names[${_k}]}")
    done
}

# _bwrap_git_lexical_mount RAW INC_PATH
#   Fallback for a git include whose symlinked directories exist in the
#   sandbox as plain directories: mount INC_PATH (read-only) at RAW collapsed
#   lexically, creating the directories git walks before the last ".." (the
#   caller's _GIT_INC_DIRS_SEEN / _GIT_INC_BOUND dedupe).  Returns 1 without
#   emitting the bind when that is not safe: the destination is outside $HOME
#   or blocked, is already in BWRAP_ARGS (never mounted over an existing
#   destination such as ~/.gitconfig or an XDG git file), or a walked
#   component is blocked, outside $HOME and not mounted, or a symlink that is
#   present in the sandbox as a symlink (not a plain directory).  Sets
#   _BWRAP_LEX_DEST on success.  Runs in the caller's shell (it appends to
#   BWRAP_ARGS), so it must not be used in a command substitution.
_bwrap_git_lexical_mount() {
    local raw="$1" inc_path="$2" d lex parent
    local -a dirs=()
    _BWRAP_LEX_DEST=""
    [[ -n "${raw}" ]] || return 1
    _bwrap_include_lexical_path "${raw}"
    lex="${_BWRAP_INC_LEXICAL}"
    [[ "${lex}" == "${_HOME}"/* && "${lex}" != "${inc_path}" ]] || return 1
    _bwrap_path_blocked "${lex}" && return 1
    while IFS= read -r d; do
        [[ -n "${d}" ]] || continue
        if _is_prefix_of "${d}" "${_HOME}"; then
            continue # $HOME or an ancestor: exists (the tmpfs mount point)
        elif [[ "${d}" == "${_HOME}"/* ]]; then
            _bwrap_path_blocked "${d}" && return 1
            if [[ -L "${d}" && -z "${_GIT_LINK_CONFLICT["${d}"]:-}" ]]; then
                return 1
            fi
            dirs+=("${d}")
        else
            _bwrap_already_mounted "${d}" || return 1
        fi
    done <<< "${_BWRAP_INC_LEXDIRS}"
    if [[ -z "${_GIT_INC_BOUND["${lex}"]:-}" ]]; then
        if _bwrap_dest_in_args "${lex}"; then
            printf 'Warning: not mounting git include at %s: that path is already in use in the sandbox.\n' "${lex}" >&2
            return 1
        fi
        for d in "${dirs[@]+"${dirs[@]}"}"; do
            [[ -z "${_GIT_INC_DIRS_SEEN["${d}"]:-}" ]] || continue
            _GIT_INC_DIRS_SEEN["${d}"]=1
            BWRAP_ARGS+=(--dir "${d}")
        done
        parent="${lex%/*}"
        if [[ "${parent}" != "${_HOME}" && -z "${_GIT_INC_DIRS_SEEN["${parent}"]:-}" ]]; then
            _GIT_INC_DIRS_SEEN["${parent}"]=1
            BWRAP_ARGS+=(--dir "${parent}")
        fi
        _GIT_INC_BOUND["${lex}"]=1
        BWRAP_ARGS+=(--ro-bind-try "${inc_path}" "${lex}")
    fi
    _BWRAP_LEX_DEST="${lex}"
    return 0
}

build_git_mounts() {
    # Resolve symlinks so we bind the real file (readlink -f is a no-op on
    # regular files).  Check the resolved target before emitting the bind:
    # ~/.gitconfig could be a symlink pointing anywhere on the filesystem.
    if [[ -f "${_HOME}/.gitconfig" ]]; then
        local _gitconfig_real
        _gitconfig_real="$(readlink -f "${_HOME}/.gitconfig")"
        _check_path_safe "${_gitconfig_real}" "\$HOME/.gitconfig (resolved)"
        BWRAP_ARGS+=(--ro-bind "${_gitconfig_real}" "${_HOME}/.gitconfig")
    fi
    _bwrap_mount_xdg_git_files

    # Git include files (read-only).
    # parse_git_includes canonicalized every include path with readlink -f
    # (GIT_INCLUDE_PATHS) and recorded the path git will actually open
    # (GIT_INCLUDE_VISIBLE).  Check each canonical path before mounting — a
    # git config could contain  path = ~/.ssh/id_rsa  or an include whose
    # parent directory is a symlink into a blocked tree.  When the visible
    # path differs from the canonical one (symlinked parent), also mount the
    # content at the visible path, since git opens the include there.
    declare -A _GIT_INC_DIRS_SEEN=()
    declare -A _GIT_INC_BOUND=()
    local inc_path inc_visible local_parent _i
    for _i in "${!GIT_INCLUDE_PATHS[@]}"; do
        inc_path="${GIT_INCLUDE_PATHS[${_i}]}"
        inc_visible="${GIT_INCLUDE_VISIBLE[${_i}]:-${inc_path}}"
        _check_path_safe "${inc_path}" "git include path"
        # Symlinked directories before a ".." in the include path: recreate
        # them so the kernel resolves ".." as on the host.  If one cannot be
        # recreated the include is mounted at its real path only.
        local _link _links_ok=1 _conflict_only=1
        while IFS= read -r _link; do
            [[ -n "${_link}" ]] || continue
            if ! _bwrap_git_recreate_link "${_link}"; then
                _links_ok=0
                [[ -n "${_GIT_LINK_CONFLICT["${_link}"]:-}" ]] || _conflict_only=0
            fi
        done <<< "${GIT_INCLUDE_LINKS[${_i}]:-}"
        local _lex=""
        if [[ "${_links_ok}" -eq 0 ]]; then
            inc_visible="${inc_path}"
            # Every symlink that could not be recreated exists in the sandbox
            # as a plain directory (conflict with a pre-created directory):
            # git resolves ".." there lexically, so provide the include at
            # its lexically collapsed path as well.  Never done when a
            # symlink failed for another reason (missing, blocked, outside
            # $HOME): that component does not exist in the sandbox.
            if [[ "${_conflict_only}" -eq 1 ]]; then
                _bwrap_git_lexical_mount "${GIT_INCLUDE_RAW[${_i}]:-}" "${inc_path}" && _lex="${_BWRAP_LEX_DEST}"
            fi
            if [[ -n "${_lex}" ]]; then
                printf 'Warning: git include %s: a symlinked directory is a plain directory in the sandbox;\n' "${GIT_INCLUDE_RAW[${_i}]}" >&2
                printf '         the include is also mounted at %s, where git looks for it there.\n' "${_lex}" >&2
            else
                printf 'Warning: git include %s needs a symlinked directory that cannot be recreated in\n' "${GIT_INCLUDE_VISIBLE[${_i}]:-${inc_path}}" >&2
                printf '         the sandbox; it is mounted at its real path (%s) only, so git may not find it.\n' "${inc_path}" >&2
            fi
        fi
        # Directories the kernel must traverse to resolve ".." in the include
        # path git opens (they hold no data; they only have to exist).
        local _predir
        while IFS= read -r _predir; do
            [[ -n "${_predir}" && -z "${_GIT_INC_DIRS_SEEN["${_predir}"]:-}" ]] || continue
            # Never create a directory inside a blocked location, not even an
            # empty one (a symlinked directory pointing there stays unresolved).
            ! _bwrap_path_blocked "${_predir}" || continue
            _GIT_INC_DIRS_SEEN["${_predir}"]=1
            BWRAP_ARGS+=(--dir "${_predir}")
        done <<< "${GIT_INCLUDE_PREDIRS[${_i}]:-}"
        if [[ -z "${_GIT_INC_BOUND["${inc_path}"]:-}" ]]; then
            _GIT_INC_BOUND["${inc_path}"]=1
            # Ensure parent directory exists as a mount point (deduplicated)
            local_parent="${inc_path%/*}"
            if [[ -z "${_GIT_INC_DIRS_SEEN["${local_parent}"]:-}" ]]; then
                _GIT_INC_DIRS_SEEN["${local_parent}"]=1
                BWRAP_ARGS+=(--dir "${local_parent}")
            fi
            BWRAP_ARGS+=(--ro-bind-try "${inc_path}" "${inc_path}")
        fi
        if [[ "${inc_visible}" != "${inc_path}" && -z "${_GIT_INC_BOUND["${inc_visible}"]:-}" ]]; then
            _GIT_INC_BOUND["${inc_visible}"]=1
            local_parent="${inc_visible%/*}"
            if [[ -z "${_GIT_INC_DIRS_SEEN["${local_parent}"]:-}" ]]; then
                _GIT_INC_DIRS_SEEN["${local_parent}"]=1
                BWRAP_ARGS+=(--dir "${local_parent}")
            fi
            BWRAP_ARGS+=(--ro-bind-try "${inc_path}" "${inc_visible}")
        fi
    done
}

# ── Pixi home + config (read-only) ──────────────────────────────
# Read-only: the host runs the tools in $PIXI_HOME/bin (pixi global installs)
# outside the sandbox, so a program replaced there would escape it.  Project
# work (pixi install/run/add/exec) writes to the project's .pixi and the cache
# directory, not here; only pixi global and pixi self-update need the host.
# --rw-path on the pixi home is the one way to make it writable.
build_pixi_mounts() {
    if [[ -d "${PIXI_HOME_DIR}" ]]; then
        if _pixi_home_rw_requested; then
            BWRAP_ARGS+=(--bind "${PIXI_HOME_DIR}" "${PIXI_HOME_DIR}")
        else
            BWRAP_ARGS+=(--ro-bind "${PIXI_HOME_DIR}" "${PIXI_HOME_DIR}")
        fi
    fi

    # Pixi checks multiple config locations; bind any that exist.
    # The config files can be symlinks (or live under a symlinked directory)
    # pointing anywhere: canonicalize and check before binding the real file.
    if [[ -f "${XDG_CONFIG_HOME}/pixi/config.toml" ]]; then
        _bwrap_canonicalize_safe "${XDG_CONFIG_HOME}/pixi/config.toml" "pixi config.toml (resolved)"
        BWRAP_ARGS+=(
            --dir "${XDG_CONFIG_HOME}/pixi"
            --ro-bind "${_BWRAP_CANON}" "${XDG_CONFIG_HOME}/pixi/config.toml"
        )
    fi
    if [[ -f "${_HOME}/.pixi/config.toml" ]]; then
        # Already available via the pixi overlay, but if the overlay is not
        # present (dir doesn't exist), bind it explicitly.
        if [[ ! -d "${PIXI_HOME_DIR}" ]]; then
            _bwrap_canonicalize_safe "${_HOME}/.pixi/config.toml" "\$HOME/.pixi/config.toml (resolved)"
            BWRAP_ARGS+=(--ro-bind "${_BWRAP_CANON}" "${_HOME}/.pixi/config.toml")
        fi
    fi
}

# ── ccache config (read-only) + cache (read-write) ──────────────
build_ccache_mounts() {
    if [[ -d "${CCACHE_CONFIG_DIR}" ]]; then
        BWRAP_ARGS+=(
            --dir "${CCACHE_CONFIG_DIR%/*}"
            --ro-bind "${CCACHE_CONFIG_DIR}" "${CCACHE_CONFIG_DIR}"
        )
    fi

    if [[ -d "${CCACHE_CACHE_DIR}" ]]; then
        BWRAP_ARGS+=(--bind "${CCACHE_CACHE_DIR}" "${CCACHE_CACHE_DIR}")
    fi
}

# ── prek cache (read-write) ─────────────────────────────────────
# Shared with the host, so a sandbox does not set up every hook environment
# (and download the Go and Node toolchains for them) again.  Like the npm
# and pixi caches, the agent can change what is in it.
build_prek_mounts() {
    if [[ -d "${PREK_CACHE_DIR}" ]]; then
        BWRAP_ARGS+=(--bind "${PREK_CACHE_DIR}" "${PREK_CACHE_DIR}")
    fi
}

# ── pixi, uv, pip and ruff caches on local disk (read-write) ────
# See "Package cache path" above for the location and the reasons.  The cache
# is the launcher's own, never the host's: PIXI_CACHE_DIR, UV_CACHE_DIR,
# PIP_CACHE_DIR and RUFF_CACHE_DIR are set to it whatever the host sets them
# to, so a session cannot change what the host's tools later run from.  A directory that cannot
# be made safe stops the launch with an error that names the way out
# (BW_PKG_CACHE_DIR=none keeps the caches under $HOME, as before).

# _pkg_cache_refuse WHY
#   Stop the launch: the package cache cannot be used.  Going on without it
#   would put the caches back into RAM, the problem the cache exists to solve,
#   and a warning just before a full-screen agent starts is easy to miss.  The
#   message names both ways out.
_pkg_cache_refuse() {
    echo "Error: the package cache cannot be used: $1." >&2
    echo "       Set BW_PKG_CACHE_DIR to a directory of yours (mode 0700), or BW_PKG_CACHE_DIR=none to" >&2
    echo "       keep the pixi, uv and pip caches under \$HOME, which is RAM in the sandbox (ruff then" >&2
    echo "       writes .ruff_cache/ in the project)." >&2
    exit 1
}

# _pkg_cache_base_ok
#   True when the base is a real directory (not a symlink) of this user with
#   mode 0700.
_pkg_cache_base_ok() {
    local _st
    [[ -d "${PKG_CACHE_BASE}" && ! -L "${PKG_CACHE_BASE}" ]] || return 1
    _st="$(stat -c '%u %a' -- "${PKG_CACHE_BASE}" 2> /dev/null || true)"
    [[ "${_st}" == "$(id -u) 700" ]]
}

# _pkg_cache_check
#   The checks that read and change nothing, so a --dry-run makes them too and
#   does not report a launch as fine that the real one stops.  The parent of
#   the base must exist and be private or sticky (as /var/tmp is), so that
#   another user cannot have made the base first, or swap it: for the default
#   location the launch refuses otherwise, for a directory the user chose it
#   warns.  A base that exists must be a real directory of this user with mode
#   0700; one that does not exist is created later.  The generation and its
#   subdirectories, when they exist, must be plain directories.  A failed check
#   stops the launch (_pkg_cache_refuse).
_pkg_cache_check() {
    local _parent _d
    _parent="${PKG_CACHE_BASE%/*}"
    [[ -n "${_parent}" ]] || _parent=/
    [[ -d "${_parent}" ]] || _pkg_cache_refuse "${_parent} does not exist"
    if ! _net_dir_is_trusted_parent "${_parent}"; then
        if [[ "${PKG_CACHE_IS_DEFAULT}" -eq 1 ]]; then
            _pkg_cache_refuse "${_parent} is not a private or sticky directory of this user or root"
        fi
        echo "Warning: ${_parent}, which holds the package cache, is a symlink or can be written to by other users" >&2
        echo "         (not a private or sticky directory of this user or root).  Anyone who can replace the cache" >&2
        echo "         can run code in this sandbox through the packages in it." >&2
    fi
    if [[ -e "${PKG_CACHE_BASE}" || -L "${PKG_CACHE_BASE}" ]] && ! _pkg_cache_base_ok; then
        _pkg_cache_refuse "${PKG_CACHE_BASE} is not a directory of this user with mode 0700"
    fi
    # What a session can leave in the generation it has write access to: a
    # symlink or a file where a directory belongs.  _pkg_cache_create refuses
    # it too; a dry run must not say it is fine.
    for _d in "${PKG_CACHE_DIR}" "${PKG_CACHE_DIR}/pixi" "${PKG_CACHE_DIR}/uv" "${PKG_CACHE_DIR}/pip" "${PKG_CACHE_DIR}/ruff"; do
        if [[ -e "${_d}" || -L "${_d}" ]] && [[ ! -d "${_d}" || -L "${_d}" ]]; then
            _pkg_cache_refuse "${_d} exists and is a symlink or not a directory: remove it"
        fi
    done
}

# _pkg_cache_create
#   Create the base (mode 0700) when it does not exist, then the current
#   generation and its four subdirectories, all 0700.  Called after
#   _pkg_cache_check; the base is checked again because it may have appeared,
#   or mkdir may have failed.
_pkg_cache_create() {
    local _d
    mkdir -m 0700 -- "${PKG_CACHE_BASE}" 2> /dev/null || true
    _pkg_cache_base_ok || _pkg_cache_refuse "${PKG_CACHE_BASE} is not a directory of this user with mode 0700"
    for _d in "${PKG_CACHE_DIR}" "${PKG_CACHE_DIR}/pixi" "${PKG_CACHE_DIR}/uv" "${PKG_CACHE_DIR}/pip" "${PKG_CACHE_DIR}/ruff"; do
        if ! mkdir -m 0700 -- "${_d}" 2> /dev/null && [[ ! -d "${_d}" || -L "${_d}" ]]; then
            _pkg_cache_refuse "cannot create ${_d}"
        fi
    done
}

# build_pkg_cache_mounts
#   Mount the current generation read-write and point the four tools at it.
#   Stops the launch when the cache cannot be used (_pkg_cache_refuse), also
#   under --dry-run, which makes every check that changes nothing, creates
#   nothing (a dry run must not change the host) and shows the mount as it
#   would be.
build_pkg_cache_mounts() {
    local _canon _real
    [[ -n "${PKG_CACHE_DIR}" ]] || return 0
    # -m, not -f: the generation may not exist yet, nor its parents.  The same
    # check as for the other directories that are bound whole: refuse one that
    # is a blocked path or contains one (for example the resolved target of
    # ~/.ssh), so that mounting it read-write cannot expose a credential.
    _canon="$(readlink -m -- "${PKG_CACHE_DIR}" 2> /dev/null || true)"
    [[ -n "${_canon}" ]] || _canon="${PKG_CACHE_DIR}"
    if _bwrap_bind_blocked "${_canon}"; then
        _pkg_cache_refuse "${PKG_CACHE_DIR} resolves into or contains a blocked location (${_canon})"
    fi
    # The pixi home is mounted read-only again after every other mount, and at
    # every read-write bind that lies inside it (pin_pixi_home_read_only): a cache
    # there would be read-only, and every install would fail on a write.
    if [[ -d "${PIXI_HOME_DIR:-}" ]] && ! _pixi_home_rw_requested; then
        _real="$(readlink -f -- "${PIXI_HOME_DIR}" 2> /dev/null || true)"
        if [[ -n "${_real}" && ("${_canon}" == "${_real}" || "${_canon}" == "${_real}/"*)   ]]; then
            _pkg_cache_refuse "${PKG_CACHE_DIR} is inside the pixi home (${_real}), which is read-only in the sandbox, so pixi could not write to the cache"
        fi
    fi
    _pkg_cache_check
    if [[ "${DRY_RUN}" -eq 0 ]]; then
        _pkg_cache_create
    fi
    BWRAP_ARGS+=(--bind "${PKG_CACHE_DIR}" "${PKG_CACHE_DIR}")
    SANDBOX_ENV+=(
        "PIXI_CACHE_DIR=${PKG_CACHE_DIR}/pixi"
        "UV_CACHE_DIR=${PKG_CACHE_DIR}/uv"
        "PIP_CACHE_DIR=${PKG_CACHE_DIR}/pip"
        "RUFF_CACHE_DIR=${PKG_CACHE_DIR}/ruff"
    )
}

# ── npm config (read-only) + cache (read-write) ─────────────────
# ~/.npmrc is a copy without comment lines, lines whose key holds auth,
# token, passw, otp, user, key or cert, and lines with credentials in a URL:
# registry settings work, credentials stay on the host.
build_npm_mounts() {
    if [[ -f "${_HOME}/.npmrc" ]]; then
        bwrap_fd_from_data ".npmrc without credentials" \
            "$(grep -v -i -E -e '^[[:space:]]*[#;]' -e '^[^=]*(auth|token|passw|otp|user|key|cert)[^=]*=' \
                -e '://[^/]*@' -- "${_HOME}/.npmrc" 2> /dev/null)"
        BWRAP_ARGS+=(--ro-bind-data "${_BWRAP_FD}" "${_HOME}/.npmrc")
    fi

    if [[ -d "${NPM_CACHE_DIR}" ]]; then
        BWRAP_ARGS+=(--bind "${NPM_CACHE_DIR}" "${NPM_CACHE_DIR}")
    fi
}

# ── User binaries (read-only) ───────────────────────────────────
build_user_bin_mount() {
    if [[ -d "${_HOME}/bin" ]]; then
        BWRAP_ARGS+=(--ro-bind "${_HOME}/bin" "${_HOME}/bin")
    fi
}

# ── Authoring directories (read-write, persistent) ──────────────
# The tools let users author reusable definitions (skills, agents, commands,
# prompts) as plain markdown under their config/home directory, and the agent
# is expected to be able to create and edit them from inside the sandbox.  The
# tool's home/config directory is a tmpfs, so each such directory must be
# bind-mounted read-write from its real host location to survive the session.
#
# _path_visible_from_host PATH
#   Return 0 when PATH already shows its host contents in the sandbox given
#   the mounts emitted so far, i.e. the LAST mount in BWRAP_ARGS covering PATH
#   (at PATH or an ancestor) is an identity bind (source == destination).  A
#   registered ancestor in _MOUNTED_PREFIXES is not enough: a later tmpfs (a
#   tool home such as CODEX_HOME=$PWD/.codex inside the working directory) or
#   a bind from a different source hides what an earlier bind exposed.
_path_visible_from_host() {
    local _path="$1" _i=0 _flag _src _dest _visible=0
    while [[ ${_i} -lt ${#BWRAP_ARGS[@]} ]]; do
        _flag="${BWRAP_ARGS[${_i}]}"
        _bwrap_flag_arity "${_flag}"
        case "${_flag}" in
            --tmpfs)
                _dest="${BWRAP_ARGS[$((_i + 1))]}"
                _is_prefix_of "${_dest}" "${_path}" && _visible=0
                ;;
            --bind | --ro-bind | --bind-try | --ro-bind-try | --dev-bind | --dev-bind-try)
                _src="${BWRAP_ARGS[$((_i + 1))]}"
                _dest="${BWRAP_ARGS[$((_i + 2))]}"
                if _is_prefix_of "${_dest}" "${_path}"; then
                    if [[ "${_src}" == "${_dest}" ]]; then
                        _visible=1
                    else
                        _visible=0
                    fi
                fi
                ;;
        esac
        _i=$((_i + 1 + _BWRAP_FLAG_ARITY))
    done
    [[ ${_visible} -eq 1 ]]
}

# _in_authoring_root REAL
#   True when REAL is one of the authoring directories of the launchers, or
#   inside one.  The sandbox can write those anyway, so a link between them
#   gives nothing away.
_in_authoring_root() {
    case "${1#"${_HOME_CANON}/"}" in
        .agents/skills | .agents/skills/* | .agents/agents | .agents/agents/* | \
            .claude/skills | .claude/skills/* | .claude/agents | .claude/agents/* | \
            .claude/commands | .claude/commands/* | \
            .config/opencode/skills | .config/opencode/skills/* | \
            .config/opencode/agents | .config/opencode/agents/* | \
            .config/opencode/commands | .config/opencode/commands/* | \
            .config/opencode2/opencode/skills | .config/opencode2/opencode/skills/* | \
            .config/opencode2/opencode/agents | .config/opencode2/opencode/agents/* | \
            .config/opencode2/opencode/commands | .config/opencode2/opencode/commands/* | \
            .codex/skills | .codex/skills/* | .codex/prompts | .codex/prompts/* | \
            .copilot/skills | .copilot/skills/* | .copilot/agents | .copilot/agents/*)
            [[ "$1" == "${_HOME_CANON}/"* ]]
            ;;
        *) return 1 ;;
    esac
}

# _authoring_link_ok REAL [KIND]
#   True when REAL, the resolved target of a symlink the sandbox may have
#   made, may be mounted (read-only): nothing blocked in or above it, and
#   either inside an authoring directory (_in_authoring_root) or under $HOME
#   but not $HOME, with no component below $HOME that starts with a dot
#   (~/.bashrc, ~/.local, ~/.config, .git) and no .git directly inside it.
#   With KIND it must also be what that kind is: a skill a directory holding
#   SKILL.md (or a helper directory whose name starts with "_", such as _lib,
#   next to such a directory), anything else a .md file.  The site-managed
#   /etc/opencode is accepted too.  Never a directory that contains the
#   working-directory mount: bound later, it would cover that mount and its
#   .opencode.
_authoring_link_ok() {
    local _real="$1" _kind="${2:-}"
    ! _bwrap_bind_blocked "${_real}" || return 1
    [[ -z "${_BIND_DIR}" || "${_BIND_DIR}" != "${_real}/"* ]] || return 1
    case "${_kind}" in
        "") ;;
        skill)
            [[ -d "${_real}" ]] || return 1
            [[ -f "${_real}/SKILL.md" ]] ||
                { [[ "${_real##*/}" == _* ]] && compgen -G "${_real%/*}/*/SKILL.md" > /dev/null; } ||
                return 1
            ;;
        *) [[ -f "${_real}" && "${_real}" == *.md ]] || return 1 ;;
    esac
    [[ "${_real}" != /etc/opencode/* ]] || return 0
    _in_authoring_root "${_real}" && return 0
    [[ "${_real}" == "${_HOME_CANON}/"?* ]] || return 1
    [[ "/${_real#"${_HOME_CANON}/"}" != */.* ]] || return 1
    [[ ! -e "${_real}/.git" ]]
}

# _mount_authoring_dir DIR CREATE KIND [SRC]
#   Mount DIR read-write.  CREATE=1 creates it on the host first (skipped
#   under --dry-run, which must not mutate host state) so a first-time user
#   can author into it; CREATE=0 mounts it only when it already exists.  KIND
#   is the word used in warnings (e.g. "skill").
#
#   SRC is the host directory to mount at DIR, for when the tool looks in one
#   place and the files live in another (default: DIR itself).  CREATE and the
#   existence test apply to SRC.
#
#   The directory is resolved with readlink -f and bound whole at its logical
#   path, so entries created inside the sandbox persist on the host.  An
#   entry that is a symlink (a common layout symlinks each skill in from a
#   separate repository) would dangle, since that repository is not
#   otherwise mounted, so each symlink's resolved target is also bound
#   READ-ONLY at its own path.  Only that target is exposed, not the
#   repository around it.  The sandbox writes these directories, so a link
#   may be the agent's own: a target is mounted only if _authoring_link_ok
#   accepts it, otherwise it is skipped with a warning.  With a
#   distinct SRC a RELATIVE symlink would resolve against DIR inside the
#   sandbox rather than against SRC, so it is skipped with a warning.
#
#   bwrap cannot bind over a symlink inside a bound directory, so when DIR
#   itself is reached through a symlink (its resolved path differs from DIR)
#   the symlink targets are not bound this way.  That case falls back to
#   binding each entry individually, at its logical path, over a tmpfs
#   directory: existing entries work, but one created inside the sandbox is
#   discarded on exit.
#
#   A DIR that resolves into a blocked location, contains one, or is already
#   covered by an earlier bind (e.g. inside the working directory) is left
#   alone.  Must be called AFTER the tool's own home mount: that mount may be
#   a tmpfs that would hide a directory bound underneath it.
_mount_authoring_dir() {
    local _dir="$1" _create="$2" _kind="$3" _src="${4:-$1}"
    local _canon _entry _real _link

    if [[ ! -e "${_src}" ]]; then
        [[ "${_create}" -eq 1 ]] || return 0
    elif [[ ! -d "${_src}" ]]; then
        return 0
    fi

    # -m, not -f: a directory about to be created may have missing parents
    # too (a fresh ~/.config/opencode), and -f yields nothing for those.
    _canon="$(readlink -m -- "${_src}" 2> /dev/null || true)"
    [[ -n "${_canon}" ]] || return 0
    if _bwrap_bind_blocked "${_canon}"; then
        echo "Warning: ${_kind} directory '${_src}' resolves into or contains a blocked location (${_canon}); not mounted." >&2
        return 0
    fi
    if [[ "${_src}" == "${_dir}" ]]; then
        _path_visible_from_host "${_dir}" && return 0
    fi
    # A directory reached through a symlink: the link may run through a tree
    # a sandbox writes, so its target gets the same rule as a link inside it
    # and is mounted read-only.
    local _expect _bind=--bind
    _expect="$(realpath -s -m -- "${_src}")"
    [[ "${_expect}" != "${_HOME}/"* ]] || _expect="${_HOME_CANON}/${_expect#"${_HOME}/"}"
    if [[ "${_canon}" != "${_expect}" ]] && ! _in_authoring_root "${_canon}"; then
        if ! _authoring_link_ok "${_canon}"; then
            echo "Warning: ${_kind} directory '${_src}' resolves to '${_canon}', outside the home, into a dot directory or a git repository root, or into a blocked location; not mounted." >&2
            return 0
        fi
        _bind=--ro-bind
    fi

    # Created only at its own path, never at the end of a symlink.
    if [[ "${_create}" -eq 1 && "${DRY_RUN}" -eq 0 && "${_canon}" == "${_expect}" ]]; then
        mkdir -p -- "${_canon}"
    fi

    if [[ ! -d "${_canon}" && "${_canon}" != "${_expect}" ]]; then
        echo "Warning: ${_kind} directory '${_src}' is a link to '${_canon}', which does not exist; not mounted." >&2
        return 0
    fi

    _emit_home_intermediate_dirs "${_dir}" inclusive

    # Reached through a symlink: only the entries that pass the link rule,
    # each read-only, never the whole directory.
    if [[ "${_bind}" == --ro-bind ]]; then
        [[ -d "${_canon}" ]] || return 0
        for _entry in "${_canon}"/* "${_canon}"/.[!.]* "${_canon}"/..?*; do
            [[ -e "${_entry}" ]] || continue
            _real="$(readlink -f -- "${_entry}" 2> /dev/null || true)"
            if [[ -z "${_real}" ]] || ! _authoring_link_ok "${_real}" "${_kind}"; then
                [[ ! -L "${_entry}" ]] ||
                    echo "Warning: ${_kind} '${_entry}' resolves to '${_real}', which is not a ${_kind} under the home outside dot directories and git repository roots, or is blocked; not mounted." >&2
                continue
            fi
            BWRAP_ARGS+=(--ro-bind "${_real}" "${_dir}/${_entry##*/}")
        done
        _MOUNTED_PREFIXES["${_dir}"]=1
        return 0
    fi

    if [[ "${_src}" == "${_dir}" && "${_canon}" != "${_dir}" ]]; then
        [[ -d "${_canon}" ]] || return 0
        for _entry in "${_dir}"/* "${_dir}"/.[!.]* "${_dir}"/..?*; do
            [[ -e "${_entry}" ]] || continue
            _real="$(readlink -f -- "${_entry}" 2> /dev/null || true)"
            [[ -n "${_real}" ]] || continue
            if [[ -L "${_entry}" ]]; then
                if ! _authoring_link_ok "${_real}" "${_kind}"; then
                    echo "Warning: ${_kind} '${_entry}' resolves to '${_real}', which is not a ${_kind} under the home outside dot directories and git repository roots, or is blocked; not mounted." >&2
                    continue
                fi
                BWRAP_ARGS+=(--ro-bind "${_real}" "${_entry}")
                continue
            fi
            if _bwrap_bind_blocked "${_real}"; then
                echo "Warning: ${_kind} '${_entry}' resolves into or contains a blocked location (${_real}); not mounted." >&2
                continue
            fi
            BWRAP_ARGS+=(--bind "${_real}" "${_entry}")
        done
        _MOUNTED_PREFIXES["${_dir}"]=1
        return 0
    fi

    BWRAP_ARGS+=(--bind "${_canon}" "${_dir}")
    _MOUNTED_PREFIXES["${_dir}"]=1

    [[ -d "${_canon}" ]] || return 0
    for _entry in "${_canon}"/* "${_canon}"/.[!.]* "${_canon}"/..?*; do
        [[ -L "${_entry}" ]] || continue
        _real="$(readlink -f -- "${_entry}" 2> /dev/null || true)"
        [[ -n "${_real}" && -e "${_real}" ]] || continue
        if [[ "${_src}" != "${_dir}" ]]; then
            _link="$(readlink -- "${_entry}" 2> /dev/null || true)"
            if [[ "${_link}" != /* ]]; then
                echo "Warning: ${_kind} '${_entry}' is a relative symlink and would not resolve at '${_dir}'; not mounted." >&2
                continue
            fi
        fi
        _path_visible_from_host "${_real}" && continue
        if ! _authoring_link_ok "${_real}" "${_kind}"; then
            echo "Warning: ${_kind} '${_entry}' resolves to '${_real}', which is not a ${_kind} under the home outside dot directories and git repository roots, or is blocked; not mounted." >&2
            continue
        fi
        _emit_home_intermediate_dirs "${_real}"
        BWRAP_ARGS+=(--ro-bind "${_real}" "${_real}")
        _MOUNTED_PREFIXES["${_real}"]=1
    done
}

# build_authoring_dir_mounts KIND DIR...
#   Mount each DIR read-write, creating it on the host when missing so
#   authoring works out of the box.  Use for the tool's own (primary)
#   location of each kind of definition.  KIND is "skill", "agent",
#   "command" or "prompt".
build_authoring_dir_mounts() {
    local _kind="$1" _dir
    shift
    for _dir in "$@"; do
        _mount_authoring_dir "${_dir}" 1 "${_kind}"
    done
}

# build_authoring_dir_mounts_from KIND SRC DEST
#   Like build_authoring_dir_mounts for one directory, but mount the host
#   directory SRC (created when missing) at DEST, where the tool looks.
build_authoring_dir_mounts_from() {
    _mount_authoring_dir "$3" 1 "$1" "$2"
}

# build_personal_authoring_mounts KIND DIR...
#   Mount additional locations the tool also reads (e.g. ~/.claude/skills or
#   ~/.agents/skills) read-write.  Missing directories are skipped, not
#   created.
build_personal_authoring_mounts() {
    local _kind="$1" _dir
    shift
    for _dir in "$@"; do
        _mount_authoring_dir "${_dir}" 0 "${_kind}"
    done
}

# ── NSLS-II software (read-only) ────────────────────────────────
# Only bind if the directory exists on the host system.
build_nsls2_mount() {
    if [[ -d /nsls2/software/bin ]]; then
        BWRAP_ARGS+=(
            --dir /nsls2/software
            --ro-bind /nsls2/software/bin /nsls2/software/bin
        )
    fi
}

# ── Dynamic tool mounts (tool binary, pixi, npm global) ──────────
# Pre-populate _MOUNTED_PREFIXES with every directory tree that is
# already unconditionally mounted above so _mount_ro_dir_if_needed
# skips them without re-mounting.
build_dynamic_tool_mounts() {
    local _preloaded
    for _preloaded in \
            /usr /bin /sbin /lib /lib64 \
            /proc /dev /tmp \
            "${PIXI_HOME_DIR}" \
            "${_HOME}/bin" \
            /nsls2/software/bin; do
        [[ -e "${_preloaded}" ]] && _MOUNTED_PREFIXES["${_preloaded}"]=1
    done

    # Resolve each tool binary dynamically.  resolve_and_mount_tool handles
    # the symlink chain and detects npm-installed binaries automatically,
    # delegating to _mount_npm_global_prefix for those.
    local _tool_bin
    for _tool_bin in \
            "${_TOOL_BIN}" \
            "$(command -v pixi 2> /dev/null || true)"; do
        [[ -n "${_tool_bin}" ]] && resolve_and_mount_tool "${_tool_bin}"
    done

    # npm global prefix: mount even when the tool is not npm-installed so
    # that any globally-installed Node.js tools are available in the sandbox.
    _mount_npm_global_prefix

    finalize_sandbox_path
}

# ── OpenTUI inside Zellij ────────────────────────────────────────
# build_opentui_zellij_env  (OpenTUI tools only: bwopencode, bwopencode2)
#   Must run AFTER build_env_vars, whose --setenv TERM this overrides.
#
#   OpenTUI repaints only the cells it thinks changed.  For tmux, GNU Screen
#   and a TERM containing "alacritty" it moves the cursor explicitly after
#   wide characters, so one width mismatch with the multiplexer cannot shift
#   the rest of a line.  It never does that for Zellij, which leaves stale
#   regions on the screen until the window is resized.  The check reads TERM
#   when the TUI starts, so inside Zellij the sandbox gets TERM=alacritty
#   (the terminfo entry is in /usr/share/terminfo) and COLORTERM=truecolor,
#   because "alacritty" lacks the "256color" that OpenTUI uses to detect
#   colour depth.  OpenCode sets TERM back to xterm-256color for the commands
#   it runs.  Only the Zellij case changes.
#
#   BWRAP_OPENTUI_TERM   unset: alacritty; a value: use it; set but empty:
#                        keep TERM as it is.
build_opentui_zellij_env() {
    [[ -n "${ZELLIJ:-}" ]] || return 0

    local _term="${BWRAP_OPENTUI_TERM-alacritty}"
    [[ -n "${_term}" ]] || return 0
    if [[ ! "${_term}" =~ ^[A-Za-z0-9._+-]+$ ]]; then
        echo "Warning: ignoring BWRAP_OPENTUI_TERM='${_term}' (not a plain terminal name)" >&2
        return 0
    fi

    BWRAP_ARGS+=(--setenv TERM "${_term}")
    if [[ -z "${COLORTERM:-}" ]]; then
        SANDBOX_ENV+=("COLORTERM=truecolor")
    fi
}

# ── Telemetry opt-outs ───────────────────────────────────────────
# Opt-outs of the tools the agents run (GitHub CLI, Azure CLI, and anything
# that honours DO_NOT_TRACK).  /etc/profile.d is not read in here, and --setenv
# beats anything passed through, so the host cannot turn them back on.
# The last one is not an opt-out: Codex sends delta metrics unless it is set, and
# the collector for the agents' own telemetry (compliance role) takes cumulative
# ones only.
build_telemetry_env() {
    BWRAP_ARGS+=(
        --setenv DO_NOT_TRACK 1
        --setenv GH_TELEMETRY false
        --setenv AZURE_CORE_COLLECT_TELEMETRY false
        --setenv OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE cumulative
    )
}

# ── OpenTUI capability probes ────────────────────────────────────
# opentui_altscreen_prepare  (OpenTUI tools only: bwopencode, bwopencode2)
#   At startup OpenTUI sends the terminal a block of capability queries
#   (CSI > 0 q, CSI ? 1016 $ p, OSC 99 ... and so on) and only then switches
#   to the alternate screen, so the queries reach the main screen.  A terminal
#   that does not know them prints them: a line of boxed "ESC" glyphs and
#   text such as "?1016$p" on the shell's screen, left behind when the TUI
#   exits, with the next prompt on the same line.  Seen with the VTE terminal
#   of RHEL 8 workstations.  Newer terminals, and tmux, ignore unknown
#   queries.
#
#   Switching to the alternate screen first moves the queries there, where
#   they are cleared when OpenTUI switches again and discarded when it
#   leaves, so the main screen is untouched.  launch_sandbox sends the switch
#   as its last step before the exec, after its own messages, which belong on
#   the main screen.
#
#   The caller decides that the tool will start its TUI, and does not call
#   this for --exec, --serve, a subcommand or text output (--help, --version):
#   those never run OpenTUI's exit, so the shell would be left on the
#   alternate screen.  This function adds the checks the caller cannot make:
#   both ends are a terminal, and the host has not turned it off.
#
#   The same happens if the tool exits before it draws anything (a bad
#   option, a broken install): nothing is left running to switch back, so its
#   error is on the alternate screen and the shell stays there until
#   `tput rmcup`.  See docs/bw-wrappers.md.
#
#   BWRAP_OPENTUI_ALTSCREEN   0: do not switch.  Anything else: switch.
OPENTUI_ALTSCREEN=0
opentui_altscreen_prepare() {
    OPENTUI_ALTSCREEN=0
    [[ "${BWRAP_OPENTUI_ALTSCREEN-1}" != 0 ]] || return 0
    [[ -t 0 && -t 1 ]] || return 0
    OPENTUI_ALTSCREEN=1
}

# ── Environment variables ────────────────────────────────────────
# The sandbox environment is exactly bwrap's environment, which
# launch_sandbox builds from scratch with `exec -c` (a few base variables plus
# SANDBOX_ENV), so no host variable reaches it unless passed through here.
# bwrap runs WITHOUT --clearenv so that environment is handed to the sandbox;
# the --setenv entries below are applied on top of it and take precedence.
build_env_vars() {
    # Always set
    BWRAP_ARGS+=(
        --setenv HOME "${_HOME}"
        --setenv USER "${_USER}"
        --setenv LOGNAME "${_USER}"
        --setenv SHELL "${SANDBOX_SHELL}"
        --setenv PATH "${SANDBOX_PATH}"
        --setenv PWD "${_PWD}"
        --setenv TERM "${TERM:-xterm-256color}"
    )
    build_telemetry_env

    # Terminal
    pass_through_if_set COLORTERM
    pass_through_if_set TERM_PROGRAM

    # Zellij: these only identify the session (no socket is mounted), so
    # OpenTUI can tell it runs inside Zellij.  Zellij drops zero-width
    # code points (emoji variation selectors, ZWJ) and has no grapheme width
    # mode, so OpenTUI's default width counting drifts from Zellij's and the
    # screen is left garbled until a resize.  Count each code point on its
    # own (OPENTUI_FORCE_WCWIDTH, which OpenTUI only tests for presence)
    # unless the user set it themselves.
    pass_through_if_set ZELLIJ
    pass_through_if_set ZELLIJ_SESSION_NAME
    pass_through_if_set ZELLIJ_PANE_ID
    if [[ -n "${OPENTUI_FORCE_WCWIDTH+x}" ]]; then
        SANDBOX_ENV+=("OPENTUI_FORCE_WCWIDTH=${OPENTUI_FORCE_WCWIDTH}")
    elif [[ -n "${ZELLIJ:-}" ]]; then
        SANDBOX_ENV+=("OPENTUI_FORCE_WCWIDTH=1")
    fi

    # Locale
    pass_through_if_set LANG
    pass_through_if_set LC_ALL
    pass_through_if_set LC_CTYPE
    pass_through_if_set LC_MESSAGES
    pass_through_if_set LC_COLLATE
    pass_through_if_set LC_NUMERIC
    pass_through_if_set LC_TIME
    pass_through_if_set LC_MONETARY

    # XDG (only if explicitly set by user)
    pass_through_if_set XDG_CONFIG_HOME
    pass_through_if_set XDG_DATA_HOME
    pass_through_if_set XDG_CACHE_HOME

    # Tool-specific
    pass_through_if_set CCACHE_DIR
    pass_through_if_set PIXI_HOME
    pass_through_if_set NPM_CONFIG_CACHE
    pass_through_if_set PREK_HOME

    # Editor
    pass_through_if_set EDITOR
    pass_through_if_set VISUAL

    # Proxy
    pass_through_if_set HTTP_PROXY
    pass_through_if_set HTTPS_PROXY
    pass_through_if_set NO_PROXY
    pass_through_if_set http_proxy
    pass_through_if_set https_proxy
    pass_through_if_set no_proxy

    # Git identity
    pass_through_if_set GIT_AUTHOR_NAME
    pass_through_if_set GIT_AUTHOR_EMAIL
    pass_through_if_set GIT_COMMITTER_NAME
    pass_through_if_set GIT_COMMITTER_EMAIL
}

# ═══════════════════════════════════════════════════════════════════
# Sandbox context
# ═══════════════════════════════════════════════════════════════════
# An agent that does not know it runs in a sandbox guesses: it takes a
# read-only bind mount of a resolved symlink for a hard link, or expects
# ~/.ssh to exist.  build_sandbox_context writes a short markdown description
# of THIS sandbox, built from the final BWRAP_ARGS so it always matches the
# real mounts, and mounts it read-only at ~/.sandbox/AGENTS.md.  Each launcher
# then makes its tool load the file in addition to the user's own
# instruction files (never in place of them; no user file is touched).
#
# The file travels as --ro-bind-data on a file descriptor (see "File
# descriptor relay"), so nothing is written to the host.  Variables set
# inside the sandbox:
#   BWRAP_SANDBOX          launcher name (for example bwopencode2)
#   BWRAP_SANDBOX_CONTEXT  path of the context file

# Row data collected from BWRAP_ARGS by _bwrap_context_collect, keyed by the
# raw destination path, so that two different paths never share a key.
# _CTX_DESTS keeps first-seen order.  A later mount at a destination replaces
# the earlier one and hides everything mounted below it (mode "hidden"), as in
# bwrap.  Paths are only cleaned where they are written into the text.
declare -A _CTX_MODE=()
declare -A _CTX_SRC=()
_CTX_DESTS=()
_CTX_HOME=""
_CTX_AT=""
# Characters that would break the markdown (control characters, | and a
# backtick) are shown as ? in every path in the text.  Lists of paths are
# sorted and read NUL-delimited, because a path may hold a newline.
_CTX_BAD='[[:cntrl:]|`]'

# _bwrap_context_collect
#   Walk BWRAP_ARGS and record every bind, file copy, tmpfs and symlink
#   destination with its mode: ro, rw, copy (--file and --bind-data: a
#   writable copy that is lost at exit), tmpfs or link.  *-try binds whose
#   source is missing are skipped (bwrap skips them too), as is anything bound
#   from /dev/null (the tty mask and, later, the binary masks).
_bwrap_context_collect() {
    _CTX_DESTS=()
    _CTX_MODE=()
    _CTX_SRC=()
    _CTX_HOME="${_HOME}"
    local _i=0 _flag _a1 _a2 _mode _src _dest _e
    while [[ ${_i} -lt ${#BWRAP_ARGS[@]} ]]; do
        _flag="${BWRAP_ARGS[${_i}]}"
        _bwrap_flag_arity "${_flag}"
        _a1="${BWRAP_ARGS[$((_i + 1))]:-}"
        _a2="${BWRAP_ARGS[$((_i + 2))]:-}"
        _i=$((_i + 1 + _BWRAP_FLAG_ARITY))
        _src=""
        case "${_flag}" in
            --ro-bind | --ro-bind-try)
                _mode="ro"
                _src="${_a1}"
                _dest="${_a2}"
                ;;
            --bind | --bind-try)
                _mode="rw"
                _src="${_a1}"
                _dest="${_a2}"
                ;;
            --ro-bind-data)
                _mode="ro"
                _dest="${_a2}"
                ;;
            --file | --bind-data)
                _mode="copy"
                _dest="${_a2}"
                ;;
            --tmpfs)
                _mode="tmpfs"
                _dest="${_a1}"
                ;;
            --symlink)
                _mode="link"
                _src="${_a1}"
                _dest="${_a2}"
                ;;
            *)
                continue
                ;;
        esac
        case "${_flag}" in
            *-try) [[ -e "${_src}" ]] || continue ;;
        esac
        [[ "${_src}" == /dev/null ]] && continue
        for _e in "${_CTX_DESTS[@]+"${_CTX_DESTS[@]}"}"; do
            [[ "${_e}" == "${_dest}"/* ]] && _CTX_MODE["${_e}"]="hidden"
        done
        [[ -n "${_CTX_MODE["${_dest}"]+x}" ]] || _CTX_DESTS+=("${_dest}")
        _CTX_MODE["${_dest}"]="${_mode}"
        _CTX_SRC["${_dest}"]="${_src}"
    done
}

# _bwrap_context_display PATH
#   Print PATH cleaned, with a leading $HOME shown as ~.
_bwrap_context_display() {
    local _p="$1" _s
    if [[ "${_p}" == "${_CTX_HOME}" ]]; then
        printf '~'
    elif [[ "${_p}" == "${_CTX_HOME}"/* ]]; then
        _s="${_p#"${_CTX_HOME}"/}"
        # shellcheck disable=SC2088  # a literal tilde is wanted
        printf '~/%s' "${_s//${_CTX_BAD}/?}"
    else
        printf '%s' "${_p//${_CTX_BAD}/?}"
    fi
}

# _bwrap_context_access MODE
#   Print the wording used for a mount mode in the context file.
_bwrap_context_access() {
    case "$1" in
        ro) printf 'ro' ;;
        rw) printf 'rw' ;;
        copy) printf 'copy' ;;
        tmpfs) printf 'tmpfs' ;;
        link) printf 'symlink' ;;
    esac
}

# _bwrap_context_mode_at PATH
#   Set _CTX_AT to the mode of the deepest visible mount that is PATH or one of
#   its ancestors (empty when none).
_bwrap_context_mode_at() {
    local _p="$1"
    _CTX_AT=""
    while [[ -n "${_p}" ]]; do
        if [[ -n "${_CTX_MODE["${_p}"]+x}" && "${_CTX_MODE["${_p}"]}" != hidden ]]; then
            _CTX_AT="${_CTX_MODE["${_p}"]}"
            return 0
        fi
        _p="${_p%/*}"
    done
}

# _bwrap_context_touched PATH
#   Return 0 when a visible mount is PATH, lies below it, or is a bind that
#   contains it (a tmpfs does not count: $HOME itself is one).
_bwrap_context_touched() {
    local _p="$1" _d _m
    for _d in "${_CTX_DESTS[@]+"${_CTX_DESTS[@]}"}"; do
        _m="${_CTX_MODE["${_d}"]}"
        [[ "${_m}" == hidden ]] && continue
        [[ "${_d}" == "${_p}" || "${_d}" == "${_p}"/* ]] && return 0
        case "${_m}" in
            ro | rw | copy) [[ "${_p}" == "${_d}"/* ]] && return 0 ;;
        esac
    done
    return 1
}

# _bwrap_context_under_writable PATH
#   Return 0 when a visible rw, copy or tmpfs mount is an ancestor of PATH: a
#   read-only mount there is an exception to it and must be listed.
_bwrap_context_under_writable() {
    local _p="$1" _d
    for _d in "${_CTX_DESTS[@]+"${_CTX_DESTS[@]}"}"; do
        case "${_CTX_MODE["${_d}"]}" in
            rw | copy | tmpfs) [[ "${_p}" == "${_d}"/* ]] && return 0 ;;
        esac
    done
    return 1
}

# _bwrap_context_network
#   Set _CTX_NET to the "Network" section of the context file, from the
#   forwards set up by build_net_isolation.
_CTX_NET=""
_bwrap_context_network() {
    local _nl=$'\n' _d _t=""
    _t+="## Network${_nl}${_nl}"
    if [[ "${_NET_PRIVATE}" -ne 1 ]]; then
        _t+="This sandbox shares the host's network (the user chose \`--share-net\`)."
        _t+=" Services listening on the host's loopback (\`127.0.0.1\`, \`localhost\`) are reachable from here,"
        _t+=" and they are not yours to use unless the user asks: they may belong to other users."
        _t+=" Anything you listen on is reachable from the host, and on \`0.0.0.0\` from the network:"
        _t+=" bind \`127.0.0.1\` unless told otherwise.${_nl}${_nl}"
        _net_log_context_text
        _CTX_NET="${_t}${_NET_LOG_CTX}"
        return 0
    fi
    _t+="This sandbox has its own network namespace (${_NET_BACKEND})."
    if [[ "${NET_FILTER}" -eq 1 ]]; then
        _t+=" Outbound connections leave from the host's address, but only to TCP ports ${_NET_FILTER_TCP} and UDP port ${_NET_FILTER_UDP}"
        _t+=" (a firewall in the namespace that you cannot change; every other port fails at once, TCP with \"No route to host\" (IPv4) or \"Permission denied\" (IPv6),"
        _t+=" UDP with \"Operation not permitted\": that is the filter, not the remote service, and only the user can lift it, with \`--net-allow-all\`);"
    else
        _t+=" Outbound connections work and leave from the host's address;"
    fi
    if [[ "${_NET_DNS_RELAY}" -eq 1 ]]; then
        _t+=" DNS goes to \`${_NET_DNS_RELAY_ADDR}\`, a relay that logs each lookup, and on to \`${_NET_DNS_EFFECTIVE}\`, which is forwarded to the host's resolver."
    else
        _t+=" DNS goes to \`${_NET_DNS_EFFECTIVE}\`, which is forwarded to the host's resolver."
    fi
    _t+=" Services listening on the host's loopback (\`127.0.0.1\`, \`localhost\`) are not reachable from here,"
    _t+=" and nothing you listen on here is reachable from the host, except as listed below."
    _t+=" \`127.0.0.1\` here is the sandbox's own loopback."
    _t+=" ICMP (\`ping\`) may not work."
    if [[ "${_NET_BACKEND}" == slirp4netns ]]; then
        _t+=" IPv4 only. Host services cannot be made reachable with this backend (no \`--host-port\`)."
    fi
    _t+="${_nl}${_nl}"

    _t+="Published ports (a server you run here, reachable from the host):"
    if [[ ${#_NET_PUBLISH_DESC[@]} -eq 0 ]]; then
        _t+=" none.${_nl}${_nl}"
    else
        _t+="${_nl}${_nl}"
        for _d in "${_NET_PUBLISH_DESC[@]}"; do
            _t+="- \`${_d%%|*}\` on the host reaches port \`${_d#*|}\` here.${_nl}"
        done
        _t+="${_nl}**Bind \`0.0.0.0\`, not \`127.0.0.1\`, or the forward will not reach your server.**"
        _t+=" Tell the user the host address above, not \`localhost\`.${_nl}${_nl}"
    fi

    _t+="Host services (reachable from here):"
    if [[ ${#_NET_HOST_DESC[@]} -eq 0 ]]; then
        _t+=" none.${_nl}${_nl}"
    else
        _t+="${_nl}${_nl}"
        for _d in "${_NET_HOST_DESC[@]}"; do
            _t+="- \`${_d#*|}\` here reaches the host's \`${_d%%|*}\`.${_nl}"
        done
        _t+="${_nl}These ports of this sandbox are taken by the forward: you cannot run your own server on them.${_nl}${_nl}"
    fi
    _t+="\`BWRAP_NET_BACKEND\` is \`${_NET_BACKEND}\`; \`BWRAP_NET_PUBLISH\`, \`BWRAP_NET_PUBLISH_ADDR\` and \`BWRAP_NET_HOST_PORTS\` hold the same information.${_nl}${_nl}"
    _net_log_context_text
    _CTX_NET="${_t}${_NET_LOG_CTX}"
}

# _bwrap_context_render TOOL DEST
#   Build the context file text for launcher TOOL (to be mounted at DEST) in
#   _SANDBOX_CONTEXT_TEXT, from BWRAP_ARGS, SANDBOX_ENV and the launcher's
#   SANDBOX_CONTEXT_NOTES.  Must run after every mount has been emitted
#   except the binary masks (the masked names come from _MASKED_BINS).
_bwrap_context_render() {
    local _tool="$1" _dest_file="$2" _nl=$'\n'
    local _t="" _d _key _mode _line _n _c _tab=$'\t' _gn _acc _p

    _bwrap_context_collect

    local -a _sorted=()
    while IFS= read -r -d '' _d; do
        _sorted+=("${_d}")
    done < <(printf '%s\0' "${_CTX_DESTS[@]+"${_CTX_DESTS[@]}"}" | LC_ALL=C sort -z)

    # Home rows are grouped by (parent directory, mode).  System mounts are
    # collapsed; a mount outside $HOME that is not read-only, or not part of
    # the system trees, is listed on its own.
    local -a _gkeys=() _sys=() _etc=() _other=()
    declare -A _gnames=() _gcount=() _gfirst=() _seen=()
    local _par
    for _d in "${_sorted[@]+"${_sorted[@]}"}"; do
        [[ -n "${_d}" ]] || continue
        _mode="${_CTX_MODE["${_d}"]}"
        [[ "${_mode}" == hidden ]] && continue
        case "${_d}" in
            "${_CTX_HOME}") continue ;;
            "${_CTX_HOME}"/*)
                _par="${_d%/*}"
                _key="${_par}${_tab}${_mode}"
                if [[ -z "${_gcount["${_key}"]:-}" ]]; then
                    _gkeys+=("${_key}")
                    _gcount["${_key}"]=0
                    _gnames["${_key}"]=""
                    _gfirst["${_key}"]="${_d}"
                fi
                _gnames["${_key}"]+="${_gnames["${_key}"]:+,}${_d##*/}"
                _c="${_gcount["${_key}"]}"
                _gcount["${_key}"]=$((_c + 1))
                ;;
            /tmp)
                [[ "${_mode}" == tmpfs ]] || _other+=("${_d}")
                ;;
            /sys/*)
                [[ "${_mode}" == ro ]] || _other+=("${_d}")
                ;;
            /usr | /bin | /sbin | /lib | /lib64)
                if [[ "${_mode}" == rw || "${_mode}" == copy ]]; then
                    _other+=("${_d}")
                else
                    _sys+=("${_d}")
                fi
                ;;
            /usr/* | /etc/*)
                if [[ "${_mode}" != ro ]] || _bwrap_context_under_writable "${_d}"; then
                    _other+=("${_d}")
                elif [[ "${_d}" == /etc/* ]]; then
                    _n="${_d#/etc/}"
                    _n="${_n%%/*}"
                    if [[ -z "${_seen["etc:${_n}"]:-}" ]]; then
                        _seen["etc:${_n}"]=1
                        _etc+=("${_n}")
                    fi
                fi
                ;;
            *) _other+=("${_d}") ;;
        esac
    done

    _t+="# Sandbox context${_nl}${_nl}"
    _t+="This session runs inside a bubblewrap (bwrap) sandbox started by \`${_tool}\`"
    _t+=" at $(date -u +%Y-%m-%dT%H:%M:%SZ)."
    _t+=" This file describes this session; trust it over assumptions about the host.${_nl}${_nl}"

    _t+="## What this means${_nl}${_nl}"
    _t+="- \`\$HOME\` (~ = ${_CTX_HOME//${_CTX_BAD}/?}) is an empty tmpfs. Only the paths listed below exist in it;"
    _t+=" anything else you write there is lost when the session ends."
    _t+=" It is backed by RAM (up to half of the host's memory, like \`/tmp\`), so keep large files,"
    _t+=" downloads and environments in the working directory, not here.${_nl}"
    _t+="- Read-only files under \`\$HOME\` that look like links are bind mounts, not hard links."
    _t+=" The launcher resolves host symlinks and mounts the target at the expected path,"
    _t+=" so a path can be a read-only mount of a file that is a symlink on the host,"
    _t+=" and two paths can show the same inode."
    _t+=" \`findmnt -T <path>\` shows the source and \`ro\`/\`rw\`.${_nl}"
    _t+="- Edit such a file at its source (for example a dotfiles repository), not at the mount point,"
    _t+=" and only if the source is mounted read-write below."
    _t+=" \"Read-only file system\" on a mount point is expected.${_nl}"
    _t+="- \`ln -s\` creates ordinary symlinks, in writable locations only.${_nl}"
    if [[ "${_NET_CONFIGURED}" -eq 1 && "${_NET_PRIVATE}" -eq 1 ]]; then
        _t+="- The network is private to this sandbox (see Network below)."
    else
        _t+="- The network is shared with the host."
    fi
    _t+=" Host processes are not visible (private PID namespace)."
    _t+=" There are no SSH or GPG agents and no sudo.${_nl}${_nl}"

    _bwrap_context_mode_at "${_PWD}"
    case "${_CTX_AT}" in
        rw) _acc="read-write" ;;
        ro) _acc="read-only" ;;
        copy) _acc="a writable copy (lost at exit)" ;;
        tmpfs) _acc="an empty tmpfs (lost at exit)" ;;
        *) _acc="not mounted" ;;
    esac
    _t+="## Working directory${_nl}${_nl}"
    _t+="\`$(_bwrap_context_display "${_PWD}")\`, ${_acc}."
    if [[ -n "${_GIT_ROOT}" ]]; then
        if [[ "${_PWD}" == "${_GIT_ROOT}" ]]; then
            _t+=" It is the root of a git repository, which is mounted whole;"
        else
            _t+=" It is inside the git repository \`$(_bwrap_context_display "${_GIT_ROOT}")\`, which is mounted whole;"
        fi
        _t+=" sibling directories of the repository are not mounted."
    else
        _t+=" It is not a git repository, so only this directory is mounted."
    fi
    _t+="${_nl}${_nl}"

    _CTX_NET=""
    [[ "${_NET_CONFIGURED}" -ne 1 ]] || _bwrap_context_network
    _t+="${_CTX_NET}"

    _t+="## Mounts${_nl}${_nl}"
    _t+="\`rw\` is the real host files (often NFS): changes persist and show on the host at once."
    _t+=" \`ro\` is read-only. \`copy\` is a writable copy of a host file: changes are lost at exit."
    _t+=" \`tmpfs\` is empty and lost at exit, except the mounts listed under it.${_nl}${_nl}"

    _t+="### Under \`\$HOME\`${_nl}${_nl}"
    _t+="| Path | Access |${_nl}| --- | --- |${_nl}"
    if [[ ${#_gkeys[@]} -eq 0 ]]; then
        _t+="| (none) | |${_nl}"
    else
        while IFS= read -r -d '' _key; do
            _mode="${_key##*"${_tab}"}"
            if [[ "${_gcount["${_key}"]}" -eq 1 ]]; then
                _d="${_gfirst["${_key}"]}"
                _line="| \`$(_bwrap_context_display "${_d}")\` | $(_bwrap_context_access "${_mode}")"
                if [[ "${_mode}" == link ]]; then
                    _line+=" to \`$(_bwrap_context_display "${_CTX_SRC["${_d}"]}")\`"
                elif [[ -n "${_CTX_SRC["${_d}"]}" && "${_CTX_SRC["${_d}"]}" != "${_d}" ]]; then
                    _line+=" (host source \`$(_bwrap_context_display "${_CTX_SRC["${_d}"]}")\`)"
                fi
            else
                _par="${_key%"${_tab}"*}"
                _gn="${_gnames["${_key}"]}"
                _line="| \`$(_bwrap_context_display "${_par}")/{${_gn//${_CTX_BAD}/?}}\` | $(_bwrap_context_access "${_mode}")"
            fi
            _t+="${_line} |${_nl}"
        done < <(printf '%s\0' "${_gkeys[@]}" | LC_ALL=C sort -z)
    fi
    _t+="${_nl}"

    _t+="### Elsewhere${_nl}${_nl}"
    if [[ ${#_sys[@]} -gt 0 ]]; then
        _line=""
        for _d in "${_sys[@]}"; do _line+="${_line:+, }\`${_d}\`"; done
        _t+="- System, read-only: ${_line}.${_nl}"
    fi
    if [[ ${#_etc[@]} -gt 0 ]]; then
        _line=""
        for _n in "${_etc[@]}"; do _line+="${_line:+, }\`${_n//${_CTX_BAD}/?}\`"; done
        _t+="- \`/etc\`, read-only, selected entries only: ${_line}.${_nl}"
    fi
    for _d in "${_other[@]+"${_other[@]}"}"; do
        _t+="- \`$(_bwrap_context_display "${_d}")\`: $(_bwrap_context_access "${_CTX_MODE["${_d}"]}").${_nl}"
    done
    if [[ -n "${PKG_CACHE_DIR}" ]]; then
        _t+="- Package caches: \`PIXI_CACHE_DIR\`, \`UV_CACHE_DIR\`, \`PIP_CACHE_DIR\` and \`RUFF_CACHE_DIR\` point into"
        _t+=" \`$(_bwrap_context_display "${PKG_CACHE_DIR}")\`, on the host's local disk. It outlives the session, is shared by your"
        _t+=" sandboxes on this host and is separate from the host's own caches; a new directory is started"
        _t+=" about every two weeks. If \`pixi install\` fails with \"failed to link ... No such file or"
        _t+=" directory\", a cached package is damaged: run \`pixi clean cache\`.${_nl}"
    fi
    _bwrap_context_mode_at /tmp
    if [[ "${_CTX_AT}" == tmpfs ]]; then
        _t+="- \`/tmp\` is a private tmpfs (lost at exit, backed by RAM)."
    else
        _t+="- \`/tmp\` is NOT private here (see its mount above): what you write there may persist on the host."
    fi
    _t+=" \`/proc\` and \`/dev\` are private to the sandbox unless listed above.${_nl}${_nl}"

    _t+="## Not available${_nl}${_nl}"
    _line=""
    for _n in .ssh .gnupg .aws .kube .docker .netrc .config/gh .bashrc .bash_profile .zshrc .profile; do
        _p="${_CTX_HOME}/${_n}"
        _bwrap_context_touched "${_p}" || _line+="${_line:+, }\`~/${_n}\`"
    done
    _t+="- Not mounted: everything under \`\$HOME\` that is not listed above"
    [[ -z "${_line}" ]] || _t+=", for example ${_line}"
    _t+=".${_nl}"
    _line=""
    for _n in "${_MASKED_BINS[@]}"; do _line+="${_line:+, }\`${_n}\`"; done
    _t+="- Disabled (replaced by an empty file, so they fail when run): ${_line}.${_nl}"
    _t+="${_nl}"

    _t+="## Environment${_nl}${_nl}"
    local -a _names=()
    local _entry
    for _entry in ${SANDBOX_ENV[@]+"${SANDBOX_ENV[@]}"}; do
        _names+=("${_entry%%=*}")
    done
    if [[ ${#_names[@]} -gt 0 ]]; then
        _line=""
        while IFS= read -r _n; do _line+="${_line:+, }\`${_n}\`"; done \
            < <(printf '%s\n' "${_names[@]}" | LC_ALL=C sort -u)
        _t+="Variables passed in from the host (names only): ${_line}.${_nl}"
    else
        _t+="No host variables are passed in beyond the standard ones (HOME, USER, PATH, TERM).${_nl}"
    fi
    _t+="\`BWRAP_SANDBOX=${_tool}\` and \`BWRAP_SANDBOX_CONTEXT=${_dest_file}\` identify this sandbox.${_nl}"

    if [[ ${#SANDBOX_CONTEXT_NOTES[@]} -gt 0 ]]; then
        _t+="${_nl}## Notes for ${_tool}${_nl}${_nl}"
        for _line in "${SANDBOX_CONTEXT_NOTES[@]}"; do
            _t+="- ${_line}${_nl}"
        done
    fi

    _SANDBOX_CONTEXT_TEXT="${_t}"
}

# build_sandbox_context TOOL
#   Generate the context file for launcher TOOL and emit its mount.  Call it
#   after every other mount builder and after build_env_vars and the tool's
#   own environment builder (it lists SANDBOX_ENV), and before
#   build_binary_masks.  Always pins the pixi home read-only first; otherwise
#   does nothing under --no-sandbox-context.  Sets
#   SANDBOX_CONTEXT_PATH (and _SANDBOX_CONTEXT_TEXT) when the file is mounted.
build_sandbox_context() {
    local _tool="$1"
    local _dir="${_HOME}/.sandbox" _file="${_HOME}/.sandbox/AGENTS.md"
    pin_pixi_home_read_only
    SANDBOX_CONTEXT_PATH=""
    [[ "${SANDBOX_CONTEXT_ENABLED}" -eq 1 ]] || return 0

    if _bwrap_dest_in_args "${_dir}"; then
        echo "Warning: ${_dir} is already used by another mount; the sandbox context file is not provided." >&2
        return 0
    fi

    _bwrap_context_render "${_tool}" "${_file}"

    bwrap_fd_from_data "sandbox context file, mounted at ${_file}" "${_SANDBOX_CONTEXT_TEXT}"
    BWRAP_ARGS+=(
        --dir "${_dir}"
        --ro-bind-data "${_BWRAP_FD}" "${_file}"
    )
    SANDBOX_ENV+=(
        "BWRAP_SANDBOX=${_tool}"
        "BWRAP_SANDBOX_CONTEXT=${_file}"
    )
    # shellcheck disable=SC2034  # read by the launchers' context loaders
    SANDBOX_CONTEXT_PATH="${_file}"
}

# _bwrap_json_quote STRING
#   Print STRING as a JSON string.  Return 1 (printing nothing) when STRING
#   holds a control character.
_bwrap_json_quote() {
    local _s="$1"
    [[ "${_s}" =~ [[:cntrl:]] ]] && return 1
    _s="${_s//\\/\\\\}"
    _s="${_s//\"/\\\"}"
    printf '"%s"' "${_s}"
}

# _bwrap_toml_string STRING
#   Print STRING as a single-line TOML basic string.  Return 1 (printing
#   nothing) when STRING holds a control character other than newline or tab.
_bwrap_toml_string() {
    local _s="$1"
    _s="${_s//$'\r'/}"
    _s="${_s//\\/\\\\}"
    _s="${_s//\"/\\\"}"
    _s="${_s//$'\n'/\\n}"
    _s="${_s//$'\t'/\\t}"
    [[ "${_s}" =~ [[:cntrl:]] ]] && return 1
    printf '"%s"' "${_s}"
}

# ═══════════════════════════════════════════════════════════════════
# File descriptor relay
# ═══════════════════════════════════════════════════════════════════
# bwrap reads some files from descriptors: --file FD for writable copies of
# credentials and config, --ro-bind-data FD for generated files such as the
# sandbox context.  The launcher does not open them itself, because bwrap is
# started by pasta (see "Network isolation"), and pasta closes every
# descriptor above 2 that it inherits.  The launcher only reserves the
# numbers and records where each one's content comes from.  A short fixed
# bash script, the relay, runs where bwrap used to (as pasta's command), opens
# each descriptor at its reserved number and execs bwrap.  Sources:
#   file PATH  the relay opens PATH read-only.
#   data       generated text, carried in the environment variable
#              _BWRAP_FD_DATA_<N>; the relay turns it into a here-string
#              (which appends one newline) and unsets the variable before
#              exec'ing bwrap.  Not for secrets: the variable stays in
#              pasta's environment for the whole session.
# Two more entries are used by the network log (see "Network log"), before
# the others:
#   note TEXT  the relay prints TEXT on the descriptor (a marker on stderr).
#   append PATH  the relay opens PATH for appending on the descriptor (the
#              user's stderr again).
#   spawn PY HELPER LISTEN UPSTREAM UDPFD TCPFD  the relay starts the DNS
#              relay (`PY -I -S HELPER dns LISTEN UPSTREAM <relay pid> UDPFD
#              TCPFD`) in the background, its output on the descriptor, and
#              waits until it listens (it says so on descriptor 3; a Python
#              start, some tens of milliseconds), at most 0.25 s, so the
#              first lookups are logged too.  UDPFD and TCPFD are sockets
#              already bound (slirp4netns) or "-" (pasta: the relay binds);
#              the relay closes its own copies afterwards.
# With pasta the outbound filter (see "Outbound filter") adds one more:
#   nft NFT    the relay loads the ruleset in _BWRAP_NET_FILTER with
#              `NFT -f -`, its output on the descriptor, and stops (126) if
#              that fails.
# Every walker of _BWRAP_FD_RELAY (_bwrap_fd_data_numbers, print_dry_run)
# must step over exactly as many words per entry as the shim shifts: data 2,
# spawn 8, the rest 3.

# _bwrap_fd_check_room
#   Exit 1 when the reserved numbers would reach _NET_FD_DNS_UDP, above which
#   the DNS relay's pre-bound sockets and then the slirp4netns launch
#   (_NET_FD_*, 90-99) keep their own descriptors.
_bwrap_fd_check_room() {
    if [[ ${_BWRAP_FD_NEXT} -ge ${_NET_FD_DNS_UDP} ]]; then
        echo "Error: too many files to pass to the sandbox by descriptor." >&2
        exit 1
    fi
}

# bwrap_fd_from_file PATH
#   Reserve a descriptor that the relay opens on PATH and set _BWRAP_FD to its
#   number.  Exits 1 when PATH cannot be read now.
bwrap_fd_from_file() {
    local _path="$1"
    if [[ ! -f "${_path}" || ! -r "${_path}" ]]; then
        echo "Error: cannot read '${_path}'." >&2
        exit 1
    fi
    _bwrap_fd_check_room
    _BWRAP_FD="${_BWRAP_FD_NEXT}"
    _BWRAP_FD_NEXT=$((_BWRAP_FD_NEXT + 1))
    _BWRAP_FD_RELAY+=("${_BWRAP_FD}" file "${_path}")
}

# bwrap_fd_from_data LABEL TEXT
#   Reserve a descriptor that the relay fills with TEXT and a newline, and set
#   _BWRAP_FD to its number.  LABEL describes the content in --dry-run output.
#   The kernel limits one environment string to 128 KiB, so TEXT must be
#   shorter than that.
bwrap_fd_from_data() {
    local _label="$1" _text="$2"
    if [[ ${#_text} -gt 120000 ]]; then
        echo "Error: the ${_label} is too large to pass to the sandbox (${#_text} characters)." >&2
        exit 1
    fi
    _bwrap_fd_check_room
    _BWRAP_FD="${_BWRAP_FD_NEXT}"
    _BWRAP_FD_NEXT=$((_BWRAP_FD_NEXT + 1))
    _BWRAP_FD_RELAY+=("${_BWRAP_FD}" data)
    _BWRAP_FD_DATA["${_BWRAP_FD}"]="${_text}"
    _BWRAP_FD_LABEL["${_BWRAP_FD}"]="${_label}"
}

# The environment loader, run by launch_sandbox as
#   exec -c bash --norc -c "${_BWRAP_ENV_LOADER}" env-loader FD COMMAND ARGS...
# exports each NUL-terminated NAME=VALUE read from FD, closes FD and execs
# COMMAND, so the values never appear on a command line.
# shellcheck disable=SC2016  # expanded by the loader, not here
_BWRAP_ENV_LOADER='
_fd="$1"
shift
while IFS= read -r -d "" -u "${_fd}" _kv; do
    export "${_kv}"
done
exec {_fd}<&-
unset _fd _kv
exec "$@"
'

# The relay, run as
#   bash --norc -c "${_BWRAP_FD_RELAY_SHIM}" bwrap-fd-relay ENTRY... -- COMMAND ARGS...
# with each ENTRY either `N file PATH` or `N data`.  N is checked to be a
# number before it reaches eval; PATH and the data are only expanded there,
# never pasted into the evaluated text.  bash exports SHLVL to the command it
# execs, so it is unset; PWD is overridden by bwrap's --setenv.
# shellcheck disable=SC2016  # expanded by the relay, not here
_BWRAP_FD_RELAY_SHIM='
while [[ $# -gt 0 && "$1" != -- ]]; do
    if [[ ! "$1" =~ ^[0-9]+$ ]]; then
        echo "$0: bad descriptor number: $1" >&2
        exit 126
    fi
    case "$2" in
        file)
            eval "exec $1<\"\$3\"" || { echo "$0: cannot open $3" >&2; exit 126; }
            shift 3
            ;;
        data)
            _v="_BWRAP_FD_DATA_$1"
            eval "exec $1<<<\"\${!_v}\"" || { echo "$0: cannot fill descriptor $1" >&2; exit 126; }
            unset "${_v}"
            shift 2
            ;;
        note)
            printf "%s\n" "$3" >&"$1"
            shift 3
            ;;
        append)
            eval "exec $1>>\"\$3\"" || { echo "$0: cannot open $3" >&2; exit 126; }
            shift 3
            ;;
        spawn)
            coproc _bwrap_dns { exec "$3" -I -S "$4" dns "$5" "$6" "$$" "$7" "$8" 3>&1 1>&"$1" 2>&"$1" < /dev/null; }
            read -r -t 0.25 _v <&"${_bwrap_dns[0]}"
            eval "exec ${_bwrap_dns[0]}<&- ${_bwrap_dns[1]}>&-"
            # Pre-bound sockets: the relay has its own copies, so close ours
            # rather than leak listening sockets into the sandbox.
            [[ "$7" == - ]] || eval "exec $7<&- $8<&-"
            shift 8
            ;;
        nft)
            "$3" -f - <<< "${_BWRAP_NET_FILTER}" >&"$1" 2>&"$1" || {
                echo "$0: the outbound filter could not be loaded ($3); --net-allow-all starts without it" >&2
                exit 126
            }
            shift 3
            ;;
        *)
            echo "$0: bad relay entry: $2" >&2
            exit 126
            ;;
    esac
done
shift
unset _v SHLVL _BWRAP_NET_FILTER
exec "$@"
'

# resolve_bash_bin
#   Print the bash that runs the relay: /usr/bin/bash or /bin/bash (labelled
#   shell_exec_t, so SELinux moves it out of pasta's domain), else the bash
#   running this script.
resolve_bash_bin() {
    local _b
    for _b in /usr/bin/bash /bin/bash "${BASH}"; do
        if [[ -n "${_b}" && -x "${_b}" ]]; then
            echo "${_b}"
            return 0
        fi
    done
    echo "Error: cannot locate bash for the descriptor relay." >&2
    exit 1
}

# _bwrap_fd_data_numbers
#   Set _BWRAP_FD_DATA_NUMS to the numbers of the data descriptors, in the
#   order they were reserved.
_BWRAP_FD_DATA_NUMS=()
_bwrap_fd_data_numbers() {
    local _r=0
    _BWRAP_FD_DATA_NUMS=()
    while [[ ${_r} -lt ${#_BWRAP_FD_RELAY[@]} ]]; do
        case "${_BWRAP_FD_RELAY[$((_r + 1))]}" in
            data)
                _BWRAP_FD_DATA_NUMS+=("${_BWRAP_FD_RELAY[${_r}]}")
                _r=$((_r + 2))
                ;;
            # Must match the shim's `shift` for spawn (see
            # _BWRAP_FD_RELAY_SHIM); tests/test_fd_relay.py checks the two.
            spawn) _r=$((_r + 8)) ;;
            *) _r=$((_r + 3)) ;;
        esac
    done
}

# ═══════════════════════════════════════════════════════════════════
# Shared launch functions
# ═══════════════════════════════════════════════════════════════════

# Resolve the `env` binary to an absolute path, immune to PATH shadowing.
#
# env is the very first program in the exec chain used by launch_sandbox;
# if it is shadowed (e.g., by a user script earlier on PATH named "env"),
# nothing downstream — bwrap, the tool itself — gets a chance to run
# correctly.  Users almost never have a legitimate reason to provide a
# local override of `env`, so we prefer the canonical /usr/bin/env.
#
# Resolution order:
#   1. /usr/bin/env if it exists and is executable (FHS-mandated location,
#      present on every Linux distro this script targets).
#   2. Fallback to `command -v env` for exotic systems (NixOS, etc.).
#      Note: this fallback IS susceptible to PATH shadowing — but if the
#      canonical location is absent, we have no better option.
#
# Echoes the resolved path to stdout.  Exits with an error if neither
# strategy finds an executable env.
resolve_env_bin() {
    if [[ -x /usr/bin/env ]]; then
        echo /usr/bin/env
        return 0
    fi
    local _env_bin
    _env_bin="$(command -v env 2> /dev/null || true)"
    if [[ -n "${_env_bin}" ]] && [[ -x "${_env_bin}" ]]; then
        echo "${_env_bin}"
        return 0
    fi
    echo "Error: cannot locate the 'env' binary (/usr/bin/env missing and no env on PATH)." >&2
    exit 1
}

# resolve_trusted_bin NAME
#   Echo the absolute path of the program NAME to run, for the two programs
#   that the launcher or the token passthrough helper starts on the host
#   outside the sandbox: bwrap and uv.
#
#   The program is NOT looked up on PATH: the sandbox mounts directories a user
#   can write to (for example ~/.npm), so a "bwrap" or "uv" earlier on PATH
#   could replace the program on the next launch.  Instead:
#     1. /opt/nsls2/bin/NAME, an optional administrator-managed build, if it
#        exists;
#     2. otherwise the distribution's /usr/bin/NAME.
#   The resolved file must be owned by root and not writable by group or
#   others; anything else is refused.  Exits with an error otherwise (inside
#   $(...) that ends only the subshell, so callers add `|| exit 1`).
#
#   The checks use /usr/bin/readlink and /usr/bin/stat by absolute path: a
#   readlink or stat found through PATH could be planted in a user-writable
#   directory and report a fabricated owner and mode.
resolve_trusted_bin() {
    local _name="$1" _cand _real _stat _owner _mode
    local _readlink=/usr/bin/readlink _stat_bin=/usr/bin/stat
    if [[ ! -x "${_readlink}" || ! -x "${_stat_bin}" ]]; then
        echo "Error: ${_readlink} and ${_stat_bin} are required to validate ${_name}." >&2
        exit 1
    fi
    for _cand in "/opt/nsls2/bin/${_name}" "/usr/bin/${_name}"; do
        [[ -e "${_cand}" ]] || continue
        _real="$("${_readlink}" -f "${_cand}")"
        [[ -n "${_real}" && -f "${_real}" && -x "${_real}" ]] || {
            echo "Error: ${_cand} does not resolve to an executable file." >&2
            exit 1
        }
        _stat="$("${_stat_bin}" -c '%u %a' "${_real}")"
        _owner="${_stat% *}"
        _mode="${_stat#* }"
        if [[ "${_owner}" != "0" ]] || (((8#${_mode} & 8#022) != 0)); then
            echo "Error: ${_real} must be owned by root and not writable by group or others (owner uid ${_owner}, mode ${_mode})." >&2
            exit 1
        fi
        echo "${_real}"
        return 0
    done
    echo "Error: cannot locate ${_name} (/opt/nsls2/bin/${_name} and /usr/bin/${_name} are missing)." >&2
    exit 1
}

# resolve_bwrap_bin
#   Echo the absolute path of the bwrap binary to run (see resolve_trusted_bin).
resolve_bwrap_bin() {
    resolve_trusted_bin bwrap
}

# _bwrap_flag_arity FLAG
#   Set _BWRAP_FLAG_ARITY to the number of value arguments that bwrap flag
#   FLAG consumes (0, 1, or 2).  Used to walk BWRAP_ARGS (print_dry_run,
#   build_extra_path_mounts) grouping flags with their values WITHOUT
#   guessing from the value's leading characters — a path value that happens
#   to start with "--" (e.g. a user-supplied --ro-path) must not be mistaken
#   for a new flag.  Only the flags this library actually emits are listed;
#   the default of 1 is a safe fallback for any single-value flag.  Sets a
#   global rather than echoing so the walks do not fork once per argument.
_BWRAP_FLAG_ARITY=1
_bwrap_flag_arity() {
    case "$1" in
        --unshare-* | --share-net | --die-with-parent | --new-session | \
            --clearenv | --as-pid-1)
            _BWRAP_FLAG_ARITY=0
            ;;
        --ro-bind | --ro-bind-try | --bind | --bind-try | --dev-bind | \
            --dev-bind-try | --symlink | --setenv | \
            --file | --bind-data | --ro-bind-data)
            _BWRAP_FLAG_ARITY=2
            ;;
        --dir | --tmpfs | --proc | --dev | --unsetenv | --chdir | --hostname)
            _BWRAP_FLAG_ARITY=1
            ;;
        *)
            _BWRAP_FLAG_ARITY=1
            ;;
    esac
}

# _is_secret_env_name NAME
#   Return 0 if NAME looks like it holds a secret (case-insensitive match on
#   KEY, TOKEN, PASSWORD, SECRET or CREDENTIAL).  Used only by print_dry_run
#   to redact printed --setenv values; the real launch path never calls it.
_is_secret_env_name() {
    local _upper="${1^^}"
    case "${_upper}" in
        *KEY* | *TOKEN* | *PASSWORD* | *SECRET* | *CREDENTIAL*) return 0 ;;
        *) return 1 ;;
    esac
}

# _pixi_home_rw_requested
#   Return 0 when --rw-path names the pixi home (a leading ~ is expanded as
#   validate_extra_path does, symlinks are resolved on both sides).
_pixi_home_rw_requested() {
    local _p _real
    _real="$(readlink -f -- "${PIXI_HOME_DIR}")"
    for _p in "${EXTRA_RW_PATHS[@]+"${EXTRA_RW_PATHS[@]}"}"; do
        _p="$(_expand_leading_tilde "${_p}")" || continue
        [[ "$(readlink -f -- "${_p}" 2> /dev/null)" == "${_real}" ]] && return 0
    done
    return 1
}

# pin_pixi_home_read_only
#   Put the read-only pixi home back on top of the mount list.  The caches
#   mounted after build_pixi_mounts are read-write, so a PIXI_HOME inside one of
#   them (for example ~/.npm/pixi), or reached through a symlink, would be
#   writable again.  A later mount covers an earlier one, so the home is mounted
#   at its own path and at its canonical path, and again at every destination
#   where a read-write bind has the pixi home, a directory in it, or a
#   directory above it as its source (for example ~/.npm that is a symlink to
#   ~/.pixi, or to a directory that holds it).  Left alone when --rw-path names
#   the pixi home.
#
#   Called first thing by build_sandbox_context, which every launcher runs after
#   its other mounts and before build_binary_masks: the context file lists the
#   mounts as they end up, and the binary masks, the very last step, still
#   cover the pin.
pin_pixi_home_read_only() {
    local _real _i _src
    local -a _pins=()
    [[ -d "${PIXI_HOME_DIR}" ]] || return 0
    ! _pixi_home_rw_requested || return 0
    _real="$(readlink -f -- "${PIXI_HOME_DIR}")"
    _pins+=(--ro-bind "${PIXI_HOME_DIR}" "${PIXI_HOME_DIR}")
    [[ "${_real}" == "${PIXI_HOME_DIR}" ]] || _pins+=(--ro-bind "${_real}" "${_real}")
    for ((_i = 0; _i + 2 < ${#BWRAP_ARGS[@]}; _i++)); do
        [[ "${BWRAP_ARGS[_i]}" == --bind ]] || continue
        _src="$(readlink -f -- "${BWRAP_ARGS[_i + 1]}" 2> /dev/null || true)"
        # readlink -f prints nothing when a parent of the source does not exist
        # (a directory a dry run has not created): an empty source would match
        # every path below.
        [[ -n "${_src}" ]] || continue
        if [[ "${_src}" == "${_real}" || "${_src}" == "${_real}/"* ]]; then
            _pins+=(--ro-bind "${_src}" "${BWRAP_ARGS[_i + 2]}")
        elif [[ "${_real}" == "${_src}/"* ]]; then
            _pins+=(--ro-bind "${_real}" "${BWRAP_ARGS[_i + 2]}/${_real#"${_src}"/}")
        fi
    done
    BWRAP_ARGS+=("${_pins[@]}")
}

print_dry_run() {
    verify_n2c_state_not_exposed
    verify_n2c_passthrough_not_exposed
    _net_require_configured
    local _BWRAP_BIN _BASH_BIN
    _BWRAP_BIN="$(resolve_bwrap_bin)"
    _BASH_BIN="$(resolve_bash_bin)"

    # Mirror the exact invocation used by launch_sandbox:
    #   exec -c <bash_bin> --norc -c <loader> env-loader <fd>, which exports
    #     <base vars> <SANDBOX_ENV> <relay data>, read from <fd>
    #     [<pasta_bin> <PASTA_ARGS> --]      (pasta backend only)
    #     [<python> -I -c <_NET_NS_IDENTITY>]          (slirp4netns only)
    #     <bash_bin> --norc -c <relay> bwrap-fd-relay <relay entries> --
    #     <bwrap_bin> <BWRAP_ARGS> -- <_TOOL_CMD> <TOOL_ARGS>
    # Values of secret-looking variables (_is_secret_env_name) are printed as
    # REDACTED, on the env line and in --setenv; only the printed text changes.
    # The relay script and its data are shown as placeholders, the data in
    # full after the command.
    printf "exec -c %s --norc -c '<env loader: exports the variables below, read from a pipe>' env-loader FD \\\\\n" "${_BASH_BIN}"
    printf "  HOME=%q \\\\\n"    "${_HOME}"
    printf "  USER=%q \\\\\n"    "${_USER}"
    printf "  LOGNAME=%q \\\\\n" "${_USER}"
    printf "  PATH=%q \\\\\n"    "/usr/bin:/bin"
    local _entry _name
    for _entry in ${SANDBOX_ENV[@]+"${SANDBOX_ENV[@]}"}; do
        _name="${_entry%%=*}"
        if _is_secret_env_name "${_name}"; then
            printf "  %s='REDACTED' \\\\\n" "${_name}"
        else
            printf "  %s=%q \\\\\n" "${_name}" "${_entry#*=}"
        fi
    done
    local _n
    _bwrap_fd_data_numbers
    for _n in ${_BWRAP_FD_DATA_NUMS[@]+"${_BWRAP_FD_DATA_NUMS[@]}"}; do
        printf "  _BWRAP_FD_DATA_%s='<%s, shown below>' \\\\\n" "${_n}" "${_BWRAP_FD_LABEL["${_n}"]}"
    done
    [[ -z "${_NET_FILTER_RULES}" ]] || printf "  _BWRAP_NET_FILTER='<outbound filter, shown below>' \\\\\n"
    local _p=0
    [[ "${_NET_BACKEND}" != pasta ]] || printf "  %s \\\\\n" "${_PASTA_BIN}"
    while [[ "${_NET_BACKEND}" == pasta && ${_p} -lt ${#PASTA_ARGS[@]} ]]; do
        case "${PASTA_ARGS[${_p}]}" in
            -t | -u | -T | -U | -I | --dns-forward | --search | --log-file)
                printf "    %s %q \\\\\n" "${PASTA_ARGS[${_p}]}" "${PASTA_ARGS[$((_p + 1))]}"
                _p=$((_p + 2))
                ;;
            *)
                printf "    %s \\\\\n" "${PASTA_ARGS[${_p}]}"
                _p=$((_p + 1))
                ;;
        esac
    done
    [[ "${_NET_BACKEND}" != pasta ]] || printf "    -- \\\\\n"
    if [[ "${_NET_BACKEND}" == slirp4netns ]]; then
        printf "  %s -I -c '<_NET_NS_IDENTITY from bwrap_sandbox_lib.sh>' \\\\\n" "${_NET_PY_BIN}"
        if [[ "${_NET_DNS_RELAY}" -eq 1 ]]; then
            printf "    --dns %s %s %s %s \\\\\n" "${_NET_DNS_RELAY_ADDR}" \
                "${_NET_DNS_RELAY_PORT}" "${_NET_FD_DNS_UDP}" "${_NET_FD_DNS_TCP}"
        fi
        [[ -z "${_NET_FILTER_RULES}" ]] || printf "    --nft %q \\\\\n" "${_NFT_BIN}"
        printf "    -- \\\\\n"
    fi
    printf "  %s --norc -c '<_BWRAP_FD_RELAY_SHIM from bwrap_sandbox_lib.sh>' bwrap-fd-relay \\\\\n" "${_BASH_BIN}"
    local _r=0
    while [[ ${_r} -lt ${#_BWRAP_FD_RELAY[@]} ]]; do
        if [[ "${_BWRAP_FD_RELAY[$((_r + 1))]}" == file || "${_BWRAP_FD_RELAY[$((_r + 1))]}" == nft ]]; then
            printf "    %s %s %q \\\\\n" "${_BWRAP_FD_RELAY[${_r}]}" "${_BWRAP_FD_RELAY[$((_r + 1))]}" "${_BWRAP_FD_RELAY[$((_r + 2))]}"
            _r=$((_r + 3))
        else
            printf "    %s data \\\\\n" "${_BWRAP_FD_RELAY[${_r}]}"
            _r=$((_r + 2))
        fi
    done
    printf "    -- \\\\\n"
    printf "  %s \\\\\n" "${_BWRAP_BIN}"

    # Print bwrap arguments one flag-plus-values per line.  Each flag's
    # value count comes from _bwrap_flag_arity, so a value beginning with
    # "--" is grouped with its flag instead of being misread as a new flag.
    # Values are %q-quoted so a path containing a quote, space or other
    # special character still yields a valid, pasteable command.
    local i=0 arg _arity _j
    while [[ $i -lt ${#BWRAP_ARGS[@]} ]]; do
        arg="${BWRAP_ARGS[$i]}"
        _bwrap_flag_arity "${arg}"
        _arity="${_BWRAP_FLAG_ARITY}"
        printf "    %q" "${arg}"
        i=$((i + 1))
        for ((_j = 0; _j < _arity && i < ${#BWRAP_ARGS[@]}; _j++)); do
            # Redact the VALUE of secret-looking --setenv variables (only the
            # printed text changes; BWRAP_ARGS keeps the real values).
            if [[ "${arg}" == "--setenv" && "${_j}" -eq 1 ]] &&
                _is_secret_env_name "${BWRAP_ARGS[$((i - 1))]}"; then
                printf " 'REDACTED'"
            else
                printf " %q" "${BWRAP_ARGS[$i]}"
            fi
            i=$((i + 1))
        done
        printf " \\\\\n"
    done
    printf "    --"
    local _cmd_part
    for _cmd_part in "${_TOOL_CMD[@]}"; do printf " %q" "${_cmd_part}"; done
    local _arg
    for _arg in ${TOOL_ARGS[@]+"${TOOL_ARGS[@]}"}; do printf " %q" "${_arg}"; done
    printf "\n"
    [[ "${_NET_BACKEND}" != slirp4netns ]] || _net_slirp_print_dry_run
    _net_log_print_dry_run
    if [[ -n "${_NET_FILTER_RULES}" ]]; then
        printf '\n# Outbound filter, loaded with %s -f - before bwrap starts (_BWRAP_NET_FILTER):\n#\n' "${_NFT_BIN}"
        printf '%s\n' "${_NET_FILTER_RULES}" | sed 's/^/# /; s/ *$//'
    fi
    for _n in ${_BWRAP_FD_DATA_NUMS[@]+"${_BWRAP_FD_DATA_NUMS[@]}"}; do
        printf '\n# Descriptor %s, filled by the relay with the %s:\n#\n' "${_n}" "${_BWRAP_FD_LABEL["${_n}"]}"
        printf '%s\n' "${_BWRAP_FD_DATA["${_n}"]}" | sed 's/^/# /; s/ *$//'
    done
    exit 0
}

# Launch bwrap itself with a scrubbed environment so /proc/1/environ
# does not leak host variables (SSH_AUTH_SOCK, DBUS_SESSION_BUS_ADDRESS, etc.).
#
# Forwarded values (SANDBOX_ENV, which includes API keys, tokens and the
# server password) travel only in environments, never on a command line:
# /proc/<pid>/cmdline is readable by every local user (`ps`), while
# /proc/<pid>/environ is readable only by its owner.  `exec -c` starts
# _BWRAP_ENV_LOADER with an empty environment; the loader reads the NAME=VALUE
# pairs, NUL-separated, from a pipe, exports them and execs the rest.
#
# pasta starts the descriptor relay in the sandbox's network namespace (see
# "Network isolation"; on the host network the relay is exec'd directly); the
# relay opens the descriptors that BWRAP_ARGS refers
# to (see "File descriptor relay") and execs bwrap.
launch_sandbox() {
    verify_n2c_state_not_exposed
    verify_n2c_passthrough_not_exposed
    _net_require_configured
    local _BWRAP_BIN _ENV_BIN _BASH_BIN _n
    _BWRAP_BIN="$(resolve_bwrap_bin)"
    _ENV_BIN="$(resolve_env_bin)"
    _BASH_BIN="$(resolve_bash_bin)"

    local -a _data_env=() _net_prefix=()
    _net_print_report
    _net_log_start
    if [[ "${_NET_BACKEND}" == pasta ]]; then
        _net_prefix=("${_PASTA_BIN}" "${PASTA_ARGS[@]}" --)
    elif [[ "${_NET_BACKEND}" == slirp4netns ]]; then
        _net_prefix=("${_NET_PY_BIN}" -I -c "${_NET_NS_IDENTITY}")
        if [[ "${_NET_DNS_RELAY}" -eq 1 ]]; then
            _net_prefix+=(--dns "${_NET_DNS_RELAY_ADDR}" "${_NET_DNS_RELAY_PORT}"
                "${_NET_FD_DNS_UDP}" "${_NET_FD_DNS_TCP}")
        fi
        [[ -z "${_NET_FILTER_RULES}" ]] || _net_prefix+=(--nft "${_NFT_BIN}")
        _net_prefix+=(--)
    fi
    _bwrap_fd_data_numbers
    for _n in ${_BWRAP_FD_DATA_NUMS[@]+"${_BWRAP_FD_DATA_NUMS[@]}"}; do
        _data_env+=("_BWRAP_FD_DATA_${_n}=${_BWRAP_FD_DATA["${_n}"]}")
    done
    [[ -z "${_NET_FILTER_RULES}" ]] || _data_env+=("_BWRAP_NET_FILTER=${_NET_FILTER_RULES}")

    [[ "${_NET_BACKEND}" != slirp4netns ]] || _net_slirp_start
    # Before stderr goes to the log FIFO below, so the holder never has it.
    _net_hold_start
    if [[ -n "${_NET_LOG_FIFO}" ]]; then
        # pasta's stderr goes to the network log (see "Network log"): a
        # write-only, append descriptor, the only kind SELinux lets pasta
        # keep.  The hold makes the open return at once even if the reader
        # is not yet there; it must not survive into pasta, so it is closed
        # again before the exec.
        local _hold
        exec {_hold}<> "${_NET_LOG_FIFO}"
        exec 2>> "${_NET_LOG_FIFO}"
        exec {_hold}<&-
    fi
    if [[ "${OPENTUI_ALTSCREEN}" -eq 1 ]]; then
        printf '\033[?1049h'
    fi
    local _envfd
    exec {_envfd}< <(printf '%s\0' "HOME=${_HOME}" "USER=${_USER}" "LOGNAME=${_USER}" \
        "PATH=/usr/bin:/bin" ${SANDBOX_ENV[@]+"${SANDBOX_ENV[@]}"} \
        ${_data_env[@]+"${_data_env[@]}"})
    exec -c "${_BASH_BIN}" --norc -c "${_BWRAP_ENV_LOADER}" env-loader "${_envfd}" \
        ${_net_prefix[@]+"${_net_prefix[@]}"} \
        "${_BASH_BIN}" --norc -c "${_BWRAP_FD_RELAY_SHIM}" bwrap-fd-relay \
        ${_BWRAP_FD_RELAY[@]+"${_BWRAP_FD_RELAY[@]}"} -- \
        "${_BWRAP_BIN}" "${BWRAP_ARGS[@]}" -- "${_TOOL_CMD[@]}" ${TOOL_ARGS[@]+"${TOOL_ARGS[@]}"}
}
