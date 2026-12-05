#!/usr/bin/env bash
# shellcheck shell=bash
################################################################################
# Tests: Repository Discovery & Filtering
################################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/lib/core.sh"
source "$PROJECT_DIR/lib/config.sh"
source "$PROJECT_DIR/lib/repo-discovery.sh"
source "$SCRIPT_DIR/test-helpers.sh"

# Suppress log output
SYNC_VERBOSITY=0

echo "=== Repository Discovery Tests ==="

# ── Setup ────────────────────────────────────────────────────────────────────
test_dir=$(setup_test_repos)
SYNC_REMOTE="origin"

# ── Test: discovers repos with remotes ───────────────────────────────────────
echo ""
echo "-- basic discovery --"

SYNC_BASE_DIRS="$test_dir"
SYNC_SCAN_DEPTH=1
SYNC_EXCLUDE=""
SYNC_INCLUDE=""

local_repos=()
discover_repos local_repos

# Should find: clean-repo, dirty-repo, unpushed-repo (3 with remotes)
# Should NOT find: no-remote-repo, not-a-repo
assert_eq "3" "${#local_repos[@]}" "finds 3 repos with remotes" || true

# ── Test: exclude filter ─────────────────────────────────────────────────────
echo ""
echo "-- exclude filter --"

SYNC_EXCLUDE="dirty-repo"
local_repos=()
discover_repos local_repos
assert_eq "2" "${#local_repos[@]}" "exclude removes 1 repo" || true

# Multiple excludes
SYNC_EXCLUDE="dirty-repo:unpushed-repo"
local_repos=()
discover_repos local_repos
assert_eq "1" "${#local_repos[@]}" "exclude removes 2 repos" || true

# ── Test: include filter ─────────────────────────────────────────────────────
echo ""
echo "-- include filter --"

SYNC_EXCLUDE=""
SYNC_INCLUDE="clean-repo"
local_repos=()
discover_repos local_repos
assert_eq "1" "${#local_repos[@]}" "include whitelist: only 1 repo" || true

# Multiple includes
SYNC_INCLUDE="clean-repo:dirty-repo"
local_repos=()
discover_repos local_repos
assert_eq "2" "${#local_repos[@]}" "include whitelist: 2 repos" || true

# ── Test: include + exclude combined ─────────────────────────────────────────
echo ""
echo "-- include + exclude combined --"

SYNC_INCLUDE="clean-repo:dirty-repo"
SYNC_EXCLUDE="dirty-repo"
local_repos=()
discover_repos local_repos
assert_eq "1" "${#local_repos[@]}" "include + exclude: exclude wins for dirty-repo" || true

# ── Test: glob pattern matching ──────────────────────────────────────────────
echo ""
echo "-- glob patterns --"

SYNC_INCLUDE=""
SYNC_EXCLUDE="*-repo"
local_repos=()
discover_repos local_repos
assert_eq "0" "${#local_repos[@]}" "glob *-repo excludes all repos" || true

SYNC_EXCLUDE="clean-*"
local_repos=()
discover_repos local_repos
assert_eq "2" "${#local_repos[@]}" "glob clean-* excludes only clean-repo" || true

# ── Test: empty directory ────────────────────────────────────────────────────
echo ""
echo "-- empty directory --"

empty_dir=$(mktemp -d)
_TEST_DIRS+=("$empty_dir")
SYNC_BASE_DIRS="$empty_dir"
SYNC_EXCLUDE=""
SYNC_INCLUDE=""
local_repos=()
discover_repos local_repos
assert_eq "0" "${#local_repos[@]}" "empty directory returns 0 repos" || true

# ── Test: scan depth ─────────────────────────────────────────────────────────
echo ""
echo "-- scan depth --"

nested_dir=$(mktemp -d)
_TEST_DIRS+=("$nested_dir")
mkdir -p "$nested_dir/level1/level2"
_create_mock_repo "$nested_dir/level1/level2/deep-repo" "clean"

SYNC_BASE_DIRS="$nested_dir"
SYNC_SCAN_DEPTH=1
local_repos=()
discover_repos local_repos
assert_eq "0" "${#local_repos[@]}" "depth 1 does not find deep repos" || true

SYNC_SCAN_DEPTH=3
local_repos=()
discover_repos local_repos
assert_eq "1" "${#local_repos[@]}" "depth 3 finds deep repos" || true

# ── Test: scan_repos_by_name builds a name -> path map (#18) ─────────────────
echo ""
echo "-- scan_repos_by_name: name to path map --"

map_dir=$(mktemp -d)
_TEST_DIRS+=("$map_dir")
create_single_mock_repo "$map_dir" "alpha"
create_single_mock_repo "$map_dir" "beta"

SYNC_BASE_DIRS="$map_dir"
SYNC_SCAN_DEPTH=2
SYNC_EXCLUDE=""
SYNC_INCLUDE=""

declare -A name_map=()
scan_repos_by_name name_map 2>/dev/null
assert_eq "2" "${#name_map[@]}" "maps both repos by name" || true
assert_eq "$map_dir/alpha" "${name_map[alpha]:-}" "alpha maps to its path" || true
assert_eq "$map_dir/beta" "${name_map[beta]:-}" "beta maps to its path" || true
assert_eq "" "${name_map[missing]:-}" "an unknown name is absent from the map" || true

# ── Test: scan_repos_by_name warns about duplicate basenames (#18) ───────────
echo ""
echo "-- scan_repos_by_name: duplicate name warning --"

dup_dir=$(mktemp -d)
_TEST_DIRS+=("$dup_dir")
mkdir -p "$dup_dir/x" "$dup_dir/y"
create_single_mock_repo "$dup_dir/x" "dup"
create_single_mock_repo "$dup_dir/y" "dup"

SYNC_BASE_DIRS="$dup_dir"
SYNC_SCAN_DEPTH=3

# Map result (own call, so the nameref reaches this scope)
declare -A dup_map=()
scan_repos_by_name dup_map 2>/dev/null
assert_eq "1" "${#dup_map[@]}" "a duplicate name collapses to a single entry" || true
assert_eq "$dup_dir/x/dup" "${dup_map[dup]:-}" "the first-found path wins" || true

# Warning text (separate call with verbosity on; stderr only)
dup_warn=$(SYNC_VERBOSITY=1 scan_repos_by_name dup_map 2>&1 >/dev/null) || true
assert_contains "$dup_warn" "Duplicate repository name" "warns about the duplicate name" || true
assert_contains "$dup_warn" "dup" "the warning names the duplicate" || true
assert_contains "$dup_warn" "$dup_dir/y/dup" "the warning lists the ignored path" || true

# ── Test: no duplicate warning when names are unique (#18) ────────────────────
echo ""
echo "-- scan_repos_by_name: no false warning --"

declare -A uniq_map=()
SYNC_BASE_DIRS="$map_dir"
SYNC_SCAN_DEPTH=2
uniq_warn=$(SYNC_VERBOSITY=1 scan_repos_by_name uniq_map 2>&1 >/dev/null) || true
assert_eq "no" "$([[ "$uniq_warn" == *"Duplicate"* ]] && echo yes || echo no)" \
    "no duplicate warning for unique names" || true

# ── Test: first base dir wins across several base dirs (#18) ──────────────────
echo ""
echo "-- scan_repos_by_name: first base dir wins --"

multi_a=$(mktemp -d)
multi_b=$(mktemp -d)
_TEST_DIRS+=("$multi_a" "$multi_b")
create_single_mock_repo "$multi_a" "shared"
create_single_mock_repo "$multi_b" "shared"

declare -A multi_map=()
SYNC_BASE_DIRS="$multi_b:$multi_a"
SYNC_SCAN_DEPTH=2
multi_warn=$(SYNC_VERBOSITY=1 scan_repos_by_name multi_map 2>&1 >/dev/null) || true
scan_repos_by_name multi_map 2>/dev/null
assert_eq "$multi_b/shared" "${multi_map[shared]:-}" "the repo in the first base dir wins" || true
assert_contains "$multi_warn" "$multi_b/shared (used)" "the warning marks the first base dir's path as used" || true
assert_contains "$multi_warn" "$multi_a/shared (ignored)" "the warning marks the later base dir's path as ignored" || true

# ── Test: three copies give one warning with both ignored paths (#18) ─────────
echo ""
echo "-- scan_repos_by_name: one warning per name --"

tri_dir=$(mktemp -d)
_TEST_DIRS+=("$tri_dir")
mkdir -p "$tri_dir/a" "$tri_dir/b" "$tri_dir/c"
create_single_mock_repo "$tri_dir/a" "triple"
create_single_mock_repo "$tri_dir/b" "triple"
create_single_mock_repo "$tri_dir/c" "triple"

declare -A tri_map=()
SYNC_BASE_DIRS="$tri_dir"
SYNC_SCAN_DEPTH=3
tri_warn=$(SYNC_VERBOSITY=1 scan_repos_by_name tri_map 2>&1 >/dev/null) || true
assert_eq "1" "$(grep -c 'Duplicate repository name' <<<"$tri_warn")" "a name with three copies is reported once" || true
assert_contains "$tri_warn" "$tri_dir/b/triple (ignored)" "the second copy is listed as ignored" || true
assert_contains "$tri_warn" "$tri_dir/c/triple (ignored)" "the third copy is listed as ignored" || true

# Newlines and backslashes cannot be part of a directory name in Git Bash on Windows
_odd_names=true
case "${OSTYPE:-}" in
    msys* | cygwin* | win32*) _odd_names=false ;;
esac

# ── Test: a newline in a path does not break the duplicate list (#18) ─────────
echo ""
echo "-- scan_repos_by_name: path with a newline --"

if [[ "$_odd_names" == "true" ]]; then
    nl_dir=$(mktemp -d)
    _TEST_DIRS+=("$nl_dir")
    nl_path=$'odd\nname'
    mkdir -p "$nl_dir/x/$nl_path" "$nl_dir/y"
    create_single_mock_repo "$nl_dir/x" "nlrepo"
    create_single_mock_repo "$nl_dir/y" "nlrepo"
    # A single-copy repo whose directory name holds a newline must not look
    # like a duplicate of anything.
    create_single_mock_repo "$nl_dir/x/$nl_path" "solo"

    declare -A nl_map=()
    SYNC_BASE_DIRS="$nl_dir"
    SYNC_SCAN_DEPTH=4
    nl_warn=$(SYNC_VERBOSITY=1 scan_repos_by_name nl_map 2>&1 >/dev/null) || true
    assert_eq "1" "$(grep -c 'Duplicate repository name' <<<"$nl_warn")" "only the real duplicate is reported" || true
    assert_eq "no" "$([[ "$nl_warn" == *"solo"* ]] && echo yes || echo no)" "a repo under a newline directory is not flagged" || true
else
    echo "  SKIP directory names with a newline are not possible on Windows"
fi

# ── Test: the warning survives quiet mode (#18) ───────────────────────────────
echo ""
echo "-- scan_repos_by_name: warning in quiet mode --"

declare -A quiet_map=()
SYNC_BASE_DIRS="$dup_dir"
SYNC_SCAN_DEPTH=3
quiet_warn=$(SYNC_VERBOSITY=0 scan_repos_by_name quiet_map 2>&1 >/dev/null) || true
assert_contains "$quiet_warn" "Duplicate repository name" "the duplicate warning is shown at SYNC_VERBOSITY=0" || true

# ── Test: a backslash in a path is shown as it is on disk (#18) ──────────────
echo ""
echo "-- scan_repos_by_name: backslash in a path --"

if [[ "$_odd_names" == "true" ]]; then
    bs_dir=$(mktemp -d)
    _TEST_DIRS+=("$bs_dir")
    mkdir -p "$bs_dir/a" "$bs_dir/b"
    create_single_mock_repo "$bs_dir/a" 'with\back'
    create_single_mock_repo "$bs_dir/b" 'with\back'

    declare -A bs_map=()
    SYNC_BASE_DIRS="$bs_dir"
    SYNC_SCAN_DEPTH=3
    bs_warn=$(SYNC_VERBOSITY=1 scan_repos_by_name bs_map 2>&1 >/dev/null) || true
    assert_contains "$bs_warn" "$bs_dir/a/with\\back (used)" "the used path shows its single backslash" || true
    assert_contains "$bs_warn" "$bs_dir/b/with\\back (ignored)" "the ignored path shows its single backslash" || true
else
    echo "  SKIP a backslash is a path separator on Windows"
fi

# ── Cleanup ──────────────────────────────────────────────────────────────────
cleanup_all
print_test_results
