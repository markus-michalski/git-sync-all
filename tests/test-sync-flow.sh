#!/usr/bin/env bash
# shellcheck shell=bash
################################################################################
# Tests: end-to-end sync_repository for the simple cases (issue #15)
#
# The conflict suite covers remote-ahead/conflict/stash flows. These cover the
# two plainest paths that had no end-to-end test: a fully clean repo, and a
# dirty repo with no remote changes (the simple commit-and-push path), plus the
# non-interactive skip.
################################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/lib/core.sh"
source "$PROJECT_DIR/lib/config.sh"
source "$PROJECT_DIR/lib/git-ops.sh"
source "$PROJECT_DIR/lib/sync.sh"
source "$SCRIPT_DIR/test-helpers.sh"

SYNC_VERBOSITY=0
SYNC_REMOTE="origin"
SYNC_PULL_STRATEGY="rebase"
DRY_RUN=false
NO_PULL=false
NO_PUSH=false
NO_COMMIT=false
SYNC_COMMIT_MSG="chore: auto-sync from test"
SYNC_COMMIT_BODY=""

echo "=== Sync Flow Tests (#15) ==="

test_dir="$(mktemp -d)"
_TEST_DIRS+=("$test_dir")

# ── Test: a clean, up-to-date repo returns clean ─────────────────────────────
echo ""
echo "-- sync_repository: clean repo --"

_create_mock_repo "$test_dir/clean-repo" "clean"
SYNC_AUTO_CONFIRM=true
result="$(sync_repository "$test_dir/clean-repo" 2>/dev/null)" || true
assert_eq "clean" "$result" "a clean up-to-date repo returns clean" || true

# ── Test: a dirty repo (no remote changes) commits and pushes ────────────────
echo ""
echo "-- sync_repository: dirty repo + auto-confirm --> synced --"

_create_mock_repo "$test_dir/dirty-repo" "dirty"
SYNC_AUTO_CONFIRM=true
result="$(sync_repository "$test_dir/dirty-repo" 2>/dev/null)" || true
assert_eq "synced" "$result" "a dirty repo auto-commits and syncs" || true
assert_eq "no" "$(has_uncommitted_changes "$test_dir/dirty-repo" && echo yes || echo no)" \
    "the dirty repo is clean after the commit" || true
assert_eq "no" "$(has_unpushed_commits "$test_dir/dirty-repo" && echo yes || echo no)" \
    "the commit was pushed to the remote" || true

# ── Test: a dirty repo in non-interactive mode is skipped ────────────────────
echo ""
echo "-- sync_repository: dirty repo, non-interactive --> skipped --"

_create_mock_repo "$test_dir/dirty-skip" "dirty"
SYNC_AUTO_CONFIRM=false
# No tty and no GSA_PROMPT_INPUT => ask_confirmation takes the non-interactive
# branch and the repo is skipped, left untouched.
result="$(sync_repository "$test_dir/dirty-skip" </dev/null 2>/dev/null)" || true
assert_eq "skipped" "$result" "a dirty repo is skipped when nothing can answer the prompt" || true
assert_eq "yes" "$(has_uncommitted_changes "$test_dir/dirty-skip" && echo yes || echo no)" \
    "the skipped repo keeps its uncommitted change" || true

cleanup_all
print_test_results
