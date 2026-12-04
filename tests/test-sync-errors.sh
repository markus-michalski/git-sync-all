#!/usr/bin/env bash
# shellcheck shell=bash
################################################################################
# Tests: fetch and push failures are surfaced, not hidden (issue #10)
#
# A failing remote used to be reported as "Clean (nothing to sync)" because the
# fetch error was swallowed (`fetch_remote ... 2>/dev/null || true`) and the push
# error was discarded (`push_commits ... 2>/dev/null`). These tests point a repo
# at an unreachable remote and assert that sync_repository prints "failed" and
# that the underlying git reason reaches stderr.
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
SYNC_TAGS=false
SYNC_COMMIT_MSG="chore: auto-sync from test"
SYNC_COMMIT_BODY=""

echo "=== Sync Error Surfacing Tests (#10) ==="

test_dir="$(mktemp -d)"
_TEST_DIRS+=("$test_dir")

# ── Test: an unreachable remote on fetch is reported as failed ───────────────
echo ""
echo "-- sync_repository: fetch against unreachable remote --> failed --"

_create_mock_repo "$test_dir/fetch-fail" "clean"
git -C "$test_dir/fetch-fail" remote set-url origin /nonexistent/path.git
SYNC_AUTO_CONFIRM=true

err_file="$(mktemp)"
result="$(sync_repository "$test_dir/fetch-fail" 2>"$err_file")" || true
stderr="$(cat "$err_file")"
rm -f "$err_file"

assert_eq "failed" "$result" "a failed fetch is reported as failed, not clean" || true
assert_contains "$stderr" "Fetch failed" "the fetch failure is named on stderr" || true
# Assert on the remote path (locale-independent) rather than git's "fatal"
# wording, which is translated under non-English locales.
assert_contains "$stderr" "/nonexistent/path.git" "git's fetch error reason is surfaced on stderr" || true

# ── Test: an unreachable remote on push is reported as failed ────────────────
echo ""
echo "-- sync_repository: push against unreachable remote --> failed --"

_create_mock_repo "$test_dir/push-fail" "unpushed"
git -C "$test_dir/push-fail" remote set-url origin /nonexistent/path.git
SYNC_AUTO_CONFIRM=true
# Skip the fetch step so we reach the push path in isolation.
NO_PULL=true

err_file="$(mktemp)"
result="$(sync_repository "$test_dir/push-fail" 2>"$err_file")" || true
stderr="$(cat "$err_file")"
rm -f "$err_file"
NO_PULL=false

assert_eq "failed" "$result" "a failed push is reported as failed" || true
assert_contains "$stderr" "Push failed" "the push failure is named on stderr" || true
# Assert on the remote path (locale-independent) rather than git's "fatal"
# wording, which is translated under non-English locales.
assert_contains "$stderr" "/nonexistent/path.git" "git's push error reason is surfaced on stderr" || true

# Helper: run sync_repository, capture stdout in $result and stderr in $stderr.
_sync_capture() {
    local err_file
    err_file="$(mktemp)"
    result="$(sync_repository "$1" 2>"$err_file")" || true
    stderr="$(cat "$err_file")"
    rm -f "$err_file"
}

# ── Test: a branch without an upstream is not a fetch failure ────────────────
echo ""
echo "-- sync_repository: local-only branch --> clean, not failed --"

_create_mock_repo "$test_dir/local-only" "clean"
git -C "$test_dir/local-only" checkout --quiet -b feature/never-pushed
_sync_capture "$test_dir/local-only"
assert_eq "clean" "$result" "a branch that was never pushed is not reported as failed" || true

# Even with an unreachable remote nothing is fetched for such a branch.
git -C "$test_dir/local-only" remote set-url origin /nonexistent/path.git
_sync_capture "$test_dir/local-only"
assert_eq "clean" "$result" "no upstream: no fetch is attempted" || true

# ── Test: the fetch follows the upstream, not the local branch name ──────────
echo ""
echo "-- sync_repository: upstream with another name --> clean, not failed --"

_create_mock_repo "$test_dir/renamed" "clean"
main_branch="$(git -C "$test_dir/renamed" rev-parse --abbrev-ref HEAD)"
git -C "$test_dir/renamed" checkout --quiet -b renamed --track "origin/$main_branch"
_sync_capture "$test_dir/renamed"
assert_eq "clean" "$result" "a branch tracking differently named remote branch is fetched correctly" || true

# The upstream moves: pull must follow the upstream name too.
_create_mock_repo "$test_dir/renamed-pull" "clean"
main_branch="$(git -C "$test_dir/renamed-pull" rev-parse --abbrev-ref HEAD)"
git -C "$test_dir/renamed-pull" checkout --quiet -b renamed --track "origin/$main_branch"
_push_remote_change "$test_dir/renamed-pull.bare" "from-remote.txt" "remote work" "remote: add file"
_sync_capture "$test_dir/renamed-pull"
assert_eq "synced" "$result" "a renamed branch pulls from its upstream when that advances" || true
assert_eq "true" "$([[ -f "$test_dir/renamed-pull/from-remote.txt" ]] && echo true || echo false)" "the upstream commit arrived" || true

# Local commits are pushed to the upstream branch, not to a branch of the local name.
_create_mock_repo "$test_dir/renamed-push" "clean"
main_branch="$(git -C "$test_dir/renamed-push" rev-parse --abbrev-ref HEAD)"
git -C "$test_dir/renamed-push" checkout --quiet -b renamed --track "origin/$main_branch"
echo "local" >"$test_dir/renamed-push/local.txt"
git -C "$test_dir/renamed-push" add -A
git -C "$test_dir/renamed-push" commit --quiet -m "local work"
_sync_capture "$test_dir/renamed-push"
assert_eq "synced" "$result" "a renamed branch pushes to its upstream" || true
assert_eq "$(git -C "$test_dir/renamed-push" rev-parse HEAD)" \
    "$(git --git-dir="$test_dir/renamed-push.bare" rev-parse "refs/heads/$main_branch")" \
    "the upstream branch has the local commit" || true

# An upstream on another remote than SYNC_REMOTE is not fetched (no failure).
_create_mock_repo "$test_dir/other-remote" "clean"
# The upstream remote is unreachable: a fetch against it would fail the repo.
git -C "$test_dir/other-remote" remote set-url origin /nonexistent/path.git
SYNC_REMOTE="elsewhere"
_sync_capture "$test_dir/other-remote"
SYNC_REMOTE="origin"
assert_eq "clean" "$result" "an upstream on another remote than SYNC_REMOTE is left alone" || true

# ── Test: dry-run does not fail on an unreachable remote ─────────────────────
echo ""
echo "-- sync_repository: dry-run with unreachable remote --> not failed --"

_create_mock_repo "$test_dir/dry-run-fail" "clean"
git -C "$test_dir/dry-run-fail" remote set-url origin /nonexistent/path.git
DRY_RUN=true
SYNC_VERBOSITY=1
_sync_capture "$test_dir/dry-run-fail"
DRY_RUN=false
SYNC_VERBOSITY=0
assert_ne "failed" "$result" "a dry-run preview never fails the run on a fetch error" || true
if [[ "$stderr" == *"/nonexistent/path.git"* ]]; then
    assert_eq "quiet" "noisy" "git's error text stays out of normal dry-run output" || true
else
    assert_eq "quiet" "quiet" "git's error text stays out of normal dry-run output" || true
fi

# ── Test: tag-sync failure is a warning and does not fail the repo ───────────
echo ""
echo "-- sync_repository: tag sync failure --> warning, repo still ok --"

_create_mock_repo "$test_dir/tags-fail" "clean"
git -C "$test_dir/tags-fail" remote set-url origin /nonexistent/path.git
git -C "$test_dir/tags-fail" checkout --quiet -b feature/no-upstream
SYNC_TAGS=true
SYNC_VERBOSITY=1
_sync_capture "$test_dir/tags-fail"
SYNC_TAGS=false
SYNC_VERBOSITY=0
assert_eq "clean" "$result" "a tag-sync failure alone does not fail the repo" || true
assert_contains "$stderr" "Tag sync failed" "the tag-sync failure is shown as a warning" || true
assert_contains "$stderr" "/nonexistent/path.git" "the tag-sync reason is shown" || true

cleanup_all
print_test_results
