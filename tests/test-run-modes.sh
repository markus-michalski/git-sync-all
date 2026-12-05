#!/usr/bin/env bash
# shellcheck shell=bash
################################################################################
# Tests: exit codes of the run modes, driven through the real binary (#13)
#
# main() calls run_verify / run_issues / run_sync and exits with their return
# code. The library tests only see the stats strings, so a wrong `cut` field or
# broken `exit $?` wiring in the wrappers would not show up there. These tests
# start bin/git-sync-all in an isolated HOME and check the exit code and the
# user-visible output.
################################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
BIN="$PROJECT_DIR/bin/git-sync-all"

source "$SCRIPT_DIR/test-helpers.sh"

echo "=== Run Mode Exit Code Tests (#13) ==="

# Fresh isolated HOME with an inventory listing the given repo names.
# Prints the HOME path; the inventory lives where the tool looks for it.
_make_home() {
    local home
    home="$(mktemp -d)"
    _TEST_DIRS+=("$home")
    mkdir -p "$home/.config/git-sync-all"
    {
        echo "all:"
        local name
        for name in "$@"; do
            echo "  - $name"
        done
    } >"$home/.config/git-sync-all/repos.yml"
    echo "$home"
}

# Run the binary; sets RUN_RC and RUN_ERR (stderr text). Extra args are flags.
# Env: RUN_HOME, RUN_BASE, optional RUN_PATH_PREFIX (dir with a gh stub).
_run_bin() {
    local err="$RUN_HOME/stderr.txt"
    RUN_RC=0
    # CI runners export XDG_CONFIG_HOME, which would point at the real config
    env -u XDG_RUNTIME_DIR -u XDG_STATE_HOME -u XDG_CONFIG_HOME -u XDG_DATA_HOME \
        -u XDG_CACHE_HOME HOME="$RUN_HOME" \
        PATH="${RUN_PATH_PREFIX:+$RUN_PATH_PREFIX:}$PATH" \
        SYNC_BASE_DIRS="$RUN_BASE" SYNC_SCAN_DEPTH=3 SYNC_AUTO_CONFIRM=false \
        "$BIN" "$@" </dev/null >/dev/null 2>"$err" || RUN_RC=$?
    RUN_ERR="$(cat "$err")"
}

# A gh stub: auth succeeds, `issue list` prints the given lines (may be empty).
_make_gh_stub() {
    local dir="$1" issues="$2"
    mkdir -p "$dir"
    # shellcheck disable=SC2016 # single quotes are intentional: the stub expands $1 $2 itself
    {
        echo '#!/usr/bin/env bash'
        echo 'case "$1 $2" in'
        echo '    "auth status") exit 0 ;;'
        echo "    \"issue list\") printf '%b' '$issues'; exit 0 ;;"
        echo 'esac'
        echo 'exit 0'
    } >"$dir/gh"
    chmod +x "$dir/gh"
}

# ── --verify ─────────────────────────────────────────────────────────────────
echo ""
echo "-- --verify exit codes --"

base="$(mktemp -d)"
_TEST_DIRS+=("$base")
create_single_mock_repo "$base" "alpha"

RUN_BASE="$base"
RUN_HOME="$(_make_home alpha ghost)"
_run_bin --verify
assert_eq "1" "$RUN_RC" "--verify exits 1 when an inventory repo is missing" || true
assert_contains "$RUN_ERR" "ghost" "--verify names the missing repo" || true

RUN_HOME="$(_make_home alpha)"
_run_bin --verify
assert_eq "0" "$RUN_RC" "--verify exits 0 when every inventory repo exists" || true

# ── --verify duplicate names (first one wins, warning is shown) ──────────────
echo ""
echo "-- --verify warns about duplicate repo names --"

dup_base="$(mktemp -d)"
_TEST_DIRS+=("$dup_base")
mkdir -p "$dup_base/one" "$dup_base/two"
create_single_mock_repo "$dup_base/one" "alpha"
create_single_mock_repo "$dup_base/two" "alpha"

RUN_BASE="$dup_base"
RUN_HOME="$(_make_home alpha)"
_run_bin --verify
assert_contains "$RUN_ERR" "Duplicate repository name" "--verify shows the duplicate warning" || true
assert_eq "1" "$(grep -c 'Duplicate repository name' <<<"$RUN_ERR")" \
    "the duplicate warning appears once per run" || true

# The warning is a data-integrity notice: it also shows with --quiet.
_run_bin --verify --quiet
assert_contains "$RUN_ERR" "Duplicate repository name" "the duplicate warning is not silenced by --quiet" || true

# ── --issues ─────────────────────────────────────────────────────────────────
echo ""
echo "-- --issues exit codes --"

gh_base="$(mktemp -d)"
_TEST_DIRS+=("$gh_base")
create_single_mock_repo "$gh_base" "alpha"
git -C "$gh_base/alpha" remote set-url origin "git@github.com:example/alpha.git"

RUN_BASE="$gh_base"
RUN_HOME="$(_make_home alpha)"

stub_open="$(mktemp -d)"
_TEST_DIRS+=("$stub_open")
_make_gh_stub "$stub_open" '1\tSome bug\n'
RUN_PATH_PREFIX="$stub_open"
_run_bin --issues
assert_eq "1" "$RUN_RC" "--issues exits 1 when a repo has open issues" || true
assert_contains "$RUN_ERR" "alpha" "--issues lists the repo with the open issue" || true
assert_contains "$RUN_ERR" "1 of 1 repos have open issues" "--issues reports the repo count" || true

stub_none="$(mktemp -d)"
_TEST_DIRS+=("$stub_none")
_make_gh_stub "$stub_none" ''
RUN_PATH_PREFIX="$stub_none"
_run_bin --issues
assert_eq "0" "$RUN_RC" "--issues exits 0 when no repo has open issues" || true
assert_contains "$RUN_ERR" "No open issues in any of the 1 repositories" "--issues reports that nothing is open" || true
RUN_PATH_PREFIX=""

# ── default sync ─────────────────────────────────────────────────────────────
echo ""
echo "-- sync exit codes --"

sync_base="$(mktemp -d)"
_TEST_DIRS+=("$sync_base")
create_single_mock_repo "$sync_base" "healthy"

RUN_BASE="$sync_base"
RUN_HOME="$(_make_home)"
_run_bin
assert_eq "0" "$RUN_RC" "sync exits 0 when every repo is fine" || true

# A remote that cannot be fetched counts as a failed repo.
create_single_mock_repo "$sync_base" "broken"
git -C "$sync_base/broken" remote set-url origin "$sync_base/does-not-exist.git"
_run_bin
assert_eq "1" "$RUN_RC" "sync exits 1 when a repo failed" || true

cleanup_all
print_test_results
