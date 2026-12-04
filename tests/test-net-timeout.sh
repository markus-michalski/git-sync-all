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

# The timing cases need a coreutils-style timeout command.
HAVE_TIMEOUT=false
if _gsa_timeout_bin >/dev/null; then
    HAVE_TIMEOUT=true
fi

# The timeout probe is cached; a test that changes PATH must probe again.
_reprobe() { unset _GSA_TIMEOUT_BIN _GSA_TIMEOUT_FG _GSA_TIMEOUT_K; }

# Assert that a number is below a limit.
assert_lt() {
    local limit="$1" actual="$2" msg="$3"
    if [[ "$actual" -lt "$limit" ]]; then
        assert_eq "ok" "ok" "$msg (${actual}s < ${limit}s)"
    else
        assert_eq "under ${limit}s" "${actual}s" "$msg"
    fi
}

# Fake git: the subcommands listed in FAKE_HANG (default: fetch pull push) hang,
# everything else is the real git.
mkdir -p "$test_dir/fake-bin"
cat >"$test_dir/fake-bin/git" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
    case " \${FAKE_HANG:-fetch pull push} " in
        *" \$arg "*) exec sleep 30 ;;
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

if [[ "$HAVE_TIMEOUT" == "true" ]]; then
    SYNC_NET_TIMEOUT=1

    # ── Test: a hanging fetch ends in "failed" instead of blocking ───────────
    echo ""
    echo "-- sync_repository: hanging fetch --> failed after the timeout --"

    _create_mock_repo "$test_dir/fetch-hang" "clean"
    PATH="$test_dir/fake-bin:$ORIG_PATH"
    _timed sync_repository "$test_dir/fetch-hang"
    PATH="$ORIG_PATH"

    assert_eq "failed" "$_T_OUT" "a timed-out fetch is reported as failed" || true
    assert_contains "$_T_ERR" "Timed out" "the timeout is named on stderr" || true
    assert_lt 15 "$_T_SECS" "the run did not wait for the hanging fetch" || true

    # ── Test: a hanging pull ends in "failed" and leaves no rebase behind ────
    echo ""
    echo "-- sync_repository: hanging pull --> failed after the timeout --"

    _create_mock_repo "$test_dir/pull-hang" "remote-ahead"
    PATH="$test_dir/fake-bin:$ORIG_PATH"
    FAKE_HANG="pull" _timed sync_repository "$test_dir/pull-hang"
    PATH="$ORIG_PATH"

    assert_eq "failed" "$_T_OUT" "a timed-out pull is reported as failed" || true
    assert_contains "$_T_ERR" "Timed out" "the pull timeout is named on stderr" || true
    if [[ -d "$test_dir/pull-hang/.git/rebase-merge" || -d "$test_dir/pull-hang/.git/rebase-apply" ]]; then
        assert_eq "no rebase" "rebase in progress" "a timed-out pull leaves no rebase behind" || true
    else
        assert_eq "no rebase" "no rebase" "a timed-out pull leaves no rebase behind" || true
    fi

    # ── Test: a hanging push ends in "failed" ────────────────────────────────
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

    # ── Test: a hanging gh call is bounded ───────────────────────────────────
    echo ""
    echo "-- gh calls: bounded by the timeout --"

    PATH="$test_dir/fake-bin:$ORIG_PATH"
    _timed _query_issues "owner/repo" 5
    assert_eq "" "$_T_OUT" "a hanging gh issue list yields no issues" || true
    assert_lt 15 "$_T_SECS" "gh issue list returned after the timeout" || true

    SYNC_GITHUB_USER=""
    _timed _get_github_username
    assert_eq "" "$_T_OUT" "a hanging gh api user yields no username" || true
    assert_lt 15 "$_T_SECS" "gh api user returned after the timeout" || true

    # A gh that does not answer is not reported as "not authenticated".
    _timed _check_gh_cli
    PATH="$ORIG_PATH"
    assert_contains "$_T_ERR" "did not answer" "a gh timeout is reported as a timeout" || true
    if [[ "$_T_ERR" == *"not authenticated"* ]]; then
        assert_eq "no auth message" "auth message" "a gh timeout is not reported as missing login" || true
    else
        assert_eq "ok" "ok" "a gh timeout is not reported as missing login" || true
    fi
else
    echo "  SKIP timing cases: no coreutils timeout/gtimeout found"
fi

# ── Test: no prompts without a terminal ──────────────────────────────────────
echo ""
echo "-- _gsa_net: unattended runs never prompt --"

unset GSA_PROMPT_INPUT
unset GIT_SSH_COMMAND
unset GIT_SSH
unset GIT_TERMINAL_PROMPT
SYNC_NET_TIMEOUT=60
env_out="$(_gsa_net env </dev/null)"
assert_contains "$env_out" "GIT_TERMINAL_PROMPT=0" "git never asks for credentials without a terminal" || true
assert_contains "$env_out" "BatchMode=yes" "ssh never asks for a password without a terminal" || true

GIT_SSH_COMMAND="ssh -i /custom/key"
env_out="$(_gsa_net env </dev/null)"
assert_contains "$env_out" "ssh -i /custom/key -o BatchMode=yes" "a custom GIT_SSH_COMMAND is kept and extended" || true
unset GIT_SSH_COMMAND

# core.sshCommand of the repository is kept and extended, not replaced.
_create_mock_repo "$test_dir/ssh-config" "clean"
git -C "$test_dir/ssh-config" config core.sshCommand "ssh -i /repo/key"
env_out="$(cd "$test_dir/ssh-config" && _gsa_net env </dev/null)"
assert_contains "$env_out" "GIT_SSH_COMMAND=ssh -i /repo/key -o BatchMode=yes" "the repository's core.sshCommand is kept and extended" || true

# A client that is not OpenSSH (plink) does not know -o: left alone.
git -C "$test_dir/ssh-config" config core.sshCommand "plink.exe -P 22"
env_out="$(cd "$test_dir/ssh-config" && _gsa_net env </dev/null)"
if [[ "$env_out" == *"BatchMode"* ]]; then
    assert_eq "no BatchMode" "BatchMode added" "core.sshCommand=plink is not extended" || true
else
    assert_eq "ok" "ok" "core.sshCommand=plink is not extended" || true
fi
GIT_SSH_COMMAND='C:\Tools\TortoisePlink.exe -batch'
env_out="$(_gsa_net env </dev/null)"
unset GIT_SSH_COMMAND
if [[ "$env_out" == *"BatchMode"* ]]; then
    assert_eq "no BatchMode" "BatchMode added" "GIT_SSH_COMMAND=plink is not extended" || true
else
    assert_eq "ok" "ok" "GIT_SSH_COMMAND=plink is not extended" || true
fi
git -C "$test_dir/ssh-config" config --unset core.sshCommand

# A quoted OpenSSH path with spaces (common on Windows) is still OpenSSH.
GIT_SSH_COMMAND='"C:/Program Files/OpenSSH/ssh.exe" -i key'
env_out="$(_gsa_net env </dev/null)"
unset GIT_SSH_COMMAND
assert_contains "$env_out" "ssh.exe\" -i key -o BatchMode=yes" "a quoted OpenSSH path with spaces is extended" || true

# GIT_SSH (plink and the like): the ssh command is left alone.
env_out="$(GIT_SSH=/opt/plink _gsa_net env </dev/null)"
assert_contains "$env_out" "GIT_TERMINAL_PROMPT=0" "git still never prompts when GIT_SSH is set" || true
if [[ "$env_out" == *"GIT_SSH_COMMAND="* ]]; then
    assert_eq "no GIT_SSH_COMMAND" "GIT_SSH_COMMAND set" "GIT_SSH is not overridden" || true
else
    assert_eq "ok" "ok" "GIT_SSH is not overridden" || true
fi

prompt_file="$test_dir/answers"
: >"$prompt_file"
GSA_PROMPT_INPUT="$prompt_file"
env_out="$(_gsa_net env </dev/null)"
unset GSA_PROMPT_INPUT
if [[ "$env_out" == *"GIT_TERMINAL_PROMPT="* ]]; then
    assert_eq "no GIT_TERMINAL_PROMPT" "GIT_TERMINAL_PROMPT set" "an interactive run keeps its prompts" || true
else
    assert_eq "ok" "ok" "an interactive run keeps its prompts" || true
fi

# ── Test: how timeout is called ──────────────────────────────────────────────
echo ""
echo "-- _gsa_net: how the timeout command is called --"

# A recording stand-in: probes (`... 1 true`) are only counted; real calls log
# their arguments, then the options and the number are skipped and the command
# runs. FAKE_NO_FG=1 makes it reject --foreground like BusyBox does.
mkdir -p "$test_dir/rec-bin"
cat >"$test_dir/rec-bin/timeout" <<EOF
#!/usr/bin/env bash
if [[ -n "\${FAKE_NO_FG:-}" && "\$*" == *--foreground* ]]; then
    exit 2
fi
if [[ "\${*: -2}" == "1 true" ]]; then
    echo probe >>"$test_dir/probe-calls"
    exit 0
fi
printf '%s\n' "\$*" >>"$test_dir/timeout-calls"
while [[ "\${1:-}" == -* ]]; do
    if [[ "\$1" == "-k" ]]; then shift 2; else shift; fi
done
shift
exec "\$@"
EOF
chmod +x "$test_dir/rec-bin/timeout"

PATH="$test_dir/rec-bin:$ORIG_PATH"
_reprobe
: >"$test_dir/timeout-calls"
: >"$test_dir/probe-calls"

SYNC_NET_TIMEOUT=0
_gsa_net true </dev/null
calls="$(cat "$test_dir/timeout-calls")"
assert_eq "" "$calls" "SYNC_NET_TIMEOUT=0 does not call timeout at all" || true

SYNC_NET_TIMEOUT=7
_gsa_net true </dev/null
calls="$(cat "$test_dir/timeout-calls")"
assert_eq "-k 10 7 true" "$calls" "unattended: limit and kill follow-up, no --foreground" || true

probes_before="$(wc -l <"$test_dir/probe-calls" | tr -d ' ')"
_gsa_net true </dev/null
probes_after="$(wc -l <"$test_dir/probe-calls" | tr -d ' ')"
assert_eq "$probes_before" "$probes_after" "the timeout command is probed once, not per call" || true

: >"$test_dir/timeout-calls"
GSA_PROMPT_INPUT="$prompt_file"
_gsa_net true </dev/null
unset GSA_PROMPT_INPUT
calls="$(cat "$test_dir/timeout-calls")"
assert_eq "-k 10 --foreground 7 true" "$calls" "with a terminal: --foreground keeps prompts answerable" || true

: >"$test_dir/timeout-calls"
SYNC_NET_TIMEOUT=86400
_gsa_net true </dev/null
calls="$(cat "$test_dir/timeout-calls")"
assert_eq "-k 10 86400 true" "$calls" "the highest allowed limit reaches timeout unchanged" || true

# A timeout without --foreground (BusyBox): no limit with a terminal, since a
# prompt would be stopped; the call itself still runs.
_reprobe
: >"$test_dir/timeout-calls"
SYNC_NET_TIMEOUT=7
GSA_PROMPT_INPUT="$prompt_file"
rc=0
FAKE_NO_FG=1 _gsa_net true </dev/null || rc=$?
unset GSA_PROMPT_INPUT
calls="$(cat "$test_dir/timeout-calls")"
assert_eq "0" "$rc" "without --foreground support the call still runs" || true
assert_eq "" "$calls" "without --foreground support no limit is applied with a terminal" || true
PATH="$ORIG_PATH"
_reprobe

# ── Test: a look-alike timeout (Windows timeout.exe) is not used ─────────────
echo ""
echo "-- _gsa_timeout_bin: rejects a timeout that is not coreutils --"

mkdir -p "$test_dir/bad-bin"
printf '#!/usr/bin/env bash\necho "ERROR: Invalid syntax." >&2\nexit 1\n' >"$test_dir/bad-bin/timeout"
chmod +x "$test_dir/bad-bin/timeout"
PATH="$test_dir/bad-bin:/nonexistent"
_reprobe
rc=0
_gsa_timeout_bin >/dev/null 2>&1 || rc=$?
assert_ne "0" "$rc" "a timeout that fails the probe is not accepted" || true
SYNC_NET_TIMEOUT=5
rc=0
_gsa_net true </dev/null || rc=$?
assert_eq "0" "$rc" "the call still runs, without a limit" || true
PATH="$ORIG_PATH"
_reprobe

# ── Test: without any timeout command the call runs unbounded ────────────────
echo ""
echo "-- _gsa_net: no timeout command available --"

no_such_dir="/nonexistent"
PATH="$no_such_dir"
_reprobe
SYNC_NET_TIMEOUT=5
rc=0
_gsa_net true </dev/null || rc=$?
PATH="$ORIG_PATH"
_reprobe
assert_eq "0" "$rc" "the command runs when no timeout command exists" || true

# ── Test: config validation ──────────────────────────────────────────────────
echo ""
echo "-- config: SYNC_NET_TIMEOUT --"

unset SYNC_NET_TIMEOUT
_set_defaults
assert_eq "60" "${SYNC_NET_TIMEOUT:-}" "the default timeout is 60 seconds" || true

SYNC_BASE_DIRS="$test_dir"
SYNC_SCAN_DEPTH=3
SYNC_VERBOSITY=0

for bad in "abc" "-1" "86401" "99999999"; do
    SYNC_NET_TIMEOUT="$bad"
    rc=0
    (validate_config) >/dev/null 2>&1 || rc=$?
    assert_ne "0" "$rc" "timeout '$bad' is rejected" || true
done

for good in "0" "30" "08" "86400"; do
    SYNC_NET_TIMEOUT="$good"
    rc=0
    (validate_config) >/dev/null 2>&1 || rc=$?
    assert_eq "0" "$rc" "timeout '$good' is accepted" || true
done

cleanup_all
print_test_results
