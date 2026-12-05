#!/usr/bin/env bash
# shellcheck shell=bash
################################################################################
# Tests: scratch file handling (issue #18)
#
# sync.sh captured command stderr in files made with a bare `mktemp`. Those are
# created inside sync_repository, which runs in a `$(...)` command-substitution
# subshell, so registering them one by one would not help: a registration made
# in a subshell never reaches the parent's EXIT cleanup.
#
# The fix is a run scratch directory, created and registered once in the main
# shell (setup_environment). sync.sh writes its scratch files there, so an
# aborted run's EXIT cleanup removes the whole directory, leaked files and all.
# Outside a run (direct calls here) _gsa_scratch_file is a plain temp file.
################################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/lib/core.sh"
source "$PROJECT_DIR/lib/config.sh"
source "$PROJECT_DIR/lib/git-ops.sh"
source "$PROJECT_DIR/lib/sync.sh"
source "$SCRIPT_DIR/test-helpers.sh"

SYNC_VERBOSITY=0

echo "=== Scratch File Tests (#18) ==="

# ── Test: sync.sh no longer calls mktemp directly ────────────────────────────
echo ""
echo "-- static: no bare mktemp in sync.sh --"

mktemp_hits="$(grep -nE '\bmktemp\b' "$PROJECT_DIR/lib/sync.sh" || true)"
assert_eq "" "$mktemp_hits" "sync.sh uses _gsa_scratch_file, not a bare mktemp" || {
    echo "    Offending lines:"
    # shellcheck disable=SC2001  # sed indents every line; parameter expansion cannot
    echo "$mktemp_hits" | sed 's/^/      /'
}

# ── Test: a scratch file lives in the run scratch directory ──────────────────
echo ""
echo "-- scratch file honours GSA_SCRATCH_DIR --"

scratch_dir="$(mktemp -d)"
_TEST_DIRS+=("$scratch_dir")
GSA_SCRATCH_DIR="$scratch_dir"

f="$(_gsa_scratch_file)"
assert_eq "yes" "$([[ "$f" == "$scratch_dir/"* ]] && echo yes || echo no)" \
    "scratch file is created inside GSA_SCRATCH_DIR" || true
assert_eq "yes" "$([[ -f "$f" ]] && echo yes || echo no)" "scratch file exists" || true

# ── Test: an aborted run removes the scratch dir and anything left in it ─────
# Mirrors setup_environment: register the dir in THIS (main) shell, then let the
# EXIT cleanup run. A file a subshell leaves behind in the dir goes with it.
echo ""
echo "-- abort cleanup removes the whole scratch dir --"

_GSA_TEMP_FILES=()
abort_dir="$(mktemp -d)"
register_temp "$abort_dir"
GSA_SCRATCH_DIR="$abort_dir"
echo "leaked stderr" >"$abort_dir/leaked.tmp"
_gsa_cleanup # this is what the EXIT trap runs on abort
assert_eq "no" "$([[ -e "$abort_dir" ]] && echo yes || echo no)" \
    "cleanup removes the scratch directory with its leftover files" || true

# ── Test: setup_environment wires the scratch dir into the EXIT cleanup ──────
# End to end in a fresh, isolated shell: after it exits the dir must be gone,
# which proves setup_environment created AND registered it in the main shell.
echo ""
echo "-- setup_environment registers the scratch dir --"

se_home="$(mktemp -d)"
_TEST_DIRS+=("$se_home")
se_dir="$(env -u XDG_RUNTIME_DIR -u XDG_STATE_HOME HOME="$se_home" \
    bash -c "source '$PROJECT_DIR/lib/core.sh'; source '$PROJECT_DIR/lib/config.sh'; gsa_init; SYNC_VERBOSITY=0; setup_environment; printf '%s' \"\$GSA_SCRATCH_DIR\"" 2>/dev/null)"
assert_eq "yes" "$([[ -n "$se_dir" ]] && echo yes || echo no)" \
    "setup_environment sets GSA_SCRATCH_DIR" || true
assert_eq "no" "$([[ -e "$se_dir" ]] && echo yes || echo no)" \
    "the scratch dir is gone after the run (EXIT cleanup removed it)" || true

# ── Test: plain temp file when no scratch dir is set ─────────────────────────
echo ""
echo "-- fallback without a scratch dir --"

unset GSA_SCRATCH_DIR
f2="$(_gsa_scratch_file)"
assert_eq "yes" "$([[ -f "$f2" ]] && echo yes || echo no)" "fallback scratch file exists" || true
rm -f "$f2"

cleanup_all
print_test_results
