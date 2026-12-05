#!/usr/bin/env bash
# shellcheck shell=bash
################################################################################
# Tests: INT/TERM stop the run (issue #7)
#
# gsa_init() installs the cleanup/signal traps; an INT or TERM must additionally
# STOP the run with the signal's conventional exit code (128 + signal) instead of
# letting execution resume after the handler returns.
#
# The traps live in gsa_init, not at source time: sourcing core.sh must not
# touch the caller's traps or shell options (issue #13). The entry point calls
# gsa_init as its first step; here the snippets call it explicitly.
#
# Real OS signal delivery is not portable to assert (background jobs inherit
# SIGINT = SIG_IGN; process-group vs single-pid delivery and bash's wait/SIGINT
# handling all differ). So the fix is verified deterministically:
#   0. sourcing core.sh installs no traps and does not enable strict mode,
#   1. gsa_init wires the traps to the right handlers (a revert to the old
#      combined `trap _gsa_cleanup EXIT INT TERM` changes this),
#   2. the INT/TERM handler exits 130/143,
#   3. the signal -> exit -> EXIT-cleanup chain still removes the lock.
################################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/lib/core.sh"
source "$SCRIPT_DIR/test-helpers.sh"

SYNC_VERBOSITY=0

# Run a snippet in a fresh shell with core.sh loaded (but NOT initialised) and an
# isolated HOME. Used to prove that sourcing alone installs nothing.
_run_raw() {
    local home="$1" snippet="$2"
    env -u XDG_RUNTIME_DIR -u XDG_STATE_HOME HOME="$home" \
        bash -c "source '$PROJECT_DIR/lib/core.sh'; $snippet" 2>&1
}

# Run a snippet in a fresh shell with core.sh loaded AND gsa_init called, i.e.
# the state a real run is in. Everything that relies on the traps or strict mode
# goes through here.
_run_core() {
    local home="$1" snippet="$2"
    env -u XDG_RUNTIME_DIR -u XDG_STATE_HOME HOME="$home" \
        bash -c "source '$PROJECT_DIR/lib/core.sh'; gsa_init; $snippet" 2>&1
}

echo "=== Signal/Trap Tests (#7) ==="

# ── Test: sourcing core.sh does not touch the caller's traps or options ──────
echo ""
echo "-- sourcing core.sh is side-effect free (#13) --"

home="$(mktemp -d)"
_TEST_DIRS+=("$home")

assert_eq "" "$(_run_raw "$home" 'trap -p EXIT')" \
    "sourcing core.sh installs no EXIT trap" || true
assert_eq "" "$(_run_raw "$home" 'trap -p INT')" \
    "sourcing core.sh installs no INT trap" || true
assert_eq "no" "$(_run_raw "$home" 'case $- in *e*) echo yes ;; *) echo no ;; esac')" \
    "sourcing core.sh does not enable errexit" || true

# ── Test: gsa_init wires the traps to separate handlers ──────────────────────
echo ""
echo "-- gsa_init trap wiring --"

assert_eq "yes" "$(_run_core "$home" 'case $- in *e*) echo yes ;; *) echo no ;; esac')" \
    "gsa_init enables errexit" || true

int_trap="$(_run_core "$home" 'trap -p INT')"
term_trap="$(_run_core "$home" 'trap -p TERM')"
exit_trap="$(_run_core "$home" 'trap -p EXIT')"

assert_contains "$int_trap" "_gsa_on_signal 2" "INT runs the signal handler, not just cleanup" || true
assert_contains "$term_trap" "_gsa_on_signal 15" "TERM runs the signal handler, not just cleanup" || true
assert_contains "$exit_trap" "_gsa_cleanup" "EXIT still runs the cleanup" || true
# The old combined trap put _gsa_cleanup on INT/TERM directly; make sure it does not.
assert_eq "no" "$(grep -q '_gsa_cleanup' <<<"$int_trap" && echo yes || echo no)" \
    "INT no longer calls _gsa_cleanup directly" || true

# ── Test: the signal handler exits with 128 + signal ─────────────────────────
echo ""
echo "-- handler exit codes --"

rc=0
_run_core "$home" '_gsa_on_signal 2' >/dev/null 2>&1 || rc=$?
assert_eq "130" "$rc" "_gsa_on_signal 2 (INT) exits 130" || true

rc=0
_run_core "$home" '_gsa_on_signal 15' >/dev/null 2>&1 || rc=$?
assert_eq "143" "$rc" "_gsa_on_signal 15 (TERM) exits 143" || true

# ── Test: signal path stops the run AND cleans up the lock ───────────────────
# Acquire the lock, then hit the INT handler: the process must exit 130 (run
# stopped) and the EXIT trap must still have removed the lock (cleanup once).
echo ""
echo "-- signal path stops the run and releases the lock --"

home2="$(mktemp -d)"
_TEST_DIRS+=("$home2")
lock_file="$home2/.local/state/git-sync-all/git-sync-all.lock"

rc=0
# shellcheck disable=SC2016 # expanded by the inner shell, not here
_run_core "$home2" 'acquire_lock; _gsa_on_signal 2; echo CONTINUED' >"$home2/out" 2>&1 || rc=$?

assert_eq "130" "$rc" "run stops with 130 after the INT handler" || true
assert_eq "no" "$(grep -q CONTINUED "$home2/out" && echo yes || echo no)" \
    "execution does not continue past the handler" || true
assert_eq "gone" "$([[ -e "$lock_file" ]] && echo present || echo gone)" \
    "EXIT cleanup still removes the lock after a signal exit" || true

# ── Test: cleanup is idempotent (a second run after a signal exit is harmless) ─
echo ""
echo "-- cleanup is idempotent --"

home4="$(mktemp -d)"
_TEST_DIRS+=("$home4")
rc=0
# shellcheck disable=SC2016 # expanded by the inner shell, not here
idem_out="$(_run_core "$home4" 'acquire_lock; _gsa_cleanup; _gsa_cleanup; echo SURVIVED' 2>&1)" || rc=$?
assert_eq "0" "$rc" "calling _gsa_cleanup twice does not fail" || true
assert_contains "$idem_out" "SURVIVED" "the shell keeps running after two cleanups" || true

# ── Test: normal exit still cleans up the lock (split did not break EXIT) ─────
echo ""
echo "-- normal exit still releases the lock --"

home3="$(mktemp -d)"
_TEST_DIRS+=("$home3")
lock_file3="$home3/.local/state/git-sync-all/git-sync-all.lock"
_run_core "$home3" 'acquire_lock' >/dev/null 2>&1 || true
assert_eq "gone" "$([[ -e "$lock_file3" ]] && echo present || echo gone)" \
    "lock is removed on normal EXIT" || true

cleanup_all
print_test_results
