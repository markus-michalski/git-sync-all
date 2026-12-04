#!/usr/bin/env bash
# shellcheck shell=bash
################################################################################
# Tests: quit aborts the whole run (issue #6)
#
# Answering `q` at an interactive prompt must stop the entire run: the current
# repo is left untouched and no later repo is processed. The old code called
# `exit 0` inside sync_repository, which runs in a `$(...)` subshell, so only
# that subshell ended; the main loop carried on and counted the quit as a
# failed repo.
#
# Interactive prompts read from ${GSA_PROMPT_INPUT:-/dev/tty}; setting
# GSA_PROMPT_INPUT to a file both marks the run interactive and feeds the
# keystrokes, so the real prompt code can be driven without a terminal.
################################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/lib/core.sh"
source "$PROJECT_DIR/lib/config.sh"
source "$PROJECT_DIR/lib/git-ops.sh"
source "$PROJECT_DIR/lib/sync.sh"
source "$SCRIPT_DIR/test-helpers.sh"

SYNC_REMOTE="origin"
SYNC_PULL_STRATEGY="rebase"
DRY_RUN=false
NO_PULL=false
NO_PUSH=false
NO_COMMIT=false
SYNC_AUTO_CONFIRM=false
SYNC_COMMIT_MSG="chore: auto-sync from test"
SYNC_COMMIT_BODY=""

echo "=== Quit Abort Tests (#6) ==="

# ── Test: feeding q at the first repo stops the run (end to end) ──────────────
echo ""
echo "-- q aborts the run through the real prompt --"

test_dir="$(mktemp -d)"
_TEST_DIRS+=("$test_dir")
# Two dirty repos (no remote changes -> the simple commit prompt is used).
_create_mock_repo "$test_dir/aaa-repo" "dirty"
_create_mock_repo "$test_dir/zzz-repo" "dirty"
quit_repos=("$test_dir/aaa-repo" "$test_dir/zzz-repo")

input="$test_dir/keys"
printf 'q\n' >"$input"

stderr_file="$test_dir/stderr"
rc=0
SYNC_VERBOSITY=1
stats="$(GSA_PROMPT_INPUT="$input" sync_all quit_repos 2>"$stderr_file")" || rc=$?
SYNC_VERBOSITY=0
stderr_text="$(cat "$stderr_file")"

assert_eq "10" "$rc" "sync_all signals the abort to the caller (return 10)" || true
assert_contains "$stderr_text" "aaa-repo" "the first repo was reached" || true
assert_eq "no" "$(grep -q 'zzz-repo' "$stderr_file" && echo yes || echo no)" \
    "no later repo is processed after q" || true
# The quit repo is not miscounted as failed.
assert_eq "0" "$(echo "$stats" | cut -d: -f5)" "quit is not counted as a failed repo" || true

# The second repo must be untouched: still dirty, no new commit.
assert_eq "yes" "$(has_uncommitted_changes "$test_dir/zzz-repo" && echo yes || echo no)" \
    "the untouched repo still has its uncommitted change" || true

# ── Test: ask_confirmation returns the quit code instead of exiting ──────────
echo ""
echo "-- ask_confirmation signals quit without exit --"

input2="$test_dir/keys2"
printf 'q\n' >"$input2"
rc=0
# Runs in the current shell; if it called `exit` the test would die here.
GSA_PROMPT_INPUT="$input2" ask_confirmation "proceed?" >/dev/null 2>&1 || rc=$?
assert_eq "2" "$rc" "ask_confirmation returns 2 (quit), does not exit the process" || true

input3="$test_dir/keys3"
printf 'n\n' >"$input3"
rc=0
GSA_PROMPT_INPUT="$input3" ask_confirmation "proceed?" >/dev/null 2>&1 || rc=$?
assert_eq "1" "$rc" "ask_confirmation still returns 1 for no" || true

input4="$test_dir/keys4"
printf 'y\n' >"$input4"
rc=0
GSA_PROMPT_INPUT="$input4" ask_confirmation "proceed?" >/dev/null 2>&1 || rc=$?
assert_eq "0" "$rc" "ask_confirmation still returns 0 for yes" || true

# ── Test: sync_all loop semantics with scripted result tokens (stub) ─────────
# Deterministic check that sync_all counts repos before the quit, stops at it,
# and does not touch repos after it. Keep this LAST: it overrides
# sync_repository. The repo's basename suffix after the last '-' is its result.
echo ""
echo "-- sync_all stops the loop on a quit token --"

sync_repository() {
    local name
    name="$(basename "$1")"
    echo "PROCESSED:$name" >&2
    echo "${name##*-}"
}

stub_dir="$test_dir/stub"
stub_repos=("$stub_dir/r1-synced" "$stub_dir/r2-skipped" "$stub_dir/r3-quit" "$stub_dir/r4-clean")

stub_err="$test_dir/stub_err"
rc=0
stub_stats="$(sync_all stub_repos 2>"$stub_err")" || rc=$?

assert_eq "10" "$rc" "sync_all returns 10 when a repo quits" || true
assert_eq "2:0:1:1:0" "$stub_stats" "counts the two repos before quit, nothing after (total:clean:synced:skipped:failed)" || true
assert_eq "no" "$(grep -q 'r4-clean' "$stub_err" && echo yes || echo no)" \
    "the repo after the quit is never processed" || true

cleanup_all
print_test_results
