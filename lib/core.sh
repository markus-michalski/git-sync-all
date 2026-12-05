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

# ── Strict Mode and Traps ────────────────────────────────────────────────────
# Both live in gsa_init (further down), not here: sourcing a library must not
# change the caller's shell options or traps. The entry point calls gsa_init as
# its first step.

# ── Global State ─────────────────────────────────────────────────────────────
declare -a _GSA_TEMP_FILES=()
GSA_LOCK_FILE=""
# Run scratch directory (set by setup_environment). Short-lived files go here so
# the EXIT cleanup removes them even when they are created in a subshell.
GSA_SCRATCH_DIR=""
DRY_RUN="${DRY_RUN:-false}"

# ── Temp File Management ─────────────────────────────────────────────────────

# Register a path for removal by the EXIT cleanup. Call it in the main shell: a
# registration made inside a command substitution (x=$(...)) or any subshell
# lands in that subshell's copy of the array, which the EXIT trap never sees, so
# the path would leak. Hence the "x=$(mktemp); register_temp x" pattern rather
# than a helper that both creates and echoes.
register_temp() {
    _GSA_TEMP_FILES+=("$1")
}

# Create a short-lived scratch file (for capturing a command's stderr, say).
# During a run it lives in the run scratch directory, which is registered once in
# the main shell, so an aborted run's EXIT cleanup removes the directory and
# everything in it — even files a command-substitution subshell created, where
# per-file registration would not reach the parent. Without a scratch directory
# (functions called directly in tests) it is a plain temp file; callers remove
# it on every normal path, and no run is in progress to abort.
_gsa_scratch_file() {
    if [[ -n "${GSA_SCRATCH_DIR:-}" ]]; then
        mktemp "${GSA_SCRATCH_DIR}/scratch.XXXXXX"
    else
        mktemp
    fi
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

# Warning that must not disappear in quiet mode (a data-integrity notice, not
# progress chatter), e.g. a repository that would be silently ignored.
log_warn_always() {
    printf '%b[WARN]%b  %s\n' "${YELLOW:-}" "${NC:-}" "$1" >&2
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

# ── Interactive Input ────────────────────────────────────────────────────────
# Prompts read from a real terminal in normal use. Setting GSA_PROMPT_INPUT to
# a file both marks the run interactive and feeds the keystrokes, so the prompt
# code can be exercised in tests without a controlling terminal. Most prompts
# open the file anew, so they get one answer per run (quit or skip at the first
# one); offer_cleanup_untracked puts the redirect on its loop over the repos and
# reads one answer per repository from a single open. It is a test seam and not
# a user setting.
_gsa_prompt_input() { printf '%s' "${GSA_PROMPT_INPUT:-/dev/tty}"; }
_gsa_interactive() { [[ -n "${GSA_PROMPT_INPUT:-}" || -t 0 ]]; }

# ── Network Calls ────────────────────────────────────────────────────────────
# Runs a command that talks to a remote (git fetch/pull/push, gh) with a time
# limit, and without credential prompts when nobody can answer them.
#   - SYNC_NET_TIMEOUT seconds (default 60, 0 = no limit). A timed-out call
#     exits 124 and says so on stderr, so callers can show the reason.
#   - Without a terminal: GIT_TERMINAL_PROMPT=0 and ssh BatchMode, so a missing
#     credential fails at once instead of waiting for input.
#   - With a terminal the command stays in the foreground process group
#     (`--foreground`), so passphrase and password prompts can still be answered
#     and Ctrl-C reaches it. In that mode only the command itself is signalled,
#     not its children, so a `-k` follow-up kills a command that ignores TERM.
#   - The ssh command is extended with BatchMode, never replaced: an exported
#     GIT_SSH_COMMAND, otherwise the repository's core.sshCommand. It is left
#     alone when GIT_SSH is set or the command is not OpenSSH (plink and the like
#     do not know -o).
# Without a working `timeout` (stock macOS) the call runs unbounded; `gtimeout`
# from coreutils is used when present.

# Finds a coreutils-style timeout command once and remembers what it supports in
# _GSA_TIMEOUT_BIN (empty = none), _GSA_TIMEOUT_FG (--foreground) and
# _GSA_TIMEOUT_K (-k). The probe rejects look-alikes such as the Windows
# timeout.exe (a pause command) and BusyBox builds without the options.
# validate_config resolves it in the main shell; a call from a subshell resolves
# again for itself, so unset the variables to force a new probe.
_gsa_timeout_resolve() {
    [[ -n "${_GSA_TIMEOUT_BIN+x}" ]] && return 0
    _GSA_TIMEOUT_BIN="" _GSA_TIMEOUT_FG=false _GSA_TIMEOUT_K=false
    local candidate
    for candidate in timeout gtimeout; do
        if command -v "$candidate" &>/dev/null && "$candidate" 1 true &>/dev/null; then
            _GSA_TIMEOUT_BIN="$candidate"
            "$candidate" --foreground 1 true &>/dev/null && _GSA_TIMEOUT_FG=true
            "$candidate" -k 1 1 true &>/dev/null && _GSA_TIMEOUT_K=true
            return 0
        fi
    done
    log_debug "No timeout command found: remote calls run without a time limit"
}

# Prints the name of the timeout command, or fails when there is none.
_gsa_timeout_bin() {
    _gsa_timeout_resolve
    [[ -n "$_GSA_TIMEOUT_BIN" ]] || return 1
    echo "$_GSA_TIMEOUT_BIN"
}

# Prints "<ssh command> -o BatchMode=yes" for an OpenSSH client, nothing for
# anything else (plink and the like do not know -o).
_gsa_ssh_batch() {
    local cmd="$1" first
    # First word of the command; a quoted path may contain spaces
    case "$cmd" in
        \"*)
            first="${cmd#\"}"
            first="${first%%\"*}"
            ;;
        \'*)
            first="${cmd#\'}"
            first="${first%%\'*}"
            ;;
        *) first="${cmd%% *}" ;;
    esac
    first="${first##*/}"
    first="${first##*\\}"
    # Wrappers (env VAR=x ssh) and other clients deliberately get no BatchMode.
    case "${first,,}" in
        ssh | ssh.exe) echo "$cmd -o BatchMode=yes" ;;
    esac
}

_gsa_net() {
    local limit="${SYNC_NET_TIMEOUT:-60}"
    local -a bound=()
    local interactive=false
    _gsa_interactive && interactive=true

    if [[ "$limit" != "0" ]]; then
        _gsa_timeout_resolve
        if [[ -z "$_GSA_TIMEOUT_BIN" ]]; then
            :
        elif [[ "$interactive" == "true" && "$_GSA_TIMEOUT_FG" != "true" ]]; then
            # Without --foreground a prompt on the terminal would be stopped, so
            # a limit is not worth it here.
            log_debug "timeout has no --foreground: running without a time limit"
        else
            bound=("$_GSA_TIMEOUT_BIN")
            [[ "$_GSA_TIMEOUT_K" == "true" ]] && bound+=(-k 10)
            [[ "$interactive" == "true" ]] && bound+=(--foreground)
            bound+=("$limit")
        fi
    fi

    local rc=0
    if [[ "$interactive" == "true" ]]; then
        ${bound[@]+"${bound[@]}"} "$@" || rc=$?
    else
        local ssh_cmd=""
        if [[ -n "${GIT_SSH_COMMAND:-}" ]]; then
            ssh_cmd=$(_gsa_ssh_batch "$GIT_SSH_COMMAND")
        elif [[ -z "${GIT_SSH:-}" ]]; then
            local ssh_base
            ssh_base=$(git config --get core.sshCommand 2>/dev/null) || ssh_base=""
            ssh_cmd=$(_gsa_ssh_batch "${ssh_base:-ssh}")
        fi

        if [[ -n "$ssh_cmd" ]]; then
            GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="$ssh_cmd" \
                ${bound[@]+"${bound[@]}"} "$@" || rc=$?
        else
            GIT_TERMINAL_PROMPT=0 \
                ${bound[@]+"${bound[@]}"} "$@" || rc=$?
        fi
    fi

    if [[ "$rc" -eq 124 && ${#bound[@]} -gt 0 ]]; then
        echo "Timed out after ${limit}s: $1 ${2:-}" >&2
    fi
    return "$rc"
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

# On INT/TERM: stop the run with the signal's conventional exit code
# (128 + signal number). The EXIT trap below then runs _gsa_cleanup exactly
# once. Without this, the EXIT-only handler cleaned up but execution resumed
# after the signal, so the run continued and cleanup ran a second time.
_gsa_on_signal() {
    local signum="$1"
    trap - INT TERM # no re-entry while we are already exiting
    exit $((128 + signum))
}

# ── Explicit Initialisation ──────────────────────────────────────────────────
# Turn on strict mode and install the cleanup/signal traps. Called once by the
# entry point as its first step. Kept out of source time so that sourcing a
# library leaves the caller's shell options and traps untouched (issue #13);
# tests that drive functions which rely on these call gsa_init themselves.
gsa_init() {
    set -euo pipefail
    trap _gsa_cleanup EXIT
    trap '_gsa_on_signal 2' INT
    trap '_gsa_on_signal 15' TERM
}

# ── Bash Version Guard ───────────────────────────────────────────────────────
# Namerefs (local -n) are used throughout (sync_all, show_status, show_issues,
# offer_cleanup_untracked, ...) and need Bash 4.3. Fail early with a clear
# message instead of an obscure runtime error on 4.0-4.2. $1/$2 override the
# detected major/minor version (for tests).
_gsa_require_bash() {
    local major="${1:-${BASH_VERSINFO[0]:-0}}"
    local minor="${2:-${BASH_VERSINFO[1]:-0}}"

    if [[ "$major" -lt 4 ]] || { [[ "$major" -eq 4 ]] && [[ "$minor" -lt 3 ]]; }; then
        echo "git-sync-all requires Bash 4.3 or newer (namerefs); found ${major}.${minor} (${BASH_VERSION:-unknown})." >&2
        return 1
    fi

    return 0
}

# ── Dependency Check ─────────────────────────────────────────────────────────
check_dependencies() {
    if ! command -v git &>/dev/null; then
        die "Required dependency 'git' not found. Please install git."
    fi

    # Check git version for --prune-tags support (requires >= 2.17).
    # Parse without `grep -P` (GNU-only): split "git version 2.43.0" on dots
    # with parameter expansion. Also tolerates suffixes such as the macOS
    # "git version 2.39.3 (Apple Git-146)".
    local git_version_str git_rest git_major git_minor
    git_version_str=$(git --version)
    git_rest="${git_version_str#*version }"
    git_major="${git_rest%%.*}"
    git_rest="${git_rest#*.}"
    git_minor="${git_rest%%.*}"

    if [[ "$git_major" =~ ^[0-9]+$ ]] && [[ "$git_minor" =~ ^[0-9]+$ ]]; then
        if [[ "$git_major" -lt 2 ]] || { [[ "$git_major" -eq 2 ]] && [[ "$git_minor" -lt 17 ]]; }; then
            log_warn "Git version ${git_major}.${git_minor} detected. Recommend >= 2.17 for --prune-tags support."
        fi
        log_debug "Git version: ${git_major}.${git_minor}"
    else
        log_debug "Could not parse git version from: ${git_version_str}"
    fi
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

# Short-lived mutex around the checks on the lock file. Where flock(1) exists
# (Linux) the kernel does the work and drops the lock when the process ends,
# so nothing can be left behind. Elsewhere a directory serves as the mutex.
# Only `flock -n` is used, the one option every flock (util-linux, BusyBox,
# Homebrew) has. mkdir is not exclusive on every Linux kernel, so a directory
# is never used where flock exists.
# GSA_NO_FLOCK=1 forces the directory variant; it exists for the tests only.
_GSA_FLOCK_FD=""
# Which variant the last _gsa_mutex_lock used: flock or dir (for error messages)
_GSA_MUTEX_KIND=""
_gsa_flock_usable() {
    [[ -z "${GSA_NO_FLOCK:-}" ]] && command -v flock >/dev/null 2>&1
}

# $1 - mutex path. Returns 0 when held, 1 after about 10 seconds, 2 if the
# lock file cannot be opened.
_gsa_mutex_lock() {
    if _gsa_flock_usable; then
        local fd attempt
        _GSA_MUTEX_KIND=flock
        { exec {fd}>>"$1.flock"; } 2>/dev/null || return 2
        local rc
        for attempt in {1..100}; do
            rc=0
            flock -n "$fd" 2>/dev/null || rc=$?
            if [[ "$rc" -eq 0 ]]; then
                _GSA_FLOCK_FD="$fd"
                return 0
            fi
            if [[ "$rc" -ne 1 ]]; then
                # flock itself failed (for example a file system without lock
                # support), which is not another instance holding the lock
                exec {fd}>&-
                _GSA_MUTEX_KIND=dir
                _gsa_dir_mutex_lock "$1"
                return
            fi
            sleep 0.1 2>/dev/null || sleep 1
        done
        exec {fd}>&-
        return 1
    fi
    _GSA_MUTEX_KIND=dir
    _gsa_dir_mutex_lock "$1"
}

# Directory variant: mkdir is atomic on local file systems of macOS and Windows.
# The directory holds the PID of its owner. A mutex whose owner no longer runs
# is removed (see _gsa_mutex_reap).
_gsa_dir_mutex_lock() {
    local mutex="$1" attempt holder
    for attempt in {1..100}; do
        if mkdir "$mutex" 2>/dev/null; then
            if ! echo $$ >"$mutex/pid" 2>/dev/null; then
                rm -f "$mutex/pid"
                rmdir "$mutex" 2>/dev/null || true
                return 1
            fi
            return 0
        fi
        holder="$(_gsa_lock_pid "$mutex/pid")"
        if [[ -n "$holder" ]]; then
            _gsa_pid_alive "$holder" || _gsa_mutex_reap "$mutex" "$holder"
        elif [[ -n "$(find "$mutex" -maxdepth 0 -mmin +1 2>/dev/null)" ]]; then
            # No pid file and older than a minute: its creator died before writing it
            _gsa_mutex_reap "$mutex" ""
        fi
        sleep 0.1 2>/dev/null || sleep 1
    done
    return 1
}

# Remove a mutex whose owner is gone. Several waiters can see the same dead
# owner, so reapers of one owner exclude each other through a guard directory
# named after it. The pid file is moved aside before it is judged, so even two
# reapers at once cannot remove a mutex that someone else took in the meantime:
# a pid file that does not name the dead owner is put back.
# $1 - mutex directory, $2 - the dead owner's PID (empty: mutex without pid file)
_gsa_mutex_reap() {
    local mutex="$1" owner="$2" guard current taken
    guard="$mutex.reap.${owner:-none}"
    if ! mkdir "$guard" 2>/dev/null; then
        _gsa_guard_clear "$guard"
        return 0
    fi
    if [[ -n "$owner" ]]; then
        taken="$mutex/pid.reap.$$"
        if mv "$mutex/pid" "$taken" 2>/dev/null; then
            current="$(_gsa_lock_pid "$taken")"
            if [[ "$current" == "$owner" ]]; then
                rm -f "$taken"
                rmdir "$mutex" 2>/dev/null || true
            else
                mv "$taken" "$mutex/pid" 2>/dev/null || rm -f "$taken"
            fi
        fi
    elif [[ -z "$(_gsa_lock_pid "$mutex/pid")" ]] \
        && [[ -n "$(find "$mutex" -maxdepth 0 -mmin +1 2>/dev/null)" ]]; then
        _gsa_mutex_orphans "$mutex"
        # an empty pid file: its creator died before writing the PID
        # (only if the file itself is old, so a holder still writing is never hit)
        if [[ ! -s "$mutex/pid" && -n "$(find "$mutex/pid" -maxdepth 0 -mmin +1 2>/dev/null)" ]]; then
            rm -f "$mutex/pid"
        fi
        rmdir "$mutex" 2>/dev/null || true
    fi
    rmdir "$guard" 2>/dev/null || true
}

# A reaper killed while it held a pid file aside leaves that file behind. If its
# reaper is gone, the file is put back as the pid file (the next attempt then
# judges that owner the normal way) or, if there is a pid file already, removed.
_gsa_mutex_orphans() {
    local mutex="$1" aside reaper
    for aside in "$mutex"/pid.reap.*; do
        [[ -e "$aside" ]] || continue
        reaper="${aside##*.}"
        _gsa_pid_alive "$reaper" && continue
        if [[ -e "$mutex/pid" ]]; then
            rm -f "$aside"
        else
            mv "$aside" "$mutex/pid" 2>/dev/null || rm -f "$aside"
        fi
    done
}

# A guard older than a minute belongs to a reaper that died. It is moved aside
# (atomic, so only one waiter gets it) and removed; the next attempt retries.
# If the path held a live reaper's fresh guard instead, that reaper loses its
# exclusion, which is harmless: see _gsa_mutex_reap.
_gsa_guard_clear() {
    local guard="$1" aside="$1.stale.$$"
    [[ -n "$(find "$guard" -maxdepth 0 -mmin +1 2>/dev/null)" ]] || return 0
    mv "$guard" "$aside" 2>/dev/null || return 0
    rmdir "$aside" 2>/dev/null || true
}

# A reaper may hold the pid file aside for a moment, which makes rmdir fail, so
# removing is retried until the directory is gone.
_gsa_mutex_unlock() {
    if [[ -n "$_GSA_FLOCK_FD" ]]; then
        local fd="$_GSA_FLOCK_FD"
        _GSA_FLOCK_FD=""
        exec {fd}>&-
        return 0
    fi
    local attempt
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
        rm -f "$1/pid"
        rmdir "$1" 2>/dev/null && return 0
        [[ -d "$1" ]] || return 0
        sleep 0.05 2>/dev/null || sleep 1
    done
    return 0
}

# Empty reap guards older than a minute belong to reapers that died after their
# mutex was gone; nothing else would ever remove them. rmdir only takes empty ones.
_gsa_sweep_guards() {
    local guard
    for guard in "$1".reap.*; do
        if [[ -d "$guard" && -n "$(find "$guard" -maxdepth 0 -mmin +1 2>/dev/null)" ]]; then
            rmdir "$guard" 2>/dev/null || true
        fi
    done
}

# Everything that checks, removes or creates the lock file happens while holding
# the mutex, so two starting instances can never both get the lock.
acquire_lock() {
    local lock_dir lock_file mutex pid
    lock_dir="$(_gsa_lock_dir)"
    if [[ ! -d "$lock_dir" ]]; then
        { mkdir -p "$lock_dir" && chmod 700 "$lock_dir"; } 2>/dev/null \
            || die "Cannot create lock directory: $lock_dir"
    fi
    lock_file="$lock_dir/git-sync-all.lock"
    mutex="$lock_file.mutex"

    if [[ -L "$lock_file" ]]; then
        die "Lock path is a symbolic link: $lock_file. Remove it and try again."
    fi
    if [[ -d "$lock_file" ]]; then
        die "Lock path is a directory: $lock_file. Remove it and try again."
    fi

    local mutex_rc=0
    _gsa_mutex_lock "$mutex" || mutex_rc=$?
    if [[ "$mutex_rc" -eq 2 ]]; then
        die "Cannot open $mutex.flock. Check the permissions of $lock_dir."
    elif [[ "$mutex_rc" -ne 0 ]]; then
        if [[ "$_GSA_MUTEX_KIND" == flock ]]; then
            die "Could not lock $mutex.flock within 10 seconds. Another instance is probably starting; try again."
        fi
        die "Could not lock $mutex within 10 seconds. If no other instance is running, remove it (and $mutex.reap.*)."
    fi

    [[ -n "$_GSA_FLOCK_FD" ]] || _gsa_sweep_guards "$mutex"

    pid="$(_gsa_lock_pid "$lock_file")"
    if _gsa_pid_alive "$pid"; then
        _gsa_mutex_unlock "$mutex"
        die "Another instance is running (PID $pid). Remove $lock_file if stale."
    fi

    if [[ -e "$lock_file" ]]; then
        log_warn "Removing stale lock file"
        rm -f "$lock_file"
    fi

    # noclobber: create the file only if it does not exist yet
    if ! (
        set -o noclobber
        echo $$ >"$lock_file"
    ) 2>/dev/null; then
        _gsa_mutex_unlock "$mutex"
        die "Could not create lock file: $lock_file"
    fi
    _gsa_mutex_unlock "$mutex"

    # Only set after success, so the exit cleanup never removes another run's lock
    GSA_LOCK_FILE="$lock_file"
    log_debug "Lock acquired: $GSA_LOCK_FILE (PID $$)"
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
    # One scratch directory for the whole run. Registered here, in the main
    # shell, so the EXIT cleanup removes it (and any scratch file left in it).
    GSA_SCRATCH_DIR="$(mktemp -d)"
    register_temp "$GSA_SCRATCH_DIR"
}
