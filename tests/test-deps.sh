#!/usr/bin/env bash
# shellcheck shell=bash
################################################################################
# Tests: dependency and runtime checks (issue #16)
#
# - The Bash version guard rejects Bash < 4.3 (namerefs) with a clear message.
# - check_dependencies parses the git version without `grep -P`, so it works
#   with a BSD grep (macOS) that has no -P option.
#
# `git` and `grep` are mocked with scripts placed first on PATH.
################################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/lib/core.sh"
source "$SCRIPT_DIR/test-helpers.sh"

SYNC_VERBOSITY=0
_disable_colors

echo "=== Dependency / Runtime Check Tests ==="

# ── Test: Bash version guard ─────────────────────────────────────────────────
echo ""
echo "-- bash version guard --"

rc=0
_gsa_require_bash >/dev/null 2>&1 || rc=$?
assert_eq "0" "$rc" "_gsa_require_bash passes on the running Bash (>= 4.3)" || true

rc=0
msg=$(_gsa_require_bash 4 2 2>&1) || rc=$?
assert_ne "0" "$rc" "_gsa_require_bash rejects Bash 4.2" || true
assert_contains "$msg" "4.3" "rejection message names the required version" || true

rc=0
_gsa_require_bash 3 2 >/dev/null 2>&1 || rc=$?
assert_ne "0" "$rc" "_gsa_require_bash rejects Bash 3.2" || true

rc=0
_gsa_require_bash 5 0 >/dev/null 2>&1 || rc=$?
assert_eq "0" "$rc" "_gsa_require_bash accepts Bash 5.0" || true

# ── Test: git version parsing without grep -P (BSD grep) ─────────────────────
echo ""
echo "-- portable git version parsing (no grep -P) --"

mockdir="$(mktemp -d)"
_TEST_DIRS+=("$mockdir")

cat >"$mockdir/git" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && {
    echo "git version 2.43.0"
    exit 0
}
exit 0
EOF

# BSD-style grep: no -P support. Any -P (also combined, e.g. -oP) is rejected
# exactly as BSD/macOS grep does; everything else delegates to the real grep.
cat >"$mockdir/grep" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
    case "$a" in
        -*P*)
            echo "grep: invalid option -- P" >&2
            exit 2
            ;;
    esac
done
_real=""
for d in /usr/bin /bin /usr/local/bin; do
    [[ -x "$d/grep" ]] && {
        _real="$d/grep"
        break
    }
done
exec "$_real" "$@"
EOF

chmod +x "$mockdir/git" "$mockdir/grep"

rc=0
out=$(PATH="$mockdir:$PATH" SYNC_VERBOSITY=2 check_dependencies 2>&1) || rc=$?
assert_eq "0" "$rc" "check_dependencies succeeds with BSD grep (no -P)" || true
assert_contains "$out" "2.43" "git version is parsed as 2.43 without grep -P" || true

# ── Results ──────────────────────────────────────────────────────────────────
print_test_results
