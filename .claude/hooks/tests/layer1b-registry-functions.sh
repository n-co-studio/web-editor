#!/usr/bin/env bash
# Layer 1b — Session registry function tests.
# Unit tests for register_session, unregister_session, check_session_overlap,
# and _iso_to_epoch in _analytics-helper.sh.
#
# Bash 3.2 compatible. No external dependencies.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/test-helpers.sh"

setup_sandbox

SB="$(get_sandbox)"
SID="$(get_test_session_id)"
SESSIONS_DIR="$SB/.claude/.state/sessions"

# Tests call registry functions directly (not via hooks). get_branch() uses
# CWD's git, which is the real repo — not the sandbox. Set _CACHED_BRANCH
# to the desired test branch so functions see the right value.
TEST_BRANCH="feature/test-reg"
_CACHED_BRANCH="$TEST_BRANCH"

tap_section "L1b.1: register_session creates session YAML file"

register_session "standard"
assert_file_exists "$SESSIONS_DIR/${SID}.yaml" "register_session creates session file"
assert_file_contains "$SESSIONS_DIR/${SID}.yaml" "session_id: $SID" "session file contains session_id"
assert_file_contains "$SESSIONS_DIR/${SID}.yaml" "session_type: standard" "session file contains session_type"
assert_file_contains "$SESSIONS_DIR/${SID}.yaml" "branch: $TEST_BRANCH" "session file contains branch"
assert_file_contains "$SESSIONS_DIR/${SID}.yaml" "^pid: " "session file contains pid"
assert_file_contains "$SESSIONS_DIR/${SID}.yaml" "^started_at: " "session file contains started_at"

tap_section "L1b.2: register_session warns on same-branch overlap"

# Create a fake overlapping session on the same branch
create_fake_session "other-session-1" "standard" "$TEST_BRANCH" "$$"

# Re-register to trigger overlap advisory (capture stderr)
OUTPUT=$(register_session "standard" 2>&1)
assert_contains "$OUTPUT" "Warning" "register_session emits warning on same-branch overlap"
assert_contains "$OUTPUT" "other-session-1" "warning mentions overlapping session ID"

# Clean up fake session
rm -f "$SESSIONS_DIR/other-session-1.yaml"

tap_section "L1b.3: unregister_session removes current session file"

# Register, verify exists, unregister, verify gone
register_session "standard"
assert_file_exists "$SESSIONS_DIR/${SID}.yaml" "session file exists before unregister"
unregister_session
assert_file_not_exists "$SESSIONS_DIR/${SID}.yaml" "unregister_session removes session file"

tap_section "L1b.4: unregister_session cleans stale entries (dead PID)"

# Re-register current session (so unregister_session can find current SID)
register_session "standard"

# Create a fake session with PID 99999999 (guaranteed dead)
create_fake_session "stale-dead-pid" "standard" "feature/other" "99999999"
assert_file_exists "$SESSIONS_DIR/stale-dead-pid.yaml" "stale file exists before cleanup"
unregister_session
assert_file_not_exists "$SESSIONS_DIR/stale-dead-pid.yaml" "unregister_session removes stale dead-PID entry"

tap_section "L1b.5: check_session_overlap returns 0 when no overlap"

# Register only this session
_CACHED_SESSION_ID=""
echo "$SID" > "$SB/.claude/.session-id"
register_session "standard"

# Set session type in phase-state for check_session_overlap
reset_phase "standard"

# Reset overlap cache between test scenarios (audit C7 added process-scoped cache)
_SESSION_OVERLAP_CHECKED=false
rc=0
check_session_overlap 2>/dev/null || rc=$?
assert_ok "$rc" "check_session_overlap returns 0 with no overlap"

tap_section "L1b.6: check_session_overlap returns 2 on non-taskgroup overlap"

# Create a fake session on the same branch with a live PID
create_fake_session "overlap-std" "standard" "$TEST_BRANCH" "$$"

# Reset overlap cache between test scenarios (audit C7)
_SESSION_OVERLAP_CHECKED=false
rc=0
OUTPUT=$(check_session_overlap 2>&1) || rc=$?
assert_fail "$rc" "check_session_overlap returns non-zero on non-taskgroup overlap"
assert_contains "$OUTPUT" "BLOCKED" "overlap check emits BLOCKED message"
assert_contains "$OUTPUT" "overlap-std" "overlap message mentions other session ID"

rm -f "$SESSIONS_DIR/overlap-std.yaml"

tap_section "L1b.7: check_session_overlap returns 0 (advisory) for taskgroup overlap"

# Both sessions must be taskgroup type
rm -f "$SESSIONS_DIR/${SID}.yaml"
reset_phase "taskgroup"
register_session "taskgroup"

create_fake_session "overlap-tg" "taskgroup" "$TEST_BRANCH" "$$"

# Reset overlap cache between test scenarios (audit C7)
_SESSION_OVERLAP_CHECKED=false
rc=0
OUTPUT=$(check_session_overlap 2>&1) || rc=$?
assert_ok "$rc" "check_session_overlap returns 0 for taskgroup overlap"
assert_contains "$OUTPUT" "Advisory" "taskgroup overlap emits Advisory message"

rm -f "$SESSIONS_DIR/overlap-tg.yaml"

tap_section "L1b.8: check_session_overlap skips taskdef-query/taskdef-brief"

# Create an overlapping standard session
create_fake_session "overlap-promptt" "standard" "$TEST_BRANCH" "$$"

# Set current session type to taskdef-query
rm -f "$SESSIONS_DIR/${SID}.yaml"
reset_phase "taskdef-query"
register_session "taskdef-query"

# Reset overlap cache between test scenarios (audit C7)
_SESSION_OVERLAP_CHECKED=false
rc=0
check_session_overlap 2>/dev/null || rc=$?
assert_ok "$rc" "check_session_overlap skips taskdef-query sessions"

# Also test taskdef-brief
rm -f "$SESSIONS_DIR/${SID}.yaml"
_CACHED_SESSION_ID=""
echo "$SID" > "$SB/.claude/.session-id"
reset_phase "taskdef-brief"
register_session "taskdef-brief"

# Reset overlap cache between test scenarios (audit C7)
_SESSION_OVERLAP_CHECKED=false
rc=0
check_session_overlap 2>/dev/null || rc=$?
assert_ok "$rc" "check_session_overlap skips taskdef-brief sessions"

rm -f "$SESSIONS_DIR/overlap-promptt.yaml"

tap_section "L1b.9: REPO_OS_SKIP_OVERLAP_CHECK=1 bypasses check"

# Create a blocking overlap scenario
rm -f "$SESSIONS_DIR/${SID}.yaml"
reset_phase "standard"
register_session "standard"
create_fake_session "overlap-skip" "standard" "$TEST_BRANCH" "$$"

# Reset overlap cache between test scenarios (audit C7)
_SESSION_OVERLAP_CHECKED=false
rc=0
REPO_OS_SKIP_OVERLAP_CHECK=1 check_session_overlap 2>/dev/null || rc=$?
assert_ok "$rc" "REPO_OS_SKIP_OVERLAP_CHECK=1 bypasses overlap check"

rm -f "$SESSIONS_DIR/overlap-skip.yaml"

tap_section "L1b.10: check_session_overlap cleans dead-PID overlap opportunistically"

# Create fake overlap with dead PID on same branch
create_fake_session "overlap-dead" "standard" "$TEST_BRANCH" "99999999"
assert_file_exists "$SESSIONS_DIR/overlap-dead.yaml" "dead-PID overlap file exists before check"

# Reset overlap cache between test scenarios (audit C7)
_SESSION_OVERLAP_CHECKED=false
rc=0
check_session_overlap 2>/dev/null || rc=$?
assert_ok "$rc" "check_session_overlap returns 0 after cleaning dead-PID overlap"
assert_file_not_exists "$SESSIONS_DIR/overlap-dead.yaml" "check_session_overlap removes dead-PID overlap file"

tap_section "L1b.11: a reused PID does not keep an orphan alive (t-0089)"
# ps is refused inside the Bash sandbox these suites run in, so the start-time
# reader is stubbed: every pid "started" at START-<pid>. What is tested is the
# decision logic; the real ps call runs in the (unsandboxed) hooks.
_pid_start_time() { case "${1:-}" in ''|*[!0-9]*) return 0 ;; esac; printf 'START-%s' "$1"; }
# $$ is alive, but the record says it started at a different time: the pid now
# belongs to another process, so the record is an orphan.
create_fake_session "overlap-reused" "standard" "$TEST_BRANCH" "$$"
printf 'pid_start: Mon Jan  1 00:00:00 2001\n' >> "$SESSIONS_DIR/overlap-reused.yaml"
_SESSION_OVERLAP_CHECKED=false
rc=0
check_session_overlap 2>/dev/null || rc=$?
assert_ok "$rc" "t-0089: a live pid with a different start time does not block"
assert_file_not_exists "$SESSIONS_DIR/overlap-reused.yaml" "t-0089: ...and its record is cleaned up"
# The same pid with its real start time is a live session and still blocks.
create_fake_session "overlap-ours" "standard" "$TEST_BRANCH" "$$"
printf 'pid_start: %s\n' "$(_pid_start_time $$)" >> "$SESSIONS_DIR/overlap-ours.yaml"
_SESSION_OVERLAP_CHECKED=false
rc=0
check_session_overlap 2>/dev/null || rc=$?
assert_fail "$rc" "t-0089: a live pid with its recorded start time still blocks"
rm -f "$SESSIONS_DIR/overlap-ours.yaml"
# No pid_start (a record from before t-0089): plain kill -0, as before.
create_fake_session "overlap-legacy" "standard" "$TEST_BRANCH" "$$"
_SESSION_OVERLAP_CHECKED=false
rc=0
check_session_overlap 2>/dev/null || rc=$?
assert_fail "$rc" "t-0089: a record with no start time keeps the kill -0 behaviour"
rm -f "$SESSIONS_DIR/overlap-legacy.yaml"
# register_session records the start time; sweep reaps a reused-pid record.
rm -f "$SESSIONS_DIR/${SID}.yaml"
register_session "standard"
assert_contains "$(cat "$SESSIONS_DIR/${SID}.yaml")" "pid_start: " "t-0089: register_session records pid_start"
create_fake_session "sweep-reused" "standard" "other-branch" "$$"
printf 'pid_start: Mon Jan  1 00:00:00 2001\n' >> "$SESSIONS_DIR/sweep-reused.yaml"
sweep_stale_sessions >/dev/null 2>&1 || true
assert_file_not_exists "$SESSIONS_DIR/sweep-reused.yaml" "t-0089: sweep_stale_sessions reaps a reused-pid record"
assert_file_exists "$SESSIONS_DIR/${SID}.yaml" "t-0089: ...and keeps this live session's own record"
# A record registered where ps was refused gets its start time from the first
# overlap check that can read it.
grep -v '^pid_start:' "$SESSIONS_DIR/${SID}.yaml" > "$SESSIONS_DIR/${SID}.tmp" && mv "$SESSIONS_DIR/${SID}.tmp" "$SESSIONS_DIR/${SID}.yaml"
_SESSION_OVERLAP_CHECKED=false
check_session_overlap >/dev/null 2>&1 || true
assert_contains "$(cat "$SESSIONS_DIR/${SID}.yaml")" "pid_start: START-" "t-0089: the overlap check fills in this session's missing start time"
_SESSION_OVERLAP_CHECKED=false
check_session_overlap >/dev/null 2>&1 || true
assert_eq "$(grep -c '^pid_start:' "$SESSIONS_DIR/${SID}.yaml")" "1" "t-0089: ...once, by appending (a second check adds nothing)"
# Where ps cannot be read, register_session writes no pid_start line at all.
_pid_start_time() { return 0; }
rm -f "$SESSIONS_DIR/${SID}.yaml"
register_session "standard"
assert_eq "$(grep -c '^pid_start:' "$SESSIONS_DIR/${SID}.yaml")" "0" "t-0089: no start time readable: register_session writes no pid_start line"
# Epoch start times allow a few seconds' drift (Linux lstart moves after NTP).
_pid_start_time() { printf '1000000'; }
_pid_still_ours "$$" "1000006"; assert_ok "$?" "t-0089: a start time within the slack is the same process"
rc=0; _pid_still_ours "$$" "1000500" || rc=$?
assert_fail "$rc" "t-0089: a start time far off is another process (pid reused)"
# When the start time cannot be read now, the live pid keeps the record.
_pid_start_time() { return 0; }
create_fake_session "overlap-unreadable" "standard" "$TEST_BRANCH" "$$"
printf 'pid_start: Mon Jan  1 00:00:00 2001\n' >> "$SESSIONS_DIR/overlap-unreadable.yaml"
_SESSION_OVERLAP_CHECKED=false
rc=0
check_session_overlap 2>/dev/null || rc=$?
assert_fail "$rc" "t-0089: a start time that cannot be read now keeps kill -0's answer (no eviction)"
rm -f "$SESSIONS_DIR/overlap-unreadable.yaml"

# ============================================================
# Summary
# ============================================================
finish_tests
