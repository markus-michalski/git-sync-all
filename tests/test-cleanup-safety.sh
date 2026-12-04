#!/usr/bin/env bash
# shellcheck shell=bash
################################################################################
# Tests: --verify cleanup safety (issue #12)
#
# offer_cleanup_untracked must not rm -rf a repo that holds unsaved work
# (uncommitted changes, unpushed commits, or stashes) on a single "y". Such
# repos require a second, explicit, default-No confirmation; a clean+pushed
# repo keeps the single-confirmation path. --dry-run still deletes nothing.
################################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/lib/core.sh"
source "$PROJECT_DIR/lib/config.sh"
source "$PROJECT_DIR/lib/git-ops.sh"
source "$PROJECT_DIR/lib/repo-discovery.sh"
source "$PROJECT_DIR/lib/inventory.sh"
source "$SCRIPT_DIR/test-helpers.sh"

# Suppress log output; make the prompt code take the interactive path.
SYNC_VERBOSITY=0
SYNC_REMOTE="origin"
DRY_RUN=false

echo "=== Cleanup Safety Tests (issue #12) ==="

# ── Helper: feed deterministic input to offer_cleanup_untracked ──────────────
# Writes the given lines to an owned mktemp file and points GSA_PROMPT_INPUT at
# it, so read -r inside the prompt loop consumes them in order.
_make_input() {
    local input_file
    input_file=$(mktemp)
    _TEST_DIRS+=("$input_file")
    printf '%s\n' "$@" >"$input_file"
    echo "$input_file"
}

# ── (a) clean+pushed repo → removable via single confirmation ────────────────
test_clean_repo_removed_single_confirm() {
    local test_dir
    test_dir=$(mktemp -d)
    _TEST_DIRS+=("$test_dir")
    create_single_mock_repo "$test_dir" "clean-repo" "clean"

    local input_file
    input_file=$(_make_input "y")

    local -a repos=("$test_dir/clean-repo")
    local stats
    stats=$(GSA_PROMPT_INPUT="$input_file" offer_cleanup_untracked repos 2>/dev/null)

    assert_eq "1:1:0" "$stats" "clean repo removed with single 'y'"
    assert_eq "false" "$([[ -d "$test_dir/clean-repo" ]] && echo true || echo false)" \
        "clean repo dir is gone after removal"
}
test_clean_repo_removed_single_confirm

# ── (b) dirty repo → single 'y' must NOT delete (needs 2nd confirm) ──────────
test_dirty_repo_refused_without_second_confirm() {
    local test_dir
    test_dir=$(mktemp -d)
    _TEST_DIRS+=("$test_dir")
    create_single_mock_repo "$test_dir" "dirty-repo" "dirty"

    # First 'y' to proceed, then 'n' to decline the second confirmation.
    local input_file
    input_file=$(_make_input "y" "n")

    local -a repos=("$test_dir/dirty-repo")
    local stats
    stats=$(GSA_PROMPT_INPUT="$input_file" offer_cleanup_untracked repos 2>/dev/null)

    assert_eq "1:0:1" "$stats" "dirty repo kept when 2nd confirmation declined"
    assert_eq "true" "$([[ -d "$test_dir/dirty-repo" ]] && echo true || echo false)" \
        "dirty repo dir still exists when 2nd confirmation not given"
}
test_dirty_repo_refused_without_second_confirm

# ── (c) unpushed repo → single 'y' must NOT delete ───────────────────────────
test_unpushed_repo_refused_without_second_confirm() {
    local test_dir
    test_dir=$(mktemp -d)
    _TEST_DIRS+=("$test_dir")
    create_single_mock_repo "$test_dir" "unpushed-repo" "unpushed"

    local input_file
    input_file=$(_make_input "y" "n")

    local -a repos=("$test_dir/unpushed-repo")
    local stats
    stats=$(GSA_PROMPT_INPUT="$input_file" offer_cleanup_untracked repos 2>/dev/null)

    assert_eq "1:0:1" "$stats" "unpushed repo kept when 2nd confirmation declined"
    assert_eq "true" "$([[ -d "$test_dir/unpushed-repo" ]] && echo true || echo false)" \
        "unpushed repo dir still exists when 2nd confirmation not given"
}
test_unpushed_repo_refused_without_second_confirm

# ── (d) stashed repo → single 'y' must NOT delete ────────────────────────────
test_stashed_repo_refused_without_second_confirm() {
    local test_dir
    test_dir=$(mktemp -d)
    _TEST_DIRS+=("$test_dir")
    # Clean + pushed repo, then create an isolated stash inside it.
    create_single_mock_repo "$test_dir" "stashed-repo" "clean"
    echo "work in progress" >"$test_dir/stashed-repo/wip.txt"
    git -C "$test_dir/stashed-repo" add -A
    git -C "$test_dir/stashed-repo" stash push -u -m "gsa-test-stash" --quiet

    local input_file
    input_file=$(_make_input "y" "n")

    local -a repos=("$test_dir/stashed-repo")
    local stats
    stats=$(GSA_PROMPT_INPUT="$input_file" offer_cleanup_untracked repos 2>/dev/null)

    assert_eq "1:0:1" "$stats" "stashed repo kept when 2nd confirmation declined"
    assert_eq "true" "$([[ -d "$test_dir/stashed-repo" ]] && echo true || echo false)" \
        "stashed repo dir still exists when 2nd confirmation not given"
}
test_stashed_repo_refused_without_second_confirm

# ── (e) dirty repo WITH second confirmation → removed ────────────────────────
test_dirty_repo_removed_with_second_confirm() {
    local test_dir
    test_dir=$(mktemp -d)
    _TEST_DIRS+=("$test_dir")
    create_single_mock_repo "$test_dir" "dirty-repo" "dirty"

    # First 'y' to proceed, then 'y' to confirm deletion despite unsaved work.
    local input_file
    input_file=$(_make_input "y" "y")

    local -a repos=("$test_dir/dirty-repo")
    local stats
    stats=$(GSA_PROMPT_INPUT="$input_file" offer_cleanup_untracked repos 2>/dev/null)

    assert_eq "1:1:0" "$stats" "dirty repo removed when 2nd confirmation given"
    assert_eq "false" "$([[ -d "$test_dir/dirty-repo" ]] && echo true || echo false)" \
        "dirty repo dir is gone after confirmed removal"
}
test_dirty_repo_removed_with_second_confirm

# ── (f) --dry-run deletes nothing, even for a dirty repo ─────────────────────
test_dry_run_deletes_nothing() {
    local test_dir
    test_dir=$(mktemp -d)
    _TEST_DIRS+=("$test_dir")
    create_single_mock_repo "$test_dir" "dirty-repo" "dirty"

    local input_file
    input_file=$(_make_input "y" "y")

    DRY_RUN=true
    local -a repos=("$test_dir/dirty-repo")
    local stats
    stats=$(GSA_PROMPT_INPUT="$input_file" offer_cleanup_untracked repos 2>/dev/null)
    DRY_RUN=false

    assert_eq "1:0:1" "$stats" "dry-run keeps all repos"
    assert_eq "true" "$([[ -d "$test_dir/dirty-repo" ]] && echo true || echo false)" \
        "repo dir still exists after dry-run"
}
test_dry_run_deletes_nothing

# ── Cleanup & Results ────────────────────────────────────────────────────────
cleanup_all
print_test_results
