#!/usr/bin/env bash
# shellcheck shell=bash
################################################################################
# Tests: dependency and runtime checks (issue #16)
#
# - The Bash version guard rejects Bash < 4.3 (namerefs) with a clear message.
# - check_dependencies reads the git version by parameter expansion, with no
#   grep at all, so it cannot break on a BSD grep (macOS) that lacks -P.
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
_gsa_require_bash 4 3 >/dev/null 2>&1 || rc=$?
assert_eq "0" "$rc" "_gsa_require_bash accepts Bash 4.3 (the boundary)" || true

rc=0
_gsa_require_bash 5 0 >/dev/null 2>&1 || rc=$?
assert_eq "0" "$rc" "_gsa_require_bash accepts Bash 5.0" || true

# ── Test: git version parsing ────────────────────────────────────────────────
echo ""
echo "-- git version parsing --"

mockdir="$(mktemp -d)"
_TEST_DIRS+=("$mockdir")
grep_log="$mockdir/grep-calls"

# git mock: prints whatever GSA_TEST_GIT_VERSION holds.
cat >"$mockdir/git" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && {
    echo "${GSA_TEST_GIT_VERSION:-git version 2.43.0}"
    exit 0
}
exit 0
EOF

# grep mock: records every call and fails like a BSD grep. check_dependencies
# must not need grep, so a recorded call means a grep pipeline came back.
cat >"$mockdir/grep" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$grep_log"
echo "grep: invalid option -- P" >&2
exit 2
EOF

chmod +x "$mockdir/git" "$mockdir/grep"

# Run check_dependencies against a mocked `git --version` string at debug level.
_run_deps() {
    GSA_TEST_GIT_VERSION="$1" PATH="$mockdir:$PATH" SYNC_VERBOSITY=2 check_dependencies 2>&1
}

rc=0
out=$(_run_deps "git version 2.43.0") || rc=$?
assert_eq "0" "$rc" "check_dependencies succeeds for git 2.43.0" || true
assert_contains "$out" "Git version: 2.43" "git 2.43.0 is parsed as 2.43" || true
warned=false
[[ "$out" == *"Recommend >= 2.17"* ]] && warned=true
assert_eq "false" "$warned" "no old-git warning for 2.43.0" || true

rc=0
out=$(_run_deps "git version 2.39.3 (Apple Git-146)") || rc=$?
assert_eq "0" "$rc" "check_dependencies succeeds for the macOS Apple Git string" || true
assert_contains "$out" "Git version: 2.39" "Apple Git suffix is parsed as 2.39" || true

rc=0
out=$(_run_deps "git version 2.10.0") || rc=$?
assert_eq "0" "$rc" "an old git only warns, it does not fail" || true
assert_contains "$out" "Recommend >= 2.17" "git 2.10.0 triggers the old-git warning" || true

rc=0
out=$(_run_deps "git version 1.9.5") || rc=$?
assert_contains "$out" "Recommend >= 2.17" "git 1.9.5 triggers the old-git warning" || true

rc=0
out=$(_run_deps "git version unknown") || rc=$?
assert_eq "0" "$rc" "an unparsable git version does not fail the run" || true
assert_contains "$out" "Could not parse git version" "an unparsable git version is logged" || true
warned=false
[[ "$out" == *"Recommend >= 2.17"* ]] && warned=true
assert_eq "false" "$warned" "no bogus old-git warning for an unparsable version" || true

# Regression guard: none of the runs above may have called grep.
grep_calls=""
[[ -f "$grep_log" ]] && grep_calls=$(<"$grep_log")
assert_eq "" "$grep_calls" "check_dependencies calls no grep (no grep -P on BSD grep)" || true

# ── Results ──────────────────────────────────────────────────────────────────
cleanup_all
print_test_results
