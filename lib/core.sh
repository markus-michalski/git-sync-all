#!/bin/bash
# shellcheck shell=bash
################################################################################
# git-sync-all: Core Library
#
# Strict mode, colors, logging, cleanup trap, dependency check, lock file.
# Source this file - do not execute directly.
################################################################################

# Prevent double-sourcing
[[ -n "${_GSA_CORE_LOADED:-}" ]] && return 0
_GSA_CORE_LOADED=1

# ── Strict Mode ──────────────────────────────────────────────────────────────
set -euo pipefail

# ── Global State ─────────────────────────────────────────────────────────────
declare -a _GSA_TEMP_FILES=()
GSA_LOCK_FILE=""
DRY_RUN="${DRY_RUN:-false}"

# ── Temp File Management ─────────────────────────────────────────────────────

# Register a temp file/dir for automatic cleanup on exit
register_temp() {
    _GSA_TEMP_FILES+=("$1")
}

# Create and register a temp file
make_temp_file() {
    local tmp
    tmp=$(mktemp)
    register_temp "$tmp"
    echo "$tmp"
}

# Create and register a temp directory
make_temp_dir() {
    local tmp
    tmp=$(mktemp -d)
    register_temp "$tmp"
    echo "$tmp"
}

# ── Colors ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# Detect color support and disable if not a terminal or --no-color
setup_colors() {
    local color_mode="${SYNC_COLOR:-auto}"

    case "$color_mode" in
        false | no | off | never)
            _disable_colors
            ;;
        true | yes | on | always)
            # Keep colors enabled
            ;;
        auto | *)
            if [[ ! -t 2 ]]; then
                _disable_colors
            fi
            ;;
    esac
}

_disable_colors() {
    RED=''
    GREEN=''
    YELLOW=''
    BLUE=''
    CYAN=''
    BOLD=''
    NC=''
}

# ── Logging (all to stderr) ─────────────────────────────────────────────────
log_error() {
    echo -e "${RED}[ERROR]${NC} $1" >&2
}

log_warn() {
    [[ "${SYNC_VERBOSITY:-1}" -ge 1 ]] && echo -e "${YELLOW}[WARN]${NC}  $1" >&2
    return 0
}

log_info() {
    [[ "${SYNC_VERBOSITY:-1}" -ge 1 ]] && echo -e "${BLUE}[INFO]${NC}  $1" >&2
    return 0
}

log_ok() {
    [[ "${SYNC_VERBOSITY:-1}" -ge 1 ]] && echo -e "${GREEN}[OK]${NC}    $1" >&2
    return 0
}

log_debug() {
    [[ "${SYNC_VERBOSITY:-1}" -ge 2 ]] && echo -e "${CYAN}[DEBUG]${NC} $1" >&2
    return 0
}

log_dry() {
    echo -e "${YELLOW}[DRY-RUN]${NC} Would: $(_safe_text "$1")" >&2
}

# Fatal error: print message and exit
die() {
    log_error "$1"
    exit "${2:-1}"
}

# ── Cleanup Trap ─────────────────────────────────────────────────────────────
_gsa_cleanup() {
    # Remove lock file, only while it still names this process
    if [[ -n "${GSA_LOCK_FILE:-}" && -f "$GSA_LOCK_FILE" ]]; then
        local lock_owner=""
        { lock_owner=$(<"$GSA_LOCK_FILE"); } 2>/dev/null || lock_owner=""
        if [[ "$lock_owner" == "$$" ]]; then
            rm -f "$GSA_LOCK_FILE"
        fi
    fi

    # Remove temp files
    local file
    for file in "${_GSA_TEMP_FILES[@]}"; do
        rm -rf "$file" 2>/dev/null || true
    done
}
trap _gsa_cleanup EXIT INT TERM

# ── Dependency Check ─────────────────────────────────────────────────────────
check_dependencies() {
    if ! command -v git &>/dev/null; then
        die "Required dependency 'git' not found. Please install git."
    fi

    # Check git version for --prune-tags support (requires >= 2.17)
    local git_version_str
    git_version_str=$(git --version)
    local git_major git_minor
    git_major=$(echo "$git_version_str" | grep -oP '\d+' | head -1)
    git_minor=$(echo "$git_version_str" | grep -oP '\d+' | head -2 | tail -1)

    if [[ "$git_major" -lt 2 ]] || { [[ "$git_major" -eq 2 ]] && [[ "$git_minor" -lt 17 ]]; }; then
        log_warn "Git version ${git_major}.${git_minor} detected. Recommend >= 2.17 for --prune-tags support."
    fi

    log_debug "Git version: ${git_major}.${git_minor}"
}

# ── Lock File ────────────────────────────────────────────────────────────────
# One private per-user directory, the same for interactive and cron runs.
_gsa_lock_dir() {
    echo "${XDG_STATE_HOME:-$HOME/.local/state}/git-sync-all"
}

# Print the PID stored in a lock file, or nothing if it is missing or unreadable
_gsa_lock_pid() {
    local pid=""
    { pid=$(<"$1"); } 2>/dev/null || pid=""
    printf '%s' "$pid"
}

_gsa_pid_alive() {
    [[ "$1" =~ ^[0-9]+$ ]] && kill -0 "$1" 2>/dev/null
}

# The lock is a hard link to a private file that already holds the PID, so it
# appears atomically and complete. An existing lock of a dead process is removed
# by one process at a time (the takeover directory), then everyone tries again.
acquire_lock() {
    local lock_dir lock_file takeover tmp_file pid attempt
    lock_dir="$(_gsa_lock_dir)"
    if [[ ! -d "$lock_dir" ]]; then
        { mkdir -p "$lock_dir" && chmod 700 "$lock_dir"; } 2>/dev/null \
            || die "Cannot create lock directory: $lock_dir"
    fi
    lock_file="$lock_dir/git-sync-all.lock"
    takeover="$lock_file.takeover"
    tmp_file="$lock_file.$$"

    if [[ -L "$lock_file" ]]; then
        die "Lock path is a symbolic link: $lock_file. Remove it and try again."
    fi

    rm -f "$tmp_file"
    if ! (
        set -o noclobber
        echo $$ >"$tmp_file"
    ) 2>/dev/null; then
        die "Could not create lock file: $tmp_file"
    fi

    for attempt in {1..20}; do
        if ln "$tmp_file" "$lock_file" 2>/dev/null; then
            rm -f "$tmp_file"
            # Only set after success, so the exit cleanup never removes another run's lock
            GSA_LOCK_FILE="$lock_file"
            log_debug "Lock acquired: $GSA_LOCK_FILE (PID $$)"
            return 0
        fi

        pid="$(_gsa_lock_pid "$lock_file")"
        if _gsa_pid_alive "$pid"; then
            rm -f "$tmp_file"
            die "Another instance is running (PID $pid). Remove $lock_file if stale."
        fi

        if mkdir "$takeover" 2>/dev/null; then
            pid="$(_gsa_lock_pid "$lock_file")"
            if ! _gsa_pid_alive "$pid"; then
                if [[ -e "$lock_file" ]]; then
                    log_warn "Removing stale lock file"
                fi
                rm -f "$lock_file"
            fi
            rmdir "$takeover"
        else
            sleep 0.1 2>/dev/null || sleep 1
        fi
    done

    rm -f "$tmp_file"
    die "Could not acquire lock: $lock_file (remove $takeover if no other instance is running)"
}

# ── Safe Text Output ─────────────────────────────────────────────────────────
# Values from outside (file names, repo names, paths) are printed with
# `echo -e`, which would turn text like \033 into real escape sequences.
# Doubles backslashes and replaces control characters so the text stays literal.
_safe_text() {
    local text="$1"
    text="${text//\\/\\\\}"
    text="${text//[[:cntrl:]]/?}"
    printf '%s' "$text"
}

# Same for values printed with printf '%s', which needs no backslash escaping
_strip_ctrl() {
    local text="$1"
    printf '%s' "${text//[[:cntrl:]]/?}"
}

# ── Environment Setup ────────────────────────────────────────────────────────
setup_environment() {
    setup_colors
    check_dependencies
    acquire_lock
}
