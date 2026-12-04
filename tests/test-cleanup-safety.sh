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

# A failed assertion must not end the file: every broken case is reported and
# print_test_results sets the exit status.
set +e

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

# ── Helpers for the cases below ──────────────────────────────────────────────
_exists() { [[ -e "$1" ]] && echo true || echo false; }

# Each case: a repo whose work exists nowhere else must need the 2nd confirmation.
_assert_needs_second_confirm() {
    local label="$1" repo="$2"
    local input_file stats
    input_file=$(_make_input "y" "n")
    local -a repos=("$repo")
    stats=$(GSA_PROMPT_INPUT="$input_file" offer_cleanup_untracked repos 2>/dev/null)
    assert_eq "1:0:1" "$stats" "$label: kept when the 2nd confirmation is declined"
    assert_eq "true" "$(_exists "$repo")" "$label: dir still exists"
}

# ── (g) repo without any remote, with local commits ──────────────────────────
test_no_remote_repo_needs_second_confirm() {
    local test_dir
    test_dir=$(mktemp -d)
    _TEST_DIRS+=("$test_dir")
    create_single_mock_repo "$test_dir" "no-remote" "no-remote"
    _assert_needs_second_confirm "repo without a remote" "$test_dir/no-remote"
}
test_no_remote_repo_needs_second_confirm

# ── (h) current branch never pushed (no upstream) ────────────────────────────
test_local_only_branch_needs_second_confirm() {
    local test_dir
    test_dir=$(mktemp -d)
    _TEST_DIRS+=("$test_dir")
    create_single_mock_repo "$test_dir" "local-branch" "clean"
    git -C "$test_dir/local-branch" checkout --quiet -b feature/local-only
    echo "x" >"$test_dir/local-branch/only-here.txt"
    git -C "$test_dir/local-branch" add -A
    git -C "$test_dir/local-branch" commit --quiet -m "local only"
    _assert_needs_second_confirm "branch without an upstream" "$test_dir/local-branch"
}
test_local_only_branch_needs_second_confirm

# ── (i) unpushed commits on ANOTHER branch, current branch is clean ──────────
test_other_branch_commits_need_second_confirm() {
    local test_dir
    test_dir=$(mktemp -d)
    _TEST_DIRS+=("$test_dir")
    create_single_mock_repo "$test_dir" "other-branch" "clean"
    local main_branch
    main_branch=$(git -C "$test_dir/other-branch" rev-parse --abbrev-ref HEAD)
    git -C "$test_dir/other-branch" checkout --quiet -b side
    echo "x" >"$test_dir/other-branch/side.txt"
    git -C "$test_dir/other-branch" add -A
    git -C "$test_dir/other-branch" commit --quiet -m "side work"
    git -C "$test_dir/other-branch" checkout --quiet "$main_branch"
    _assert_needs_second_confirm "unpushed commits on another branch" "$test_dir/other-branch"
}
test_other_branch_commits_need_second_confirm

# ── (j) git-ignored file (a .env is stored nowhere else) ─────────────────────
test_ignored_file_needs_second_confirm() {
    local test_dir
    test_dir=$(mktemp -d)
    _TEST_DIRS+=("$test_dir")
    create_single_mock_repo "$test_dir" "ignored" "clean"
    echo ".env" >>"$test_dir/ignored/.git/info/exclude"
    echo "SECRET=1" >"$test_dir/ignored/.env"
    _assert_needs_second_confirm "git-ignored file" "$test_dir/ignored"
}
test_ignored_file_needs_second_confirm

# ── (j1) a credential inside an ignored DIRECTORY needs the 2nd confirmation ─
test_credential_in_ignored_dir_needs_second_confirm() {
    local test_dir
    test_dir=$(mktemp -d)
    _TEST_DIRS+=("$test_dir")
    create_single_mock_repo "$test_dir" "ignored-dir" "clean"
    printf 'certs/\nconfig/local/\n' >>"$test_dir/ignored-dir/.git/info/exclude"
    mkdir -p "$test_dir/ignored-dir/certs" "$test_dir/ignored-dir/config/local"
    echo "key" >"$test_dir/ignored-dir/certs/server.key"
    _assert_needs_second_confirm "key in an ignored directory" "$test_dir/ignored-dir"

    create_single_mock_repo "$test_dir" "ignored-nested" "clean"
    printf 'config/local/\n' >>"$test_dir/ignored-nested/.git/info/exclude"
    mkdir -p "$test_dir/ignored-nested/config/local"
    echo "SECRET=1" >"$test_dir/ignored-nested/config/local/.env"
    _assert_needs_second_confirm ".env in a nested ignored directory" "$test_dir/ignored-nested"
}
test_credential_in_ignored_dir_needs_second_confirm

# ── (j2) ignored, regenerable files do not trigger the second prompt ─────────
test_ignored_build_output_single_confirm() {
    local test_dir input_file stats
    test_dir=$(mktemp -d)
    _TEST_DIRS+=("$test_dir")
    create_single_mock_repo "$test_dir" "built" "clean"
    printf 'node_modules/\nvendor/\n' >>"$test_dir/built/.git/info/exclude"
    mkdir -p "$test_dir/built/node_modules" "$test_dir/built/vendor"
    echo "x" >"$test_dir/built/node_modules/dep.js"
    input_file=$(_make_input "y")
    local -a repos=("$test_dir/built")
    stats=$(GSA_PROMPT_INPUT="$input_file" offer_cleanup_untracked repos 2>/dev/null)
    assert_eq "1:1:0" "$stats" "ignored build output does not need a second confirmation"
    assert_eq "false" "$(_exists "$test_dir/built")" "the repo with only ignored build output is gone"
}
test_ignored_build_output_single_confirm

# ── (k) a plain directory without .git is removable with one 'y' ─────────────
test_non_git_dir_single_confirm() {
    local test_dir input_file stats
    test_dir=$(mktemp -d)
    _TEST_DIRS+=("$test_dir")
    mkdir -p "$test_dir/plain"
    echo "x" >"$test_dir/plain/file.txt"
    input_file=$(_make_input "y")
    local -a repos=("$test_dir/plain")
    stats=$(GSA_PROMPT_INPUT="$input_file" offer_cleanup_untracked repos 2>/dev/null)
    assert_eq "1:1:0" "$stats" "plain directory removed with a single 'y'"
    assert_eq "false" "$(_exists "$test_dir/plain")" "plain directory is gone"
}
test_non_git_dir_single_confirm

# ── (l) a .git that git cannot inspect fails closed ──────────────────────────
test_uninspectable_repo_needs_second_confirm() {
    local test_dir
    test_dir=$(mktemp -d)
    _TEST_DIRS+=("$test_dir")
    mkdir -p "$test_dir/broken"
    echo "gitdir: /nonexistent/gitdir" >"$test_dir/broken/.git"
    local summary
    summary=$(_cleanup_unsaved_summary "$test_dir/broken")
    assert_contains "$summary" "could not inspect" "an uninspectable repo is reported, not treated as safe"
    _assert_needs_second_confirm "uninspectable repo" "$test_dir/broken"
}
test_uninspectable_repo_needs_second_confirm

# ── (m) answers at the 2nd prompt: empty, EOF, 'yes', uppercase ──────────────
test_second_prompt_answers() {
    local test_dir input_file stats
    test_dir=$(mktemp -d)
    _TEST_DIRS+=("$test_dir")

    create_single_mock_repo "$test_dir" "empty-answer" "dirty"
    input_file=$(_make_input "y" "")
    local -a repos=("$test_dir/empty-answer")
    stats=$(GSA_PROMPT_INPUT="$input_file" offer_cleanup_untracked repos 2>/dev/null)
    assert_eq "1:0:1" "$stats" "an empty answer at the 2nd prompt means No"
    assert_eq "true" "$(_exists "$test_dir/empty-answer")" "empty answer keeps the repo"

    create_single_mock_repo "$test_dir" "eof-answer" "dirty"
    input_file=$(mktemp)
    _TEST_DIRS+=("$input_file")
    printf 'y\n' >"$input_file"
    repos=("$test_dir/eof-answer")
    stats=$(GSA_PROMPT_INPUT="$input_file" offer_cleanup_untracked repos 2>/dev/null)
    assert_eq "true" "$(_exists "$test_dir/eof-answer")" "end of input at the 2nd prompt keeps the repo"

    create_single_mock_repo "$test_dir" "upper-y" "dirty"
    input_file=$(_make_input "y" "Y")
    repos=("$test_dir/upper-y")
    stats=$(GSA_PROMPT_INPUT="$input_file" offer_cleanup_untracked repos 2>/dev/null)
    assert_eq "1:1:0" "$stats" "uppercase Y at the 2nd prompt confirms"
}
test_second_prompt_answers

# ── (n) 'q' and end of input at the first prompt keep the repo ───────────────
test_quit_at_first_prompt() {
    local test_dir input_file stats
    test_dir=$(mktemp -d)
    _TEST_DIRS+=("$test_dir")
    create_single_mock_repo "$test_dir" "quit-repo" "dirty"
    input_file=$(_make_input "q")
    local -a repos=("$test_dir/quit-repo")
    stats=$(GSA_PROMPT_INPUT="$input_file" offer_cleanup_untracked repos 2>/dev/null)
    assert_eq "1:0:1" "$stats" "q keeps the repo"
    assert_eq "true" "$(_exists "$test_dir/quit-repo")" "repo still exists after q"

    input_file=$(mktemp)
    _TEST_DIRS+=("$input_file")
    : >"$input_file"
    stats=$(GSA_PROMPT_INPUT="$input_file" offer_cleanup_untracked repos 2>/dev/null)
    assert_eq "true" "$(_exists "$test_dir/quit-repo")" "end of input at the 1st prompt keeps the repo"
}
test_quit_at_first_prompt

# ── (o) two dirty repos in one run keep the answers in order ─────────────────
test_two_repos_answer_order() {
    local test_dir input_file stats
    test_dir=$(mktemp -d)
    _TEST_DIRS+=("$test_dir")
    create_single_mock_repo "$test_dir" "first" "dirty"
    create_single_mock_repo "$test_dir" "second" "dirty"
    # first: y then n (kept). second: y then y (removed).
    input_file=$(_make_input "y" "n" "y" "y")
    local -a repos=("$test_dir/first" "$test_dir/second")
    stats=$(GSA_PROMPT_INPUT="$input_file" offer_cleanup_untracked repos 2>/dev/null)
    assert_eq "2:1:1" "$stats" "one repo kept, one removed"
    assert_eq "true" "$(_exists "$test_dir/first")" "the first repo was kept"
    assert_eq "false" "$(_exists "$test_dir/second")" "the second repo was removed"
}
test_two_repos_answer_order

# ── (p) the summary names every kind of unsaved work, joined with ', ' ───────
test_summary_text() {
    local test_dir summary
    test_dir=$(mktemp -d)
    _TEST_DIRS+=("$test_dir")
    create_single_mock_repo "$test_dir" "both" "unpushed"
    echo "dirty" >"$test_dir/both/dirty.txt"
    git -C "$test_dir/both" stash push -u -m s --quiet
    echo "dirty again" >"$test_dir/both/dirty2.txt"
    summary=$(_cleanup_unsaved_summary "$test_dir/both")
    assert_contains "$summary" "1 uncommitted file(s), 1 commit(s) on no remote, 1 stash(es)" \
        "the summary lists uncommitted files, commits and stashes with ', '"
}
test_summary_text

# ── Cleanup & Results ────────────────────────────────────────────────────────
cleanup_all
print_test_results
