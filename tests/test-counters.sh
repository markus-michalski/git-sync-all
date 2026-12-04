#!/usr/bin/env bash
# shellcheck shell=bash
################################################################################
# Tests: Counter increments are errexit-safe (issue #11)
#
# `((var++))` and `((var += n))` return exit status 1 when the old value is 0.
# Under `set -euo pipefail` (set in lib/core.sh) that aborts the script as soon
# as such a counter is touched outside a command substitution. These tests lock
# in the fix (`var=$((var + 1))`) and guard against the pattern creeping back.
################################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/lib/core.sh"
source "$PROJECT_DIR/lib/config.sh"
source "$PROJECT_DIR/lib/git-ops.sh"
source "$PROJECT_DIR/lib/sync.sh"
source "$SCRIPT_DIR/test-helpers.sh"

# Suppress log output
SYNC_VERBOSITY=0

echo "=== Counter errexit-safety Tests (#11) ==="

# ── Test: no ((var++))/((var--))/((var += ))/((var -= )) left in the sources ──
echo ""
echo "-- static: no errexit-unsafe counter statements --"

# Match ((name++)), ((name--)), ((name += ...)), ((name -= ...)).
# These are the forms that evaluate to 0 (status 1) when the counter is 0.
unsafe_pattern='\(\([[:space:]]*[a-zA-Z_][a-zA-Z0-9_]*([+][+]|[-][-]|[[:space:]]*[+]=|[[:space:]]*[-]=)'

matches="$(grep -rnE "$unsafe_pattern" "$PROJECT_DIR/bin" "$PROJECT_DIR/lib" || true)"
assert_eq "" "$matches" "no ((var++))/((var+=n)) counter statements remain in bin/ and lib/" || {
    echo "    Offending lines:"
    # shellcheck disable=SC2001 # readable indent of an arbitrary multi-line list
    echo "$matches" | sed 's/^/      /'
}

# ── Test: show_status completes when called directly under set -e ─────────────
# Reproduces the real failure mode from #11: the function increments `total`
# and `dirty_count` from 0 while errexit is active and NOT inside $(...).
#
# The call runs in a *separate* bash process. A ( ) subshell or a wrapping
# `|| rc=$?` would suspend errexit inside the tested command, hiding the bug;
# a fresh process keeps its own `set -euo pipefail` (from core.sh) active, so
# the first `((total++))` on a zero counter genuinely aborts before the fix.
echo ""
echo "-- functional: show_status runs outside command substitution --"

test_dir="$(setup_test_repos)"

# shellcheck disable=SC2016 # single quotes are intentional: the inner bash expands these
driver='
    set -euo pipefail
    source "$GSA_PROJECT_DIR/lib/core.sh"
    source "$GSA_PROJECT_DIR/lib/config.sh"
    source "$GSA_PROJECT_DIR/lib/git-ops.sh"
    source "$GSA_PROJECT_DIR/lib/sync.sh"
    SYNC_VERBOSITY=0
    status_repos=("$@")
    show_status status_repos
'

rc=0
GSA_PROJECT_DIR="$PROJECT_DIR" bash -c "$driver" _ \
    "$test_dir/clean-repo" "$test_dir/dirty-repo" >/dev/null 2>&1 || rc=$?
assert_eq "0" "$rc" "show_status does not abort on the first counter increment" || true

# ── Cleanup ──────────────────────────────────────────────────────────────────
cleanup_all
print_test_results
