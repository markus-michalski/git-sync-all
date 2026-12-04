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

cleanup_all
print_test_results
