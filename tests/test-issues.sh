#!/usr/bin/env bash
# shellcheck shell=bash
################################################################################
# Tests: GitHub issues check (issue #15 - close the lib/issues.sh gap)
#
# lib/issues.sh had no tests. `gh` is mocked with a script placed first on PATH,
# so the counting, skip and stats logic can be checked offline.
################################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/lib/core.sh"
source "$PROJECT_DIR/lib/config.sh"
source "$PROJECT_DIR/lib/repo-discovery.sh"
source "$PROJECT_DIR/lib/issues.sh"
source "$SCRIPT_DIR/test-helpers.sh"

SYNC_VERBOSITY=0
SYNC_REMOTE="origin"
SYNC_SCAN_DEPTH=1
_disable_colors

# Make a plain repo with a chosen remote URL (no reachable remote needed).
_mk_repo_with_remote() {
    local path="$1" url="$2"
    git init --quiet "$path"
    git -C "$path" remote add origin "$url"
}

# gh mock: auth always ok; `issue list` returns two issues only for a repo
# whose name ends in has-issues, nothing otherwise. It is an executable on PATH
# because remote calls run through `timeout`, which cannot start a function.
_gh_mock_dir="$(mktemp -d)"
_TEST_DIRS+=("$_gh_mock_dir")
cat >"$_gh_mock_dir/gh" <<'EOF'
#!/usr/bin/env bash
sub="${1:-} ${2:-}"
case "$sub" in
    "auth status") exit 0 ;;
    "issue list")
        prev="" repo=""
        for a in "$@"; do
            [[ "$prev" == "--repo" ]] && repo="$a"
            prev="$a"
        done
        case "$repo" in
            */has-issues) printf '101\tFirst bug\n102\tSecond bug\n' ;;
            *) : ;;
        esac
        exit 0
        ;;
    *) exit 0 ;;
esac
EOF
chmod +x "$_gh_mock_dir/gh"
PATH="$_gh_mock_dir:$PATH"

echo "=== GitHub Issues Tests (#15) ==="

# ── Setup: repos on disk ─────────────────────────────────────────────────────
base="$(mktemp -d)"
_TEST_DIRS+=("$base")
SYNC_BASE_DIRS="$base"

_mk_repo_with_remote "$base/has-issues" "git@github.com:acme/has-issues.git"
_mk_repo_with_remote "$base/no-issues" "git@github.com:acme/no-issues.git"
_mk_repo_with_remote "$base/not-github" "/some/local/bare.git"

# ── _get_github_repo ─────────────────────────────────────────────────────────
echo ""
echo "-- _get_github_repo --"

assert_eq "acme/has-issues" "$(_get_github_repo "$base/has-issues")" \
    "parses owner/repo from an SSH github URL" || true

https_dir="$base/https-repo"
_mk_repo_with_remote "$https_dir" "https://github.com/acme/widget.git"
assert_eq "acme/widget" "$(_get_github_repo "$https_dir")" \
    "parses owner/repo from an HTTPS github URL (.git stripped)" || true

nogit_rc=0
_get_github_repo "$base/not-github" >/dev/null || nogit_rc=$?
assert_ne "0" "$nogit_rc" "non-github remote yields no owner/repo" || true

# ── repo lookup on disk ──────────────────────────────────────────────────────
# show_issues now resolves repo paths from a single scan_repos_by_name map
# instead of scanning the disk once per inventory entry. The map itself is
# covered in test-repo-discovery.sh; here we check it resolves the issues repos.
echo ""
echo "-- disk lookup via scan_repos_by_name --"

declare -A _disk=()
scan_repos_by_name _disk 2>/dev/null
assert_eq "$base/has-issues" "${_disk[has-issues]:-}" \
    "scan maps a repo directory by name under the base dirs" || true
assert_eq "" "${_disk[does-not-exist]:-}" \
    "a repo that is not on disk is absent from the map" || true

# ── _query_issues (gh mock) ──────────────────────────────────────────────────
echo ""
echo "-- _query_issues --"

assert_eq "101	First bug" "$(_query_issues "acme/has-issues" | head -1)" \
    "returns tab-separated number and title for a repo with issues" || true
assert_eq "" "$(_query_issues "acme/no-issues")" \
    "returns nothing for a repo without issues" || true

# ── show_issues stats ────────────────────────────────────────────────────────
echo ""
echo "-- show_issues stats --"

# has-issues (2), no-issues (0), not-github (skipped: not on GitHub),
# missing-repo (skipped: not found on disk)
issue_repos=("has-issues" "no-issues" "not-github" "missing-repo")
stats="$(show_issues issue_repos 2>/dev/null)"
assert_eq "4:1:2:2" "$stats" \
    "stats = total:repos_with_issues:total_issues:skipped" || true

# ── show_issues verbose output ───────────────────────────────────────────────
echo ""
echo "-- show_issues verbose detail --"

only_issues=("has-issues")
verbose_out="$(SYNC_VERBOSITY=2 show_issues only_issues 2>&1)"
assert_contains "$verbose_out" "First bug" "verbose mode lists the issue titles" || true
assert_contains "$verbose_out" "#101" "verbose mode lists the issue numbers" || true

cleanup_all
print_test_results
