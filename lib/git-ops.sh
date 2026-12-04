#!/bin/bash
# shellcheck shell=bash
################################################################################
# git-sync-all: Git Operations
#
# All git operations with subshell isolation and dry-run support.
# Source this file - do not execute directly.
################################################################################

[[ -n "${_GSA_GIT_OPS_LOADED:-}" ]] && return 0
_GSA_GIT_OPS_LOADED=1

# ── Dry-Run Wrapper ──────────────────────────────────────────────────────────
# Wraps git commands: shows instead of executes in dry-run mode
git_cmd() {
    if [[ "${DRY_RUN:-false}" == "true" ]]; then
        log_dry "git $*"
        return 0
    fi
    git "$@"
}

# Like git_cmd, for commands that talk to the remote: time-limited and without
# credential prompts when unattended (see _gsa_net).
git_net_cmd() {
    if [[ "${DRY_RUN:-false}" == "true" ]]; then
        log_dry "git $*"
        return 0
    fi
    _gsa_net git "$@"
}

# ── Read-Only Operations (always execute, even in dry-run) ───────────────────

get_current_branch() {
    local repo_path="$1"
    (
        cd "$repo_path" || return 1
        git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown"
    )
}

has_uncommitted_changes() {
    local repo_path="$1"
    (
        cd "$repo_path" || return 1
        [[ -n "$(git status --porcelain 2>/dev/null)" ]]
    )
}

count_dirty_files() {
    local repo_path="$1"
    (
        cd "$repo_path" || return 1
        git status --porcelain 2>/dev/null | wc -l
    )
}

# Show changed files (first N lines)
show_changed_files() {
    local repo_path="$1"
    local max_lines="${2:-5}"
    (
        cd "$repo_path" || return 1
        local changed_files
        changed_files=$(git status --porcelain | head -"$max_lines")
        while IFS= read -r line; do
            echo -e "    ${YELLOW}$(_safe_text "$line")${NC}" >&2
        done <<<"$changed_files"

        local total
        total=$(git status --porcelain | wc -l)
        if [[ "$total" -gt "$max_lines" ]]; then
            echo -e "    ${YELLOW}... and $((total - max_lines)) more files${NC}" >&2
        fi
    )
}

has_unpushed_commits() {
    local repo_path="$1"
    (
        cd "$repo_path" || return 1
        local upstream
        # shellcheck disable=SC1083
        upstream=$(git rev-parse --abbrev-ref --symbolic-full-name @{u} 2>/dev/null) || return 1
        [[ -z "$upstream" ]] && return 1

        local count
        count=$(git log "${upstream}..HEAD" --oneline 2>/dev/null | wc -l)
        [[ "$count" -gt 0 ]]
    )
}

count_unpushed() {
    local repo_path="$1"
    (
        cd "$repo_path" || return 1
        local upstream
        # shellcheck disable=SC1083
        upstream=$(git rev-parse --abbrev-ref --symbolic-full-name @{u} 2>/dev/null) || {
            echo "0"
            return
        }
        git log "${upstream}..HEAD" --oneline 2>/dev/null | wc -l
    )
}

count_unpulled() {
    local repo_path="$1"
    (
        cd "$repo_path" || return 1
        local upstream
        # shellcheck disable=SC1083
        upstream=$(git rev-parse --abbrev-ref --symbolic-full-name @{u} 2>/dev/null) || {
            echo "0"
            return
        }
        git log "HEAD..${upstream}" --oneline 2>/dev/null | wc -l
    )
}

# ── Write Operations (respect dry-run) ──────────────────────────────────────

# True if a new file looks like it holds credentials or private keys.
# Matches on the file name only. Built-in patterns plus SYNC_PROTECT_PATTERNS
# (colon-separated globs).
_is_protected_file() {
    # File name without directories, lower case, no subprocess
    local name="${1%/}"
    name="${name##*/}"
    name="${name,,}"

    case "$name" in
        *.example | *.sample | *.dist | *.template) return 1 ;;
        .env | .env.* | *.pem | *.key | *.p12 | *.pfx | *.kdbx | .netrc | .pgpass | \
            id_rsa | id_dsa | id_ecdsa | id_ed25519 | credentials.json)
            return 0
            ;;
    esac

    # Split on ":" without pathname expansion against the current directory
    local -a patterns=()
    local pattern
    IFS=':' read -r -a patterns <<<"${SYNC_PROTECT_PATTERNS:-}"
    [[ ${#patterns[@]} -gt 0 ]] || return 1
    for pattern in "${patterns[@]}"; do
        pattern="${pattern,,}"
        [[ -n "$pattern" ]] || continue
        # shellcheck disable=SC2254
        case "$name" in $pattern) return 0 ;; esac
    done

    return 1
}

# Print the untracked files (NUL-separated) that must not be committed
_list_protected_untracked() {
    local file
    while IFS= read -r -d '' file; do
        if _is_protected_file "$file"; then
            printf '%s\0' "$file"
        fi
    done < <(git ls-files --others --exclude-standard -z)
}

commit_changes() {
    local repo_path="$1"
    local commit_msg="$2"
    local commit_body="${3:-}"

    (
        cd "$repo_path" || return 1

        local -a add_args=(-A -- .)
        if [[ "${SYNC_PROTECT_SECRETS:-true}" == "true" ]]; then
            local protected
            while IFS= read -r -d '' protected; do
                add_args+=(":(exclude,literal)${protected}")
                log_warn "  Not committing (looks like credentials): $(_safe_text "$protected")"
            done < <(_list_protected_untracked)
        fi

        git_cmd add "${add_args[@]}"

        if [[ "${DRY_RUN:-false}" != "true" ]] && git diff --cached --quiet; then
            log_warn "  Nothing left to commit (protected files stay local; add them to .gitignore to silence this)"
            return 0
        fi

        if [[ -n "$commit_body" ]]; then
            git_cmd commit -m "$commit_msg" -m "$commit_body"
        else
            git_cmd commit -m "$commit_msg"
        fi
    )
}

# Branch name to use on the remote for pull and push. A branch whose upstream is
# on the sync remote is synced with that upstream branch, even when the local
# name differs (local "main" tracking origin/master). Otherwise the local name.
# Run inside the repository.
_gsa_remote_branch() {
    local branch="$1"
    local remote="${SYNC_REMOTE:-origin}"
    local up_remote up_ref
    up_remote=$(git config --get "branch.${branch}.remote" 2>/dev/null) || up_remote=""
    up_ref=$(git config --get "branch.${branch}.merge" 2>/dev/null) || up_ref=""
    if [[ "$up_remote" == "$remote" && "$up_ref" == refs/heads/* ]]; then
        echo "${up_ref#refs/heads/}"
    else
        echo "$branch"
    fi
}

pull_changes() {
    local repo_path="$1"
    local strategy="${SYNC_PULL_STRATEGY:-rebase}"
    local remote="${SYNC_REMOTE:-origin}"

    (
        cd "$repo_path" || return 1
        local branch remote_branch
        branch=$(git rev-parse --abbrev-ref HEAD)
        remote_branch=$(_gsa_remote_branch "$branch")

        case "$strategy" in
            rebase)
                git_net_cmd pull --rebase "$remote" "$remote_branch"
                ;;
            merge)
                git_net_cmd pull "$remote" "$remote_branch"
                ;;
            *)
                log_error "Unknown pull strategy: $strategy"
                return 1
                ;;
        esac
    )
}

push_commits() {
    local repo_path="$1"
    local remote="${SYNC_REMOTE:-origin}"

    (
        cd "$repo_path" || return 1
        local branch remote_branch
        branch=$(git rev-parse --abbrev-ref HEAD)
        remote_branch=$(_gsa_remote_branch "$branch")
        git_net_cmd push "$remote" "HEAD:refs/heads/${remote_branch}"
    )
}

sync_tags() {
    local repo_path="$1"
    local remote="${SYNC_REMOTE:-origin}"

    (
        cd "$repo_path" || return 1
        # stderr is left to propagate so the caller can surface the reason.
        git_net_cmd fetch --tags --prune-tags "$remote"
    )
}

# ── Fetch (without full pull) ────────────────────────────────────────────────

fetch_remote() {
    local repo_path="$1"
    local remote="${SYNC_REMOTE:-origin}"

    (
        cd "$repo_path" || return 1
        local branch up_remote up_ref
        branch=$(git rev-parse --abbrev-ref HEAD)
        # Fetch what the branch's upstream really names. A branch without an
        # upstream (never pushed, detached HEAD, empty repo) has nothing to compare
        # against, so there is nothing to fetch and that is not a failure. An
        # upstream on another remote than SYNC_REMOTE is left alone as well: pull
        # and push work against SYNC_REMOTE, so fetching elsewhere would only make
        # the comparison disagree with them.
        up_remote=$(git config --get "branch.${branch}.remote" 2>/dev/null) || up_remote=""
        up_ref=$(git config --get "branch.${branch}.merge" 2>/dev/null) || up_ref=""
        if [[ -z "$up_ref" || "$up_remote" != "$remote" ]]; then
            return 0
        fi
        # Raw git (not git_cmd): a fetch only updates remote-tracking refs, so it
        # runs even in dry-run to assess state. stderr is left to propagate so the
        # caller can surface the reason when it fails.
        _gsa_net git fetch "$remote" "$up_ref" --quiet
    )
}

# Checks for unpulled commits without fetching (assumes fetch already done)
has_unpulled_commits_local() {
    local repo_path="$1"
    (
        cd "$repo_path" || return 1
        local upstream
        # shellcheck disable=SC1083
        upstream=$(git rev-parse --abbrev-ref --symbolic-full-name @{u} 2>/dev/null) || return 1
        [[ -z "$upstream" ]] && return 1

        local count
        count=$(git log "HEAD..${upstream}" --oneline 2>/dev/null | wc -l)
        [[ "$count" -gt 0 ]]
    )
}

# ── Conflict Detection ───────────────────────────────────────────────────────

# List locally modified files (uncommitted changes)
get_local_dirty_files() {
    local repo_path="$1"
    (
        cd "$repo_path" || return 1
        git status --porcelain 2>/dev/null | sed 's/^...//' | sed 's/.* -> //'
    )
}

# List files changed on remote since HEAD (requires prior fetch)
get_remote_changed_files() {
    local repo_path="$1"
    (
        cd "$repo_path" || return 1
        local upstream
        # shellcheck disable=SC1083
        upstream=$(git rev-parse --abbrev-ref --symbolic-full-name @{u} 2>/dev/null) || return 1
        git diff --name-only "HEAD..${upstream}" 2>/dev/null
    )
}

# Find files changed both locally and on remote (potential merge conflicts)
# Outputs conflicting filenames (one per line), empty if none
detect_potential_conflicts() {
    local repo_path="$1"
    local local_files remote_files
    local_files=$(get_local_dirty_files "$repo_path")
    remote_files=$(get_remote_changed_files "$repo_path")

    # No conflicts if either side has no changes
    [[ -z "$local_files" ]] && return 0
    [[ -z "$remote_files" ]] && return 0

    comm -12 <(echo "$local_files" | sort -u) <(echo "$remote_files" | sort -u)
}

# ── Recovery Operations ──────────────────────────────────────────────────────

is_rebase_in_progress() {
    local repo_path="$1"
    [[ -d "$repo_path/.git/rebase-merge" ]] || [[ -d "$repo_path/.git/rebase-apply" ]]
}

abort_rebase() {
    local repo_path="$1"
    (
        cd "$repo_path" || return 1
        git_cmd rebase --abort
    )
}

is_merge_in_progress() {
    local repo_path="$1"
    [[ -f "$repo_path/.git/MERGE_HEAD" ]]
}

abort_merge() {
    local repo_path="$1"
    (
        cd "$repo_path" || return 1
        git_cmd merge --abort
    )
}

# ── Stash Operations ─────────────────────────────────────────────────────────

stash_changes() {
    local repo_path="$1"
    local msg="${2:-git-sync-all: auto-stash}"
    (
        cd "$repo_path" || return 1
        git_cmd stash push --include-untracked -m "$msg"
    )
}

stash_pop() {
    local repo_path="$1"
    (
        cd "$repo_path" || return 1
        git_cmd stash pop
    )
}
