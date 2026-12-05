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

# ── Cleanup ──────────────────────────────────────────────────────────────────
cleanup_all
print_test_results
