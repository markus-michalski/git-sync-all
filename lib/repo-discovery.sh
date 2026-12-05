#!/bin/bash
# shellcheck shell=bash
################################################################################
# git-sync-all: Repository Discovery
#
# Find Git repositories, apply include/exclude filters.
# Source this file - do not execute directly.
################################################################################

[[ -n "${_GSA_REPO_DISCOVERY_LOADED:-}" ]] && return 0
_GSA_REPO_DISCOVERY_LOADED=1

# ── Discover Repos ───────────────────────────────────────────────────────────
# Populates the named array reference with discovered repo paths
discover_repos() {
    local -n _result=$1
    _result=()

    local IFS=":"
    local base_dir
    for base_dir in $SYNC_BASE_DIRS; do
        log_debug "Scanning: $base_dir (depth: $SYNC_SCAN_DEPTH)"

        # maxdepth = scan_depth + 1 because .git is always one level below the repo dir
        local find_depth=$((SYNC_SCAN_DEPTH + 1))
        while IFS= read -r -d '' git_dir; do
            local repo_dir
            repo_dir="$(dirname "$git_dir")"
            local repo_name
            repo_name="$(basename "$repo_dir")"

            # Apply include/exclude filters
            if _should_skip_repo "$repo_name"; then
                log_debug "Skipping filtered repo: $(_safe_text "$repo_name")"
                continue
            fi

            # Check remote exists
            if ! _has_remote "$repo_dir"; then
                log_debug "Skipping repo without remote: $(_safe_text "$repo_name")"
                continue
            fi

            _result+=("$repo_dir")
        done < <(find "$base_dir" -maxdepth "$find_depth" \
            -type d -name ".git" -print0 2>/dev/null | sort -z)
    done

    log_info "Found ${#_result[@]} repositories"
}

# ── Scan Repos by Name ───────────────────────────────────────────────────────
# Scans SYNC_BASE_DIRS once and fills the named associative array with a
# repo-name -> path map (no include/exclude filtering, no remote check — callers
# that need those use discover_repos). Scanning once and reusing the map avoids
# re-walking the disk for every lookup.
#
# The map is keyed by directory basename. When the same basename is found at
# more than one path, the first one (base-dir order, then sorted within a dir)
# wins and a clear warning lists the paths that are ignored, so a silent
# overwrite can no longer hide a repo.
#
# Args:
#   $1 - nameref: output associative array (name -> path)
scan_repos_by_name() {
    local -n _srn_map=$1
    _srn_map=()

    # name -> newline-separated list of every path seen for it (to spot dupes)
    local -A _srn_all=()

    local IFS=":"
    local base_dir
    for base_dir in $SYNC_BASE_DIRS; do
        local find_depth=$((SYNC_SCAN_DEPTH + 1))
        while IFS= read -r -d '' git_dir; do
            local repo_dir repo_name
            repo_dir="$(dirname "$git_dir")"
            repo_name="$(basename "$repo_dir")"
            if [[ -z "${_srn_map[$repo_name]+x}" ]]; then
                _srn_map["$repo_name"]="$repo_dir"
                _srn_all["$repo_name"]="$repo_dir"
            elif [[ "${_srn_map[$repo_name]}" != "$repo_dir" ]]; then
                _srn_all["$repo_name"]+=$'\n'"$repo_dir"
            fi
        done < <(find "$base_dir" -maxdepth "$find_depth" \
            -type d -name ".git" -print0 2>/dev/null | sort -z)
    done
    unset IFS

    # Warn about every name that appeared at more than one path
    local name
    for name in "${!_srn_all[@]}"; do
        if [[ "${_srn_all[$name]}" == *$'\n'* ]]; then
            log_warn "Duplicate repository name '$(_safe_text "$name")' at more than one path; using the first and ignoring the rest:"
            local path first=true
            while IFS= read -r path; do
                [[ -z "$path" ]] && continue
                if [[ "$first" == "true" ]]; then
                    log_warn "    $(_safe_text "$path") (used)"
                    first=false
                else
                    log_warn "    $(_safe_text "$path") (ignored)"
                fi
            done <<<"${_srn_all[$name]}"
        fi
    done

    log_debug "Scanned ${#_srn_map[@]} repositories by name"
}

# ── Filter Logic ─────────────────────────────────────────────────────────────

# Returns 0 (true) if repo should be skipped
_should_skip_repo() {
    local repo_name="$1"

    # Include filter (whitelist): if set, repo MUST match one pattern
    if [[ -n "${SYNC_INCLUDE:-}" ]]; then
        local saved_ifs="$IFS"
        IFS=":"
        local matched=false
        local pattern
        for pattern in $SYNC_INCLUDE; do
            # shellcheck disable=SC2053
            if [[ "$repo_name" == $pattern ]]; then
                matched=true
                break
            fi
        done
        IFS="$saved_ifs"

        if [[ "$matched" == "false" ]]; then
            return 0 # skip: not in include list
        fi
    fi

    # Exclude filter (blacklist)
    if [[ -n "${SYNC_EXCLUDE:-}" ]]; then
        local saved_ifs="$IFS"
        IFS=":"
        local pattern
        for pattern in $SYNC_EXCLUDE; do
            # shellcheck disable=SC2053
            if [[ "$repo_name" == $pattern ]]; then
                IFS="$saved_ifs"
                return 0 # skip: matches exclude
            fi
        done
        IFS="$saved_ifs"
    fi

    return 1 # don't skip
}

# Check if repo has configured remote
_has_remote() {
    local repo_dir="$1"
    (
        cd "$repo_dir" || return 1
        git remote get-url "${SYNC_REMOTE:-origin}" &>/dev/null
    )
}
