#!/usr/bin/env bash
# shellcheck shell=bash
################################################################################
# Tests: Lock file handling, config file checks, output sanitising,
#        protected file patterns
################################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/lib/core.sh"
source "$PROJECT_DIR/lib/config.sh"
source "$PROJECT_DIR/lib/git-ops.sh"
source "$SCRIPT_DIR/test-helpers.sh"

SYNC_VERBOSITY=0
_disable_colors

# POSIX permission bits are not meaningful in Git Bash on Windows
_posix_perms=true
case "${OSTYPE:-}" in
    msys* | cygwin* | win32*) _posix_perms=false ;;
esac

# Run a snippet in a fresh shell with the libraries loaded and an isolated HOME
# $1 - HOME directory, $2 - snippet
_run_isolated() {
    local home_dir="$1"
    local snippet="$2"
    env -u XDG_RUNTIME_DIR -u XDG_STATE_HOME HOME="$home_dir" \
        bash -c "source '$PROJECT_DIR/lib/core.sh'; source '$PROJECT_DIR/lib/config.sh'; $snippet" 2>&1
}

echo "=== Safety Tests ==="

# ── Lock file location ───────────────────────────────────────────────────────
echo ""
echo "-- lock file location --"

home_dir=$(mktemp -d)
_TEST_DIRS+=("$home_dir")

# shellcheck disable=SC2016
lock_path=$(_run_isolated "$home_dir" 'acquire_lock; echo "$GSA_LOCK_FILE"' | tail -1)
assert_eq "$home_dir/.local/state/git-sync-all/git-sync-all.lock" "$lock_path" \
    "lock lives in the per-user state directory, not /tmp" || true

if [[ "$_posix_perms" == "true" ]]; then
    # shellcheck disable=SC2016
    dir_mode=$(_run_isolated "$home_dir" 'acquire_lock; stat -c %a "$(dirname "$GSA_LOCK_FILE")"' | tail -1)
    assert_eq "700" "$dir_mode" "lock directory is private (700)" || true
fi

# ── Lock file: second instance ───────────────────────────────────────────────
echo ""
echo "-- lock file: running instance --"

home_dir=$(mktemp -d)
_TEST_DIRS+=("$home_dir")
lock_file="$home_dir/.local/state/git-sync-all/git-sync-all.lock"

env -u XDG_RUNTIME_DIR -u XDG_STATE_HOME HOME="$home_dir" \
    bash -c "source '$PROJECT_DIR/lib/core.sh'; acquire_lock; sleep 10" >/dev/null 2>&1 &
holder_pid=$!

for _ in $(seq 1 50); do
    [[ -s "$lock_file" ]] && break
    sleep 0.1
done

second_out=""
second_rc=0
second_out=$(_run_isolated "$home_dir" 'acquire_lock') || second_rc=$?
assert_ne "0" "$second_rc" "second instance is refused" || true
assert_contains "$second_out" "Another instance" "refusal message names the cause" || true
assert_eq "yes" "$([[ -s "$lock_file" ]] && echo yes || echo no)" \
    "refused instance leaves the running instance's lock in place" || true

kill "$holder_pid" 2>/dev/null || true
wait "$holder_pid" 2>/dev/null || true

# ── Lock file: stale and invalid content ─────────────────────────────────────
echo ""
echo "-- lock file: stale content --"

home_dir=$(mktemp -d)
_TEST_DIRS+=("$home_dir")
mkdir -p "$home_dir/.local/state/git-sync-all"
echo "not-a-pid" >"$home_dir/.local/state/git-sync-all/git-sync-all.lock"

stale_rc=0
_run_isolated "$home_dir" 'acquire_lock' >/dev/null || stale_rc=$?
assert_eq "0" "$stale_rc" "non-numeric lock content counts as stale" || true

# ── Lock file: symbolic link ─────────────────────────────────────────────────
echo ""
echo "-- lock file: symbolic link --"

home_dir=$(mktemp -d)
_TEST_DIRS+=("$home_dir")
mkdir -p "$home_dir/.local/state/git-sync-all"
echo "keep me" >"$home_dir/victim.txt"

if ln -s "$home_dir/victim.txt" "$home_dir/.local/state/git-sync-all/git-sync-all.lock" 2>/dev/null; then
    link_rc=0
    _run_isolated "$home_dir" 'acquire_lock' >/dev/null || link_rc=$?
    assert_ne "0" "$link_rc" "lock path that is a symbolic link is refused" || true
    assert_eq "keep me" "$(cat "$home_dir/victim.txt")" "link target is not modified" || true
else
    echo "  SKIP symbolic links not available"
fi

# ── Config file checks ───────────────────────────────────────────────────────
echo ""
echo "-- config file permissions --"

if [[ "$_posix_perms" == "true" ]]; then
    home_dir=$(mktemp -d)
    _TEST_DIRS+=("$home_dir")
    mkdir -p "$home_dir/repos"
    printf 'SYNC_BASE_DIRS="%s/repos"\nSYNC_SCAN_DEPTH=4\n' "$home_dir" >"$home_dir/config.conf"

    chmod 600 "$home_dir/config.conf"
    ok_out=$(_run_isolated "$home_dir" "load_config '$home_dir/config.conf'; echo \"depth=\$SYNC_SCAN_DEPTH\"" | tail -1)
    assert_eq "depth=4" "$ok_out" "private config file is loaded" || true

    chmod 664 "$home_dir/config.conf"
    grp_out=$(_run_isolated "$home_dir" "load_config '$home_dir/config.conf'; echo \"depth=\$SYNC_SCAN_DEPTH\"" | tail -1)
    assert_eq "depth=4" "$grp_out" "group-writable config file is still loaded (private user groups)" || true

    chmod 666 "$home_dir/config.conf"
    bad_rc=0
    bad_out=$(_run_isolated "$home_dir" "load_config '$home_dir/config.conf'") || bad_rc=$?
    assert_ne "0" "$bad_rc" "world-writable config file is refused" || true
    assert_contains "$bad_out" "writable by others" "refusal explains how to fix it" || true
else
    echo "  SKIP POSIX permissions not available"
fi

# ── Output sanitising ────────────────────────────────────────────────────────
echo ""
echo "-- output sanitising --"

quoted='"x\033[31my"'
rendered=$(echo -e "$(_safe_text "$quoted")")
assert_eq "$quoted" "$rendered" "quoted escape sequences stay literal under echo -e" || true

raw=$(_safe_text $'a\033[31mb')
assert_eq "a?[31mb" "$raw" "raw control characters are replaced" || true

assert_eq "plain name-1.0" "$(_safe_text 'plain name-1.0')" "ordinary text is unchanged" || true

test_dir=$(mktemp -d)
_TEST_DIRS+=("$test_dir")
create_single_mock_repo "$test_dir" "odd-names" "clean"
if touch "$test_dir/odd-names/$(printf 'a\033[31mb')" 2>/dev/null; then
    changed_out=$(show_changed_files "$test_dir/odd-names" 5 2>&1)
    has_escape=no
    [[ "$changed_out" == *$'\033'* ]] && has_escape=yes
    assert_eq "no" "$has_escape" "changed file list contains no escape characters" || true
else
    echo "  SKIP file names with control characters not supported"
fi

# ── Protected file patterns ──────────────────────────────────────────────────
echo ""
echo "-- protected file patterns --"

_head_files() {
    git -C "$1" show --name-only --pretty=format: HEAD | sort | tr '\n' ' '
}

SYNC_PROTECT_SECRETS=true
SYNC_PROTECT_PATTERNS=""

test_dir=$(mktemp -d)
_TEST_DIRS+=("$test_dir")
create_single_mock_repo "$test_dir" "guard" "clean"
repo="$test_dir/guard"
echo "x" >"$repo/app.txt"
echo "SECRET=1" >"$repo/.env"
echo "SECRET=" >"$repo/.env.example"
echo "k" >"$repo/server.pem"
echo "k" >"$repo/id_rsa"

DRY_RUN=false
commit_changes "$repo" "test commit" "" >/dev/null 2>&1 || true
committed=$(_head_files "$repo")
assert_contains "$committed" "app.txt" "ordinary files are committed" || true
assert_contains "$committed" ".env.example" "example env files are committed" || true
assert_eq "no" "$([[ "$committed" == *".env "* ]] && echo yes || echo no)" ".env is not committed" || true
assert_eq "no" "$([[ "$committed" == *"server.pem"* ]] && echo yes || echo no)" "key files are not committed" || true
assert_eq "no" "$([[ "$committed" == *"id_rsa"* ]] && echo yes || echo no)" "private keys are not committed" || true
assert_contains "$(git -C "$repo" status --porcelain)" "?? .env" "skipped files stay untouched on disk" || true

# Only protected files pending: no commit is created, call succeeds
test_dir=$(mktemp -d)
_TEST_DIRS+=("$test_dir")
create_single_mock_repo "$test_dir" "only-protected" "clean"
repo="$test_dir/only-protected"
echo "SECRET=1" >"$repo/.env"
head_before=$(git -C "$repo" rev-parse HEAD)
only_rc=0
commit_changes "$repo" "test commit" "" >/dev/null 2>&1 || only_rc=$?
assert_eq "0" "$only_rc" "nothing left to commit is not an error" || true
assert_eq "$head_before" "$(git -C "$repo" rev-parse HEAD)" "no empty commit is created" || true

# Already tracked files are not affected
test_dir=$(mktemp -d)
_TEST_DIRS+=("$test_dir")
create_single_mock_repo "$test_dir" "tracked" "clean"
repo="$test_dir/tracked"
echo "A=1" >"$repo/.env"
git -C "$repo" add -f .env
git -C "$repo" commit -m "tracked env" --quiet
echo "A=2" >"$repo/.env"
commit_changes "$repo" "update" "" >/dev/null 2>&1 || true
assert_contains "$(_head_files "$repo")" ".env" "changes to already tracked files are committed" || true

# Custom patterns
test_dir=$(mktemp -d)
_TEST_DIRS+=("$test_dir")
create_single_mock_repo "$test_dir" "custom" "clean"
repo="$test_dir/custom"
echo "d" >"$repo/db.dump"
echo "x" >"$repo/notes.txt"
SYNC_PROTECT_PATTERNS="*.dump"
commit_changes "$repo" "custom" "" >/dev/null 2>&1 || true
custom_files=$(_head_files "$repo")
assert_contains "$custom_files" "notes.txt" "custom patterns: other files are committed" || true
assert_eq "no" "$([[ "$custom_files" == *"db.dump"* ]] && echo yes || echo no)" "custom patterns are honoured" || true

# Opt-out
test_dir=$(mktemp -d)
_TEST_DIRS+=("$test_dir")
create_single_mock_repo "$test_dir" "optout" "clean"
repo="$test_dir/optout"
echo "SECRET=1" >"$repo/.env"
SYNC_PROTECT_PATTERNS=""
SYNC_PROTECT_SECRETS=false
commit_changes "$repo" "optout" "" >/dev/null 2>&1 || true
assert_contains "$(_head_files "$repo")" ".env" "protection can be switched off" || true
SYNC_PROTECT_SECRETS=true

cleanup_all
print_test_results
