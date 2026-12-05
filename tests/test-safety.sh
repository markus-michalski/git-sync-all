#!/usr/bin/env bash
# shellcheck shell=bash
################################################################################
# Tests: Lock file handling, config file checks, output sanitising,
#        protected file patterns
################################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/lib/core.sh"
source "$PROJECT_DIR/lib/config.sh"
source "$PROJECT_DIR/lib/git-ops.sh"
source "$PROJECT_DIR/lib/sync.sh"
source "$PROJECT_DIR/lib/inventory.sh"
source "$PROJECT_DIR/lib/issues.sh"
source "$SCRIPT_DIR/test-helpers.sh"

SYNC_VERBOSITY=0
_disable_colors

# POSIX permission bits are not meaningful in Git Bash on Windows
_posix_perms=true
case "${OSTYPE:-}" in
    msys* | cygwin* | win32*) _posix_perms=false ;;
esac

# Run a snippet in a fresh shell with the libraries loaded and an isolated HOME
# $1 - HOME directory, $2 - snippet
# The deterministic mutex tests exercise the directory variant
export GSA_NO_FLOCK=1

# gsa_init after sourcing puts the inner shell in the state a real run is in
# (strict mode + cleanup/signal traps); sourcing alone no longer does this (#13).
_run_isolated() {
    local home_dir="$1"
    local snippet="$2"
    env -u XDG_RUNTIME_DIR -u XDG_STATE_HOME HOME="$home_dir" \
        bash -c "source '$PROJECT_DIR/lib/core.sh'; source '$PROJECT_DIR/lib/config.sh'; gsa_init; $snippet" 2>&1
}

# Print the permission bits of a path (GNU or BSD stat)
_mode_of() {
    stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"
}

_new_home() {
    local dir
    dir=$(mktemp -d)
    _TEST_DIRS+=("$dir")
    echo "$dir"
}

# A process id that is certainly not running
_dead_pid() {
    local pid
    true &
    pid=$!
    wait "$pid"
    echo "$pid"
}

echo "=== Safety Tests ==="

# ── Lock file location ───────────────────────────────────────────────────────
echo ""
echo "-- lock file location --"

home_dir=$(_new_home)
expected_lock="$home_dir/.local/state/git-sync-all/git-sync-all.lock"

# shellcheck disable=SC2016
lock_path=$(_run_isolated "$home_dir" 'acquire_lock; echo "$GSA_LOCK_FILE"' | tail -1)
assert_eq "$expected_lock" "$lock_path" \
    "lock lives in the per-user state directory, not /tmp" || true

# shellcheck disable=SC2016
runtime_path=$(env -u XDG_STATE_HOME HOME="$home_dir" XDG_RUNTIME_DIR="$home_dir" \
    bash -c "source '$PROJECT_DIR/lib/core.sh'; gsa_init; acquire_lock; echo \"\$GSA_LOCK_FILE\"" 2>&1 | tail -1)
assert_eq "$expected_lock" "$runtime_path" \
    "lock location does not depend on XDG_RUNTIME_DIR" || true

if [[ "$_posix_perms" == "true" ]]; then
    # shellcheck disable=SC2016
    dir_mode=$(_run_isolated "$home_dir" 'acquire_lock; stat -c %a "$(dirname "$GSA_LOCK_FILE")" 2>/dev/null || stat -f %Lp "$(dirname "$GSA_LOCK_FILE")"' | tail -1)
    assert_eq "700" "$dir_mode" "lock directory is private (700)" || true
fi

# ── Lock file: second instance ───────────────────────────────────────────────
echo ""
echo "-- lock file: running instance --"

home_dir=$(_new_home)
lock_file="$home_dir/.local/state/git-sync-all/git-sync-all.lock"

env -u XDG_RUNTIME_DIR -u XDG_STATE_HOME HOME="$home_dir" \
    bash -c "source '$PROJECT_DIR/lib/core.sh'; gsa_init; acquire_lock; sleep 5 & wait \$!" >/dev/null 2>&1 &
holder_pid=$!

for _ in $(seq 1 50); do
    [[ -s "$lock_file" ]] && break
    sleep 0.1
done

second_out=""
second_rc=0
second_out=$(_run_isolated "$home_dir" 'acquire_lock') || second_rc=$?
assert_ne "0" "$second_rc" "second instance is refused" || true
assert_contains "$second_out" "Another instance" "refusal message names the cause" || true
assert_eq "yes" "$([[ -s "$lock_file" ]] && echo yes || echo no)" \
    "refused instance leaves the running instance's lock in place" || true
assert_eq "$holder_pid" "$(cat "$lock_file")" \
    "lock still names the running instance" || true

kill "$holder_pid" 2>/dev/null || true
wait "$holder_pid" 2>/dev/null || true
assert_eq "no" "$([[ -e "$lock_file" ]] && echo yes || echo no)" \
    "lock is removed when the owner exits" || true

# ── Lock file: stale and invalid content ─────────────────────────────────────
echo ""
echo "-- lock file: stale content --"

home_dir=$(_new_home)
mkdir -p "$home_dir/.local/state/git-sync-all"
lock_file="$home_dir/.local/state/git-sync-all/git-sync-all.lock"

for stale_content in "not-a-pid" "" "$(_dead_pid)"; do
    printf '%s\n' "$stale_content" >"$lock_file"
    # shellcheck disable=SC2016
    stale_out=$(_run_isolated "$home_dir" 'acquire_lock; cat "$GSA_LOCK_FILE"; echo "$$"') || true
    assert_eq "$(echo "$stale_out" | tail -2 | head -1)" "$(echo "$stale_out" | tail -1)" \
        "stale lock ('${stale_content}') is replaced by the new owner's PID" || true
done

# ── Lock file: symbolic link ─────────────────────────────────────────────────
echo ""
echo "-- lock file: symbolic link --"

home_dir=$(_new_home)
mkdir -p "$home_dir/.local/state/git-sync-all"
echo "keep me" >"$home_dir/victim.txt"
link_path="$home_dir/.local/state/git-sync-all/git-sync-all.lock"

if ln -s "$home_dir/victim.txt" "$link_path" 2>/dev/null && [[ -L "$link_path" ]]; then
    link_rc=0
    _run_isolated "$home_dir" 'acquire_lock' >/dev/null || link_rc=$?
    assert_ne "0" "$link_rc" "lock path that is a symbolic link is refused" || true
    assert_eq "keep me" "$(cat "$home_dir/victim.txt")" "link target is not modified" || true
else
    echo "  SKIP symbolic links not available"
fi

# ── Lock file: parallel start ────────────────────────────────────────────────
echo ""
echo "-- lock file: parallel start --"

# The directory mutex relies on mkdir creating a directory for exactly one of
# several simultaneous callers. Some kernels (seen on GitHub runners with Linux 7.0)
# let several callers succeed; the directory variant cannot be tested there.
_mkdir_is_exclusive() {
    local dir round i wins
    dir=$(mktemp -d)
    for round in $(seq 1 100); do
        for i in 1 2 3 4 5 6 7 8; do
            (mkdir "$dir/t$round" 2>/dev/null && : >"$dir/w$round.$i") &
        done
        wait
        wins=$(find "$dir" -maxdepth 1 -name "w$round.*" | wc -l)
        if [[ "$wins" -gt 1 ]]; then
            rm -rf "$dir"
            return 1
        fi
    done
    rm -rf "$dir"
    return 0
}

for lockmode in flock dir; do
    if [[ "$lockmode" == flock ]]; then
        if ! command -v flock >/dev/null 2>&1; then
            echo "  SKIP parallel starts with flock: flock not installed"
            continue
        fi
        nf_env=()
        modes="fresh dead-pid empty-file"
    else
        if ! _mkdir_is_exclusive; then
            echo "  SKIP parallel starts with the directory mutex: mkdir is not exclusive on this system"
            continue
        fi
        nf_env=(GSA_NO_FLOCK=1)
        modes="fresh dead-pid empty-file dead-mutex dead-mutex-and-lock"
    fi
    for mode in $modes; do
        # Left-over mutex: staggered starts (no common start signal) as a smoke test;
        # the reaping races themselves are covered by the deterministic reap tests below
        rounds=3
        starts=20
        start_wait="while [[ ! -e '@HOME@/go' ]]; do :; done;"
        if [[ "$mode" == dead-mutex* ]]; then
            rounds=4
            starts=30
            # shellcheck disable=SC2016  # evaluated by the child shell
            start_wait='sleep 0.0$((RANDOM % 6));'
        fi
        for round in $(seq 1 "$rounds"); do
            home_dir=$(_new_home)
            state_dir="$home_dir/.local/state/git-sync-all"
            mkdir -p "$state_dir"
            case "$mode" in
                dead-pid) _dead_pid >"$state_dir/git-sync-all.lock" ;;
                empty-file) : >"$state_dir/git-sync-all.lock" ;;
                dead-mutex | dead-mutex-and-lock)
                    mkdir "$state_dir/git-sync-all.lock.mutex"
                    _dead_pid >"$state_dir/git-sync-all.lock.mutex/pid"
                    [[ "$mode" == "dead-mutex-and-lock" ]] && _dead_pid >"$state_dir/git-sync-all.lock"
                    ;;
            esac

            # Every instance that gets the lock enters a section that only one may
            # be in at a time. A second one inside at the same moment is an overlap.
            # Late instances may legitimately get the lock after the first one has
            # finished, so the number of winners is not fixed. All instances wait
            # for a start signal so that they run into the lock at the same moment.
            pids=()
            for i in $(seq 1 "$starts"); do
                env -u XDG_RUNTIME_DIR -u XDG_STATE_HOME -u GSA_NO_FLOCK "${nf_env[@]}" HOME="$home_dir" \
                    bash -c "source '$PROJECT_DIR/lib/core.sh'; gsa_init; ${start_wait//@HOME@/$home_dir} acquire_lock; if ( set -C; : >'$home_dir/inside' ) 2>/dev/null; then echo WIN; sleep 0.3; rm -f '$home_dir/inside'; else echo OVERLAP; fi" \
                    >"$home_dir/out.$i" 2>&1 &
                pids+=($!)
            done
            sleep 0.5
            touch "$home_dir/go"
            wait "${pids[@]}" 2>/dev/null || true

            overlaps=$(cat "$home_dir"/out.* | grep -c '^OVERLAP$' || true)
            winners=$(cat "$home_dir"/out.* | grep -c '^WIN$' || true)
            if [[ "$overlaps" != "0" || "$winners" -lt 1 ]]; then
                assert_eq "0 overlaps, at least 1 winner" "$overlaps overlaps, $winners winners" \
                    "parallel starts never overlap ($lockmode, $mode, round $round)" || true
            fi
        done
        assert_eq "ok" "ok" "$rounds rounds of $starts parallel starts without overlap ($lockmode, $mode)" || true
    done
done

# flock variant with a flock that only knows -n (BusyBox): still works
if command -v flock >/dev/null 2>&1; then
    home_dir=$(_new_home)
    busybox_rc=0
    env -u GSA_NO_FLOCK HOME="$home_dir" bash -c "source '$PROJECT_DIR/lib/core.sh'; gsa_init; flock() { [[ \"\$1\" == -n ]] || { echo \"flock: invalid option -- \$1\" >&2; return 1; }; command flock \"\$@\"; }; acquire_lock" >/dev/null 2>&1 || busybox_rc=$?
    assert_eq "0" "$busybox_rc" "flock without -w (BusyBox) is supported" || true

    # flock itself fails (no lock support on the file system): the directory mutex takes over
    home_dir=$(_new_home)
    broken_rc=0
    env -u GSA_NO_FLOCK HOME="$home_dir" bash -c "source '$PROJECT_DIR/lib/core.sh'; gsa_init; flock() { return 65; }; acquire_lock" >/dev/null 2>&1 || broken_rc=$?
    assert_eq "0" "$broken_rc" "a failing flock falls back to the directory mutex" || true

    # After the fallback a timeout is reported for the directory mutex
    home_dir=$(_new_home)
    mkdir -p "$home_dir/.local/state/git-sync-all/git-sync-all.lock.mutex"
    echo $$ >"$home_dir/.local/state/git-sync-all/git-sync-all.lock.mutex/pid"
    fb_out=$(env -u GSA_NO_FLOCK HOME="$home_dir" bash -c "source '$PROJECT_DIR/lib/core.sh'; gsa_init; flock() { return 65; }; acquire_lock" 2>&1) || true
    assert_contains "$fb_out" "remove it" "timeout after the fallback names the directory mutex" || true

    # The lock file of the mutex cannot be opened: clear message, no waiting
    home_dir=$(_new_home)
    mkdir -p "$home_dir/.local/state/git-sync-all/git-sync-all.lock.mutex.flock"
    open_rc=0
    open_out=$(env -u GSA_NO_FLOCK HOME="$home_dir" bash -c "source '$PROJECT_DIR/lib/core.sh'; gsa_init; acquire_lock" 2>&1) || open_rc=$?
    assert_ne "0" "$open_rc" "unopenable mutex file is refused" || true
    assert_contains "$open_out" "Cannot open" "message names the cause" || true
fi

# flock variant: a second instance is refused while the first runs, and a
# killed instance leaves nothing that blocks the next start
if command -v flock >/dev/null 2>&1; then
    home_dir=$(_new_home)
    env -u XDG_RUNTIME_DIR -u XDG_STATE_HOME -u GSA_NO_FLOCK HOME="$home_dir" \
        bash -c "source '$PROJECT_DIR/lib/core.sh'; gsa_init; acquire_lock; sleep 30" >/dev/null 2>&1 &
    holder_pid=$!
    for _ in $(seq 1 50); do
        [[ -s "$home_dir/.local/state/git-sync-all/git-sync-all.lock" ]] && break
        sleep 0.1
    done
    second_rc=0
    second_out=$(env -u XDG_RUNTIME_DIR -u XDG_STATE_HOME -u GSA_NO_FLOCK HOME="$home_dir" \
        bash -c "source '$PROJECT_DIR/lib/core.sh'; gsa_init; acquire_lock" 2>&1) || second_rc=$?
    assert_ne "0" "$second_rc" "flock: second instance is refused while the first runs" || true
    assert_contains "$second_out" "Another instance is running (PID $holder_pid)" "flock: refusal names the running instance" || true
    kill -9 "$holder_pid" 2>/dev/null || true
    wait "$holder_pid" 2>/dev/null || true
    third_rc=0
    env -u XDG_RUNTIME_DIR -u XDG_STATE_HOME -u GSA_NO_FLOCK HOME="$home_dir" \
        bash -c "source '$PROJECT_DIR/lib/core.sh'; gsa_init; acquire_lock" >/dev/null 2>&1 || third_rc=$?
    assert_eq "0" "$third_rc" "flock: a killed instance leaves nothing that blocks the next start" || true
else
    echo "  SKIP flock variant: flock not installed"
fi

# Lock path is a directory: refused, nothing is placed inside it
home_dir=$(_new_home)
mkdir -p "$home_dir/.local/state/git-sync-all/git-sync-all.lock"
dirlock_rc=0
dirlock_out=$(_run_isolated "$home_dir" 'acquire_lock') || dirlock_rc=$?
assert_ne "0" "$dirlock_rc" "lock path that is a directory is refused" || true
assert_contains "$dirlock_out" "is a directory" "refusal names the directory" || true
assert_eq "no" "$([[ "$dirlock_out" == *"stale"* ]] && echo yes || echo no)" \
    "a directory is not treated as a stale lock" || true
assert_eq "0" "$(find "$home_dir/.local/state/git-sync-all/git-sync-all.lock" -type f | wc -l | tr -d ' ')" \
    "nothing is created inside a directory at the lock path" || true

# A mutex left behind by a process that no longer exists does not block
home_dir=$(_new_home)
mkdir -p "$home_dir/.local/state/git-sync-all/git-sync-all.lock.mutex"
_dead_pid >"$home_dir/.local/state/git-sync-all/git-sync-all.lock.mutex/pid"
mutex_rc=0
_run_isolated "$home_dir" 'acquire_lock' >/dev/null || mutex_rc=$?
assert_eq "0" "$mutex_rc" "mutex of a dead process is cleaned up" || true

# A mutex without a pid file that is old enough is left over from a killed process
home_dir=$(_new_home)
mkdir -p "$home_dir/.local/state/git-sync-all/git-sync-all.lock.mutex"
touch -t 200001010000 "$home_dir/.local/state/git-sync-all/git-sync-all.lock.mutex"
nopid_rc=0
_run_isolated "$home_dir" 'acquire_lock' >/dev/null || nopid_rc=$?
assert_eq "0" "$nopid_rc" "old mutex without pid file is cleaned up" || true

# A reap guard left by a killed reaper does not block the lock for good
home_dir=$(_new_home)
state_dir="$home_dir/.local/state/git-sync-all"
dead=$(_dead_pid)
mkdir -p "$state_dir/git-sync-all.lock.mutex" "$state_dir/git-sync-all.lock.mutex.reap.$dead"
echo "$dead" >"$state_dir/git-sync-all.lock.mutex/pid"
touch -t 200001010000 "$state_dir/git-sync-all.lock.mutex.reap.$dead"
guard_rc=0
_run_isolated "$home_dir" 'acquire_lock' >/dev/null || guard_rc=$?
assert_eq "0" "$guard_rc" "old reap guard of a dead reaper is cleaned up" || true

# A mutex whose creator died before writing the PID (empty pid file) does not block the lock
home_dir=$(_new_home)
state_dir="$home_dir/.local/state/git-sync-all"
mkdir -p "$state_dir/git-sync-all.lock.mutex"
: >"$state_dir/git-sync-all.lock.mutex/pid"
touch -t 200001010000 "$state_dir/git-sync-all.lock.mutex/pid" "$state_dir/git-sync-all.lock.mutex"
empty_rc=0
_run_isolated "$home_dir" 'acquire_lock' >/dev/null || empty_rc=$?
assert_eq "0" "$empty_rc" "old mutex with an empty pid file is cleaned up" || true

# An old guard of a reaper that died after its mutex was gone is swept; a fresh one stays
home_dir=$(_new_home)
state_dir="$home_dir/.local/state/git-sync-all"
mkdir -p "$state_dir/git-sync-all.lock.mutex.reap.111" "$state_dir/git-sync-all.lock.mutex.reap.222"
touch -t 200001010000 "$state_dir/git-sync-all.lock.mutex.reap.111"
_run_isolated "$home_dir" 'acquire_lock' >/dev/null || true
assert_eq "no" "$([[ -d "$state_dir/git-sync-all.lock.mutex.reap.111" ]] && echo yes || echo no)" "old orphaned reap guard is swept" || true
assert_eq "yes" "$([[ -d "$state_dir/git-sync-all.lock.mutex.reap.222" ]] && echo yes || echo no)" "fresh reap guard is not swept" || true

# A fresh empty pid file in an old mutex (a holder still writing) is not removed
home_dir=$(_new_home)
state_dir="$home_dir/.local/state/git-sync-all"
mkdir -p "$state_dir/m2"
: >"$state_dir/m2/pid"
touch -t 200001010000 "$state_dir/m2"
_run_isolated "$home_dir" "_gsa_mutex_reap '$state_dir/m2' ''" >/dev/null || true
assert_eq "yes" "$([[ -e "$state_dir/m2/pid" ]] && echo yes || echo no)" "a fresh empty pid file is not removed by the reaper" || true

# A pid file left aside by a reaper that was killed does not block the lock
home_dir=$(_new_home)
state_dir="$home_dir/.local/state/git-sync-all"
dead=$(_dead_pid)
mkdir -p "$state_dir/git-sync-all.lock.mutex"
echo "$dead" >"$state_dir/git-sync-all.lock.mutex/pid.reap.$dead"
touch -t 200001010000 "$state_dir/git-sync-all.lock.mutex"
orphan_rc=0
_run_isolated "$home_dir" 'acquire_lock' >/dev/null || orphan_rc=$?
assert_eq "0" "$orphan_rc" "pid file left aside by a dead reaper is cleaned up" || true

# The holder's unlock removes its mutex even if a reaper had the pid file aside for a moment
home_dir=$(_new_home)
state_dir="$home_dir/.local/state/git-sync-all"
mkdir -p "$state_dir/m"
echo $$ >"$state_dir/m/pid"
cat >"$state_dir/unlock-stub.sh" <<STUB
( sleep 0.2; rm -f "$state_dir/m/pid.reap.1" ) &
mv "$state_dir/m/pid" "$state_dir/m/pid.reap.1"
_gsa_mutex_unlock "$state_dir/m"
[[ -d "$state_dir/m" ]] && echo left || echo gone
STUB
unlock_out=$(_run_isolated "$home_dir" "source '$state_dir/unlock-stub.sh'" | tail -1)
assert_eq "gone" "$unlock_out" "unlock retries while a reaper holds the pid file aside" || true

# Clearing an old guard leaves nothing behind
home_dir=$(_new_home)
state_dir="$home_dir/.local/state/git-sync-all"
mkdir -p "$state_dir/guard-old"
touch -t 200001010000 "$state_dir/guard-old"
_run_isolated "$home_dir" "_gsa_guard_clear '$state_dir/guard-old'" >/dev/null || true
assert_eq "0" "$(find "$state_dir" -mindepth 1 | wc -l | tr -d ' ')" "clearing an old guard leaves no folder behind" || true
# A fresh guard is not touched
mkdir -p "$state_dir/guard-new"
_run_isolated "$home_dir" "_gsa_guard_clear '$state_dir/guard-new'" >/dev/null || true
assert_eq "yes" "$([[ -d "$state_dir/guard-new" ]] && echo yes || echo no)" "a fresh guard is left alone" || true

# Two reapers of the same dead owner cannot remove a mutex that a new holder took:
# its pid file names a live process, so it is left alone
home_dir=$(_new_home)
state_dir="$home_dir/.local/state/git-sync-all"
dead=$(_dead_pid)
mkdir -p "$state_dir/git-sync-all.lock.mutex"
echo $$ >"$state_dir/git-sync-all.lock.mutex/pid"
reap_out=$(_run_isolated "$home_dir" "_gsa_mutex_reap '$state_dir/git-sync-all.lock.mutex' '$dead'; cat '$state_dir/git-sync-all.lock.mutex/pid' 2>/dev/null || echo missing" | tail -1)
assert_eq "$$" "$reap_out" "mutex of a new holder survives a reap for the old owner" || true

# ── Config file checks ───────────────────────────────────────────────────────
echo ""
echo "-- config file permissions --"

if [[ "$_posix_perms" == "true" ]]; then
    home_dir=$(_new_home)
    mkdir -p "$home_dir/repos"
    printf 'SYNC_BASE_DIRS="%s/repos"\nSYNC_SCAN_DEPTH=4\n' "$home_dir" >"$home_dir/config.conf"
    load_snippet="load_config '$home_dir/config.conf'; echo \"depth=\$SYNC_SCAN_DEPTH\""

    chmod 600 "$home_dir/config.conf"
    ok_out=$(_run_isolated "$home_dir" "$load_snippet" | tail -1)
    assert_eq "depth=4" "$ok_out" "private config file is loaded" || true

    case "${OSTYPE:-}" in
        darwin*) ;;
        *)
            chmod 664 "$home_dir/config.conf"
            grp_out=$(_run_isolated "$home_dir" "$load_snippet" | tail -1)
            assert_eq "depth=4" "$grp_out" "group-writable config file is loaded (private user groups)" || true
            ;;
    esac

    chmod 666 "$home_dir/config.conf"
    bad_rc=0
    bad_out=$(_run_isolated "$home_dir" "load_config '$home_dir/config.conf'") || bad_rc=$?
    assert_ne "0" "$bad_rc" "world-writable config file is refused" || true
    assert_contains "$bad_out" "writable by others" "refusal explains how to fix it" || true

    # Directory that anyone may write to (no sticky bit)
    chmod 600 "$home_dir/config.conf"
    mkdir -p "$home_dir/shared"
    chmod 777 "$home_dir/shared"
    cp "$home_dir/config.conf" "$home_dir/shared/config.conf"
    chmod 600 "$home_dir/shared/config.conf"
    dir_rc=0
    dir_out=$(_run_isolated "$home_dir" "load_config '$home_dir/shared/config.conf'") || dir_rc=$?
    assert_ne "0" "$dir_rc" "config in a directory writable by others is refused" || true
    assert_contains "$dir_out" "directory" "refusal names the directory" || true

    # Config reached through a symbolic link into a directory writable by others
    mkdir -p "$home_dir/safe-dir"
    if ln -s "$home_dir/shared/config.conf" "$home_dir/safe-dir/config.conf" 2>/dev/null; then
        link_rc=0
        link_out=$(_run_isolated "$home_dir" "load_config '$home_dir/safe-dir/config.conf'") || link_rc=$?
        assert_ne "0" "$link_rc" "config behind a link into a writable directory is refused" || true
        assert_contains "$link_out" "$home_dir/shared" "refusal names the directory of the real file" || true
    fi

    # macOS rules, with a stubbed stat: file 600, directory mode given below
    # shellcheck disable=SC2016  # the stub body is evaluated later, inside the isolated shell
    mac_stub='stat() { local last="${*: -1}"; case "$*" in *%u*) id -u ;; *) if [[ "$last" == "'"$home_dir"'/config.conf" ]]; then echo 600; else echo "$DIR_MODE"; fi ;; esac; }'
    mac_sticky_out=$(_run_isolated "$home_dir" "OSTYPE=darwin23; DIR_MODE=1777; $mac_stub; load_config '$home_dir/config.conf'; echo \"depth=\$SYNC_SCAN_DEPTH\"" 2>&1 | tail -1) || true
    assert_eq "depth=4" "$mac_sticky_out" "macOS: sticky shared directory (1777) is accepted" || true

    mac_group_rc=0
    mac_group_out=$(_run_isolated "$home_dir" "OSTYPE=darwin23; DIR_MODE=0775; $mac_stub; load_config '$home_dir/config.conf'") || mac_group_rc=$?
    assert_ne "0" "$mac_group_rc" "macOS: group-writable directory is refused" || true
    assert_contains "$mac_group_out" "group-writable" "macOS: refusal names the cause" || true

    # Every directory on the way through a chain of links is checked
    mkdir -p "$home_dir/hop-open" "$home_dir/hop-end"
    chmod 777 "$home_dir/hop-open"
    chmod 700 "$home_dir/hop-end"
    cp "$home_dir/config.conf" "$home_dir/hop-end/config.conf"
    if ln -s "$home_dir/hop-end/config.conf" "$home_dir/hop-open/link2" 2>/dev/null \
        && ln -s "$home_dir/hop-open/link2" "$home_dir/safe-dir/link1" 2>/dev/null; then
        chain_rc=0
        chain_out=$(_run_isolated "$home_dir" "load_config '$home_dir/safe-dir/link1'") || chain_rc=$?
        assert_ne "0" "$chain_rc" "directory of a middle link in a chain is checked" || true
        assert_contains "$chain_out" "$home_dir/hop-open" "refusal names the directory of the middle link" || true
    fi

    # Owner checks, with a stubbed stat so no root is needed
    stub_other='stat() { case "$*" in *%u*) echo 12345 ;; *) echo 600 ;; esac; }'
    other_rc=0
    other_out=$(_run_isolated "$home_dir" "$stub_other; load_config '$home_dir/config.conf'") || other_rc=$?
    assert_ne "0" "$other_rc" "config owned by another user is refused" || true
    assert_contains "$other_out" "owned by another user" "refusal names the owner problem" || true

    stub_root='stat() { case "$*" in *%u*) echo 0 ;; *) echo 600 ;; esac; }'
    root_out=$(_run_isolated "$home_dir" "$stub_root; load_config '$home_dir/config.conf'; echo \"depth=\$SYNC_SCAN_DEPTH\"" | tail -1)
    assert_eq "depth=4" "$root_out" "config owned by root is loaded" || true

    stub_fail='stat() { return 1; }'
    fail_rc=0
    fail_out=$(_run_isolated "$home_dir" "$stub_fail; load_config '$home_dir/config.conf'") || fail_rc=$?
    assert_ne "0" "$fail_rc" "config is not loaded when its permissions cannot be read" || true
    assert_contains "$fail_out" "Cannot check" "refusal explains the cause" || true

    # Switch for protected files is validated
    chmod 600 "$home_dir/config.conf"
    printf 'SYNC_BASE_DIRS="%s/repos"\nSYNC_PROTECT_SECRETS=yes\n' "$home_dir" >"$home_dir/bad.conf"
    chmod 600 "$home_dir/bad.conf"
    val_rc=0
    val_out=$(_run_isolated "$home_dir" "load_config '$home_dir/bad.conf'") || val_rc=$?
    assert_ne "0" "$val_rc" "invalid SYNC_PROTECT_SECRETS value is rejected" || true
    assert_contains "$val_out" "SYNC_PROTECT_SECRETS" "message names the setting" || true
else
    echo "  SKIP POSIX permissions not available"
fi

# ── Output sanitising ────────────────────────────────────────────────────────
echo ""
echo "-- output sanitising --"

quoted='"x\033[31my"'
rendered=$(echo -e "$(_safe_text "$quoted")")
assert_eq "$quoted" "$rendered" "quoted escape sequences stay literal under echo -e" || true

raw=$(_safe_text $'a\033[31mb')
assert_eq "a?[31mb" "$raw" "raw control characters are replaced" || true

assert_eq "plain name-1.0" "$(_safe_text 'plain name-1.0')" "ordinary text is unchanged" || true

dry_out=$(DRY_RUN=true log_dry 'git add \033[31mx' 2>&1)
has_escape=no
[[ "$dry_out" == *$'\033'* ]] && has_escape=yes
assert_eq "no" "$has_escape" "dry-run output keeps names literal" || true
assert_contains "$dry_out" '\033[31mx' "dry-run output shows the name as written" || true

test_dir=$(mktemp -d)
_TEST_DIRS+=("$test_dir")
create_single_mock_repo "$test_dir" "odd-names" "clean"
if touch "$test_dir/odd-names/$(printf 'a\033[31mb')" 2>/dev/null; then
    changed_out=$(show_changed_files "$test_dir/odd-names" 5 2>&1)
    has_escape=no
    [[ "$changed_out" == *$'\033'* ]] && has_escape=yes
    assert_eq "no" "$has_escape" "changed file list contains no escape characters" || true
else
    echo "  SKIP file names with control characters not supported"
fi

# Names with control characters in the lists and tables
_has_esc() {
    [[ "$1" == *$'\033'* ]] && echo yes || echo no
}

odd_name=$'odd\033[31mname'
test_dir=$(mktemp -d)
_TEST_DIRS+=("$test_dir")

if create_single_mock_repo "$test_dir" "$odd_name" "dirty" 2>/dev/null; then
    status_repos=("$test_dir/$odd_name")
    status_out=$(show_status status_repos 2>&1) || true
    assert_contains "$status_out" "odd?[31mname" "status table shows the name with control characters replaced" || true
    assert_eq "no" "$(_has_esc "$status_out")" "status table contains no escape characters" || true
else
    echo "  SKIP file names with control characters not supported"
fi

verify_repos=("$odd_name")
SYNC_BASE_DIRS="$test_dir/none"
mkdir -p "$SYNC_BASE_DIRS"
SYNC_SCAN_DEPTH=2
SYNC_GITHUB_USER="tester"
verify_out=$(SYNC_VERBOSITY=1 verify_inventory verify_repos 2>&1) || true
assert_contains "$verify_out" "odd?[31mname" "verify output shows the name with control characters replaced" || true
assert_eq "no" "$(_has_esc "$verify_out")" "verify output contains no escape characters" || true

untracked=("$test_dir/$odd_name" '/tmp/x\033[31my')
cleanup_out=$(SYNC_VERBOSITY=1 offer_cleanup_untracked untracked 2>&1 </dev/null) || true
assert_eq "no" "$(_has_esc "$cleanup_out")" "cleanup list contains no escape characters" || true
assert_contains "$cleanup_out" '/tmp/x\033[31my' "cleanup list shows backslashes literally" || true

# Interactive prompt: needs a terminal (the answers are read from /dev/tty)
if command -v script >/dev/null 2>&1 && [[ "$_posix_perms" == "true" ]] && script -qec true /dev/null >/dev/null 2>&1; then
    pty_dir="$test_dir/pty"
    mkdir -p "$pty_dir/keep-me" "$pty_dir/remove-me" "$pty_dir/odd"$'\r'"name"
    cat >"$pty_dir/run.sh" <<RUN
source "$PROJECT_DIR/lib/core.sh"
source "$PROJECT_DIR/lib/inventory.sh"
SYNC_VERBOSITY=1
repos=("$pty_dir/keep-me" "$pty_dir/remove-me" "$pty_dir/odd"\$'\r'"name")
stats=\$(offer_cleanup_untracked repos)
echo "stats=\$stats"
RUN
    pty_out=$({
        for answer in n y n; do
            sleep 0.4
            echo "$answer"
        done
        sleep 0.6
    } | script -qec "bash '$pty_dir/run.sh'" /dev/null 2>&1) || true
    assert_contains "$pty_out" "Kept: keep-me" "cleanup prompt: n keeps the directory" || true
    assert_contains "$pty_out" "stats=3:1:2" "cleanup prompt: the result counts one removed and two kept" || true
    assert_contains "$pty_out" "Removed: remove-me" "cleanup prompt: y reports the removal" || true
    assert_eq "no" "$([[ -e "$pty_dir/remove-me" ]] && echo yes || echo no)" "cleanup prompt: y removes only the chosen directory" || true
    assert_eq "yes" "$([[ -d "$pty_dir/keep-me" ]] && echo yes || echo no)" "cleanup prompt: the kept directory is still there" || true
    assert_contains "$pty_out" "$pty_dir/odd?name) [y/n/q]" "cleanup prompt: the prompt line shows name and path with control characters replaced" || true
else
    echo "  SKIP cleanup prompt needs script(1) and a POSIX system"
fi

# gh is an executable stub on PATH: remote calls run through `timeout`, which
# cannot start a shell function and would reach the real gh and the network.
_gh_stub_dir="$(mktemp -d)"
_TEST_DIRS+=("$_gh_stub_dir")
printf '#!/usr/bin/env bash\nexit 0\n' >"$_gh_stub_dir/gh"
chmod +x "$_gh_stub_dir/gh"
_PATH_BEFORE_GH_STUB="$PATH"
PATH="$_gh_stub_dir:$PATH"
issue_repos=("$odd_name")
issues_out=$(show_issues issue_repos 2>&1) || true
assert_contains "$issues_out" "odd?[31mname" "issues table shows the name with control characters replaced" || true
assert_eq "no" "$(_has_esc "$issues_out")" "issues table contains no escape characters" || true
PATH="$_PATH_BEFORE_GH_STUB"

# ── Protected file patterns ──────────────────────────────────────────────────
echo ""
echo "-- protected file patterns --"

_head_files() {
    git -C "$1" show --name-only --pretty=format: HEAD | sort | tr '\n' ' '
}

_in_head() {
    [[ " $(_head_files "$1")" == *" $2 "* ]] && echo yes || echo no
}

SYNC_PROTECT_SECRETS=true
SYNC_PROTECT_PATTERNS=""
DRY_RUN=false

test_dir=$(mktemp -d)
_TEST_DIRS+=("$test_dir")
create_single_mock_repo "$test_dir" "guard" "clean"
repo="$test_dir/guard"
echo "x" >"$repo/app.txt"
echo "SECRET=1" >"$repo/.env"
echo "SECRET=" >"$repo/.env.example"
echo "k" >"$repo/server.pem"
echo "k" >"$repo/id_rsa"

commit_changes "$repo" "test commit" "" >/dev/null 2>&1 || true
assert_eq "yes" "$(_in_head "$repo" app.txt)" "ordinary files are committed" || true
assert_eq "yes" "$(_in_head "$repo" .env.example)" "example env files are committed" || true
assert_eq "no" "$(_in_head "$repo" .env)" ".env is not committed" || true
assert_eq "no" "$(_in_head "$repo" server.pem)" "key files are not committed" || true
assert_eq "no" "$(_in_head "$repo" id_rsa)" "private keys are not committed" || true
assert_contains "$(git -C "$repo" status --porcelain)" "?? .env" "skipped files stay untouched on disk" || true

# Odd names, nested paths, letter case
test_dir=$(mktemp -d)
_TEST_DIRS+=("$test_dir")
create_single_mock_repo "$test_dir" "names" "clean"
repo="$test_dir/names"
mkdir -p "$repo/d/e" "$repo/sp ace"
echo "k" >"$repo/-x.pem"
echo "k" >"$repo/SERVER.KEY"
echo "k" >"$repo/Id_Rsa"
echo "k" >"$repo/d/e/.env"
echo "k" >"$repo/sp ace/token.key"
echo "k" >"$repo/a*.pem"
echo "ok" >"$repo/d/readme.txt"
commit_changes "$repo" "names" "" >/dev/null 2>&1 || true
assert_eq "yes" "$(_in_head "$repo" d/readme.txt)" "names: ordinary nested file is committed" || true
assert_eq "no" "$(_in_head "$repo" -x.pem)" "names: file name starting with a dash is protected" || true
assert_eq "no" "$(_in_head "$repo" SERVER.KEY)" "names: upper case key file is protected" || true
assert_eq "no" "$(_in_head "$repo" Id_Rsa)" "names: mixed case private key is protected" || true
assert_eq "no" "$(_in_head "$repo" d/e/.env)" "names: nested .env is protected" || true
assert_eq "no" "$(_in_head "$repo" "sp ace/token.key")" "names: name with a space is protected" || true
assert_eq "no" "$(_in_head "$repo" 'a*.pem')" "names: name with a glob character is protected" || true

# Only protected files pending: no commit is created, call succeeds
test_dir=$(mktemp -d)
_TEST_DIRS+=("$test_dir")
create_single_mock_repo "$test_dir" "only-protected" "clean"
repo="$test_dir/only-protected"
echo "SECRET=1" >"$repo/.env"
head_before=$(git -C "$repo" rev-parse HEAD)
only_rc=0
commit_changes "$repo" "test commit" "" >/dev/null 2>&1 || only_rc=$?
assert_eq "0" "$only_rc" "nothing left to commit is not an error" || true
assert_eq "$head_before" "$(git -C "$repo" rev-parse HEAD)" "no empty commit is created" || true

# _do_commit reports what really happened
SYNC_AUTO_CONFIRM=true
do_out=$(SYNC_VERBOSITY=1 _do_commit "$repo" 2>&1) || true
assert_contains "$do_out" "No commit created" "commit step says when nothing was committed" || true
assert_eq "no" "$([[ "$do_out" == *"Changes committed"* ]] && echo yes || echo no)" \
    "commit step does not claim a commit" || true

echo "text" >"$repo/notes.txt"
do_out=$(SYNC_VERBOSITY=1 _do_commit "$repo" 2>&1) || true
assert_contains "$do_out" "Changes committed" "commit step reports a real commit" || true

# Dry run: nothing changes, protected names are listed literally
test_dir=$(mktemp -d)
_TEST_DIRS+=("$test_dir")
create_single_mock_repo "$test_dir" "dry" "clean"
repo="$test_dir/dry"
echo "SECRET=1" >"$repo/.env"
echo "x" >"$repo/a.txt"
head_before=$(git -C "$repo" rev-parse HEAD)
dry_out=$(DRY_RUN=true commit_changes "$repo" "dry" "" 2>&1) || true
assert_contains "$dry_out" ":(exclude,literal).env" "dry run lists the excluded file" || true
assert_eq "$head_before" "$(git -C "$repo" rev-parse HEAD)" "dry run creates no commit" || true
do_out=$(DRY_RUN=true SYNC_VERBOSITY=1 _do_commit "$repo" 2>&1) || true
assert_contains "$do_out" "Changes committed" "dry run does not report 'No commit created'" || true
SYNC_AUTO_CONFIRM=false

# Already tracked files are not affected
test_dir=$(mktemp -d)
_TEST_DIRS+=("$test_dir")
create_single_mock_repo "$test_dir" "tracked" "clean"
repo="$test_dir/tracked"
echo "A=1" >"$repo/.env"
git -C "$repo" add -f .env
git -C "$repo" commit -m "tracked env" --quiet
echo "A=2" >"$repo/.env"
commit_changes "$repo" "update" "" >/dev/null 2>&1 || true
assert_eq "yes" "$(_in_head "$repo" .env)" "changes to already tracked files are committed" || true

# Custom patterns: several, matched in subdirectories, never expanded against the repo
test_dir=$(mktemp -d)
_TEST_DIRS+=("$test_dir")
create_single_mock_repo "$test_dir" "custom" "clean"
repo="$test_dir/custom"
mkdir -p "$repo/sub"
echo "d" >"$repo/root.dump"
echo "d" >"$repo/sub/nested.dump"
echo "d" >"$repo/sub/data.sqlite"
echo "x" >"$repo/notes.txt"
SYNC_PROTECT_PATTERNS="*.dump:*.sqlite"
commit_changes "$repo" "custom" "" >/dev/null 2>&1 || true
assert_eq "yes" "$(_in_head "$repo" notes.txt)" "custom patterns: other files are committed" || true
assert_eq "no" "$(_in_head "$repo" root.dump)" "custom patterns: top-level match is protected" || true
assert_eq "no" "$(_in_head "$repo" sub/nested.dump)" "custom patterns: nested match is protected" || true
assert_eq "no" "$(_in_head "$repo" sub/data.sqlite)" "custom patterns: second pattern is honoured" || true

# Opt-out
test_dir=$(mktemp -d)
_TEST_DIRS+=("$test_dir")
create_single_mock_repo "$test_dir" "optout" "clean"
repo="$test_dir/optout"
echo "SECRET=1" >"$repo/.env"
SYNC_PROTECT_PATTERNS=""
SYNC_PROTECT_SECRETS=false
commit_changes "$repo" "optout" "" >/dev/null 2>&1 || true
assert_eq "yes" "$(_in_head "$repo" .env)" "protection can be switched off" || true
SYNC_PROTECT_SECRETS=true

cleanup_all
print_test_results
