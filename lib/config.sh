#!/bin/bash
# shellcheck shell=bash
################################################################################
# git-sync-all: Configuration
#
# Load, validate, and manage configuration.
# Source this file - do not execute directly.
################################################################################

[[ -n "${_GSA_CONFIG_LOADED:-}" ]] && return 0
_GSA_CONFIG_LOADED=1

# ── Defaults ─────────────────────────────────────────────────────────────────
_set_defaults() {
    SYNC_BASE_DIRS="${SYNC_BASE_DIRS:-$HOME/projekte}"
    SYNC_SCAN_DEPTH="${SYNC_SCAN_DEPTH:-3}"
    SYNC_EXCLUDE="${SYNC_EXCLUDE:-}"
    SYNC_INCLUDE="${SYNC_INCLUDE:-}"
    SYNC_COMMIT_MSG="${SYNC_COMMIT_MSG:-chore: auto-sync from {hostname}}"
    SYNC_COMMIT_BODY="${SYNC_COMMIT_BODY:-Automatic synchronization of uncommitted changes.}"
    SYNC_AUTO_CONFIRM="${SYNC_AUTO_CONFIRM:-false}"
    SYNC_PULL_STRATEGY="${SYNC_PULL_STRATEGY:-rebase}"
    SYNC_TAGS="${SYNC_TAGS:-true}"
    SYNC_REMOTE="${SYNC_REMOTE:-origin}"
    SYNC_NET_TIMEOUT="${SYNC_NET_TIMEOUT:-60}"
    SYNC_COLOR="${SYNC_COLOR:-auto}"
    SYNC_VERBOSITY="${SYNC_VERBOSITY:-1}"
    SYNC_CONFLICT_STRATEGY="${SYNC_CONFLICT_STRATEGY:-skip}"
    SYNC_INVENTORY_FILE="${SYNC_INVENTORY_FILE:-}"
    SYNC_VERIFY_GROUP="${SYNC_VERIFY_GROUP:-all}"
    SYNC_PROTECT_SECRETS="${SYNC_PROTECT_SECRETS:-true}"
    SYNC_PROTECT_PATTERNS="${SYNC_PROTECT_PATTERNS:-}"
}

# ── Config File Resolution ───────────────────────────────────────────────────
_resolve_config_path() {
    echo "${XDG_CONFIG_HOME:-$HOME/.config}/git-sync-all/config.conf"
}

# ── Config File Check ────────────────────────────────────────────────────────
# The config file is shell code that gets sourced, so only files you control
# are loaded: owned by you (or root), not writable by everyone, and not in a
# directory everyone may write to. Group-writable files are accepted except on
# macOS, where all users share one group.
# Skipped on Windows (Git Bash), where POSIX permissions carry no meaning.
_check_config_file_safe() {
    local file="$1"

    case "${OSTYPE:-}" in
        msys* | cygwin* | win32*) return 0 ;;
    esac

    local mode owner
    mode=$(stat -L -c '%a' "$file" 2>/dev/null || stat -L -f '%Lp' "$file" 2>/dev/null) \
        || die "Config error: Cannot check permissions of $file. Refusing to load it."
    owner=$(stat -L -c '%u' "$file" 2>/dev/null || stat -L -f '%u' "$file" 2>/dev/null) \
        || die "Config error: Cannot check owner of $file. Refusing to load it."

    if [[ "$owner" != "$(id -u)" && "$owner" != "0" ]]; then
        die "Config error: $file is owned by another user (uid $owner). Refusing to load it."
    fi

    if ((8#$mode & 8#002)); then
        die "Config error: $file is writable by others (mode $mode). Fix with: chmod o-w \"$file\""
    fi

    case "${OSTYPE:-}" in
        darwin*)
            if ((8#$mode & 8#020)); then
                die "Config error: $file is group-writable (mode $mode). Fix with: chmod g-w \"$file\""
            fi
            ;;
    esac

    # The directory of the file as given, and of every link on the way to the
    # real file when the path is a symbolic link
    local target="$file" link hops=0
    _check_config_dir_safe "$(dirname "$target")" "$file"
    while [[ -L "$target" && "$hops" -lt 20 ]]; do
        link="$(readlink "$target")"
        if [[ "$link" == /* ]]; then
            target="$link"
        else
            target="$(dirname "$target")/$link"
        fi
        _check_config_dir_safe "$(dirname "$target")" "$file"
        hops=$((hops + 1))
    done
}

# A directory that others can write to (without sticky bit) lets them replace
# the config file; on macOS a group-writable directory does too.
_check_config_dir_safe() {
    local dir="$1" file="$2" dir_mode

    # BSD stat: %Mp%Lp includes the sticky bit, %Lp alone does not
    dir_mode=$(stat -L -c '%a' "$dir" 2>/dev/null || stat -L -f '%Mp%Lp' "$dir" 2>/dev/null) \
        || die "Config error: Cannot check permissions of directory $dir. Refusing to load $file."

    if (((8#$dir_mode & 8#1002) == 8#002)); then
        die "Config error: directory $dir is writable by others (mode $dir_mode). Fix with: chmod o-w \"$dir\""
    fi

    case "${OSTYPE:-}" in
        darwin*)
            # Sticky directories (like /tmp) keep group members from replacing files
            if (((8#$dir_mode & 8#1020) == 8#020)); then
                die "Config error: directory $dir is group-writable (mode $dir_mode). Fix with: chmod g-w \"$dir\""
            fi
            ;;
    esac
}

# ── Load Config ──────────────────────────────────────────────────────────────
load_config() {
    local config_file="${1:-}"

    # Set defaults first
    _set_defaults

    # Resolve config path if not explicitly provided
    if [[ -z "$config_file" ]]; then
        config_file="$(_resolve_config_path)"
    fi

    # Source config if it exists (overrides defaults)
    if [[ -f "$config_file" ]]; then
        _check_config_file_safe "$config_file"
        # shellcheck source=/dev/null
        source "$config_file"
        log_debug "Loaded config from $config_file"
    else
        log_debug "No config file found at $config_file. Using defaults."
    fi

    # Validate
    validate_config
}

# ── Validation ───────────────────────────────────────────────────────────────
validate_config() {
    # Validate base dirs exist
    local IFS=":"
    local dir
    for dir in $SYNC_BASE_DIRS; do
        if [[ ! -d "$dir" ]]; then
            die "Config error: directory not found: $dir (SYNC_BASE_DIRS)"
        fi
    done

    # Validate pull strategy
    case "$SYNC_PULL_STRATEGY" in
        rebase | merge) ;;
        *) die "Config error: SYNC_PULL_STRATEGY must be 'rebase' or 'merge' (got: $SYNC_PULL_STRATEGY)" ;;
    esac

    # Validate network timeout
    if [[ ! "${SYNC_NET_TIMEOUT:-60}" =~ ^[0-9]{1,5}$ ]] || [[ "$((10#${SYNC_NET_TIMEOUT:-60}))" -gt 86400 ]]; then
        die "Config error: SYNC_NET_TIMEOUT must be a number of seconds from 0 (no limit) to 86400 (got: $SYNC_NET_TIMEOUT)"
    fi

    # Validate verbosity
    if [[ ! "$SYNC_VERBOSITY" =~ ^[012]$ ]]; then
        die "Config error: SYNC_VERBOSITY must be 0, 1, or 2 (got: $SYNC_VERBOSITY)"
    fi

    # Validate scan depth
    if [[ ! "$SYNC_SCAN_DEPTH" =~ ^[0-9]+$ ]] || [[ "$SYNC_SCAN_DEPTH" -lt 1 ]]; then
        die "Config error: SYNC_SCAN_DEPTH must be a positive integer (got: $SYNC_SCAN_DEPTH)"
    fi

    # Validate conflict strategy
    case "${SYNC_CONFLICT_STRATEGY:-skip}" in
        skip | stash | commit) ;;
        *) die "Config error: SYNC_CONFLICT_STRATEGY must be 'skip', 'stash', or 'commit' (got: $SYNC_CONFLICT_STRATEGY)" ;;
    esac

    # Validate secret protection switch
    case "${SYNC_PROTECT_SECRETS:-true}" in
        true | false) ;;
        *) die "Config error: SYNC_PROTECT_SECRETS must be 'true' or 'false' (got: $SYNC_PROTECT_SECRETS)" ;;
    esac

    # Probe the timeout command once, here in the main shell, so the remote calls
    # (which mostly run in subshells) do not probe again.
    _gsa_timeout_resolve

    log_debug "Config validated"
}

# ── Init Config ──────────────────────────────────────────────────────────────
init_config() {
    local config_dir config_file
    config_file="$(_resolve_config_path)"
    config_dir="$(dirname "$config_file")"

    if [[ -f "$config_file" ]]; then
        log_warn "Config already exists: $config_file"
        log_info "Edit with: \${EDITOR:-nano} $config_file"
        return 0
    fi

    # Find example config relative to script
    local example_config="${GSA_LIB_DIR}/../config/config.conf.example"
    if [[ ! -f "$example_config" ]]; then
        # Fallback for installed version
        example_config="${GSA_LIB_DIR}/../../share/git-sync-all/config.conf.example"
    fi

    mkdir -p "$config_dir"

    if [[ -f "$example_config" ]]; then
        cp "$example_config" "$config_file"
        log_ok "Config created: $config_file"
    else
        # Generate minimal config inline
        cat >"$config_file" <<'CONF'
# git-sync-all configuration
# See: https://github.com/markus-michalski/git-sync-all

# Directories to scan for Git repositories (colon-separated)
SYNC_BASE_DIRS="$HOME/projekte"

# Maximum depth for repo discovery
SYNC_SCAN_DEPTH=3

# Exclude repos by name (colon-separated glob patterns)
# SYNC_EXCLUDE="node_modules:vendor"

# Only sync these repos (colon-separated glob patterns)
# SYNC_INCLUDE="my-project:other-project"

# Default commit message ({hostname} and {date} are replaced)
SYNC_COMMIT_MSG="chore: auto-sync from {hostname}"

# Auto-confirm all repos without asking
SYNC_AUTO_CONFIRM=false

# Pull strategy: rebase or merge
SYNC_PULL_STRATEGY="rebase"

# Sync tags from remote
SYNC_TAGS=true

# Remote name
SYNC_REMOTE="origin"

# Seconds to wait for a remote call (fetch, pull, push, gh) before the repo
# counts as failed. 0 = no limit, at most 86400
SYNC_NET_TIMEOUT=60

# Color output: auto, true, false
SYNC_COLOR="auto"

# Verbosity: 0=quiet, 1=normal, 2=verbose
SYNC_VERBOSITY=1
CONF
        log_ok "Config created: $config_file"
    fi

    # Open in editor if interactive.
    # The default editor is not guaranteed to exist (Git Bash ships no nano),
    # so fall back to just printing the path instead of failing.
    if [[ -t 0 ]]; then
        local editor="${EDITOR:-${VISUAL:-nano}}"
        if command -v "$editor" &>/dev/null; then
            log_info "Opening config with $editor..."
            "$editor" "$config_file"
        else
            log_info "Editor '$editor' not found. Edit manually: $config_file"
        fi
    fi
}
