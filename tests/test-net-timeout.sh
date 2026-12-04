#!/usr/bin/env bash
# shellcheck shell=bash
################################################################################
# Tests: network calls are bounded and never prompt unattended (issue #9)
#
# A hanging remote or a credential prompt used to block the whole run. These
# tests put a fake `git` / `gh` that sleeps in front of the real ones and assert
# that the run finishes, the repo counts as failed and the reason names the
# timeout.
################################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/lib/core.sh"
source "$PROJECT_DIR/lib/config.sh"
source "$PROJECT_DIR/lib/git-ops.sh"
source "$PROJECT_DIR/lib/sync.sh"
source "$PROJECT_DIR/lib/issues.sh"
source "$PROJECT_DIR/lib/inventory.sh"
source "$SCRIPT_DIR/test-helpers.sh"

SYNC_VERBOSITY=0
SYNC_REMOTE="origin"
SYNC_PULL_STRATEGY="rebase"
DRY_RUN=false
NO_PULL=false
NO_PUSH=false
NO_COMMIT=false
SYNC_TAGS=false
SYNC_AUTO_CONFIRM=true
SYNC_COMMIT_MSG="chore: auto-sync from test"
SYNC_COMMIT_BODY=""

echo "=== Network Timeout Tests (#9) ==="

test_dir="$(mktemp -d)"
_TEST_DIRS+=("$test_dir")

REAL_GIT="$(command -v git)"
ORIG_PATH="$PATH"

# Fake git: remote operations hang, everything else is the real git.
mkdir -p "$test_dir/fake-bin"
cat >"$test_dir/fake-bin/git" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
    case "\$arg" in
        fetch | pull | push) exec sleep 30 ;;
    esac
done
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$test_dir/fake-bin/git"

# Fake gh: every call hangs.
cat >"$test_dir/fake-bin/gh" <<'EOF'
#!/usr/bin/env bash
exec sleep 30
EOF
chmod +x "$test_dir/fake-bin/gh"

# Run a command, report its stdout, its stderr and the seconds it took.
_timed() {
    local err_file
    err_file="$(mktemp)"
    local start=$SECONDS
    _T_OUT="$("$@" 2>"$err_file")" || true
    _T_SECS=$((SECONDS - start))
    _T_ERR="$(cat "$err_file")"
    rm -f "$err_file"
}

# ── Test: a hanging fetch ends in "failed" instead of blocking ───────────────
echo ""
echo "-- sync_repository: hanging fetch --> failed after the timeout --"

_create_mock_repo "$test_dir/fetch-hang" "clean"
SYNC_NET_TIMEOUT=1
PATH="$test_dir/fake-bin:$ORIG_PATH"
_timed sync_repository "$test_dir/fetch-hang"
PATH="$ORIG_PATH"

assert_eq "failed" "$_T_OUT" "a timed-out fetch is reported as failed" || true
assert_contains "$_T_ERR" "Timed out" "the timeout is named on stderr" || true
if [[ "$_T_SECS" -lt 15 ]]; then
    assert_eq "ok" "ok" "the run did not wait for the hanging fetch (${_T_SECS}s)" || true
else
    assert_eq "under 15s" "${_T_SECS}s" "the run did not wait for the hanging fetch" || true
fi

# ── Test: a hanging push ends in "failed" ────────────────────────────────────
echo ""
echo "-- sync_repository: hanging push --> failed after the timeout --"

_create_mock_repo "$test_dir/push-hang" "unpushed"
NO_PULL=true
PATH="$test_dir/fake-bin:$ORIG_PATH"
_timed sync_repository "$test_dir/push-hang"
PATH="$ORIG_PATH"
NO_PULL=false

assert_eq "failed" "$_T_OUT" "a timed-out push is reported as failed" || true
assert_contains "$_T_ERR" "Timed out" "the push timeout is named on stderr" || true

# ── Test: a hanging gh call is bounded ───────────────────────────────────────
echo ""
echo "-- gh calls: bounded by the timeout --"

PATH="$test_dir/fake-bin:$ORIG_PATH"
_timed _query_issues "owner/repo" 5
assert_eq "" "$_T_OUT" "a hanging gh issue list yields no issues" || true
if [[ "$_T_SECS" -lt 15 ]]; then
    assert_eq "ok" "ok" "gh issue list returned after the timeout (${_T_SECS}s)" || true
else
    assert_eq "under 15s" "${_T_SECS}s" "gh issue list returned after the timeout" || true
fi

SYNC_GITHUB_USER=""
_timed _get_github_username
assert_eq "" "$_T_OUT" "a hanging gh api user yields no username" || true
if [[ "$_T_SECS" -lt 15 ]]; then
    assert_eq "ok" "ok" "gh api user returned after the timeout (${_T_SECS}s)" || true
else
    assert_eq "under 15s" "${_T_SECS}s" "gh api user returned after the timeout" || true
fi
PATH="$ORIG_PATH"

# ── Test: no prompts without a terminal ──────────────────────────────────────
echo ""
echo "-- _gsa_net: unattended runs never prompt --"

unset GSA_PROMPT_INPUT
unset GIT_SSH_COMMAND
SYNC_NET_TIMEOUT=60
env_out="$(_gsa_net env </dev/null)"
assert_contains "$env_out" "GIT_TERMINAL_PROMPT=0" "git never asks for credentials without a terminal" || true
assert_contains "$env_out" "BatchMode=yes" "ssh never asks for a password without a terminal" || true

GIT_SSH_COMMAND="ssh -i /custom/key"
env_out="$(_gsa_net env </dev/null)"
assert_contains "$env_out" "ssh -i /custom/key -o BatchMode=yes" "a custom GIT_SSH_COMMAND is kept and extended" || true
unset GIT_SSH_COMMAND

prompt_file="$test_dir/answers"
: >"$prompt_file"
GSA_PROMPT_INPUT="$prompt_file"
env_out="$(_gsa_net env </dev/null)"
unset GSA_PROMPT_INPUT
if [[ "$env_out" == *"GIT_TERMINAL_PROMPT=0"* ]]; then
    assert_eq "no GIT_TERMINAL_PROMPT" "GIT_TERMINAL_PROMPT=0 set" "an interactive run keeps its prompts" || true
else
    assert_eq "ok" "ok" "an interactive run keeps its prompts" || true
fi

# ── Test: SYNC_NET_TIMEOUT=0 switches the limit off ──────────────────────────
echo ""
echo "-- _gsa_net: SYNC_NET_TIMEOUT=0 disables the limit --"

SYNC_NET_TIMEOUT=0
rc=0
_gsa_net true </dev/null || rc=$?
assert_eq "0" "$rc" "a command runs normally without a limit" || true

# ── Test: config validation ──────────────────────────────────────────────────
echo ""
echo "-- config: SYNC_NET_TIMEOUT --"

unset SYNC_NET_TIMEOUT
_set_defaults
assert_eq "60" "${SYNC_NET_TIMEOUT:-}" "the default timeout is 60 seconds" || true

SYNC_BASE_DIRS="$test_dir"
SYNC_SCAN_DEPTH=3
SYNC_VERBOSITY=0
SYNC_NET_TIMEOUT="abc"
rc=0
(validate_config) >/dev/null 2>&1 || rc=$?
assert_ne "0" "$rc" "a non-numeric timeout is rejected" || true

SYNC_NET_TIMEOUT="30"
rc=0
(validate_config) >/dev/null 2>&1 || rc=$?
assert_eq "0" "$rc" "a numeric timeout is accepted" || true

cleanup_all
print_test_results
