#!/usr/bin/env bash
# Pre-commit gate verification — blocking enforcement.
# Runs automatically before git commit via .claude/settings.json hook.
# Exit non-zero to block the commit.
#
# Gates enforced:
#   Phase — assert_phase commit (blocking, primary check when phase-state active)
#   A4  Safety — secret scanning (always, blocking)
#   A3  Quality — design token enforcement (progressive; advisory when no tooling, blocking with ESLint)
#   A3.3 Build verification — tsc --noEmit --incremental (skips if no tsconfig.json; SKIP_BUILD_CHECK=1)
#   A3.4 Functional verification — build/pack/test scripts from package.json
#            (headless/auto: blocking; interactive: advisory; skips when no package.json;
#             SKIP_FUNC_CHECK=1 (interactive only); REPO_OS_RECOVER=1 (headless); per-command timeout: REPO_OS_FUNC_CHECK_TIMEOUT, default 120s)
#   State verification — plan-approved, cohesion-reviewed, diff-review-complete, qa-verified,
#                        pragmatist-signed (always blocking)
#   A5  Cohesion — cohesion-reviewed + diff-review-complete both APPROVED required (blocking);
#                  session-type-aware: only enforced for session types with a review phase;
#                  GATE_RESULT: BLOCKED in either file blocks commit
#   State verification also blocks on GATE_RESULT: BLOCKED in qa-verified, with no
#   session-type skip (qa is required on every non-experiment branch). That half was
#   missing until 2026-10-25: a commit could carry its own QA verdict saying it
#   should not have. See t-0004's amendment.
#   A2  Process — scope check >100 lines (blocking with large-scope override)
#   A6  Task Group — contract staging (blocking)
#   A6.3 Integration points — artifact existence check from contract integration_points (blocking)
#   A6 claim — outside a task group, a Gates-A trailer saying A6-pass is refused (t-0078)
#   Scope — staged files vs task-contract scope_files; a queue run with no contract blocks (t-0078)
#   High-risk — pattern detection + sign-off enforcement (blocking)
#   A1  Decision trigger parser (blocking — enforced by .a1-triggers-enforced sentinel)
#
# Overrides:
#   REPO_OS_RECOVER=1    — skip all state-dependent checks (emergency recovery)
#   SKIP_CONTRACT_CHECK=1 — skip A6 contract checks (existence, staging, A6.3 integration points)
#   SKIP_BUILD_CHECK=1    — skip A3.3 TypeScript type-check
#   SKIP_FUNC_CHECK=1     — skip A3.4 functional verification (interactive only — ignored in headless/auto; Decision t-0044 Amendment 1)
#   REPO_OS_FUNC_CHECK_TIMEOUT — per-command timeout in seconds for A3.4 (default: 120)
#
# Branch profiles:
#   experiment/*  — A4 only (all state checks skipped)
#   hotfix/*      — A2 scope relaxed, A5 cohesion skipped
#   editor-live   — per-loop: A4 only; close: full gates minus plan-approved

set -euo pipefail
# NOTE: errtrace (-E) is enabled conditionally, next to _gate_abort() below —
# it is only safe where $BASHPID exists to distinguish subshells. Do not add
# -E here.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/_analytics-helper.sh"
source "$SCRIPT_DIR/_phase-helper.sh"
source "$SCRIPT_DIR/_secret-pattern.sh"
source "$SCRIPT_DIR/_commit-message-helper.sh"
source "$SCRIPT_DIR/_mechanism-helper.sh"
START_MS=$(now_ms)

# --- jq presence guard (fail-closed) ---
# jq is required for parsing hook payloads. Without it, security gates (A4,
# A1, high-risk) cannot inspect the commit command, so we block rather than
# silently skipping checks. Install jq: https://jqlang.github.io/jq/download/
if ! command -v jq &>/dev/null; then
  echo "GATE-FINAL: jq is required for pre-commit gate checks but was not found." >&2
  echo "  Install jq (https://jqlang.github.io/jq/download/) and retry. (no override)" >&2
  exit 2
fi

REPO_ROOT="$(get_repo_root)"
STATE_DIR="$(get_session_state_dir)"
DECISIONS_DIR="$REPO_ROOT/docs/ai/decisions"

# --- Fail-closed abort guard (blocking) ---
# Every gate below records failure in $FAILED and defers to the single `exit 2`
# at the end of this file. Under `set -euo pipefail`, any unhandled non-zero
# command aborts the script *before* that exit with status 1 — and the Claude
# Code hook protocol blocks on exit 2 ONLY, treating any other non-zero as a
# non-blocking error that lets the tool call proceed. A crash therefore became
# a silent, total bypass of every gate in this file.
#
# This trap converts that class of failure from fail-open to fail-closed: an
# unexpected abort now blocks the commit and says where it happened. It is a
# backstop, not a licence to leave real aborts unfixed — each one should be
# diagnosed and repaired at its source.
#
# errtrace (-E) widens the trap to shell functions, so an abort inside a
# sourced helper fails closed instead of exiting 1. It is enabled BELOW, and
# only when $BASHPID exists, for the reason that follows.
#
# errtrace also propagates into SUBSHELLS and COMMAND SUBSTITUTIONS, and
# there the trap is actively wrong. Gates deliberately capture failing exit
# codes, e.g.
#     A33_OUTPUT=$(cd "$REPO_ROOT" && npx tsc --noEmit) || A33_EXIT=$?
# The `||` protects the outer assignment from errexit, but the inner command's
# failure fires ERR *inside the substitution's subshell*. An unguarded trap
# exits that subshell with 2, so the gate reads the wrong status (a tsc/npm
# failure of 1 arrives as 2), prints a spurious "gate defect" message, and
# logs a false gate_script_abort. A plain type error or schema violation would
# tell the operator the gate itself is broken.
#
# So: fail closed in the main shell (top level AND functions, which share
# $BASHPID), and stay out of the way in subshells, where a non-zero status is
# the caller's to handle. errexit still terminates the subshell with its
# original status, which is exactly what the `||` capture expects.
# Whether $LINENO in the ERR trap can be trusted. Set true only where errtrace
# is actually enabled (see the block below). Without -E the trap still fires at
# this script's top level, but $LINENO then reports the ENCLOSING CONSTRUCT
# rather than the failing command — so the old message asserted a line the trap
# could not determine. The child repo n-co-studio/web-editor was sent to line
# 803 for a write that failed at 591, and an isolated reproduction of the same
# trap reported line 23 for a failure at line 18. Declared before _gate_abort
# so the trap can never read it unset under `set -u`.
_GATE_ERRTRACE=false

_gate_abort() {
  local rc=$?
  local line="${1:-unknown}"
  if [ "${BASHPID:-$$}" != "$$" ]; then
    return "$rc"
  fi
  local where
  if [ "$_GATE_ERRTRACE" = true ]; then
    where="at line ${line}"
  else
    # Naming the construct line here would send the reader to the wrong place,
    # which is worse than admitting the line is unknown.
    where="at an undetermined line (errtrace unavailable on bash ${BASH_VERSINFO[0]:-3}.x, so the trap cannot identify the failing command)"
  fi
  echo "GATE-FINAL: pre-commit gate aborted unexpectedly ${where} (exit ${rc}) — failing closed rather than letting the commit through. NEXT: this is a gate defect; re-run with 'bash -x .claude/hooks/pre-commit-gates.sh' to locate it, and verify with 'bash .claude/tools/gate-conformance.sh'. (no override)" >&2
  if [ "$_GATE_ERRTRACE" = true ]; then
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "gate_script_abort" "line:${line} rc:${rc}" 2>/dev/null || true
  else
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "gate_script_abort" "line:unreliable rc:${rc}" 2>/dev/null || true
  fi
  exit 2
}
trap '_gate_abort "$LINENO"' ERR

# Enable errtrace ONLY where the subshell guard above can actually work.
# $BASHPID is a bash 4.0+ feature; macOS ships bash 3.2.57, where it is unset
# and `$$` reports the parent's PID even inside a subshell — leaving no way to
# tell a command substitution from the main shell. Enabling -E there would
# hijack every deliberately-captured failure (a tsc/npm exit of 1 arriving as
# 2, plus a false "gate defect" message).
#
# Without -E the trap still covers this script's top level, which is where the
# fail-open this decision exists to fix actually occurred. Aborts inside
# sourced helper functions remain exit-1 on bash 3.2 — a known, narrower gap,
# recorded in Decision t-0049 rather than papered over.
if [ -n "${BASHPID:-}" ]; then
  set -E
  # Only now can the trap's $LINENO be trusted to name the failing command.
  _GATE_ERRTRACE=true
fi

FAILED=0
BLOCKED_REASONS=""
WARN_REASONS=""

# Helper: append to block/warn reason lists
block() { BLOCKED_REASONS="${BLOCKED_REASONS:+$BLOCKED_REASONS }$1"; FAILED=1; }
warn()  { WARN_REASONS="${WARN_REASONS:+$WARN_REASONS }$1"; }

# --- Gates-A outcomes (Decision t-0086) ---
# What each A check did for this commit: pass (ran and passed), n/a (does not
# apply here), skip (would apply but did not run), advisory (ran without
# blocking power, or failed where it only advises). _finish saves them for the
# commit-msg hook, which writes the Gates-A trailer — the agent no longer does.
GA_A1=n/a GA_A2=n/a GA_A3=n/a GA_A4=pass GA_A5=n/a GA_A6=n/a
# A3 has three parts; advisory outranks pass, and pass needs one part to run.
_ga_a3() {
  case "$1" in
    advisory) GA_A3=advisory ;;
    pass) [ "$GA_A3" = advisory ] || GA_A3=pass ;;
  esac
}
_write_gates_a_record() {
  local tree
  tree=$(git write-tree 2>/dev/null) || return 0
  mkdir -p "$REPO_ROOT/.claude/.state" 2>/dev/null || true
  printf 'tree: %s\nline: A1-%s A2-%s A3-%s A4-%s A5-%s A6-%s\n' "$tree" \
    "$GA_A1" "$GA_A2" "$GA_A3" "$GA_A4" "$GA_A5" "$GA_A6" \
    > "$REPO_ROOT/.claude/.state/gates-a-result" 2>/dev/null || true
}

# --- Read hook payload (PreToolUse JSON on stdin) ---
INPUT=$(cat)

# --- Harness session_id plumbing (must precede first get_session_id call) ---
export _REPO_OS_STDIN_SID
_REPO_OS_STDIN_SID="$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null || true)"

COMMIT_CMD=$(echo "$INPUT" | jq -r '.tool_input.command // empty' 2>/dev/null || true)


# --- Self-filter: skip the full gate chain for non-commit commands ---
# The matcher is now "Bash" (fires on every Bash call); guard against running
# A1-A6 + secret scan on unrelated commands like 'ls' or 'echo'.
# The literal 'git commit' anywhere still counts, so 'git commit' in a -m
# message stays an accepted false positive. Until Decision t-0087 that was the
# ONLY test, so `git -C <path> commit` skipped every gate in this file;
# git_invokes also recognises git's global options, cd/&&/;/env prefixes and a
# path to git. With the helper missing, any text naming git and commit runs the
# gates (fail closed).
_PCG_IS_COMMIT=false
case "$COMMIT_CMD" in
  *"git commit"*) _PCG_IS_COMMIT=true ;;
esac
if [ "$_PCG_IS_COMMIT" = false ]; then
  if [ -f "$SCRIPT_DIR/_git-command-helper.sh" ]; then
    # shellcheck source=_git-command-helper.sh
    source "$SCRIPT_DIR/_git-command-helper.sh"
    if git_invokes commit "$COMMIT_CMD"; then _PCG_IS_COMMIT=true; fi
  else
    case "$COMMIT_CMD" in *git*commit*) _PCG_IS_COMMIT=true ;; esac
  fi
fi
if [ "$_PCG_IS_COMMIT" = false ]; then
  exit 0
fi

# Text the trailer gates search: the command string, plus a -F file when one is
# readable. Strictly a superset of COMMIT_CMD, so no invocation that works today
# can regress. Computed AFTER the self-filter above — there is no reason to
# resolve a message for the many Bash calls that are not commits at all.
# See _commit-message-helper.sh and decision t-0053.
COMMIT_TEXT=$(resolve_commit_text "$COMMIT_CMD")

# --- REPO_OS_RECOVER override (env var or file-based signal) ---
RECOVER_SIGNAL_FILE="$REPO_ROOT/.claude/.state/.recover-signal"
# Set when the file-based signal was present. Consumed in _finish() on success.
RECOVER_SIGNAL_ARMED=false
if [ "${REPO_OS_RECOVER:-0}" = "1" ]; then
  log_override "pre-commit-gates" "REPO_OS_RECOVER"
  echo "REPO_OS_RECOVER=1 — skipping all state-dependent checks" >&2
  if [ "${CLAUDE_HEADLESS:-0}" = "1" ]; then
    _RECOVER_ESC_DIR="$(get_escalations_dir)"
    mkdir -p "$_RECOVER_ESC_DIR" 2>/dev/null || true
    printf 'type: governance-block\ngate: A3.4\nreason: REPO_OS_RECOVER_used_in_headless\nmessage: REPO_OS_RECOVER=1 bypass in headless mode -- A3.4 checks were skipped\ntimestamp: %s\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      > "$_RECOVER_ESC_DIR/recover-bypass-$(date -u +%Y%m%d-%H%M%S).yaml" 2>/dev/null || true
  fi
  SKIP_STATE=true
elif [ -f "$RECOVER_SIGNAL_FILE" ]; then
  log_override "pre-commit-gates" "recover-signal-file"
  # NOT deleted here. The signal only suppresses state-dependent gates, so A1
  # and others can still block afterwards — and deleting on sight spent the
  # operator's one-shot token on a commit that never happened, with nothing
  # saying so. It is consumed in _finish(), on a genuine success only. See
  # decision t-0053.
  RECOVER_SIGNAL_ARMED=true
  echo "Recovery signal armed — state-dependent checks skipped (consumed only if this commit proceeds)" >&2
  SKIP_STATE=true
else
  SKIP_STATE=false
fi

# --- Success exit (consumes the recovery signal) ---
#
# There is no single exit 0 in this script: the experiment branch and the
# editor-live loop each have their own, plus the end of the gate chain. Every
# one of them means "this commit is going ahead", and that is the only moment
# the operator's one-shot token has actually done its job.
#
# Block exits do NOT call this, so a commit stopped by a gate the signal does
# not cover leaves the token armed for the retry. Nor does _gate_abort: a
# crash in the gate script is a defect, not a verdict, and burning the token on
# it would cost the operator their bypass for a reason unrelated to what they
# were recovering from.
_finish() {
  local reason="$1"
  if [ "$RECOVER_SIGNAL_ARMED" = true ]; then
    rm -f "$RECOVER_SIGNAL_FILE" 2>/dev/null || true
    echo "Recovery signal consumed — the commit proceeded." >&2
  fi
  _write_gates_a_record
  log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "allow" "$START_MS" "$reason"
  exit 0
}

# --- Block exit (leaves the recovery signal armed) ---
_blocked() {
  if [ "$RECOVER_SIGNAL_ARMED" = true ]; then
    echo "Recovery signal left armed — it covers state-dependent checks only, and this commit was stopped by: ${BLOCKED_REASONS:-a later gate}. Fix that, then retry; the signal is still in place." >&2
  fi
  log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "$BLOCKED_REASONS"
  echo "Commit blocked by pre-commit gate check." >&2
  exit 2
}

# --- Branch detection ---
CURRENT_BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")
IS_EXPERIMENT=false
IS_HOTFIX=false
[[ "$CURRENT_BRANCH" == experiment/* ]] && IS_EXPERIMENT=true
[[ "$CURRENT_BRANCH" == hotfix/* ]]     && IS_HOTFIX=true

# Experiment branches skip all state checks (Decision 0006)
if [ "$IS_EXPERIMENT" = true ]; then
  SKIP_STATE=true
fi
if [ "$SKIP_STATE" = true ]; then
  GA_A2=skip GA_A3=skip GA_A5=skip GA_A6=skip
fi

# --- Staged files (used by multiple checks) ---
# `R` is included (known-issue R30). Without it a RENAMED file was invisible to
# every check that reads this list, A1 among them: renumbering a decision from
# t-0055 to t-0058 staged as `R098`, and the gate saw no decision file in the
# change set at all, so it never asked for the `Decisions:` trailer it would have
# demanded for the same content arriving as an addition.
#
# Measured before changing it, because the risk was that a rename yields TWO
# paths and this list would gain one that no longer exists on disk: with
# `--name-only`, `ACM` emits 0 lines for a staged rename and `ACMR` emits exactly
# 1 — the destination, which exists. No phantom entries, so the checks that read
# file contents from this list are unaffected.
#
# `D` stays out: a deleted path has no content to scan and A1 triggers on added
# lines, so including it would only feed non-existent paths to the readers.
STAGED_FILES=$(git diff --cached --name-only --diff-filter=ACMR 2>/dev/null || true)

# --- Cached staged diff for content scanning (lazy-loaded, shared by A4 + high-risk + A1) ---
_CACHED_STAGED_DIFF=""
_CACHED_STAGED_DIFF_LOADED=false

_get_staged_diff() {
  if [ "$_CACHED_STAGED_DIFF_LOADED" = false ]; then
    _CACHED_STAGED_DIFF=$(git diff --cached -U0 2>/dev/null || true)
    _CACHED_STAGED_DIFF_LOADED=true
  fi
  printf '%s\n' "$_CACHED_STAGED_DIFF"
}

# ============================================================
# A4: Safety — Secret Scanning (always runs, blocking)
# Scans added lines in staged diff (not working-tree files) to catch
# only what's being committed. Pre-existing secrets are not flagged.
# ============================================================
if [ -n "$STAGED_FILES" ]; then
  # Scan added lines only (^+ prefix) from staged diff — catches what's being
  # committed, not pre-existing content. Uses _get_staged_diff lazy cache.
  A4_ADDED_LINES=$(_get_staged_diff | awk '
    /^\+\+\+ / { file=substr($0,5); next }
    /^\+/ && !/^\+\+\+/ && file !~ /_secret-pattern\.sh$/ { print file ": " substr($0,2) }
  ')
  A4_MATCHES=$(echo "$A4_ADDED_LINES" | grep -iE "$_REPO_OS_SECRET_PATTERN" 2>/dev/null || true)
  if [ -n "$A4_MATCHES" ]; then
    A4_FIRST_FILE=$(echo "$A4_MATCHES" | head -1 | sed 's/^b\///' | sed 's/: .*//')
    echo "GATE-RECOVERABLE: A4 — possible secret in staged diff: $A4_FIRST_FILE. NEXT: Remove the secret from staged files before committing." >&2
    block "A4_secret_detected"
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "A4_secret_detected" "" "$A4_FIRST_FILE"
  fi
fi

# --- Exit early for experiment branches (A4 only) ---
if [ "$IS_EXPERIMENT" = true ]; then
  if [ "$FAILED" -ne 0 ]; then
    _blocked
  fi
  GA_A1=skip
  _finish "experiment_branch"
fi

# --- Editor-live session type detection (uses shared is_session_closing predicate) ---
# Per-loop commits (not closing): A4 only, skip state checks.
# Close commits (closing): full gates minus plan-approved.
# is_session_closing() (from _phase-helper.sh) provides the same predicate used
# by session-close-check.sh, ensuring consistent pause vs close classification.
IS_EDITOR_LIVE_LOOP=false
IS_EDITOR_LIVE_CLOSE=false
if [ "$SKIP_STATE" = false ]; then
  _EL_STYPE=$(get_session_type)
  if [ "$_EL_STYPE" = "editor-live" ]; then
    if is_session_closing 2>/dev/null; then
      IS_EDITOR_LIVE_CLOSE=true
    else
      # Not closing (or phase-state absent — safe default: A4 only)
      IS_EDITOR_LIVE_LOOP=true
    fi
  fi
fi

# Exit early for editor-live per-loop commits (A4 only — same as experiment)
if [ "$IS_EDITOR_LIVE_LOOP" = true ]; then
  if [ "$FAILED" -ne 0 ]; then
    _blocked
  fi
  GA_A1=skip GA_A2=skip GA_A3=skip GA_A5=skip GA_A6=skip
  _finish "editor_live_loop"
fi

# --- Governance-close session types (Decision t-0069) ---
# spec-*, advisory-* and audit have no commit phase, but their prompts commit at
# close. They commit from the phases get_close_commit_phases names, on their own
# evidence in place of qa-verified (_close_commit_evidence below). Empty for
# every other type, which keeps the gates below unchanged for them.
CLOSE_STYPE=""
CLOSE_COMMIT_PHASES=""
if [ "$SKIP_STATE" = false ]; then
  CLOSE_STYPE=$(get_session_type)
  # Only with a live phase: get_session_type falls back to .claude/.session-type
  # when phase-state is missing or stale, and this path must not open on that.
  if [ -n "$(get_phase)" ]; then
    CLOSE_COMMIT_PHASES=$(get_close_commit_phases "$CLOSE_STYPE")
  fi
fi

# spec_version of a governance evidence file: quotes and trailing whitespace
# stripped; null, ~, missing and empty all read as "" (Decision 0041).
_gov_spec_version() {
  awk -F': *' '
    /^spec_version:[[:space:]]*/ {
      v=$2
      gsub(/^["'\'']|["'\'']$/, "", v)
      gsub(/[[:space:]]+$/, "", v)
      if (v == "null" || v == "~") v=""
      print v
      exit
    }
  ' "$1"
}

# manifest.json `active`, "" when null or the manifest is missing.
_manifest_active_version() {
  local m="$REPO_ROOT/docs/spec/compiled/manifest.json"
  [ -f "$m" ] || return 0
  jq -r '.active // ""' "$m" 2>/dev/null || true
}

# The advisory review's findings file (t-0082): docs/spec/review-findings/<v>.yaml,
# one level deep and .yaml only. Prompt A writes it, and so does a spec session,
# which reviews its draft before compile (t-0083).
_close_commit_review_findings() {
  case "$1" in
    docs/spec/review-findings/*/*) return 1 ;;
    docs/spec/review-findings/?*.yaml) return 0 ;;
  esac
  return 1
}

# Paths a governance-close session may commit: what its prompt writes and
# nothing else. The evidence below is a file the agent writes itself, so this
# scope is what keeps it from carrying product code past QA (t-0069).
_close_commit_allowed() {
  case "$1" in
    docs/ai/logs/sessions/*)
      case "${1#docs/ai/logs/sessions/}" in
        */*) ;;                       # `*` crosses `/` in case: no nested paths
        session-*.md) return 0 ;;
      esac ;;
    docs/ai/governance/criteria-verdicts/*)
      # state-writer.sh writes this whenever a verdict carries criteria (t-0048)
      case "${1#docs/ai/governance/criteria-verdicts/}" in
        */*) ;;
        *.yaml) return 0 ;;
      esac ;;
  esac
  case "$CLOSE_STYPE" in
    spec-fresh|spec-update)
      # product-graph.yaml: the close sequence refreshes an existing graph in
      # every session type (workflow.md step 1); the KG gate still checks it.
      # The session reviews its own draft before compile (t-0083), so it writes
      # advisory-reviewed too, and the draft it compiled from.
      case "$1" in
        docs/spec/compiled/*|docs/spec/drafts/*|docs/ai/governance/spec-compiled|docs/ai/governance/advisory-reviewed|docs/ai/knowledge-graph/product-graph.yaml) return 0 ;;
      esac
      _close_commit_review_findings "$1" && return 0 ;;
    advisory-init|advisory-reinit)
      case "$1" in
        docs/ai/governance/advisory-reviewed|docs/ai/knowledge-graph/coverage.yaml|docs/ai/knowledge-graph/product-graph.yaml) return 0 ;;
      esac
      _close_commit_review_findings "$1" && return 0 ;;
    audit)
      # Prompt C's deferral exception — the only write an audit session makes.
      case "$1" in docs/ai/logs/known-issues.md|.claude/.deferrals-pending) return 0 ;; esac ;;
  esac
  return 1
}

# The one deletion a governance-close commit may carry: a spec session's
# compile removes the draft it compiled, which may have been committed before
# (t-0083). Nothing else a close session writes is ever deleted.
_close_commit_deletable() {
  case "$CLOSE_STYPE" in
    spec-fresh|spec-update)
      case "$1" in docs/spec/drafts/?*) return 0 ;; esac ;;
  esac
  return 1
}

# A file inside a compiled spec version. Compile adds a new version and updates
# manifest.json; nothing modifies a version once written (t-0083 amendment).
_close_commit_compiled() {
  case "$1" in
    docs/spec/compiled/manifest.json) return 1 ;;
    docs/spec/compiled/?*) return 0 ;;
  esac
  return 1
}

# Append every out-of-scope change in one `git diff` listing to the caller's
# `bad`. Own list, not STAGED_FILES: --diff-filter=ACMR hides deletions, and
# rename detection hides a rename's source. Only additions and modifications
# pass (never a modification inside a compiled spec version), and a spec
# session's draft deletions. A listing that fails counts as out of scope
# (fail-closed).
#
# The listing is --raw, so each change carries its new file mode (t-0089): a
# findings file must be a plain 100644 file, not a symlink or an executable.
_close_commit_scan() {  # <label> [git diff args...]
  local label="$1" tmp meta st p nm ver
  shift
  tmp=$(mktemp "${TMPDIR:-/tmp}/close-scope-XXXXXX") || { bad="${bad:+$bad, }($label: cannot list)"; return 0; }
  if ! git diff "$@" --no-renames --raw -z > "$tmp" 2>/dev/null; then
    bad="${bad:+$bad, }($label: git diff failed)"
  else
    # Each record: ":<old mode> <new mode> <old sha> <new sha> <status>" NUL <path> NUL
    while IFS= read -r -d '' meta && IFS= read -r -d '' p; do
      st="${meta##* }"
      nm="${meta#* }"; nm="${nm%% *}"
      if _close_commit_review_findings "$p" && { [ "$st" = A ] || [ "$st" = M ]; } && [ "$nm" != 100644 ]; then
        bad="${bad:+$bad, }$label $st $p (a findings file must be a plain non-executable file, mode $nm, t-0089)"
        continue
      fi
      case "$st" in
        A)
          # A new file inside a version that already exists changes that
          # version just as an edit would (t-0089). A new version is compile's.
          if _close_commit_compiled "$p"; then
            ver="${p#docs/spec/compiled/}"; ver="${ver%%/*}"
            if [ "$ver" != "${p#docs/spec/compiled/}" ] && git cat-file -e "HEAD:docs/spec/compiled/$ver" 2>/dev/null; then
              bad="${bad:+$bad, }$label $st $p (compiled version $ver already exists; versions never change, t-0083/t-0089)"
              continue
            fi
          fi
          _close_commit_allowed "$p" && continue ;;
        M)
          if _close_commit_compiled "$p"; then
            bad="${bad:+$bad, }$label $st $p (compiled versions never change, t-0083)"
            continue
          fi
          _close_commit_allowed "$p" && continue ;;
        D) _close_commit_deletable "$p" && continue ;;
      esac
      bad="${bad:+$bad, }$label $st $p"
    done < "$tmp"
  fi
  rm -f "$tmp"
}

# What a governance-close type commits on in place of qa-verified: changes
# within _close_commit_allowed, plus (spec, advisory) its governance evidence.
_close_commit_evidence() {
  local ev f v active bad=""
  # This hook runs before the whole Bash call, so staging chained into it
  # (`git add x && git commit`) happens after the scans below. With the scope
  # as the only control, such a call is refused outright. Message text naming
  # one of these verbs is refused too; commit with -F <file>.
  if printf '%s' "$COMMIT_CMD" | grep -qE 'git([[:space:]]+-[^[:space:]]+([[:space:]]+[^-[:space:]][^[:space:]]*)?)*[[:space:]]+(add|stage|rm|mv|apply|checkout|restore|reset|update-index|stash|merge|cherry-pick|revert|pull|switch|read-tree)([[:space:]]|$)'; then
    echo "GATE-RECOVERABLE: a $CLOSE_STYPE commit must not change the index in the same call (Decision t-0069) — this hook checks the index before the call runs. NEXT: Stage in a separate call, then commit alone (git commit -F <file>)." >&2
    block "close_commit_chained_staging"
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "close_commit_chained_staging"
  fi
  _close_commit_scan staged --cached
  # Unstaged tracked changes too: `commit -a` or a pathspec commits them even
  # though they were never in the index this hook reads.
  _close_commit_scan unstaged
  if [ -n "$bad" ]; then
    echo "GATE-RECOVERABLE: a $CLOSE_STYPE session commits only what its prompt writes (Decision t-0069) — also changed: $bad. NEXT: Unstage those; stash unstaged tracked changes (commit -a or a pathspec would carry them). Other changes need a build session." >&2
    block "close_commit_scope"
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "close_commit_scope"
  fi
  case "$CLOSE_STYPE" in
    spec-fresh|spec-update)         ev="spec-compiled" ;;
    advisory-init|advisory-reinit)  ev="advisory-reviewed" ;;
    *) return 0 ;;                  # audit: the scope above is the whole check
  esac
  f="$REPO_ROOT/docs/ai/governance/$ev"
  if [ ! -f "$f" ] || ! grep -q '^status:[[:space:]]*complete' "$f"; then
    echo "GATE-RECOVERABLE: a $CLOSE_STYPE session commits on docs/ai/governance/$ev (Decision t-0069) — it is missing or not 'status: complete'. NEXT: Write the governance evidence file the prompt describes, then commit." >&2
    block "close_commit_evidence_missing"
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "close_commit_evidence_missing" "$ev"
    return 0
  fi
  v=$(_gov_spec_version "$f")
  active=$(_manifest_active_version)
  if [ "$v" != "$active" ]; then
    echo "GATE-RECOVERABLE: docs/ai/governance/$ev records spec_version '${v:-null}' but manifest.json active is '${active:-null}' (Decision t-0069). NEXT: Rewrite $ev with the active version, then commit." >&2
    block "close_commit_evidence_stale"
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "close_commit_evidence_stale" "$ev"
  fi
}

# ============================================================
# Phase Gate: assert_phase commit (blocking — skipped by REPO_OS_RECOVER)
# Primary check: session must have reached commit phase.
# Falls back to individual state files if phase-state absent/stale.
# ============================================================
if [ "$SKIP_STATE" = false ]; then
  # Decision 0042: prefer the cached phase verdict when fresh; falls through to
  # the canonical assert_phase / get_phase reads on cache miss.
  CURRENT_PHASE=""
  if read_phase_gates 2>/dev/null; then
    CURRENT_PHASE="$GATES_CURRENT_PHASE"
  fi
  [ -z "$CURRENT_PHASE" ] && CURRENT_PHASE=$(get_phase)
  if [ -n "$CURRENT_PHASE" ]; then
    # Phase-state active — use phase model as primary check
    if [ -n "$CLOSE_COMMIT_PHASES" ]; then
      case " $CLOSE_COMMIT_PHASES " in
        *" $CURRENT_PHASE "*) ;;
        *)
          echo "GATE-RECOVERABLE: Session in '$CURRENT_PHASE' phase — a $CLOSE_STYPE session commits from: $CLOSE_COMMIT_PHASES (Decision t-0069). NEXT: Finish the session's work and advance to one of those phases." >&2
          block "phase_gate_not_close_commit"
          log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "phase_gate_not_close_commit" "phase:$CURRENT_PHASE"
          ;;
      esac
    elif ! assert_phase "commit"; then
      echo "GATE-RECOVERABLE: Session in '$CURRENT_PHASE' phase — must reach 'commit' phase. NEXT: Complete QA verification (qa-verifier agent) to advance to commit phase." >&2
      block "phase_gate_not_commit"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "phase_gate_not_commit" "phase:$CURRENT_PHASE"
    fi
  else
    # Phase-state absent — fail-closed on non-exempt session types.
    # Sessions that lack phase-state either never called init_phase (governance
    # bypass) or are exempt types that don't use the phase model.
    _FC_STYPE=$(get_session_type)
    _FC_EXEMPT=false
    case "$_FC_STYPE" in
      ephemeral|taskdef-query|taskdef-brief|audit|queue-triage) _FC_EXEMPT=true ;;
      prototype-*|advisory-*) _FC_EXEMPT=true ;;
      "")
        # Cannot determine session type — fail-closed unless experiment branch
        # (experiment branches already exit early, but belt-and-suspenders)
        if [[ "$CURRENT_BRANCH" == experiment/* ]]; then
          _FC_EXEMPT=true
        fi
        ;;
    esac
    if [ "$_FC_EXEMPT" = false ]; then
      echo "GATE-FINAL: Phase state not initialized — session must call init_phase before committing. Session type: ${_FC_STYPE:-unknown}. (no override)" >&2
      block "phase_state_missing"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "phase_state_missing" "stype:${_FC_STYPE:-unknown}"
    fi
  fi
fi

# ============================================================
# State File Verification (always blocking — defense-in-depth)
# Individual state files are checked regardless of phase gate status.
# Defense-in-depth: even if phase gate passes, missing state files block.
# Session-binding (adversarial C1/C4/H4): state files must contain a
# session_id that matches the current .session-id — rejects forged/stale files.
# ============================================================

# --- Headless mode detection (adversarial 4.2) ---
IS_HEADLESS=false
[ "${CLAUDE_HEADLESS:-0}" = "1" ] && IS_HEADLESS=true

# --- No-review-backstop detection (A3.4 — Decision 0044) ---
# Tracks whether a human can catch missed build/test failures at op-review.
# True when: (1) running headless (no human in loop at all), OR
# (2) phase mode is 'auto' (operator has delegated review to automation).
IS_NO_REVIEW_BACKSTOP=false
[ "$IS_HEADLESS" = true ] && IS_NO_REVIEW_BACKSTOP=true
if [ "$IS_NO_REVIEW_BACKSTOP" = false ] && [ -f "$STATE_DIR/phase-state" ]; then
  _A34_MODE=$(grep '^mode: ' "$STATE_DIR/phase-state" 2>/dev/null | sed 's/^mode: *//' | tr -d '[:space:]' | head -1 || echo "")
  [ "$_A34_MODE" = "auto" ] && IS_NO_REVIEW_BACKSTOP=true
fi
_A34_APPLICABLE=false

# --- Session-id validation helper (adversarial C1/C4/H4) ---
# Returns 0 if state file contains matching session_id, 1 otherwise.
_validate_state_session_id() {
  local state_file="$1"
  [ -f "$state_file" ] || return 1
  local file_sid
  file_sid=$(grep '^session_id:' "$state_file" 2>/dev/null | sed 's/^session_id: *//' | tr -d '[:space:]' | head -1)
  local current_sid
  current_sid="$(peek_session_id "$REPO_ROOT")"
  # No current session → skip validation (pre-session context)
  [ -z "$current_sid" ] && return 0
  # State file missing session_id but session exists → forged/stale (reject)
  [ -z "$file_sid" ] && return 1
  [ "$file_sid" = "$current_sid" ]
}

# --- A verdict counts only for the approval it followed (Decision t-0075) ---
# state-writer stamps each verdict with approval_ref: the first 16 hex of the
# plan-approved digest at capture (`none` without one). Returns 1, saying why, when
# the stamp names a different approval: a previous work unit's verdict that init
# could not delete (the sandbox refuses the agent's delete) must not count. A
# verdict without the stamp predates t-0075 and is accepted with an advisory.
# Callers use it for APPROVED verdicts only — a block binds whatever it followed.
_PCG_APPROVAL_REF_NOTED=""
_verdict_follows_approval() {  # state_file
  local f="$1" name ref cur
  name=$(basename "$f")
  ref=$(sed -n 's/^approval_ref: *//p' "$f" 2>/dev/null | head -1 | tr -d '[:space:]')
  if [ -z "$ref" ]; then
    case " $_PCG_APPROVAL_REF_NOTED " in *" $name "*) ;; *)
      echo "Advisory: $name has no approval_ref (written before t-0075) — accepted; re-run that agent to bind it to this approval." >&2
      _PCG_APPROVAL_REF_NOTED="$_PCG_APPROVAL_REF_NOTED $name" ;;
    esac
    return 0
  fi
  cur="none"
  if [ -f "$STATE_DIR/plan-approved" ]; then
    cur=$(portable_hash < "$STATE_DIR/plan-approved" 2>/dev/null | cut -c1-16) || true
    [ -n "$cur" ] || cur="unreadable"
  fi
  [ "$ref" = "$cur" ] && [ "$cur" != "unreadable" ] && return 0
  echo "GATE-RECOVERABLE: $name was written before the current plan approval (approval_ref $ref, current $cur) — it does not count for this work unit. NEXT: Re-dispatch that agent from its phase. (override: REPO_OS_RECOVER=1)" >&2
  return 1
}

# Number of items in the contract's top-level `verification:` list that the Critic
# must score (0 when the contract or the list is absent). `[deferred]` items are
# left out, as the Critic leaves them out of its count (critic.md, N/A). Items may
# sit at any indent; the list ends at the next top-level key. CRLF-tolerant.
_contract_verification_count() {
  [ -f "$1" ] || { echo 0; return; }
  awk '{ sub(/\r$/, "") }
       /^verification:[ \t]*\[/  {          # inline list: verification: [a, b]
         s = $0; sub(/^verification:[ \t]*\[/, "", s); sub(/\][ \t]*$/, "", s)
         k = split(s, it, ",")
         for (i = 1; i <= k; i++) if (it[i] ~ /[^ \t]/ && it[i] !~ /\[deferred\]/) n++
         next }
       /^verification:/          { v = 1; next }
       v && /^[^ \t#-]/          { v = 0 }
       v && /^[ \t]*- / && !/\[deferred\]/ { n++ }
       END { print n + 0 }' "$1"
}

# GATE_RESULT value (first word) recorded in a state file; empty if none.
_state_gate_result() {
  grep '^GATE_RESULT: ' "$1" 2>/dev/null | sed 's/^GATE_RESULT: *//' | awk '{print $1}' | head -1 || true
}

# --- Plan content hash validation (compensating control for session-ID mismatch) ---
# Compares plan-approved.question_hash against session-resume.yaml plan_hash verdict
# to verify the approval matches the current plan (content-addressed confirmation).
# Returns 0 (valid) when:
#   - Both hashes present and match (content-addressed validation), OR
#   - Resume marker absent / no plan_hash entry (backward-compat: presence-check fallback)
# Returns 1 (invalid) when:
#   - Both hashes present but mismatch (plan changed or stale file)
#
# Backward-compatibility fallback: Sessions started before this change won't have a
# plan_hash in the resume marker. In that case, fall back to presence-check (return 0
# if question_hash is non-empty). This fallback can be removed once all active sessions
# have the resume marker with plan_hash support.
_validate_plan_content_hash() {
  local state_file="$1"
  [ -f "$state_file" ] || return 1

  # Read question_hash from plan-approved
  local file_hash
  file_hash=$(grep '^question_hash:' "$state_file" 2>/dev/null | sed 's/^question_hash: *//' | tr -d '[:space:]' | head -1)
  # Hash must be non-empty to serve as compensating control
  [ -n "$file_hash" ] || return 1

  # Read plan_hash from session-resume.yaml agent_verdicts section
  local state_dir
  state_dir="$(get_session_state_dir)"
  local resume_file="$state_dir/session-resume.yaml"
  local resume_hash=""

  if [ -f "$resume_file" ]; then
    resume_hash=$(grep '^ *plan_hash:' "$resume_file" 2>/dev/null | sed 's/^ *plan_hash: *//' | tr -d '[:space:]' | head -1)
  fi

  # If resume marker absent or no plan_hash entry: backward-compat presence-check
  if [ -z "$resume_hash" ]; then
    return 0
  fi

  # Both present: content-addressed comparison
  if [ "$file_hash" = "$resume_hash" ]; then
    return 0
  else
    return 1
  fi
}

if [ "$SKIP_STATE" = false ]; then
  # plan-approved: required on all non-experiment branches
  # Provenance (Decision 0038): file may be written by plan-approval.sh
  # (legacy AskUserQuestion path) or by drift_check from a valid handoff bundle.
  # Both write the same schema with a matching session_id; the existing
  # _validate_state_session_id check covers both provenances uniformly.
  # Override: REPO_OS_SKIP_PLAN_GATE=1 (parity with bash-guard plan gate)
  # editor-live: skip (never has plan gate — no approval phase)
  if [ "$IS_EDITOR_LIVE_CLOSE" = true ]; then
    : # editor-live never has plan-approved — skip silently
  elif [ -n "$CLOSE_COMMIT_PHASES" ] && ! has_plan_gate "$CLOSE_STYPE"; then
    : # advisory-*/audit: no approval phase, so nothing could write plan-approved (t-0069)
  elif [ "${REPO_OS_SKIP_PLAN_GATE:-0}" = "1" ]; then
    log_override "pre-commit-gates" "REPO_OS_SKIP_PLAN_GATE"
  elif [ ! -f "$STATE_DIR/plan-approved" ]; then
    # R13 diagnostic: distinguish "hook didn't fire" from "approval not given"
    _CURRENT_PHASE=$(get_phase)
    if [ "$_CURRENT_PHASE" = "build" ] || [ "$_CURRENT_PHASE" = "plan" ] || [ "$_CURRENT_PHASE" = "approval" ]; then
      echo "GATE-RECOVERABLE: Phase is '$_CURRENT_PHASE' but plan-approved state file is missing — plan-approval.sh hook may not have fired after AskUserQuestion (see known-issues.md R13). NEXT: Re-ask the plan approval question. If the hook still does not fire, stop and ask the operator to recover it from a terminal (recover signal or REPO_OS_SKIP_PLAN_GATE=1) — not for the agent to do (Decision t-0073)." >&2
    elif [ "$IS_HEADLESS" = true ]; then
      echo "GATE-RECOVERABLE: plan-approved state file missing. NEXT: Write escalation file to .claude/.automation/escalations/ with type 'governance-block'. (override: REPO_OS_SKIP_PLAN_GATE=1)" >&2
    else
      echo "GATE-RECOVERABLE: plan-approved state file missing. NEXT: Use AskUserQuestion to present plan for operator approval (triggers plan-approval hook). (override: REPO_OS_SKIP_PLAN_GATE=1)" >&2
    fi
    block "state_plan_missing"
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "state_plan_missing"
  elif ! _validate_state_session_id "$STATE_DIR/plan-approved"; then
    # Session-ID mismatch — compare plan-approved.question_hash against resume marker plan_hash.
    # Content-addressed validation: if both hashes match, the approval is for the current plan.
    if _validate_plan_content_hash "$STATE_DIR/plan-approved"; then
      echo "Advisory: plan-approved session_id mismatch but plan content hash validated — approval matches current plan, downgrading to warning." >&2
      warn "hash_validated_sid_mismatch"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "warn" "$START_MS" "hash_validated_sid_mismatch"
    else
      # Hash mismatch: plan-approved question_hash does not match resume marker plan_hash.
      # This means the plan changed after approval, or the plan-approved file is from a different session.
      echo "GATE-RECOVERABLE: plan-approved question_hash does not match session resume marker — plan may have changed or file is stale. NEXT: Re-approve plan in this session. (override: REPO_OS_SKIP_PLAN_GATE=1)" >&2
      block "hash_mismatch_sid_mismatch"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "hash_mismatch_sid_mismatch"
    fi
  fi

  # The task contract is what the operator approved (Decision t-0072). plan-approval.sh
  # records contract_sha when it records an approval; the contract on disk must still
  # hash to it, or the scope and criteria the gates check against are not the ones
  # approved. No field (bundle, queue-draft, older approvals) skips the check.
  if [ -f "$STATE_DIR/plan-approved" ]; then
    _PCG_APPROVED_CONTRACT=$(sed -n 's/^contract_sha: *//p' "$STATE_DIR/plan-approved" 2>/dev/null | head -1 | tr -d '[:space:]')
    if [ -n "$_PCG_APPROVED_CONTRACT" ]; then
      _PCG_CONTRACT_NOW=absent
      if [ -f "$REPO_ROOT/.claude/local/task-contract.yaml" ]; then
        # Same digest as plan-approval.sh.
        # An unreadable contract must block (exit 2), not abort the gate (exit 1 fails open).
        _PCG_CONTRACT_NOW=$(portable_hash < "$REPO_ROOT/.claude/local/task-contract.yaml" 2>/dev/null | cut -c1-16) || _PCG_CONTRACT_NOW=unreadable
        [ -n "$_PCG_CONTRACT_NOW" ] || _PCG_CONTRACT_NOW=unreadable
      fi
      # `unreadable` on either side never counts as a match.
      if { [ "$_PCG_CONTRACT_NOW" != "$_PCG_APPROVED_CONTRACT" ] || [ "$_PCG_CONTRACT_NOW" = unreadable ]; } \
         && [ "$IS_HEADLESS" = true ] && [ -n "${REPO_OS_AUTOMATION_ENTRY:-}" ]; then
        # Decision t-0086: in a queue run the runner wrote the contract from the brief.
        echo "GATE-RECOVERABLE: the task contract is not the one the runner wrote from this queue run's brief (approved $_PCG_APPROVED_CONTRACT, now $_PCG_CONTRACT_NOW). Only the operator changes a queue run's file list. NEXT: Stop and end the session — the entry goes to review, where the operator edits the brief and approves again. (override: REPO_OS_RECOVER=1)" >&2
        _PCG_CC_ESC="$(get_escalations_dir)"
        mkdir -p "$_PCG_CC_ESC" 2>/dev/null || true
        printf 'escalation:\n  id: "esc-contract-%s"\n  queue_entry_id: "%s"\n  type: "governance-block"\n  severity: "blocking"\n  phase_at_exit: "commit"\n  tag_at_exit: "agent"\n  message: "task contract changed after the runner wrote it from the brief"\n  created_at: "%s"\n  resolved: false\n  resolution: ""\n' \
          "$(date -u +%Y%m%d-%H%M%S)" "$REPO_OS_AUTOMATION_ENTRY" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
          > "$_PCG_CC_ESC/esc-contract-$(date -u +%Y%m%d-%H%M%S).yaml" 2>/dev/null || true
        block "contract_changed_since_approval"
        log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "contract_changed_since_approval" "$_PCG_APPROVED_CONTRACT:$_PCG_CONTRACT_NOW"
      elif [ "$_PCG_CONTRACT_NOW" != "$_PCG_APPROVED_CONTRACT" ] || [ "$_PCG_CONTRACT_NOW" = unreadable ]; then
        echo "GATE-RECOVERABLE: the task contract changed since the operator approved the plan (approved $_PCG_APPROVED_CONTRACT, now $_PCG_CONTRACT_NOW). NEXT: Show the operator the amended contract (scope_files and verification) in a plan question and get it re-approved — that re-binds it. The approval resets the phase, so Critic and QA must be earned again. (override: REPO_OS_RECOVER=1)" >&2
        block "contract_changed_since_approval"
        log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "contract_changed_since_approval" "$_PCG_APPROVED_CONTRACT:$_PCG_CONTRACT_NOW"
      fi
    fi
  fi

  # A3.3: Build Verification — TypeScript type-check
  # Placed before A5 (cohesion gate) so build errors surface before review state checks.
  # Skips silently when tsconfig.json is absent (non-TypeScript projects).
  # Override: SKIP_BUILD_CHECK=1
  if [ -n "$STAGED_FILES" ]; then
    if [ "${SKIP_BUILD_CHECK:-0}" = "1" ]; then
      log_override "pre-commit-gates" "SKIP_BUILD_CHECK"
    elif [ -f "$REPO_ROOT/tsconfig.json" ]; then
      A33_OUTPUT=""
      A33_EXIT=0
      A33_OUTPUT=$(cd "$REPO_ROOT" && npx tsc --noEmit --incremental 2>&1) || A33_EXIT=$?
      if [ "$A33_EXIT" -ne 0 ]; then
        echo "GATE-RECOVERABLE: A3.3 build verification failed — TypeScript type errors detected. NEXT: Fix type errors shown below. (override: SKIP_BUILD_CHECK=1)" >&2
        printf '%s\n' "$A33_OUTPUT" >&2
        block "A3.3_type_error"
        log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "A3.3_type_error"
      else
        _ga_a3 pass
        log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "allow" "$START_MS" "A3.3_pass"
      fi
    else
      # Make the skip VISIBLE. A gate that is documented as blocking but
      # silently no-ops is indistinguishable from a gate that ran and passed —
      # in the output and in telemetry. That ambiguity is how a dead gate stays
      # dead unnoticed. Not a warning: absence of tsconfig.json is a correct,
      # expected state for a non-TypeScript repo (the template itself).
      echo "A3.3 SKIPPED: no tsconfig.json at repo root — TypeScript build verification is inactive in this repo." >&2
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "allow" "$START_MS" "A3.3_skipped_no_tsconfig"
    fi
  fi

  # A3.4: Functional Verification Gate (blocking in headless/auto — advisory otherwise)
  # Replaces the human op-review checkpoint that is skipped in auto/solo mode (Decision 0017).
  # Reads package.json to infer build/pack/test commands; skips silently when no package.json.
  # Override: SKIP_FUNC_CHECK=1 (interactive only — ignored in headless/auto; Decision t-0044 Amendment 1)
  # Per-command timeout: REPO_OS_FUNC_CHECK_TIMEOUT (default 120s)
  if [ -n "$STAGED_FILES" ]; then
    _A34_SKIP_EFFECTIVE=false
    if [ "${SKIP_FUNC_CHECK:-0}" = "1" ]; then
      if [ "$IS_NO_REVIEW_BACKSTOP" = false ]; then
        log_override "pre-commit-gates" "SKIP_FUNC_CHECK"
        _A34_SKIP_EFFECTIVE=true
      else
        log_override "pre-commit-gates" "SKIP_FUNC_CHECK_IGNORED_HEADLESS"
        _A34_ESC_DIR_SKIP="$(get_escalations_dir)"
        mkdir -p "$_A34_ESC_DIR_SKIP" 2>/dev/null || true
        printf 'type: governance-block\ngate: A3.4\nreason: SKIP_FUNC_CHECK_ignored_in_headless\nmessage: SKIP_FUNC_CHECK=1 was set but is not honored in headless/auto mode (Decision t-0044 Amendment 1) -- A3.4 checks will run\ntimestamp: %s\n' \
          "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
          > "$_A34_ESC_DIR_SKIP/a34-skip-ignored-$(date -u +%Y%m%d-%H%M%S).yaml" 2>/dev/null || true
      fi
    fi
    if [ "$_A34_SKIP_EFFECTIVE" = false ] && [ ! -f "$REPO_ROOT/package.json" ]; then
      # Make the skip VISIBLE — see the A3.3 note above. A3.4 is documented as
      # blocking in headless/auto; with no package.json it does nothing, and
      # silence made that identical to having run and passed.
      echo "A3.4 SKIPPED: no package.json at repo root — functional verification is inactive in this repo." >&2
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "allow" "$START_MS" "A3.4_skipped_no_package_json"
    fi
    if [ "$_A34_SKIP_EFFECTIVE" = false ] && [ -f "$REPO_ROOT/package.json" ]; then
      _A34_TIMEOUT="${REPO_OS_FUNC_CHECK_TIMEOUT:-120}"
      _A34_CMDS=()
      # Infer applicable scripts from package.json
      _A34_HAS_BUILD=$(jq -r '.scripts.build // empty' "$REPO_ROOT/package.json" 2>/dev/null || echo "")
      _A34_HAS_BUILD_PACK=$(jq -r '.scripts["build:pack"] // empty' "$REPO_ROOT/package.json" 2>/dev/null || echo "")
      _A34_HAS_TEST=$(jq -r '.scripts.test // empty' "$REPO_ROOT/package.json" 2>/dev/null || echo "")
      _A34_HAS_VERIFY=$(jq -r '.scripts.verify // empty' "$REPO_ROOT/package.json" 2>/dev/null || echo "")
      _A34_PKG_NAME=$(jq -r '.name // empty' "$REPO_ROOT/package.json" 2>/dev/null || echo "")
      [ -n "$_A34_HAS_BUILD" ] && _A34_CMDS+=("build")
      [ -n "$_A34_HAS_BUILD_PACK" ] && _A34_CMDS+=("build:pack")
      [ -n "$_A34_HAS_TEST" ] && _A34_CMDS+=("test")
      [ -n "$_A34_HAS_VERIFY" ] && _A34_CMDS+=("verify")
      if [ ${#_A34_CMDS[@]} -gt 0 ] || [ -n "$_A34_PKG_NAME" ]; then
        _A34_APPLICABLE=true
      fi
      if [ "$_A34_APPLICABLE" = true ]; then
        # npm presence guard (analogous to jq guard at top of file)
        if ! command -v npm &>/dev/null; then
          if [ "$IS_NO_REVIEW_BACKSTOP" = true ]; then
            echo "GATE-RECOVERABLE: A3.4 functional verification requires npm but npm was not found. NEXT: Install npm or set REPO_OS_RECOVER=1 to bypass in headless/auto mode." >&2
            block "A3.4_npm_missing"
            log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "A3.4_npm_missing"
          else
            echo "Advisory: A3.4 functional verification — npm not found; skipping script execution (human review backstop active)." >&2
            warn "A3.4_npm_missing_advisory"
          fi
        else
        _A34_FAIL=false
        _A34_FAIL_DETAIL=""
        # `${arr[@]+"${arr[@]}"}`, not `"${arr[@]}"`. On bash 3.2 — which this
        # repo targets and macOS ships — expanding an EMPTY array under `set -u`
        # is an unbound-variable error, and that exits the hook with status 1.
        # Only exit 2 blocks a tool call, so this fail-OPEN silently disabled the
        # entire pre-commit gate chain for any repo whose package.json has a
        # `name` but none of build/build:pack/test/verify: the condition above
        # admits that case on _A34_PKG_NAME alone, with zero commands collected.
        # It also masked the unguarded functional-verified write below, dying
        # before execution ever reached it. Found 2026-10-15 by a conformance
        # case that had to add a package.json to reach this code at all.
        for _A34_CMD in ${_A34_CMDS[@]+"${_A34_CMDS[@]}"}; do
          _A34_OUT=""
          _A34_RC=0
          _A34_OUT=$(cd "$REPO_ROOT" && timeout "$_A34_TIMEOUT" npm run "$_A34_CMD" 2>&1) || _A34_RC=$?
          if [ "$_A34_RC" -ne 0 ]; then
            _A34_FAIL=true
            _A34_FAIL_DETAIL="${_A34_FAIL_DETAIL}[npm run ${_A34_CMD} exit=${_A34_RC}]\n${_A34_OUT}\n"
          fi
        done
        # npm pack --dry-run structural sanity check (when package has a name and no script failures yet)
        if [ -n "$_A34_PKG_NAME" ] && [ "$_A34_FAIL" = false ]; then
          _A34_PACK_OUT=""
          _A34_PACK_RC=0
          _A34_PACK_OUT=$(cd "$REPO_ROOT" && timeout "$_A34_TIMEOUT" npm pack --dry-run 2>&1) || _A34_PACK_RC=$?
          if [ "$_A34_PACK_RC" -ne 0 ]; then
            _A34_FAIL=true
            _A34_FAIL_DETAIL="${_A34_FAIL_DETAIL}[npm pack --dry-run exit=${_A34_PACK_RC}]\n${_A34_PACK_OUT}\n"
          fi
        fi
        if [ "$_A34_FAIL" = false ]; then
          # Write functional-verified state file on pass
          _A34_CURRENT_SID="$(peek_session_id "$REPO_ROOT")"
          # Guarded exactly like the high-risk-detected write below: this was the
          # only one of the three $STATE_DIR writes with neither guard, and an
          # absent state dir therefore turned a reportable "no session" condition
          # into an unoverridable GATE-FINAL abort of the whole chain. Found in
          # the child repo n-co-studio/web-editor on 2026-10-15, where it blocked
          # a docs commit across three sessions.
          #
          # This does NOT paper over an uninitialized session: the phase-state
          # check above independently fails closed on a missing phase-state FILE,
          # and no gate anywhere tests $STATE_DIR as a directory
          # (`grep -n '\-d "\$STATE_DIR"' .claude/hooks/*.sh` returns nothing),
          # so creating the dir cannot make an uninitialized session look valid.
          #
          # `|| true` is the part that prevents the abort. The `2>/dev/null` does
          # NOT suppress the open-failure message — redirections are applied left
          # to right, so the shell reports it before stderr is redirected — and is
          # kept only for consistency with the two sibling writes. mkdir -p is
          # what actually keeps the normal path quiet.
          mkdir -p "$STATE_DIR" 2>/dev/null || true
          _ga_a3 pass
          printf 'timestamp: %s\nsession_id: %s\nresult: PASSED\n' \
            "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$_A34_CURRENT_SID" \
            > "$STATE_DIR/functional-verified" 2>/dev/null || true
          refresh_manifest_entry "functional-verified" 2>/dev/null || true
        else
          # Blocking in headless/auto; advisory otherwise
          if [ "$IS_NO_REVIEW_BACKSTOP" = true ]; then
            echo "GATE-RECOVERABLE: A3.4 functional verification failed — build/pack/test scripts did not pass. NEXT: Fix failures below, or set REPO_OS_RECOVER=1 to bypass in headless/auto mode." >&2
            printf '%b' "$_A34_FAIL_DETAIL" >&2
            _A34_ESC_DIR="$(get_escalations_dir)"
            if [ -d "$_A34_ESC_DIR" ]; then
              printf 'type: gate-failure\ngate: A3.4\nreason: functional_verification_failed\ntimestamp: %s\n' \
                "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
                > "$_A34_ESC_DIR/a34-func-fail-$(date -u +%Y%m%d-%H%M%S).yaml"
            fi
            block "A3.4_func_verification_failed"
            log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "A3.4_func_verification_failed"
          else
            echo "Advisory: A3.4 functional verification — build/pack/test scripts failed (human review backstop active; not blocking in interactive mode). Fix before merging to main." >&2
            printf '%b' "$_A34_FAIL_DETAIL" >&2
            _ga_a3 advisory
            warn "A3.4_func_verification_advisory"
            log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "warn" "$START_MS" "A3.4_func_verification_advisory"
          fi
        fi  # end: _A34_FAIL check
        fi  # end: npm present (else branch of npm guard)
      fi  # end: _A34_APPLICABLE
    fi  # end: package.json present
  fi  # end: STAGED_FILES

  # A5: Cohesion + Diff-Review Gate (blocking)
  # Session-type-aware: only enforce for session types whose phase sequence includes 'review'.
  # hotfix/* is always exempt (IS_HOTFIX). Other session types without review phase also exempt.
  # REPO_OS_RECOVER=1 bypasses all A5 checks via SKIP_STATE=true (already handled above).
  _A5_SKIP="$IS_HOTFIX"
  if [ "$_A5_SKIP" = false ]; then
    _A5_STYPE=$(get_session_type)
    _A5_PHASES=$(get_phases_for_type "$_A5_STYPE" 2>/dev/null || echo "")
    case " $_A5_PHASES " in
      *" review "*) ;; # has review phase — A5 applies
      *) _A5_SKIP=true ;; # no review phase — skip A5 silently
    esac
  fi
  if [ "$_A5_SKIP" = false ]; then GA_A5=pass; fi

  # cohesion-reviewed: required when A5 applies
  if [ "$_A5_SKIP" = false ] && [ ! -f "$STATE_DIR/cohesion-reviewed" ]; then
    echo "GATE-RECOVERABLE: A5 cohesion review not passed — cohesion-reviewed state file missing. NEXT: Dispatch Critic agent in cohesion mode (after Builder completes, before QA). (override: REPO_OS_RECOVER=1)" >&2
    block "state_cohesion_missing"
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "state_cohesion_missing"
  elif [ "$_A5_SKIP" = false ] && [ -f "$STATE_DIR/cohesion-reviewed" ] && ! _validate_state_session_id "$STATE_DIR/cohesion-reviewed"; then
    echo "GATE-RECOVERABLE: A5 — cohesion-reviewed state file has stale session_id. NEXT: Re-run Critic cohesion review in this session. (override: REPO_OS_RECOVER=1)" >&2
    block "state_cohesion_stale_session"
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "state_cohesion_stale_session"
  elif [ "$_A5_SKIP" = false ] && [ "$(_state_gate_result "$STATE_DIR/cohesion-reviewed")" != "BLOCKED" ] && \
       ! _verdict_follows_approval "$STATE_DIR/cohesion-reviewed"; then
    block "state_cohesion_stale_approval"
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "state_cohesion_stale_approval"
  elif [ "$_A5_SKIP" = false ] && [ -f "$STATE_DIR/cohesion-reviewed" ] && \
       _validate_state_session_id "$STATE_DIR/cohesion-reviewed"; then
    # Dispatch evidence check: reject verdict files lacking dispatch_phase field.
    _PCG_COHESION_DISPATCH_PHASE=$(grep '^dispatch_phase:' "$STATE_DIR/cohesion-reviewed" 2>/dev/null | sed 's/^dispatch_phase: *//' | head -1 || true)
    if [ -z "$_PCG_COHESION_DISPATCH_PHASE" ]; then
      echo "GATE-RECOVERABLE: A5 cohesion-reviewed lacks dispatch_phase — not produced by a real agent dispatch. NEXT: Re-dispatch Critic in cohesion mode. (override: REPO_OS_RECOVER=1)" >&2
      block "A5_cohesion_no_dispatch_evidence"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "A5_cohesion_no_dispatch_evidence"
    fi
    # A5 hardening: only an APPROVED cohesion verdict passes (t-0075 — this used to
    # block on exactly BLOCKED, so NEEDS_WORK, the Critic's own word, let a commit through).
    _PCG_COHESION_RESULT=$(grep '^GATE_RESULT: ' "$STATE_DIR/cohesion-reviewed" 2>/dev/null | sed 's/^GATE_RESULT: *//' | awk '{print $1}' | head -1 || true)
    if [ "$_PCG_COHESION_RESULT" != "APPROVED" ]; then
      echo "GATE-RECOVERABLE: A5 cohesion review not approved — cohesion-reviewed records GATE_RESULT: ${_PCG_COHESION_RESULT:-none}. NEXT: Resolve the Critic's findings and re-run Critic in cohesion mode. (override: REPO_OS_RECOVER=1)" >&2
      block "A5_cohesion_blocked"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "A5_cohesion_blocked"
    fi
    # A5 extension: completeness check — block if COMPLETENESS_GATE: NEEDS_WORK
    # Backward compat: absent COMPLETENESS_GATE field falls through silently.
    _PCG_COMPLETENESS_GATE=$(grep '^COMPLETENESS_GATE: ' "$STATE_DIR/cohesion-reviewed" 2>/dev/null | sed 's/^COMPLETENESS_GATE: *//' | head -1 || true)
    if [ "$_PCG_COMPLETENESS_GATE" = "NEEDS_WORK" ]; then
      _PCG_COMPLETENESS_SCORE=$(grep '^COMPLETENESS: ' "$STATE_DIR/cohesion-reviewed" 2>/dev/null | sed 's/^COMPLETENESS: *//' | head -1 || true)
      echo "GATE-RECOVERABLE: A5 completeness check failed — ${_PCG_COMPLETENESS_SCORE:-N/M criteria not met}. NEXT: Loop back to Builder to address incomplete criteria, then re-run Critic and QA. (override: REPO_OS_RECOVER=1)" >&2
      block "A5_completeness_needs_work"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "A5_completeness_needs_work" "${_PCG_COMPLETENESS_SCORE:-unknown}"
    fi
    # t-0071: a completeness verdict counts only if it scored the contract. With
    # N verification items the score must read k/M with M >= N — a Critic
    # dispatched without the contract scores 0/0 and reports APPROVED.
    _PCG_CONTRACT_CRITERIA=$(_contract_verification_count "$REPO_ROOT/.claude/local/task-contract.yaml")
    if [ "$_PCG_CONTRACT_CRITERIA" -gt 0 ] && [ "$_PCG_COMPLETENESS_GATE" != "NEEDS_WORK" ]; then
      _PCG_COMPLETENESS_SCORE=$(grep '^COMPLETENESS: ' "$STATE_DIR/cohesion-reviewed" 2>/dev/null | sed 's/^COMPLETENESS: *//' | head -1 || true)
      _PCG_SCORED_OF=$(printf '%s' "$_PCG_COMPLETENESS_SCORE" | sed -n 's#^[0-9][0-9]*/\([0-9][0-9]*\).*#\1#p')
      if [ -z "$_PCG_SCORED_OF" ] || [ "$_PCG_SCORED_OF" -lt "$_PCG_CONTRACT_CRITERIA" ] \
         || [ -z "$_PCG_COMPLETENESS_GATE" ]; then
        echo "GATE-RECOVERABLE: A5 completeness not scored against the contract — Critic reported '${_PCG_COMPLETENESS_SCORE:-no score}', the contract lists $_PCG_CONTRACT_CRITERIA verification item(s). NEXT: Re-dispatch the Critic with .claude/local/task-contract.yaml and have it score every item. (override: REPO_OS_RECOVER=1)" >&2
        block "A5_completeness_unscored"
        log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "A5_completeness_unscored" "${_PCG_COMPLETENESS_SCORE:-none}/$_PCG_CONTRACT_CRITERIA"
      fi
    fi
  fi

  # diff-review-complete: required alongside cohesion-reviewed when A5 applies
  # New in Brief 3 — enforced for session types with a review phase (same as cohesion).
  if [ "$_A5_SKIP" = false ] && [ ! -f "$STATE_DIR/diff-review-complete" ]; then
    echo "GATE-RECOVERABLE: A5 diff-review not passed — diff-review-complete state file missing. NEXT: Dispatch Critic in diff-review mode (after cohesion review, before QA). (override: REPO_OS_RECOVER=1)" >&2
    block "state_diff_review_missing"
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "state_diff_review_missing"
  elif [ "$_A5_SKIP" = false ] && [ -f "$STATE_DIR/diff-review-complete" ] && ! _validate_state_session_id "$STATE_DIR/diff-review-complete"; then
    echo "GATE-RECOVERABLE: A5 — diff-review-complete state file has stale session_id. NEXT: Re-run Critic in diff-review mode in this session. (override: REPO_OS_RECOVER=1)" >&2
    block "state_diff_review_stale_session"
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "state_diff_review_stale_session"
  elif [ "$_A5_SKIP" = false ] && [ "$(_state_gate_result "$STATE_DIR/diff-review-complete")" != "BLOCKED" ] && \
       ! _verdict_follows_approval "$STATE_DIR/diff-review-complete"; then
    block "state_diff_review_stale_approval"
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "state_diff_review_stale_approval"
  elif [ "$_A5_SKIP" = false ] && [ -f "$STATE_DIR/diff-review-complete" ] && \
       _validate_state_session_id "$STATE_DIR/diff-review-complete"; then
    # Dispatch evidence check: reject verdict files lacking dispatch_phase field.
    _PCG_DIFF_DISPATCH_PHASE=$(grep '^dispatch_phase:' "$STATE_DIR/diff-review-complete" 2>/dev/null | sed 's/^dispatch_phase: *//' | head -1 || true)
    if [ -z "$_PCG_DIFF_DISPATCH_PHASE" ]; then
      echo "GATE-RECOVERABLE: A5 diff-review-complete lacks dispatch_phase — not produced by a real agent dispatch. NEXT: Re-dispatch Critic in diff-review mode. (override: REPO_OS_RECOVER=1)" >&2
      block "A5_diff_no_dispatch_evidence"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "A5_diff_no_dispatch_evidence"
    fi
    _PCG_DIFF_REVIEW_RESULT=$(grep '^GATE_RESULT: ' "$STATE_DIR/diff-review-complete" 2>/dev/null | sed 's/^GATE_RESULT: *//' | awk '{print $1}' | head -1 || true)
    if [ "$_PCG_DIFF_REVIEW_RESULT" != "APPROVED" ]; then  # only APPROVED passes (t-0075)
      echo "GATE-RECOVERABLE: A5 diff-review not approved — diff-review-complete records GATE_RESULT: ${_PCG_DIFF_REVIEW_RESULT:-none}. NEXT: Resolve all critical diff-review findings and re-run Critic in diff-review mode. (override: REPO_OS_RECOVER=1)" >&2
      block "A5_diff_review_blocked"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "A5_diff_review_blocked"
    fi
  fi

  # qa-verified: required on all non-experiment branches, except that a
  # governance-close type commits on its own evidence instead (t-0069)
  if [ -n "$CLOSE_COMMIT_PHASES" ]; then
    _close_commit_evidence
  elif [ ! -f "$STATE_DIR/qa-verified" ]; then
    echo "GATE-RECOVERABLE: qa-verified state file missing. NEXT: Dispatch QA verification agent (after Critic cohesion review passes). (override: REPO_OS_RECOVER=1)" >&2
    block "state_qa_missing"
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "state_qa_missing"
  elif [ -f "$STATE_DIR/qa-verified" ] && ! _validate_state_session_id "$STATE_DIR/qa-verified"; then
    echo "GATE-RECOVERABLE: qa-verified state file has stale session_id. NEXT: Re-run QA verification in this session. (override: REPO_OS_RECOVER=1)" >&2
    block "state_qa_stale_session"
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "state_qa_stale_session"
  elif [ "$(_state_gate_result "$STATE_DIR/qa-verified")" != "BLOCKED" ] && \
       ! _verdict_follows_approval "$STATE_DIR/qa-verified"; then
    block "state_qa_stale_approval"
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "state_qa_stale_approval"
  elif [ -f "$STATE_DIR/qa-verified" ] && _validate_state_session_id "$STATE_DIR/qa-verified"; then
    # Dispatch evidence check: reject verdict files lacking dispatch_phase field.
    # Files written by state-writer.sh always contain this field (written since
    # this fix). Absence means the file was not produced via a real agent dispatch.
    _PCG_QA_DISPATCH_PHASE=$(grep '^dispatch_phase:' "$STATE_DIR/qa-verified" 2>/dev/null | sed 's/^dispatch_phase: *//' | head -1 || true)
    if [ -z "$_PCG_QA_DISPATCH_PHASE" ]; then
      echo "GATE-RECOVERABLE: qa-verified lacks dispatch_phase — not produced by a real agent dispatch. NEXT: Re-dispatch QA verification agent. (override: REPO_OS_RECOVER=1)" >&2
      block "state_qa_no_dispatch_evidence"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "state_qa_no_dispatch_evidence"
    fi
    # A BLOCKED QA verdict blocks the commit, the same way a BLOCKED cohesion
    # verdict does above.
    #
    # Until this was added the asymmetry was real and exploitable: the three
    # checks on this file (existence, session id, dispatch_phase) all pass on a
    # file whose terminal line reads `GATE_RESULT: BLOCKED`, so a commit could
    # land with its own QA verdict recording that it should not have. That was
    # hit live on 2026-10-24 — the verdict read BLOCKED for four unresolved
    # gate items and the gate would have allowed the commit.
    #
    # Not an authorised route: state-writer.sh documents BLOCKED as looping back
    # to build, qa-verifier.md defines it as a refusal, and no decision permits
    # committing over one. The omission simply never got written, which is why
    # `quality-gates.md` documented "BLOCKED is now blocking" for cohesion only.
    #
    # No _A5_SKIP equivalent: qa-verified is required on every non-experiment
    # branch (see the missing-file branch above), so there is no session type
    # that legitimately commits over a BLOCKED QA verdict.
    #
    # The grep matches the same shape as the A5 check — the sentinel's first
    # word, so a verdict carrying a trailing `reason="..."` is still read as
    # BLOCKED.
    _PCG_QA_RESULT=$(grep '^GATE_RESULT: ' "$STATE_DIR/qa-verified" 2>/dev/null | sed 's/^GATE_RESULT: *//' | awk '{print $1}' | head -1 || true)
    # Only APPROVED passes (t-0075): QA returned NEEDS_WORK (the Critic's word) in practice, which
    # an exact-BLOCKED test let through.
    if [ "$_PCG_QA_RESULT" != "APPROVED" ]; then
      echo "GATE-RECOVERABLE: qa-verified records GATE_RESULT: ${_PCG_QA_RESULT:-none} — QA did not approve. NEXT: Resolve them and re-dispatch the QA verification agent. (override: REPO_OS_RECOVER=1)" >&2
      block "state_qa_blocked"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "state_qa_blocked"
    fi
  fi

  # A3.4 functional-verified binding gate (defense-in-depth for headless/auto)
  # Only fires when A3.4 found applicable scripts AND no earlier gate has already blocked.
  # Catches the edge case where functional-verified was not written (e.g., state was reset
  # between the A3.4 check and the qa-verified check in a crash-recovery scenario).
  if [ "$IS_NO_REVIEW_BACKSTOP" = true ] && [ "$_A34_APPLICABLE" = true ] && \
     [ "$FAILED" -eq 0 ]; then
    if [ ! -f "$STATE_DIR/functional-verified" ]; then
      echo "GATE-RECOVERABLE: A3.4 functional-verified state file missing in headless/auto mode — check for earlier A3.4 failure. (override: REPO_OS_RECOVER=1)" >&2
      block "state_func_verified_missing"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "state_func_verified_missing"
    elif ! _validate_state_session_id "$STATE_DIR/functional-verified"; then
      echo "GATE-RECOVERABLE: functional-verified state file has stale session_id. NEXT: Re-run commit gate in this session (A3.4 re-runs automatically). (override: REPO_OS_RECOVER=1)" >&2
      block "state_func_verified_stale_session"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "state_func_verified_stale_session"
    fi
  fi

  # pragmatist-signed: required on session types with an approval phase (Decision 0025)
  # Phase-state-aware: only enforce when phase-state exists (session initialized).
  # Sessions from before this gate was deployed won't have phase-state, providing
  # backward compatibility without a sentinel file.
  #
  # Provenance (Decision 0038 + this session): pragmatist-signed may be written by
  # three legitimate paths, each stamping a distinct marker:
  #   Writer 1 — state-writer.sh (Pragmatist Plan-Gating dispatch):
  #              field: dispatch_phase:
  #   Writer 2 — bundle_to_pragmatist_signed (Decision 0038 drift-check path):
  #              field: source: handoff-bundle
  #   Writer 3 — write_alignment_check_pragmatist_signed (Orchestrator deterministic
  #              alignment-check, Decision 0038 §7):
  #              field: source: alignment-check
  #
  # After session_id validation, at least one recognised provenance marker must be
  # present. A file carrying none is rejected as hand-written / forged.
  # Note: the marker is a provenance signal, not a cryptographic boundary — any
  # process that can write the state file can write the marker. This raises the bar
  # from "trivially forgeable" to "deliberately forgeable", which is the actual goal
  # (Decision t-0004: mechanical enforcement deters, does not cryptographically prevent).
  #
  # Backward compatibility: the provenance check lives inside the same
  # `has_plan_gate && [ -f phase-state ]` guard as the existing checks. Sessions
  # that pre-date the phase-state sentinel (before this gate was deployed) will
  # never enter this block, so pre-existing pragmatist-signed files are unaffected.
  if [ "$IS_EDITOR_LIVE_CLOSE" = true ]; then
    : # editor-live never has pragmatist-signed — skip silently
  elif [ "${REPO_OS_SKIP_PRAGMATIST_GATE:-0}" = "1" ]; then
    log_override "pre-commit-gates" "REPO_OS_SKIP_PRAGMATIST_GATE"
  else
    _PCG_STYPE=$(get_session_type)
    # Spec types are plan-gated but never Pragmatist-reviewed (t-0069).
    if has_plan_gate "$_PCG_STYPE" && ! is_pragmatist_exempt "$_PCG_STYPE" && [ -f "$STATE_DIR/phase-state" ]; then
      if [ ! -f "$STATE_DIR/pragmatist-signed" ]; then
        echo "GATE-RECOVERABLE: pragmatist-signed state file missing. NEXT: Dispatch Pragmatist agent in plan-gating mode before presenting plan to operator (Decision 0025). (override: REPO_OS_SKIP_PRAGMATIST_GATE=1)" >&2
        block "state_pragmatist_missing"
        log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "state_pragmatist_missing"
      elif ! _validate_state_session_id "$STATE_DIR/pragmatist-signed"; then
        echo "GATE-RECOVERABLE: pragmatist-signed state file has stale session_id. NEXT: Re-dispatch Pragmatist in this session. (override: REPO_OS_SKIP_PRAGMATIST_GATE=1)" >&2
        block "state_pragmatist_stale_session"
        log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "state_pragmatist_stale_session"
      else
        # Verdict check: block if Pragmatist verdict was BLOCKED (FUNDAMENTAL-MISMATCH).
        # This enforces that a blocking pragmatist finding was resolved or overridden
        # before committing, regardless of which writer produced the file.
        _PCG_PRAG_RESULT=$(grep '^GATE_RESULT: ' "$STATE_DIR/pragmatist-signed" 2>/dev/null | sed 's/^GATE_RESULT: *//' | awk '{print $1}' | head -1 || true)
        if [ "$_PCG_PRAG_RESULT" = "BLOCKED" ]; then
          echo "GATE-RECOVERABLE: pragmatist-signed verdict is BLOCKED — Pragmatist found a FUNDAMENTAL-MISMATCH that was not resolved. NEXT: Revise the plan to address the finding, re-dispatch Pragmatist, or override (Decision 0025 auto-mode: log advisory and proceed requires REPO_OS_SKIP_PRAGMATIST_GATE=1 at commit). (override: REPO_OS_SKIP_PRAGMATIST_GATE=1)" >&2
          block "state_pragmatist_blocked"
          log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "state_pragmatist_blocked"
        fi
        # Provenance check: require at least one recognised writer marker.
        # dispatch_phase: — Writer 1 (state-writer.sh / Pragmatist Plan-Gating dispatch)
        # source: handoff-bundle — Writer 2 (bundle_to_pragmatist_signed, Decision 0038)
        # source: alignment-check — Writer 3 (write_alignment_check_pragmatist_signed)
        _PCG_PRAG_DISPATCH=$(grep '^dispatch_phase:' "$STATE_DIR/pragmatist-signed" 2>/dev/null | head -1 || true)
        _PCG_PRAG_SOURCE=$(grep '^source:' "$STATE_DIR/pragmatist-signed" 2>/dev/null | sed 's/^source: *//' | head -1 || true)
        if [ -z "$_PCG_PRAG_DISPATCH" ] && \
           [ "$_PCG_PRAG_SOURCE" != "handoff-bundle" ] && \
           [ "$_PCG_PRAG_SOURCE" != "alignment-check" ]; then
          echo "GATE-RECOVERABLE: pragmatist-signed lacks a recognised provenance marker — not produced by a legitimate writer. Expected one of: dispatch_phase: (Pragmatist dispatch), source: handoff-bundle (bundle path), or source: alignment-check (deterministic alignment-check). NEXT: Dispatch Pragmatist in plan-gating mode (Decision 0025) or use write_alignment_check_pragmatist_signed / bundle_to_pragmatist_signed as appropriate. (override: REPO_OS_SKIP_PRAGMATIST_GATE=1)" >&2
          block "state_pragmatist_no_provenance"
          log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "state_pragmatist_no_provenance"
        fi
      fi
    fi
  fi
fi

# ============================================================
# Gate 3: Inter-session governance (advisory, first-fire, version-aware)
# Moved from former branch-guard Edit/Write to commit-time.
# Checks that Prompt 0 (spec-compiled) and Prompt A (advisory-reviewed)
# governance files exist AND that their embedded spec_version matches
# manifest.json `active` (Decision 0041). Non-blocking.
#
# Predicate per file:
#   match  := file exists AND spec_version == manifest.json.active
#             (null == null is treated as match — template/pre-spec state)
# On full match (both files match): write governance-checked, suppress
#   for rest of session.
# On any mismatch or missing: warn + DELETE governance-checked so the
#   warning re-fires on subsequent commit-gate runs.
# ============================================================
if [ "$SKIP_STATE" = false ]; then
  GOVERNANCE_CHECKED_FILE="$STATE_DIR/governance-checked"

  if [ ! -f "$GOVERNANCE_CHECKED_FILE" ]; then
    GOV_DIR="$REPO_ROOT/docs/ai/governance"
    GOV_WARNINGS=""
    GOV_ANY_FAIL=false
    MISSING_FILES=""
    MISMATCH_FILES=""

    case "$CURRENT_BRANCH" in
      feature/*|fix/*|hotfix/*|release/*)
        # Read manifest active version (empty when null or manifest missing).
        ACTIVE_VERSION=$(_manifest_active_version)

        for _ev in spec-compiled advisory-reviewed; do
          _evfile="$GOV_DIR/$_ev"
          if [ "$_ev" = "spec-compiled" ]; then
            _prompt_name="Prompt 0"
          else
            _prompt_name="Prompt A"
          fi
          if [ ! -f "$_evfile" ]; then
            GOV_WARNINGS="${GOV_WARNINGS}Advisory: docs/ai/governance/$_ev not found — $_prompt_name may not have completed governance write.\n"
            MISSING_FILES="${MISSING_FILES:+$MISSING_FILES,}$_ev"
            GOV_ANY_FAIL=true
            continue
          fi
          # null/~/missing/empty all read as "" so empty == empty matches in
          # template-mode / pre-spec repos (shared with the t-0069 check).
          _ev_version=$(_gov_spec_version "$_evfile")
          if [ "$_ev_version" != "$ACTIVE_VERSION" ]; then
            GOV_WARNINGS="${GOV_WARNINGS}Advisory: $_prompt_name not re-run since spec v${_ev_version:-<none>} → v${ACTIVE_VERSION:-<none>} — re-run to refresh docs/ai/governance/$_ev.\n"
            MISMATCH_FILES="${MISMATCH_FILES:+$MISMATCH_FILES,}$_ev"
            GOV_ANY_FAIL=true
          fi
        done
        ;;
    esac

    if [ -n "$GOV_WARNINGS" ]; then
      printf '%b' "$GOV_WARNINGS" >&2
      _warn_detail=""
      [ -n "$MISSING_FILES" ] && _warn_detail="missing:$MISSING_FILES"
      [ -n "$MISMATCH_FILES" ] && _warn_detail="${_warn_detail:+$_warn_detail;}mismatch:$MISMATCH_FILES"
      warn "gate3_gov_warning"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "warn" "$START_MS" "gate3_gov_warning" "$_warn_detail"
    fi

    if [ "$GOV_ANY_FAIL" = true ]; then
      # Reset first-fire so warning re-surfaces on the next gate run.
      rm -f "$GOVERNANCE_CHECKED_FILE" 2>/dev/null || true
    else
      mkdir -p "$STATE_DIR" 2>/dev/null || true
      echo "checked" > "$GOVERNANCE_CHECKED_FILE" 2>/dev/null || true
    fi
  fi
fi

# ============================================================
# A2: Process — Scope Check (blocking with large-scope override)
# Any diff over 100 lines requires large-scope: true in plan-approved.
# Headless sessions: the runner's plan-approved carries large-scope: true.
# Hotfix sessions: approval phase exists; interactive sessions can obtain approval.
# ============================================================
if [ "$SKIP_STATE" = false ] && [ -n "$STAGED_FILES" ]; then
  LINES_CHANGED=$(git diff --cached --numstat | awk '{s+=$1+$2} END {print s+0}')
  # Emit scope metric event for trend analysis (even for passing commits)
  log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "allow" "$START_MS" "A2_scope_check" "lines:$LINES_CHANGED"
  GA_A2=pass
  if [ "$LINES_CHANGED" -gt 100 ]; then
    # Check large-scope flag in plan-approved state file
    LARGE_SCOPE=false
    if [ -f "$STATE_DIR/plan-approved" ] && grep -q 'large-scope: true' "$STATE_DIR/plan-approved"; then
      LARGE_SCOPE=true
    fi
    if [ "$LARGE_SCOPE" = false ]; then
      echo "GATE-RECOVERABLE: A2 — $LINES_CHANGED lines changed, exceeds 100-line threshold. NEXT: Get large-scope approval (include 'large-scope: true' in plan-approved state file via AskUserQuestion)." >&2
      block "A2_scope_exceeded"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "A2_scope_exceeded" "lines:$LINES_CHANGED"
    fi
  fi
fi

# ============================================================
# A6: Task Group — Contract Checks (blocking)
# Override: SKIP_CONTRACT_CHECK=1
# A6.1: Contract existence — task group sessions must have an active contract.
# A6.2: Contract staging — modified contracts must be staged.
# Note: Template-mode contracts live in .claude/local/task-groups/ (gitignored),
# so git diff won't detect them — A6.2 staging check is inherently N/A for those.
# A6.1 uses filesystem check (not git diff), so it works in both modes.
# ============================================================
if [ "${SKIP_CONTRACT_CHECK:-0}" = "1" ]; then
  log_override "pre-commit-gates" "SKIP_CONTRACT_CHECK"
  GA_A6=skip
fi
if [ "$SKIP_STATE" = false ] && [ "${SKIP_CONTRACT_CHECK:-0}" != "1" ]; then
  # Three-tier resolution: REPO_OS_MODE env var > .claude/repo-mode file > default "child"
  #
  # TWO directories are searched: the MAIN repo's and this session's.
  #
  # A contract belongs to the GROUP, not to one brief, but inside a worktree
  # session $REPO_ROOT is the worktree root. This gate is what made the
  # 2026-10-19 task-details-header failure unrecoverable: the group's contract
  # was destroyed along with its worktree, A6.1 then found no
  # `status: in_progress` anywhere, and the session could not commit even a
  # record of being blocked. A main-repo copy survives `git worktree remove`.
  #
  # Both are searched rather than main alone because the prompts still instruct
  # agents to write the contract at a session-relative path, and the guards that
  # would need a new exemption to allow a main-rooted write (write-guard.sh,
  # bash-guard.sh) are immune paths that cannot be modified. Searching both is
  # correct for either writer location; moving the writer is a separate redesign
  # (see known-issues).
  # CONTRACT_DIR is THIS SESSION's directory and is searched first; the main
  # repo's is the fallback. Session-first because briefs write the session copy,
  # so a main-first order would let a stale copy satisfy A6.1 and then feed A6.3's
  # integration-point checks the wrong content.
  _A61_MAIN_ROOT="$(get_main_repo_root 2>/dev/null)" || _A61_MAIN_ROOT=""
  [ -n "$_A61_MAIN_ROOT" ] || _A61_MAIN_ROOT="$REPO_ROOT"
  if [ "$(get_mode)" = "template" ]; then
    CONTRACT_DIR="$REPO_ROOT/.claude/local/task-groups"
    CONTRACT_DIR_ALT="$_A61_MAIN_ROOT/.claude/local/task-groups"
  else
    CONTRACT_DIR="$REPO_ROOT/docs/ai/task-groups"
    CONTRACT_DIR_ALT="$_A61_MAIN_ROOT/docs/ai/task-groups"
  fi
  # Collapse to one when the session IS the main repo, so the glob below does
  # not list every contract twice.
  [ "$CONTRACT_DIR_ALT" = "$CONTRACT_DIR" ] && CONTRACT_DIR_ALT=""

  # A6.1: Contract existence (blocking for task group sessions, Decision 0018)
  # Task group sessions must have a contract with status: in_progress before
  # committing. Prevents the failure where an agent commits without ever
  # creating the contract during contract-init phase.
  # Also tracks the contract file path for A6.3 integration point verification.
  A6_SESSION_TYPE=$(get_session_type)
  A6_CONTRACT_PATH=""  # set when in_progress contract is found — used by A6.3
  if [ "$A6_SESSION_TYPE" = "taskgroup" ] || [ "$A6_SESSION_TYPE" = "taskgroup-merge" ]; then
    GA_A6=pass
    CONTRACT_FOUND=false
    # Both roots. An unmatched glob stays literal, so the -f test is what filters
    # a missing directory — no -d guard needed per directory.
    for _a6_cf in "$CONTRACT_DIR"/*.yaml ${CONTRACT_DIR_ALT:+"$CONTRACT_DIR_ALT"/*.yaml}; do
      [ -f "$_a6_cf" ] || continue
      # Skip template files (prefixed with _)
      case "$(basename "$_a6_cf")" in _*) continue ;; esac
      if grep -q "status: in_progress" "$_a6_cf" 2>/dev/null; then
        CONTRACT_FOUND=true
        A6_CONTRACT_PATH="$_a6_cf"
        break
      fi
    done
    if [ "$CONTRACT_FOUND" = false ]; then
      echo "GATE-RECOVERABLE: A6 — task group session ($A6_SESSION_TYPE) but no contract with 'status: in_progress'. NEXT: Create the contract during contract-init phase. (override: SKIP_CONTRACT_CHECK=1)" >&2
      block "A6_contract_missing"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "A6_contract_missing" "session_type:$A6_SESSION_TYPE"
    fi
  else
    # Decision t-0078: A6 runs only for task groups, so outside one an `A6-pass`
    # trailer records a check that never happened. The other Gates-A entries are
    # still the agent's own record; this is the one the session type settles.
    # Unanchored, so `-m "Gates-A: …"` on the command line is seen too.
    _A6_CLAIM=$(extract_trailer "$COMMIT_TEXT" 'Gates-A')
    if printf '%s' "$_A6_CLAIM" | grep -qE '(^|[^[:alnum:]])A6-pass([^[:alnum:]]|$)'; then
      echo "GATE-RECOVERABLE: A6 — the Gates-A trailer says A6-pass, but A6 runs only for task group sessions and this is '${A6_SESSION_TYPE:-unknown}'. NEXT: Remove the Gates-A trailer — the commit hook writes it from what the gates checked (Decision t-0086)." >&2
      block "A6_claim_not_run"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "A6_claim_not_run" "session_type:${A6_SESSION_TYPE:-unknown}"
    fi
  fi

  # A6.2: Contract staging (blocking for all sessions with modified contracts)
  #
  # Deliberately uses the SESSION-rooted directory, not the main-rooted
  # CONTRACT_DIR that A6.1 searches. A6.2 asks a question about THIS repository's
  # index — "is a modified contract staged?" — and git can only answer it for
  # paths inside the current work tree. Pointing this at the main root inside a
  # worktree made `git diff` fatal with "outside repository", which
  # `2>/dev/null || true` then swallowed: UNSTAGED_CONTRACTS came back empty, the
  # gate passed, and A6_contract_unstaged could never fire. That is a fail-open,
  # and it is also the directory briefs actually write, so it is the one that
  # needs checking. In the main repo the two paths are identical and behaviour is
  # unchanged.
  if [ "$(get_mode)" = "template" ]; then
    _A62_DIR="$REPO_ROOT/.claude/local/task-groups"
  else
    _A62_DIR="$REPO_ROOT/docs/ai/task-groups"
  fi
  if [ -d "$_A62_DIR" ]; then
    UNSTAGED_CONTRACTS=$(git diff --name-only -- "$_A62_DIR"/*.yaml 2>/dev/null || true)
    if [ -n "$UNSTAGED_CONTRACTS" ]; then
      NOT_STAGED=""
      while IFS= read -r CF; do
        [ -z "$CF" ] && continue
        if ! echo "$STAGED_FILES" | grep -qxF "$CF"; then
          NOT_STAGED="${NOT_STAGED:+$NOT_STAGED, }$CF"
        fi
      done <<< "$UNSTAGED_CONTRACTS"
      if [ -n "$NOT_STAGED" ]; then
        echo "GATE-RECOVERABLE: A6 — task group contract modified but not staged: $NOT_STAGED. NEXT: Stage the contract with git add." >&2
        block "A6_contract_unstaged"
        log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "A6_contract_unstaged" "" "$NOT_STAGED"
      fi
    fi
  fi

  # A6.3: Integration point artifact verification (blocking)
  # When a task group contract exists with non-empty integration_points:,
  # verify each artifact path exists in the working tree.
  # Skip silently when: no contract found, no integration_points block, empty integration_points.
  # Override: SKIP_CONTRACT_CHECK=1 (already applies — outer guard handles this).
  if [ -n "$A6_CONTRACT_PATH" ]; then
    _A63_IN_IP=false
    _A63_ENTRY_STARTED=false
    _A63_NAME=""
    _A63_PRODUCER=""
    _A63_CONSUMER=""
    _A63_ARTIFACT=""

    _a63_check_artifact() {
      local _name="$1" _producer="$2" _consumer="$3" _artifact="$4"
      [ -z "$_artifact" ] && return  # empty artifact — skip silently
      local _found=false
      # Check for glob pattern vs specific file path
      case "$_artifact" in
        *\**|*\?*)
          # Glob pattern — check if any match exists
          set +e
          ls "$REPO_ROOT/$_artifact" > /dev/null 2>&1 && _found=true
          set -e
          ;;
        *)
          # Specific file path
          [ -f "$REPO_ROOT/$_artifact" ] && _found=true
          ;;
      esac
      if [ "$_found" = false ]; then
        echo "GATE-RECOVERABLE: A6.3 integration point artifact missing — $_artifact declared as produced by '${_producer:-unknown}' for '${_consumer:-unknown}' not found in working tree. NEXT: Ensure the producing brief has created this artifact. (override: SKIP_CONTRACT_CHECK=1)" >&2
        block "A6_3_artifact_missing"
        log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "A6_3_artifact_missing" "" "$_artifact"
      fi
    }

    while IFS= read -r _a63_line; do
      case "$_a63_line" in
        "integration_points:"*)
          _A63_IN_IP=true
          ;;
        "  - "*)
          # New list entry — check previous entry if we have one
          if [ "$_A63_ENTRY_STARTED" = true ] && [ -n "$_A63_ARTIFACT" ]; then
            _a63_check_artifact "$_A63_NAME" "$_A63_PRODUCER" "$_A63_CONSUMER" "$_A63_ARTIFACT"
          fi
          _A63_ENTRY_STARTED=true
          _A63_NAME=""
          _A63_PRODUCER=""
          _A63_CONSUMER=""
          _A63_ARTIFACT=""
          # Inline name: YAML format is "  - name: ..." (name on same line as list marker)
          if [ "$_A63_IN_IP" = true ]; then
            case "$_a63_line" in
              *"name: "*)
                _A63_NAME="${_a63_line#*name: }"
                _A63_NAME="${_A63_NAME#\"}"
                _A63_NAME="${_A63_NAME%\"}"
                # Strip inline YAML comment if present
                _A63_NAME="${_A63_NAME%%  #*}"
                _A63_NAME="${_A63_NAME% }"
                ;;
            esac
          fi
          ;;
        "    name: "*)
          # Separate-line name field (alternative YAML style)
          if [ "$_A63_IN_IP" = true ] && [ -z "$_A63_NAME" ]; then
            _A63_NAME="${_a63_line#*name: }"
            _A63_NAME="${_A63_NAME#\"}"
            _A63_NAME="${_A63_NAME%\"}"
          fi
          ;;
        "    producer: "*)
          if [ "$_A63_IN_IP" = true ]; then
            _A63_PRODUCER="${_a63_line#*producer: }"
            _A63_PRODUCER="${_A63_PRODUCER#\"}"
            _A63_PRODUCER="${_A63_PRODUCER%\"}"
          fi
          ;;
        "    consumer: "*)
          if [ "$_A63_IN_IP" = true ]; then
            _A63_CONSUMER="${_a63_line#*consumer: }"
            _A63_CONSUMER="${_A63_CONSUMER#\"}"
            _A63_CONSUMER="${_A63_CONSUMER%\"}"
          fi
          ;;
        "    artifact: "*)
          if [ "$_A63_IN_IP" = true ]; then
            _A63_ARTIFACT="${_a63_line#*artifact: }"
            _A63_ARTIFACT="${_A63_ARTIFACT#\"}"
            _A63_ARTIFACT="${_A63_ARTIFACT%\"}"
          fi
          ;;
        *)
          # Non-indented line after integration_points: ends the block
          if [ "$_A63_IN_IP" = true ]; then
            case "$_a63_line" in
              "  "*) ;; # still indented — inside integration_points
              *)
                # Check last entry before exiting block
                if [ "$_A63_ENTRY_STARTED" = true ] && [ -n "$_A63_ARTIFACT" ]; then
                  _a63_check_artifact "$_A63_NAME" "$_A63_PRODUCER" "$_A63_CONSUMER" "$_A63_ARTIFACT"
                  _A63_ENTRY_STARTED=false
                fi
                _A63_IN_IP=false
                ;;
            esac
          fi
          ;;
      esac
    done < "$A6_CONTRACT_PATH"

    # Check last entry if file ends while still in block
    if [ "$_A63_ENTRY_STARTED" = true ] && [ -n "$_A63_ARTIFACT" ]; then
      _a63_check_artifact "$_A63_NAME" "$_A63_PRODUCER" "$_A63_CONSUMER" "$_A63_ARTIFACT"
    fi
  fi
fi

# ============================================================
# Scope Classification Gate (blocking for out-of-scope, advisory for unbriefed)
# Compares staged files against task contract scope_files list.
# Skip: no contract, no scope_files, experiment, REPO_OS_RECOVER — except a queue
# run's standard session, where no contract or no scope_files blocks (t-0078).
# ============================================================
if [ "$SKIP_STATE" = false ] && [ -n "$STAGED_FILES" ]; then
  CONTRACT_FILE="$REPO_ROOT/.claude/local/task-contract.yaml"
  SCOPE_FILES=""
  if [ -f "$CONTRACT_FILE" ]; then
    # Extract scope_files list from contract (YAML list items after scope_files:)
    _IN_SCOPE=false
    while IFS= read -r _sc_line; do
      case "$_sc_line" in
        "scope_files:"*) _IN_SCOPE=true; continue ;;
        "  - "*)
          if [ "$_IN_SCOPE" = true ]; then
            _sf_val="${_sc_line#  - }"
            # Strip surrounding quotes if present
            _sf_val="${_sf_val#\"}"
            _sf_val="${_sf_val%\"}"
            SCOPE_FILES="${SCOPE_FILES:+$SCOPE_FILES
}$_sf_val"
          fi
          ;;
        *)
          # Non-list-item line after scope_files: ends the block
          if [ "$_IN_SCOPE" = true ]; then
            _IN_SCOPE=false
          fi
          ;;
      esac
    done < "$CONTRACT_FILE"

    if [ -n "$SCOPE_FILES" ]; then
      # Collect parent directories of scope files for unbriefed-in-scope classification
      SCOPE_PARENTS=""
      while IFS= read -r _sp_file; do
        [ -z "$_sp_file" ] && continue
        _sp_parent=$(dirname "$_sp_file")
        [ "$_sp_parent" = "." ] && continue
        # Deduplicate (pure Bash, avoid forks)
        case "
$SCOPE_PARENTS
" in
          *"
$_sp_parent
"*) ;;
          *) SCOPE_PARENTS="${SCOPE_PARENTS:+$SCOPE_PARENTS
}$_sp_parent" ;;
        esac
      done <<< "$SCOPE_FILES"

      OUT_OF_SCOPE_FILES=""
      UNBRIEFED_IN_SCOPE_FILES=""

      while IFS= read -r _staged; do
        [ -z "$_staged" ] && continue
        _classified=false

        # Check exact match against scope_files
        while IFS= read -r _sf; do
          [ -z "$_sf" ] && continue
          if [ "$_staged" = "$_sf" ]; then
            _classified=true
            break
          fi
        done <<< "$SCOPE_FILES"

        if [ "$_classified" = true ]; then
          continue  # briefed — no action needed
        fi

        # Check if parent directory matches any scope file parent (unbriefed-in-scope)
        _staged_parent=$(dirname "$_staged")
        _parent_match=false
        while IFS= read -r _sp; do
          [ -z "$_sp" ] && continue
          if [ "$_staged_parent" = "$_sp" ]; then
            _parent_match=true
            break
          fi
        done <<< "$SCOPE_PARENTS"

        # A queue run's list is the operator's exact list (Decision t-0086), so
        # a neighbour of a listed file is out of scope there, not advisory.
        if [ "$_parent_match" = true ] && [ "$IS_HEADLESS" = true ] && [ -n "${REPO_OS_AUTOMATION_ENTRY:-}" ]; then
          _parent_match=false
        fi
        if [ "$_parent_match" = true ]; then
          UNBRIEFED_IN_SCOPE_FILES="${UNBRIEFED_IN_SCOPE_FILES:+$UNBRIEFED_IN_SCOPE_FILES
}$_staged"
        else
          OUT_OF_SCOPE_FILES="${OUT_OF_SCOPE_FILES:+$OUT_OF_SCOPE_FILES
}$_staged"
        fi
      done <<< "$STAGED_FILES"

      # Out-of-scope files: block commit and write escalation
      if [ -n "$OUT_OF_SCOPE_FILES" ]; then
        # The name is written into an escalation's quoted YAML (t-0086): drop
        # quotes, backslashes and control characters so it cannot add keys.
        _oos_first=$(echo "$OUT_OF_SCOPE_FILES" | head -1 | tr -d '"\\' | tr -d '[:cntrl:]')
        _oos_count=$(echo "$OUT_OF_SCOPE_FILES" | wc -l | tr -d ' ')
        # Decision t-0086: a queue run's contract is the runner's copy of the
        # brief, so the agent may not widen it. The escalation carries the entry
        # id, which is what lets the runner move the entry to review.
        _oos_entry=""
        if [ "$IS_HEADLESS" = true ] && [ -n "${REPO_OS_AUTOMATION_ENTRY:-}" ]; then
          _oos_entry="$REPO_OS_AUTOMATION_ENTRY"
          echo "GATE-RECOVERABLE: Scope — $_oos_count file(s) out of scope: $_oos_first. This queue run's contract comes from its brief, so do not edit .claude/local/task-contract.yaml. NEXT: Unstage the file(s) if they are not needed; otherwise stop and end the session — the entry goes to review, where the operator decides whether to add them to the brief." >&2
        else
          echo "GATE-RECOVERABLE: Scope — $_oos_count file(s) out of scope: $_oos_first. NEXT: Add files to task contract scope_files or remove from staging." >&2
        fi
        block "scope_out_of_scope"
        log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "scope_out_of_scope" "count:$_oos_count" "$_oos_first"

        # Write escalation file for runner integration
        ESC_DIR="$(get_escalations_dir)"
        mkdir -p "$ESC_DIR" 2>/dev/null || true
        _esc_id="esc-scope-$(date +%Y%m%d-%H%M%S)"
        {
          printf 'escalation:\n'
          printf '  id: "%s"\n' "$_esc_id"
          printf '  queue_entry_id: "%s"\n' "$_oos_entry"
          printf '  type: "scope-deviation"\n'
          printf '  severity: "blocking"\n'
          printf '  phase_at_exit: "commit"\n'
          printf '  tag_at_exit: "agent"\n'
          printf '  message: "%s file(s) out of scope"\n' "$_oos_count"
          printf '  context: "%s"\n' "$_oos_first"
          printf '  scope_classification: "out-of-scope"\n'
          printf '  risk_gain:\n'
          printf '    risk: ""\n'
          printf '    gain: ""\n'
          printf '  created_at: "%s"\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
          printf '  resolved: false\n'
          printf '  resolution: ""\n'
        } > "$ESC_DIR/${_esc_id}.yaml" 2>/dev/null || true
      fi

      # Unbriefed-in-scope files: advisory escalation
      if [ -n "$UNBRIEFED_IN_SCOPE_FILES" ]; then
        _uis_first=$(echo "$UNBRIEFED_IN_SCOPE_FILES" | head -1 | tr -d '"\\' | tr -d '[:cntrl:]')
        _uis_count=$(echo "$UNBRIEFED_IN_SCOPE_FILES" | wc -l | tr -d ' ')
        echo "Advisory: $_uis_count file(s) unbriefed-in-scope — in related directories but not in task contract scope_files: $_uis_first" >&2
        warn "scope_unbriefed_in_scope"
        log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "warn" "$START_MS" "scope_unbriefed_in_scope" "count:$_uis_count" "$_uis_first"

        # Write advisory escalation with risk/gain (from state file if populated by agent)
        ESC_DIR="$(get_escalations_dir)"
        mkdir -p "$ESC_DIR" 2>/dev/null || true
        _esc_id="esc-scope-$(date +%Y%m%d-%H%M%S)-adv"
        _rg_risk=""
        _rg_gain=""
        if [ -f "$STATE_DIR/scope-risk-gain" ]; then
          _rg_risk=$(grep '^risk:' "$STATE_DIR/scope-risk-gain" 2>/dev/null | sed 's/^risk: *//' || true)
          _rg_gain=$(grep '^gain:' "$STATE_DIR/scope-risk-gain" 2>/dev/null | sed 's/^gain: *//' || true)
          # Sanitize for safe YAML embedding (escape backslashes, double quotes)
          _rg_risk="${_rg_risk//\\/\\\\}"; _rg_risk="${_rg_risk//\"/\\\"}"
          _rg_gain="${_rg_gain//\\/\\\\}"; _rg_gain="${_rg_gain//\"/\\\"}"
        fi
        {
          printf 'escalation:\n'
          printf '  id: "%s"\n' "$_esc_id"
          printf '  queue_entry_id: ""\n'
          printf '  type: "scope-deviation"\n'
          printf '  severity: "advisory"\n'
          printf '  phase_at_exit: "commit"\n'
          printf '  tag_at_exit: "agent"\n'
          printf '  message: "%s file(s) unbriefed-in-scope"\n' "$_uis_count"
          printf '  context: "%s"\n' "$_uis_first"
          printf '  scope_classification: "unbriefed-in-scope"\n'
          printf '  risk_gain:\n'
          printf '    risk: "%s"\n' "$_rg_risk"
          printf '    gain: "%s"\n' "$_rg_gain"
          printf '  created_at: "%s"\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
          printf '  resolved: false\n'
          printf '  resolution: ""\n'
        } > "$ESC_DIR/${_esc_id}.yaml" 2>/dev/null || true
      fi
    fi
  fi

  # Decision t-0078 (R62): a queue run's standard session must commit against
  # its contract. Without one this gate and A5's contract scoring both skip, so
  # the run is unenforced and nothing says so. REPO_OS_AUTOMATION_ENTRY is set
  # by runner.sh for queue runs only; interactive sessions are unchanged.
  if [ -z "$SCOPE_FILES" ] && [ "$IS_HEADLESS" = true ] && [ -n "${REPO_OS_AUTOMATION_ENTRY:-}" ]; then
    _SCM_STYPE=$(get_session_type 2>/dev/null || echo "unknown")
    _SCM_PHASE=$(get_phase 2>/dev/null || echo "")
    # t-0086: every session type whose queue runs take a contract from the brief.
    case "$_SCM_STYPE" in standard|hotfix|taskgroup) _scm_needs=true ;; *) _scm_needs=false ;; esac
    if [ "$_scm_needs" = true ] && [ "$_SCM_PHASE" != "close" ]; then
      if [ -f "$CONTRACT_FILE" ]; then _scm_why="lists no scope_files (read as '  - path' items under scope_files:)"; else _scm_why="is missing"; fi
      echo "GATE-RECOVERABLE: Scope — queue run (entry $REPO_OS_AUTOMATION_ENTRY) but .claude/local/task-contract.yaml $_scm_why, so scope and completeness cannot be checked. The runner writes a queue run's contract from its brief (Decision t-0086); do not write one yourself. NEXT: Stop and end the session — the operator adds scope_files to the brief and approves again." >&2
      block "scope_contract_missing"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "scope_contract_missing" "entry:$REPO_OS_AUTOMATION_ENTRY" "$_scm_why"
    fi
  fi
fi

# ============================================================
# Mechanism-change detection (blocking) — Decision t-0063
# A staged change to the enforcement mechanism (hooks, tools, automation,
# settings.json, and their tests) is verified by the mechanism it modifies, so
# a green run proves little. It must carry pristine evidence: a run of the
# change's own tests against an unmodified merge-base checkout, from
# .claude/tools/verify-pristine.sh, staged under
# docs/ai/governance/pristine-evidence/ and bound to this exact change.
# The gate demands a RUN, not a GREEN run: failures are shown, not blocked on.
# Exit: REPO_OS_SKIP_PRISTINE_GATE=1 (interactive only; ignored headless/auto).
# ============================================================
if [ "$SKIP_STATE" = false ]; then
  # Deletions and renames count: removing a verifier is the plainest way to weaken
  # one. STAGED_FILES (ACMR) still cannot see them, so this block builds its own list
  # (--no-renames turns a rename into delete + add, so the old path is visible).
  # T (typechange, e.g. a script replaced by a symlink) is a mechanism change too.
  _MECH_STAGED=$(git diff --cached --name-only --no-renames --diff-filter=ACMDT 2>/dev/null || true)
  MECH_FILES=$(mech_filter "$_MECH_STAGED")
  if [ -n "$MECH_FILES" ]; then
    mkdir -p "$STATE_DIR" 2>/dev/null || true
    printf 'timestamp: %s\nreason: staged files intersect the enforcement mechanism\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      > "$STATE_DIR/mechanism-change-detected" 2>/dev/null || true

    _MECH_ESC_DIR="$(get_escalations_dir)"
    _MECH_COUNT=$(printf '%s\n' "$MECH_FILES" | wc -l | tr -d ' ')
    _MECH_FIRST=$(printf '%s\n' "$MECH_FILES" | head -1)
    _MECH_SKIP=false
    if [ "${REPO_OS_SKIP_PRISTINE_GATE:-0}" = "1" ]; then
      if [ "$IS_NO_REVIEW_BACKSTOP" = false ]; then
        log_override "pre-commit-gates" "REPO_OS_SKIP_PRISTINE_GATE"
        _MECH_SKIP=true
        echo "Advisory: REPO_OS_SKIP_PRISTINE_GATE=1 — $_MECH_COUNT mechanism file(s) committed WITHOUT pristine evidence (override logged)." >&2
      else
        log_override "pre-commit-gates" "REPO_OS_SKIP_PRISTINE_GATE_IGNORED_HEADLESS"
        mkdir -p "$_MECH_ESC_DIR" 2>/dev/null || true
        printf 'type: governance-block\ngate: pristine-evidence\nreason: REPO_OS_SKIP_PRISTINE_GATE_ignored_in_headless\nmessage: REPO_OS_SKIP_PRISTINE_GATE=1 was set but is not honored in headless/auto mode (Decision t-0063) -- pristine evidence is required\ntimestamp: %s\n' \
          "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
          > "$_MECH_ESC_DIR/pristine-skip-ignored-$(date -u +%Y%m%d-%H%M%S).yaml" 2>/dev/null || true
      fi
    fi

    if [ "$_MECH_SKIP" = false ]; then
      _MECH_STATUS=$(mech_evidence_status "$MECH_FILES")
      case "$_MECH_STATUS" in
        fresh*)
          _MECH_FAIL=$(printf '%s' "$_MECH_STATUS" | sed -n 's/.*fail=\([0-9]*\).*/\1/p')
          if printf '%s' "$_MECH_STATUS" | grep -q 'outcome=tool_error'; then
            echo "WARNING: pristine verification hit a tool_error — NOTHING was verified against an unmodified checkout. The commit proceeds (the tool failing must not wedge the repo) but an escalation is written; fix the tool or have an operator review." >&2
            mkdir -p "$_MECH_ESC_DIR" 2>/dev/null || true
            printf 'type: governance-block\ngate: pristine-evidence\nreason: pristine_tool_error\nmessage: verify-pristine.sh reported tool_error for a mechanism change (%s files, first: %s) -- the change was committed without a successful pristine run\ntimestamp: %s\n' \
              "$_MECH_COUNT" "$_MECH_FIRST" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
              > "$_MECH_ESC_DIR/pristine-tool-error-$(date -u +%Y%m%d-%H%M%S).yaml" 2>/dev/null || true
            warn "pristine_tool_error"
          else
            echo "Advisory: pristine evidence present for $_MECH_COUNT mechanism file(s) — fail=${_MECH_FAIL:-0} (${_MECH_STATUS#fresh }). Read the failures; a failing pristine run is data, not a pass." >&2
          fi
          ;;
        *)
          echo "GATE-RECOVERABLE: $_MECH_COUNT staged file(s) change the enforcement mechanism (first: $_MECH_FIRST) and carry no fresh pristine-verification evidence (status: $_MECH_STATUS; 'empty' means the run executed no test — name at least one existing suite with --suite; if the tool reports tool_error before a merge base, pass --base=<ref> for your default branch). NEXT: run 'bash .claude/tools/verify-pristine.sh --suite=<suite> --out=docs/ai/governance/pristine-evidence/<name>.yaml', then 'git add -f' that file. The evidence is bound to the staged mechanism files — re-run it after any further change. Operator exit (interactive only): REPO_OS_SKIP_PRISTINE_GATE=1." >&2
          block "mechanism_change_no_pristine_evidence"
          log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "mechanism_change_no_pristine_evidence" "$_MECH_FIRST"
          ;;
      esac
    fi
  fi
fi

# ============================================================
# High-Risk Pattern Detection (blocking)
# Requires reviewer-signed + security-signed state files
# ============================================================
# The guards themselves (Decision t-0071): a change to what enforces the gates is
# high-risk by name. The words below missed write-guard.sh, a security guard.
GUARD_PATH_PATTERN='^\.claude/(hooks/(write-guard|bash-guard|pre-commit-gates|pre-push-gates|state-writer|pretooluse-permission|permission-request|agent-git-guard|ask-user-deny|_mode-guard-helper|_permission-allowlist)\.sh|settings\.json)$'
# STAGED_FILES is ACMR and names a rename by its destination, so a guard deleted
# or renamed away is invisible there. --no-renames splits a rename into D + A,
# so the D list holds both deletions and rename sources.
_GUARD_REMOVED=$(git diff --cached --name-only --no-renames --diff-filter=D 2>/dev/null | grep -E "$GUARD_PATH_PATTERN" || true)
if [ "$SKIP_STATE" = false ] && { [ -n "$STAGED_FILES" ] || [ -n "$_GUARD_REMOVED" ]; }; then
  HIGH_RISK=false

  # --- Path-based risk patterns ---
  RISK_PATH_PATTERN='(auth|login|session|payment|billing|crypto|migration|schema)'

  # Filter out test/fixture paths before scanning. The enforcement mechanism's own
  # test files (.claude/hooks/tests/, .claude/.automation/tests/) are tests too:
  # "tests/" does not match "(test|fixture)/", so they are named explicitly.
  NON_TEST_FILES=$(echo "$STAGED_FILES" | grep -vE '(test|fixture|__mocks__)/' || true)
  _HR_NON_MECH_TEST=""
  while IFS= read -r _hr_f; do
    [ -n "$_hr_f" ] || continue
    if ! mech_is_test_path "$_hr_f"; then _HR_NON_MECH_TEST="${_HR_NON_MECH_TEST}${_hr_f}"$'\n'; fi
  done <<HR_EOF
$NON_TEST_FILES
HR_EOF
  NON_TEST_FILES=$(printf '%s' "$_HR_NON_MECH_TEST")

  # PATH scan (Decision t-0063): governance prose is excluded, but .claude/ is NOT.
  # A hook whose path says session/auth/crypto is classified like any source file;
  # before this, one list excluded .claude/ for both scans and the enforcement
  # mechanism was invisible to high-risk classification.
  PATH_SCAN_FILES=$(echo "$NON_TEST_FILES" | grep -vE '^(docs/ai/|AI\.md$|CLAUDE\.md$|repo-os-explainer\.html$)' || true)
  # KEYWORD scan: descriptive text in governance docs and .claude/ prose says
  # "password"/"token" constantly (false positives), so it keeps the full exclusion.
  NON_TEST_FILES=$(echo "$NON_TEST_FILES" | grep -vE '^(docs/ai/|\.claude/|AI\.md$|CLAUDE\.md$|repo-os-explainer\.html$)' || true)

  RISK_PATH_MATCHES=""
  RISK_CONTENT_MATCHES=""
  if [ -n "$PATH_SCAN_FILES" ]; then
    RISK_PATH_MATCHES=$(echo "$PATH_SCAN_FILES" | grep -iE "$RISK_PATH_PATTERN|$GUARD_PATH_PATTERN" || true)
    if [ -n "$RISK_PATH_MATCHES" ]; then
      HIGH_RISK=true
    fi
  fi
  if [ -n "$_GUARD_REMOVED" ]; then
    RISK_PATH_MATCHES="${RISK_PATH_MATCHES:+$RISK_PATH_MATCHES
}$(printf '%s' "$_GUARD_REMOVED" | sed 's/$/ (removed)/')"
    HIGH_RISK=true
  fi

  # --- Content-based risk patterns (on non-test staged + lines) ---
  if [ "$HIGH_RISK" = false ] && [ -n "$NON_TEST_FILES" ]; then
    RISK_CONTENT_PATTERN='(password|secret|token)'
    # Scan added lines in non-test files only
    _HR_FILE_LIST=$(echo "$NON_TEST_FILES" | tr '\n' '|' | sed 's/|$//')
    RISK_CONTENT_MATCHES=$(_get_staged_diff | awk -v files="$_HR_FILE_LIST" '
      BEGIN { n=split(files, fa, "|"); for(i=1;i<=n;i++) wanted["b/"fa[i]]=1 }
      /^\+\+\+ / { f=substr($0,5); active=(f in wanted) ? 1 : 0; next }
      active && /^\+/ && !/^\+\+\+/ { print }
    ' | grep -iE "$RISK_CONTENT_PATTERN" || true)
    if [ -n "$RISK_CONTENT_MATCHES" ]; then
      HIGH_RISK=true
    fi
  fi

  if [ "$HIGH_RISK" = true ]; then
    # Write audit trail (shell I/O — not blocked by state-guard)
    TIMESTAMP=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    mkdir -p "$STATE_DIR" 2>/dev/null || true
    printf 'timestamp: %s\nreason: high-risk patterns detected in staged files\n' "$TIMESTAMP" \
      > "$STATE_DIR/high-risk-detected" 2>/dev/null || true

    # Check for required sign-offs. A sign-off is an APPROVED verdict from this
    # session: state-writer writes the file for BLOCKED verdicts too (t-0071) —
    # and from this work unit's approval (t-0075).
    MISSING_SIGNOFFS=""
    for _so in reviewer-signed security-signed; do
      if [ "$(_state_gate_result "$STATE_DIR/$_so")" != "APPROVED" ] || \
         ! _validate_state_session_id "$STATE_DIR/$_so" || \
         ! _verdict_follows_approval "$STATE_DIR/$_so"; then
        MISSING_SIGNOFFS="${MISSING_SIGNOFFS:+$MISSING_SIGNOFFS, }$_so"
      fi
    done

    if [ -n "$MISSING_SIGNOFFS" ]; then
      echo "GATE-RECOVERABLE: High-risk patterns detected — missing or not APPROVED sign-offs: $MISSING_SIGNOFFS. NEXT: Dispatch Reviewer and Security agents for sign-off (in the verify phase)." >&2
      # Build detail with risk source (path or content match)
      RISK_DETAIL=""
      if [ -n "$RISK_PATH_MATCHES" ]; then
        echo "  Risk paths: $RISK_PATH_MATCHES" >&2
        # Truncate to first match for detail field
        RISK_FIRST=$(echo "$RISK_PATH_MATCHES" | head -1)
        RISK_DETAIL="path:$RISK_FIRST"
      elif [ -n "$RISK_CONTENT_MATCHES" ]; then
        RISK_DETAIL="content:pattern_match"
      fi
      block "high_risk_no_signoff"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "high_risk_no_signoff" "$RISK_DETAIL"
    fi
  fi
fi

# ============================================================
# A dispatched review binds (Decision t-0071)
# ============================================================
# Whether or not the change is high-risk: a Reviewer or Security verdict from this
# session that is not APPROVED blocks, and so does a non-APPROVED verdict that
# state-writer discarded (wrong phase, no sentinel) until that agent is re-run
# and its verdict captured — a block must change an outcome, not just leave a file.
# Any staged change, not just STAGED_FILES (ACMR): a deletion-only commit binds too.
if [ "$SKIP_STATE" = false ] && ! git diff --cached --quiet 2>/dev/null; then
  # A high-risk commit has already required both as APPROVED above; say it once.
  [ "${HIGH_RISK:-false}" = true ] && _SO_CHECK="" || _SO_CHECK="reviewer-signed security-signed"
  for _so in $_SO_CHECK; do
    [ -f "$STATE_DIR/$_so" ] && _validate_state_session_id "$STATE_DIR/$_so" || continue
    _so_result=$(_state_gate_result "$STATE_DIR/$_so")
    if [ "$_so_result" != "APPROVED" ]; then
      echo "GATE-RECOVERABLE: $_so records GATE_RESULT: ${_so_result:-none} — a Reviewer/Security verdict that is not APPROVED blocks the commit. NEXT: Resolve its findings and re-dispatch that agent in the verify phase. (override: REPO_OS_RECOVER=1)" >&2
      block "signoff_not_approved"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "signoff_not_approved" "$_so:${_so_result:-none}"
    fi
  done
  for _vd in "$STATE_DIR"/verdict-discarded-*; do
    [ -f "$_vd" ] || continue
    _vd_agent="${_vd##*/verdict-discarded-}"
    _vd_reason=$(sed -n 's/^reason: *//p' "$_vd" 2>/dev/null | head -1)
    echo "GATE-RECOVERABLE: a non-APPROVED $_vd_agent verdict was discarded (${_vd_reason:-unknown reason}) — it still binds. NEXT: Resolve its findings and re-dispatch $_vd_agent from the phase it belongs to so its verdict is captured; if no such phase exists in this session type, the operator can clear it with REPO_OS_RECOVER=1. (override: REPO_OS_RECOVER=1)" >&2
    block "verdict_discarded"
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "verdict_discarded" "$_vd_agent"
  done
fi

# --- Platform guard: timeout command availability ---
# timeout is needed for ReDoS protection on user-supplied regex patterns.
# GNU coreutils provides it on Linux; macOS may lack it (Homebrew: `brew install coreutils`).
_REPO_OS_HAS_TIMEOUT=false
command -v timeout &>/dev/null && _REPO_OS_HAS_TIMEOUT=true
if [ "$_REPO_OS_HAS_TIMEOUT" = false ]; then
  echo "Advisory: 'timeout' command not found — A1 regex matching runs without ReDoS protection. Install coreutils for hardened matching." >&2
fi

# Helper: run grep with optional timeout guard for ReDoS protection.
# Usage: _guarded_grep -E "$pattern" (or -iE, etc.)
_guarded_grep() {
  if [ "$_REPO_OS_HAS_TIMEOUT" = true ]; then
    timeout 2 grep "$@"
  else
    grep "$@"
  fi
}

# --- _guarded_grep with a malformed-pattern alarm ---
# grep exit 1 is "no match" (normal and extremely common here); exit >= 2 means
# the PATTERN itself was rejected or grep failed. Every call site wraps
# _guarded_grep in `|| true`, which collapsed those two cases into one and made
# a bad pattern indistinguishable from an honest no-match.
#
# That is the mechanism that hid known-issue R6 for months: a truncated regex
# reached grep, grep errored "parentheses not balanced", `|| true` swallowed it,
# and ten decisions silently stopped triggering with no signal anywhere. Fixing
# the delimiter removes today's cause; this removes the blindness, so the next
# malformed pattern is loud instead of silent.
#
# Still non-fatal by design — A1 must not block a commit because a decision
# author wrote a bad regex — but it warns and records an analytics event.
# Arguments: $1 — context label for the warning; rest — grep args
_grep_or_warn() {
  local ctx="$1"
  shift
  local _out _rc=0
  _out=$(_guarded_grep "$@" 2>/dev/null) || _rc=$?
  if [ "$_rc" -ge 2 ]; then
    echo "A1 WARNING: pattern rejected by grep (exit $_rc) for $ctx — this trigger matched nothing and was skipped. Check the decision's Triggers regex, then regenerate: bash .claude/.automation/lib/rebuild-trigger-index.sh" >&2
    warn "A1_pattern_invalid"
    return "$_rc"
  fi
  printf '%s' "$_out"
  return 0
}

# ============================================================
# A1: Decision Trigger Parser (blocking — enforced by .a1-triggers-enforced sentinel)
# Uses compiled index (.a1-trigger-index) when present for fast matching.
# Falls back to file-by-file parsing when index is absent.
# ============================================================
if [ -n "$STAGED_FILES" ] && [ -d "$DECISIONS_DIR" ]; then
  A1_BLOCKING=false
  [ -f "$DECISIONS_DIR/.a1-triggers-enforced" ] && A1_BLOCKING=true
  if [ "$A1_BLOCKING" = true ]; then GA_A1=pass; else GA_A1=advisory; fi

  if [ "$A1_BLOCKING" = false ]; then
    warn "A1_advisory_mode"
    echo "Advisory: docs/ai/decisions/.a1-triggers-enforced not found — A1 decision triggers running in advisory mode (not blocking)" >&2
    # In headless mode, stderr advisories are invisible to operators.
    # Write escalation file for visibility (audit 4.3).
    if [ "$IS_HEADLESS" = true ]; then
      _A1_ESC_DIR="$(get_escalations_dir)"
      mkdir -p "$_A1_ESC_DIR" 2>/dev/null || true
      {
        printf 'escalation:\n'
        printf '  type: "governance-block"\n'
        printf '  severity: "advisory"\n'
        printf '  message: "A1 triggers running in advisory mode — .a1-triggers-enforced sentinel absent"\n'
        printf '  created_at: "%s"\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '  resolved: false\n'
      } > "$_A1_ESC_DIR/esc-a1-advisory-$(date +%Y%m%d-%H%M%S).yaml" 2>/dev/null || true
    fi
  fi

  TRIGGERED_DECISIONS=""
  A1_INDEX="$DECISIONS_DIR/.a1-trigger-index"

  if [ -f "$A1_INDEX" ]; then
    # --- Fast path: compiled trigger index ---
    # Index format: decision_id|path_regex|keywords (pipe-delimited)
    # Eliminates per-file grep/sed expansion (~80 forks → ~5-10 typical)

    # Staleness guard: two-tier content-digest check.
    # Tier 1 (cheap): mtime pre-filter. If no decision file is newer than the index,
    # the index is definitely current — stop here (common case after a real regenerate).
    # Tier 2 (only when Tier 1 fires): compare the digest stored in the index header
    # against a freshly-computed digest of all ## Triggers sections. Warn only when
    # digests differ — i.e. when triggers have genuinely changed, not merely when git
    # checkout shuffled mtimes (Decision t-0033: worktree is the default, making
    # mtime-shuffling on checkout the common case, not the edge case).
    _A1_MTIME_STALE=0
    for _A1_DF in "$DECISIONS_DIR"/t-*.md "$DECISIONS_DIR"/0*.md; do
      [ -f "$_A1_DF" ] || continue
      if [ "$_A1_DF" -nt "$A1_INDEX" ]; then
        _A1_MTIME_STALE=1
        break
      fi
    done

    if [ "$_A1_MTIME_STALE" = "1" ]; then
      # Tier 2: compare freshly-computed digest to the stored digest in the index header.
      _A1_STORED_DIGEST=$(grep '^# digest: ' "$A1_INDEX" 2>/dev/null | sed 's/^# digest: *//')
      if [ -n "$_A1_STORED_DIGEST" ]; then
        # Detect available sha256 tool (macOS: shasum; Linux/Docker: sha256sum).
        _A1_DIGEST_TOOL=""
        if command -v sha256sum >/dev/null 2>&1; then
          _A1_DIGEST_TOOL="sha256sum"
        elif command -v shasum >/dev/null 2>&1; then
          _A1_DIGEST_TOOL="shasum -a 256"
        fi

        if [ -n "$_A1_DIGEST_TOOL" ]; then
          # Locale-independent sort matches rebuild-trigger-index.sh exactly.
          # `ls` exits non-zero when EITHER glob matches nothing — and the real
          # decisions dir holds only t-*.md, so the 0*.md glob never matches.
          # Under `set -euo pipefail` that failure propagated out of the command
          # substitution and aborted the whole gate script. Tolerate it: the
          # byte stream is unchanged when files exist, empty when none do.
          # rebuild-trigger-index.sh computes this digest the same way and must
          # be kept byte-identical, or the digests can never agree.
          _A1_FRESH_DIGEST=$(
            { LC_ALL=C ls "$DECISIONS_DIR"/t-*.md "$DECISIONS_DIR"/0*.md 2>/dev/null || true; } \
              | LC_ALL=C sort \
              | while IFS= read -r _f; do
                  [ -f "$_f" ] || continue
                  grep -q '^## Triggers' "$_f" || continue
                  sed -n '/^## Triggers/,/^## /{ /^## Triggers/d; /^## /d; p; }' "$_f"
                done \
              | $_A1_DIGEST_TOOL \
              | awk '{print $1}'
          )
          if [ "$_A1_FRESH_DIGEST" != "$_A1_STORED_DIGEST" ]; then
            echo "A1 WARNING: .a1-trigger-index may be stale — regenerate: bash .claude/.automation/lib/rebuild-trigger-index.sh" >&2
            warn "A1_index_stale"
          fi
          # Digests match → mtimes were shuffled by checkout; index is current. No warning.
        else
          # No sha256 tool available — fall back to mtime-based warning.
          echo "A1 WARNING: .a1-trigger-index may be stale — regenerate: bash .claude/.automation/lib/rebuild-trigger-index.sh" >&2
          warn "A1_index_stale"
        fi
      else
        # No stored digest (old index format without header) — fall back to mtime warning.
        echo "A1 WARNING: .a1-trigger-index may be stale — regenerate: bash .claude/.automation/lib/rebuild-trigger-index.sh" >&2
        warn "A1_index_stale"
      fi
    fi

    # Dual-format row parsing (known-issue R6). Format 2 rows are 0x1f-delimited;
    # format 1 rows are pipe-delimited. Detected per ROW rather than from the
    # `# format:` header so a hand-patched or partially-regenerated index cannot
    # desync the two. Reading the raw line and splitting explicitly (rather than
    # letting `read` do it via IFS) is what makes a path regex containing "|"
    # survive intact — the format-1 three-field read is exactly the bug.
    _A1_LEGACY_SEEN=false
    while IFS= read -r _A1_ROW; do
      # Skip comments and blank lines
      case "$_A1_ROW" in '#'*|'') continue ;; esac

      case "$_A1_ROW" in
        *$'\037'*)
          _A1_DID="${_A1_ROW%%$'\037'*}"
          _A1_REST="${_A1_ROW#*$'\037'}"
          _A1_PATH="${_A1_REST%%$'\037'*}"
          case "$_A1_REST" in
            *$'\037'*) _A1_KW="${_A1_REST#*$'\037'}" ;;
            *)         _A1_KW="" ;;
          esac
          ;;
        *)
          # Legacy format 1: preserve today's behaviour verbatim, including its
          # limitation, so an un-regenerated child index behaves exactly as it
          # does now instead of silently matching nothing.
          _A1_LEGACY_SEEN=true
          _A1_DID="${_A1_ROW%%|*}"
          _A1_REST="${_A1_ROW#*|}"
          _A1_PATH="${_A1_REST%%|*}"
          case "$_A1_REST" in
            *'|'*) _A1_KW="${_A1_REST#*|}" ;;
            *)     _A1_KW="" ;;
          esac
          ;;
      esac

      [ -z "$_A1_PATH" ] && continue

      # Match staged files against path pattern (guarded against ReDoS, and
      # loud when the pattern itself is rejected)
      _A1_MATCHING=$(echo "$STAGED_FILES" | _grep_or_warn "decision $_A1_DID path regex" -E "$_A1_PATH" || true)
      [ -z "$_A1_MATCHING" ] && continue

      # If keywords defined, check diff content in matching files
      if [ -n "$_A1_KW" ]; then
        _A1_KW_PAT=$(echo "$_A1_KW" | sed 's/[[:space:]]*,[[:space:]]*/|/g')
        _A1_FLIST=$(echo "$_A1_MATCHING" | tr '\n' '|' | sed 's/|$//')
        _A1_KW_HIT=$(_get_staged_diff | awk -v files="$_A1_FLIST" '
          BEGIN { n=split(files, fa, "|"); for(i=1;i<=n;i++) wanted["b/"fa[i]]=1 }
          /^\+\+\+ / { f=substr($0,5); active=(f in wanted) ? 1 : 0; next }
          active && /^\+/ && !/^\+\+\+/ { print }
        ' | _grep_or_warn "decision $_A1_DID keywords" -iE "$_A1_KW_PAT" || true)
        [ -z "$_A1_KW_HIT" ] && continue
      fi

      # Decision triggered — deduplicate (pure Bash, no forks)
      case ",$TRIGGERED_DECISIONS," in
        *",$_A1_DID,"*) ;;
        *) TRIGGERED_DECISIONS="${TRIGGERED_DECISIONS:+$TRIGGERED_DECISIONS, }$_A1_DID" ;;
      esac
    done < "$A1_INDEX"

    # A legacy-format row means this index predates the R6 delimiter fix, so any
    # decision whose path regex uses alternation is still being skipped. Surface
    # it once with the regenerate command rather than leaving the gap silent.
    if [ "$_A1_LEGACY_SEEN" = true ]; then
      echo "A1 WARNING: .a1-trigger-index uses the legacy pipe-delimited format — decisions whose path regex contains '|' are not detected. Regenerate: bash .claude/.automation/lib/rebuild-trigger-index.sh" >&2
      warn "A1_index_legacy_format"
    fi

  else
    # --- Fallback: parse decision files directly (no index) ---
    MISSING_TRIGGERS=0
    TOTAL_DECISIONS=0

    # Iterate both t-*.md (template decisions, Decision 0022) and 0*.md (child decisions)
    for DECISION_FILE in "$DECISIONS_DIR"/t-*.md "$DECISIONS_DIR"/0*.md; do
      [ -f "$DECISION_FILE" ] || continue
      TOTAL_DECISIONS=$((TOTAL_DECISIONS + 1))

      DECISION_ID=$(basename "$DECISION_FILE" | sed -E 's/^(t-)?([0-9]+)-.*/\2/')

      # Check if ## Triggers section exists
      if ! grep -q '^## Triggers' "$DECISION_FILE"; then
        MISSING_TRIGGERS=$((MISSING_TRIGGERS + 1))
        continue
      fi

      # Extract trigger block (from ## Triggers to next ## or EOF)
      TRIGGER_BLOCK=$(sed -n '/^## Triggers/,/^## /{ /^## Triggers/d; /^## /d; p; }' "$DECISION_FILE")
      [ -z "$TRIGGER_BLOCK" ] && continue

      # Extract paths (lines starting with - path: or - paths:)
      TRIGGER_PATHS=$(echo "$TRIGGER_BLOCK" | grep -oE 'paths?:\s*.*' | sed -E 's/^paths?:[[:space:]]*//' || true)
      # Extract keywords
      TRIGGER_KEYWORDS=$(echo "$TRIGGER_BLOCK" | grep -oE 'keywords?:\s*.*' | sed -E 's/^keywords?:[[:space:]]*//' || true)

      # Match staged files against trigger paths
      DECISION_TRIGGERED=false
      if [ -n "$TRIGGER_PATHS" ]; then
        while IFS= read -r GLOB_PATTERN; do
          GLOB_PATTERN=$(echo "$GLOB_PATTERN" | sed 's/^[[:space:]]*//' | sed 's/[[:space:]]*$//' | sed 's/^`//' | sed 's/`$//')
          [ -z "$GLOB_PATTERN" ] && continue
          # Validate pattern is a safe regex (guarded against catastrophic backtracking)
          if ! _guarded_grep -qE "$GLOB_PATTERN" /dev/null 2>/dev/null; then
            echo "A1 WARNING: Skipping invalid path pattern in decision $DECISION_ID: $GLOB_PATTERN" >&2
            continue
          fi
          # Match staged files against glob (guarded against ReDoS)
          MATCHING_FILES=$(echo "$STAGED_FILES" | _guarded_grep -E "$GLOB_PATTERN" || true)
          if [ -n "$MATCHING_FILES" ]; then
            if [ -n "$TRIGGER_KEYWORDS" ]; then
              # If keywords defined, also check content
              KW_PATTERN=$(echo "$TRIGGER_KEYWORDS" | sed 's/`//g' | sed 's/[[:space:]]*,[[:space:]]*/|/g' | sed 's/^[[:space:]]*//' | sed 's/[[:space:]]*$//')
              # Validate keyword pattern before use (guarded against ReDoS)
              if ! _guarded_grep -qiE "$KW_PATTERN" /dev/null 2>/dev/null; then
                echo "A1 WARNING: Skipping invalid keyword pattern in decision $DECISION_ID: $KW_PATTERN" >&2
                continue
              fi
              _A1_FILE_LIST=$(echo "$MATCHING_FILES" | tr '\n' '|' | sed 's/|$//')
              KW_MATCHES=$(_get_staged_diff | awk -v files="$_A1_FILE_LIST" '
                BEGIN { n=split(files, fa, "|"); for(i=1;i<=n;i++) wanted["b/"fa[i]]=1 }
                /^\+\+\+ / { f=substr($0,5); active=(f in wanted) ? 1 : 0; next }
                active && /^\+/ && !/^\+\+\+/ { print }
              ' | _guarded_grep -iE "$KW_PATTERN" || true)
              [ -n "$KW_MATCHES" ] && DECISION_TRIGGERED=true
            else
              DECISION_TRIGGERED=true
            fi
          fi
        done <<< "$TRIGGER_PATHS"
      fi

      if [ "$DECISION_TRIGGERED" = true ]; then
        TRIGGERED_DECISIONS="${TRIGGERED_DECISIONS:+$TRIGGERED_DECISIONS, }$DECISION_ID"
      fi
    done

    # --- A1 structural check (fallback path only) ---
    if [ "$MISSING_TRIGGERS" -gt 0 ]; then
      if [ "$A1_BLOCKING" = true ]; then
        echo "GATE-RECOVERABLE: A1 — $MISSING_TRIGGERS of $TOTAL_DECISIONS decision files lack ## Triggers section. NEXT: Add ## Triggers section to decision files." >&2
        block "A1_missing_triggers"
      else
        echo "GATE A1 WARNING: $MISSING_TRIGGERS of $TOTAL_DECISIONS decision files lack ## Triggers section" >&2
        warn "A1_structural_advisory"
      fi
    fi
  fi

  # --- Trailer check (shared by both paths) ---
  if [ -n "$TRIGGERED_DECISIONS" ]; then
    DECISIONS_TRAILER=$(extract_trailer "$COMMIT_TEXT" 'Decisions')
    MISSING_DECISION_IDS=""

    IFS=', ' read -ra TRIGGERED_ARRAY <<< "$TRIGGERED_DECISIONS"
    for DID in "${TRIGGERED_ARRAY[@]}"; do
      DID=$(echo "$DID" | sed 's/^[[:space:]]*//' | sed 's/[[:space:]]*$//')
      [ -z "$DID" ] && continue
      if [ -z "$DECISIONS_TRAILER" ] || ! echo "$DECISIONS_TRAILER" | grep -q "$DID"; then
        MISSING_DECISION_IDS="${MISSING_DECISION_IDS:+$MISSING_DECISION_IDS, }$DID"
      fi
    done

    if [ -n "$MISSING_DECISION_IDS" ]; then
      A1_DETAIL="triggered:${TRIGGERED_DECISIONS// /} missing:${MISSING_DECISION_IDS// /}"
      if [ "$A1_BLOCKING" = true ]; then
        echo "GATE-RECOVERABLE: A1 — decisions triggered but not in trailer: $MISSING_DECISION_IDS. NEXT: Add Decisions: trailer to commit message." >&2
        block "A1_decisions_missing"
        log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "A1_decisions_missing" "$A1_DETAIL"
      else
        echo "GATE A1 WARNING: Decisions triggered but not declared in trailer: $MISSING_DECISION_IDS — include in Decisions: trailer" >&2
        warn "A1_decisions_advisory"
        log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "warn" "$START_MS" "A1_decisions_advisory" "$A1_DETAIL"
      fi
    fi
  fi
fi

# ============================================================
# Expected Changes trailer (advisory — NEVER blocks; Decision t-0050)
# ============================================================
# When the active brief declares expected_changes, nudge for a `Changes: EC-n`
# trailer so ec-report.sh can join intent to diffs.
#
# Deliberately advisory. Blocking would push people to staple an ID onto chore
# and session-log commits, and an unattributed commit is a RESULT here — it is
# reported as an "additional change", which is the most informative row in the
# report. Forcing attribution would destroy exactly the signal this exists for.
if [ "$SKIP_STATE" = false ] && [ -n "$STAGED_FILES" ]; then
  _EC_SRC=""
  for _ec_cand in "$REPO_ROOT"/.claude/local/handoff-bundles/*.yaml \
                  "$REPO_ROOT/.claude/local/task-contract.yaml"; do
    [ -f "$_ec_cand" ] || continue
    if grep -q '^[[:space:]]*expected_changes:[[:space:]]*$' "$_ec_cand" 2>/dev/null \
       && grep -qE '^[[:space:]]*-[[:space:]]*id:[[:space:]]*["'"'"']?EC-' "$_ec_cand" 2>/dev/null; then
      _EC_SRC="$_ec_cand"
      break
    fi
  done
  if [ -n "$_EC_SRC" ]; then
    if ! printf '%s' "$COMMIT_TEXT" | grep -qiE 'Changes:[[:space:]]*EC-'; then
      echo "Advisory: brief declares expected_changes but this commit has no 'Changes: EC-n' trailer — it will be reported as an additional change. Add one if it delivers a declared outcome. (bash .claude/tools/ec-report.sh --text)" >&2
      warn "ec_trailer_absent"
    fi
  fi
fi

# ============================================================
# Override Trailer Check (advisory — mode-guard overrides)
# ============================================================
# When mode-guard overrides were used this session, advise including
# an Overrides: trailer in the commit message for persistent audit.
if [ "$SKIP_STATE" = false ] && [ -f "$STATE_DIR/overrides.log" ]; then
  MODE_GUARD_OVERRIDES=$(grep "mode-guard" "$STATE_DIR/overrides.log" 2>/dev/null || true)
  if [ -n "$MODE_GUARD_OVERRIDES" ]; then
    OVERRIDES_TRAILER=$(extract_trailer "$COMMIT_TEXT" 'Overrides')
    if [ -z "$OVERRIDES_TRAILER" ]; then
      echo "Advisory: mode-guard overrides used this session — consider adding Overrides: trailer (e.g., Overrides: mode-guard/REPO_OS_UNLOCK_PATH)" >&2
      warn "override_trailer_advisory"
    fi
  fi
fi


# ============================================================
# Project-Specific Checks (Gate A3 — Design Token Enforcement)
# ============================================================
# A3: Design Token Enforcement (Progressive)
# Activation: Install eslint-plugin-tailwindcss + custom design-token rules in child repo.
# Generate .tokens-manifest.json via `npm run tokens:build`.
# Gate is inert until tooling detected. Advisory when grep-only. Blocking when ESLint active.
# ============================================================
# Source helper (defines check_design_token_tooling, run_eslint_staged,
# run_grep_fallback, get_staged_frontend_files)
# shellcheck source=_a3-design-token-check.sh
source "$SCRIPT_DIR/_a3-design-token-check.sh"

# Only run when staged files exist and we are not in recovery mode
if [ "$SKIP_STATE" = false ] && [ -n "$STAGED_FILES" ]; then

  # --- Stage 1: Tooling detection ---
  A3_HAS_TOOLING=false
  check_design_token_tooling && A3_HAS_TOOLING=true
  # Nothing staged still leaves A3 n/a; something staged that no A3 part ran on is a skip.
  [ "$GA_A3" = n/a ] && GA_A3=skip
  [ "$A3_HAS_TOOLING" = true ] && _ga_a3 pass

  if [ "$A3_HAS_TOOLING" = false ]; then
    # Neither ESLint token rules nor .tokens-manifest.json present — inert / advisory
    echo "A3 ADVISORY: Design token enforcement not configured — install ESLint token rules and generate token manifest to activate." >&2
    warn "A3_tooling_absent"
    log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "warn" "$START_MS" "A3_tooling_absent"
  else
    # --- Stage 2: ESLint on staged frontend files ---
    A3_ESLINT_OUTPUT=""
    A3_ESLINT_EXIT=0
    A3_ESLINT_OUTPUT=$(run_eslint_staged) || A3_ESLINT_EXIT=$?

    if [ "$A3_ESLINT_EXIT" -ne 0 ]; then
      echo "GATE-RECOVERABLE: A3 — ESLint design token violations in staged frontend files (see output above). NEXT: Fix token violations then re-stage. (override: REPO_OS_RECOVER=1)" >&2
      printf '%s\n' "$A3_ESLINT_OUTPUT" >&2
      block "A3_eslint_violation"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "A3_eslint_violation"
    fi
  fi

  # --- Stage 3: Grep fallback (always runs when frontend files are staged) ---
  # Advisory when ESLint absent; redundant catch (still blocking) when ESLint present.
  A3_GREP_FINDINGS=""
  A3_GREP_EXIT=0
  A3_GREP_FINDINGS=$(run_grep_fallback 2>/dev/null) || A3_GREP_EXIT=$?

  if [ "$A3_GREP_EXIT" -ne 0 ] && [ -n "$A3_GREP_FINDINGS" ]; then
    if [ "$A3_HAS_TOOLING" = true ]; then
      # ESLint present — grep catch is redundant confirmation, still block
      echo "GATE-RECOVERABLE: A3 — Hardcoded design values detected in staged diff (grep fallback). NEXT: Replace hardcoded values with design tokens then re-stage. (override: REPO_OS_RECOVER=1)" >&2
      printf '%s\n' "$A3_GREP_FINDINGS" | head -5 >&2
      block "A3_grep_violation_with_eslint"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "A3_grep_violation_with_eslint"
    else
      # No ESLint — advisory only
      echo "A3 ADVISORY: Possible hardcoded design values detected (grep fallback — install ESLint token rules to enforce blocking):" >&2
      printf '%s\n' "$A3_GREP_FINDINGS" | head -5 >&2
      _ga_a3 advisory
      warn "A3_grep_advisory"
      log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "warn" "$START_MS" "A3_grep_advisory"
    fi
  fi

fi

# ============================================================
# KG Schema Gate (blocking — Decision 0034 Amendments 4, 9)
# The template graph is retired (Amendment 9); product-graph.yaml is the only
# graph. When it is staged, the INDEX copy — what the commit will contain, not
# the working tree — is validated with kg-validate.sh --strict. Runs BEFORE the
# product-graph gate below, which skips its coverage checks on an invalid graph
# so the author sees the real schema error instead of misleading "no node"
# messages built from a graph that does not parse.
# ============================================================
_KG_GRAPH_REL="docs/ai/knowledge-graph/product-graph.yaml"
_KG_VALIDATOR="$REPO_ROOT/.claude/tools/kg-validate.sh"
_KG_GRAPH_INVALID=false
# Every temp file the two KG gates create is listed here and removed on ANY exit
# — including the ERR trap's exit 2 — not only on the normal path. This hook sets
# no other EXIT trap.
_KG_TMPFILES=""
trap 'rm -f $_KG_TMPFILES 2>/dev/null' EXIT

# Writes the INDEX copy of the product graph to $1. Returns 1 when the graph is
# not in the index (absent, or deleted by this commit).
_kg_index_graph() {
  git cat-file -e ":$_KG_GRAPH_REL" 2>/dev/null || return 1
  git show ":$_KG_GRAPH_REL" > "$1" 2>/dev/null
}

if [ -n "$STAGED_FILES" ]; then
  case "$STAGED_FILES" in
    *"$_KG_GRAPH_REL"*)
      if [ ! -f "$_KG_VALIDATOR" ]; then
        echo "Advisory: kg-validate.sh not found at $_KG_VALIDATOR — KG schema gate skipped" >&2
        warn "kg_schema_validator_missing"
      else
        _KG_IDX=$(mktemp "${TMPDIR:-/tmp}/kg-index-graph.XXXXXX"); _KG_TMPFILES="$_KG_TMPFILES $_KG_IDX"
        if _kg_index_graph "$_KG_IDX"; then
          KG_VALIDATE_EXIT=0
          KG_VALIDATE_OUTPUT=$(bash "$_KG_VALIDATOR" --strict --file "$_KG_IDX" 2>&1) || KG_VALIDATE_EXIT=$?
          if [ "$KG_VALIDATE_EXIT" -ne 0 ]; then
            _KG_GRAPH_INVALID=true
            echo "GATE-RECOVERABLE: KG schema — the staged product-graph.yaml is invalid. NEXT: Fix the violations listed below, then git add docs/ai/knowledge-graph/product-graph.yaml." >&2
            printf '%s\n' "$KG_VALIDATE_OUTPUT" | sed "s#$_KG_IDX#$_KG_GRAPH_REL (staged)#" >&2
            block "kg_schema_violation"
            log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "kg_schema_violation" "target:product"
          else
            log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "allow" "$START_MS" "kg_schema_pass" "target:product"
          fi
        fi
        rm -f "$_KG_IDX"
      fi
      ;;
  esac
fi

# ============================================================
# KG Product-Graph Gate (blocking — Decision t-0034 Amendment 9)
#
# Child repos model their product code in product-graph.yaml. This gate keeps
# that model true for the files a commit actually touches. Its rules are the
# operator's, recorded in Amendment 9:
#
#   SCOPE   Per-repo, child-owned docs/ai/knowledge-graph/coverage.yaml:
#           roots (path globs, `*` crosses `/`), extensions (an INCLUDE list,
#           so an unknown file type passes — a gate that blocks on a new .svg
#           is worse than a missed node), and extra exclude globs on top of the
#           built-ins below. Evaluated on the STAGED change set only, never the
#           whole repo: coverage is partial in every child today, and a
#           repo-wide check would block the next commit behind ~40 unrelated
#           nodes.
#   NODE    An in-scope added/modified file needs a LIVE node (status other
#           than stale) with its path. Never an edge or connectivity: seeded
#           edges like "config-eslint constrains component-neuralgrid" are true
#           of every file and mean nothing. A stale node is not coverage —
#           otherwise marking a node stale would satisfy the gate.
#   MEANING The live node's description must not be the seeder default
#           "Product source file" and must be >= 20 characters. Presence alone
#           ships as a no-op: 102 of web-editor's 114 nodes carry the default.
#   RENAME  R old→new: a node must point at `new`, and none may still point at
#           `old` unless it is stale — the node is moved, not duplicated.
#   DELETE  No node may still point at a deleted in-scope path unless stale.
#           Skipping R and D is how the template graph accumulated phantom
#           nodes for files that no longer existed.
#   FRESH   Any in-scope change ⇒ product-graph.yaml staged too, or this
#           session's kg-updated marker present (written when the gate passes).
#           Every block message says `git add docs/ai/knowledge-graph/
#           product-graph.yaml` explicitly: kg-cover.sh writes no marker, so a
#           retry without staging the graph would fail FRESH.
#
# BOTH files are read from the INDEX — what the commit will contain. Deleting
# either one in the same commit as in-scope changes blocks: otherwise
# `git rm` of the graph or of coverage.yaml would be a one-command bypass. (An
# uncommitted coverage.yaml edit cannot change what is judged, either.)
#
# Deliberately NOT gated on $STAGED_FILES: that list is --diff-filter=ACMR, so a
# delete-only commit leaves it empty and the DELETE rule would never run. This
# gate takes its own `git diff --cached -M --name-status -z` — NUL-separated, so
# a path git would otherwise print quoted ("caf\303\251.ts") is read as itself.
#
# Exemptions (advisory, never block): audit session; a task-group CONTENT brief
# with a KG delta pending (it writes the delta instead of the graph, and the
# merge brief's commit is judged — a leftover delta must not exempt anyone
# else); REPO_OS_RECOVER (via SKIP_STATE); REPO_OS_SKIP_KG_GATE (interactive
# only — ignored in headless/auto). experiment/* never reaches this gate: the
# hook exits early on those branches.
# Not configured:
#   no coverage.yaml   → nothing is in scope. Child mode: advisory with an
#                        example (plain warn — no override is being used).
#                        Template mode: silent; the template ships neither file.
#   empty roots or extensions → advisory that the gate is inert.
#   no product graph   → in-scope changes get an advisory pointing at
#                        kg-seed.sh --target product, logged via log_override
#                        because the gate is being bypassed.
# ============================================================
if [ "$SKIP_STATE" = false ]; then
  _KGP_COV_REL="docs/ai/knowledge-graph/coverage.yaml"
  _KGP_MODE="${REPO_OS_MODE:-}"
  if [ -z "$_KGP_MODE" ] && [ -f "$REPO_ROOT/.claude/repo-mode" ]; then
    _KGP_MODE=$(tr -d '[:space:]' < "$REPO_ROOT/.claude/repo-mode" 2>/dev/null)
  fi
  _KGP_MODE="${_KGP_MODE:-child}"
  _KGP_NAMES=$(git diff --cached --name-only 2>/dev/null || true)

  # coverage.yaml as committed: the index copy, or — when this commit deletes
  # it — the HEAD copy, so the deletion can still be judged against its scope.
  _KGP_COV=$(mktemp "${TMPDIR:-/tmp}/kg-coverage.XXXXXX"); _KG_TMPFILES="$_KG_TMPFILES $_KGP_COV"
  _KGP_COV_STATE="none"
  if git cat-file -e ":$_KGP_COV_REL" 2>/dev/null; then
    git show ":$_KGP_COV_REL" > "$_KGP_COV" 2>/dev/null && _KGP_COV_STATE="index"
  elif git cat-file -e "HEAD:$_KGP_COV_REL" 2>/dev/null; then
    git show "HEAD:$_KGP_COV_REL" > "$_KGP_COV" 2>/dev/null && _KGP_COV_STATE="deleted"
  fi

  if [ -z "$_KGP_NAMES" ]; then
    :   # nothing staged, nothing to judge
  elif [ "$_KGP_COV_STATE" = "none" ]; then
    if [ "$_KGP_MODE" = "child" ]; then
      echo "Advisory: KG product-graph gate is not configured — create docs/ai/knowledge-graph/coverage.yaml to declare what product-graph.yaml must cover, e.g.:" >&2
      printf '         roots: [src/app, src/components]\n         extensions: [ts, tsx, css, scss]\n         exclude: ["*.stories.*", storybook/]   (optional; tests, .d.ts, dist/, build/, generated/ are excluded already)\n' >&2
      warn "kg_product_unconfigured"
    fi
  else
    # Deleting coverage.yaml switches the gate off entirely. Allowed (a commit
    # that also changes in-scope files is blocked further down), but never silent.
    if [ "$_KGP_COV_STATE" = "deleted" ]; then
      echo "Advisory: KG product-graph — this commit deletes docs/ai/knowledge-graph/coverage.yaml, which switches the product-graph gate off. Logged as an override." >&2
      log_override "pre-commit-gates" "kg-product-coverage-deleted"
      warn "kg_product_coverage_deleted"
    fi

    # --- coverage.yaml: three lists, block (`  - value`) or inline ([a, b]) ---
    # Tolerates CRLF, comments and quotes; roots lose a leading ./ and trailing
    # /, extensions a leading dot. Exclude entries keep a trailing / — it marks
    # a directory exclude (see _kgp_in_scope).
    _kgp_list() {   # $1 = roots|extensions|exclude, $2 = file (default: the committed copy)
      tr -d '\r' < "${2:-$_KGP_COV}" | awk -v want="$1" '
        function emit(v) {
          sub(/[[:space:]]+#.*$/, "", v); gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
          gsub(/^["'\'']|["'\'']$/, "", v)
          if (want == "roots")      { sub(/^\.\//, "", v); sub(/\/+$/, "", v) }
          if (want == "extensions") { sub(/^\./, "", v) }
          if (v != "") print v
        }
        /^[A-Za-z0-9_-]+:/ {
          sec = $0; sub(/:.*/, "", sec)
          rest = $0; sub(/^[^:]*:[[:space:]]*/, "", rest); sub(/[[:space:]]+#.*$/, "", rest)
          if (sec == want && rest ~ /^\[/) {
            sub(/^\[/, "", rest); sub(/\][[:space:]]*$/, "", rest)
            n = split(rest, parts, ",")
            for (i = 1; i <= n; i++) emit(parts[i])
          }
          next
        }
        sec == want && /^[[:space:]]*-[[:space:]]*/ { v = $0; sub(/^[[:space:]]*-[[:space:]]*/, "", v); emit(v) }'
    }
    _KGP_ROOTS=$(_kgp_list roots)
    _KGP_EXTS=" $(_kgp_list extensions | tr '\n' ' ') "
    _KGP_EXCL=$(_kgp_list exclude)

    # Narrowing coverage.yaml is allowed, but it switches checks off for every
    # later commit, so it must not pass silently (security review): a root or
    # extension removed, or an exclude added, versus HEAD's copy is an advisory
    # AND a logged override. Widening is not logged.
    if [ "$_KGP_COV_STATE" = "index" ] && printf '%s\n' "$_KGP_NAMES" | grep -qxF "$_KGP_COV_REL" \
       && git cat-file -e "HEAD:$_KGP_COV_REL" 2>/dev/null; then
      _KGP_COV_HEAD=$(mktemp "${TMPDIR:-/tmp}/kg-coverage-head.XXXXXX"); _KG_TMPFILES="$_KG_TMPFILES $_KGP_COV_HEAD"
      if git show "HEAD:$_KGP_COV_REL" > "$_KGP_COV_HEAD" 2>/dev/null; then
        _KGP_NARROWED=""
        _kgp_missing() {   # entries of list $1 absent from list $2
          printf '%s\n' "$1" | while IFS= read -r _kgp_e; do
            [ -n "$_kgp_e" ] || continue
            printf '%s\n' "$2" | grep -qxF -- "$_kgp_e" || printf '%s ' "$_kgp_e"
          done
        }
        _kgp_gone=$(_kgp_missing "$(_kgp_list roots "$_KGP_COV_HEAD")" "$_KGP_ROOTS")
        [ -n "$_kgp_gone" ] && _KGP_NARROWED="${_KGP_NARROWED}roots removed: ${_kgp_gone}; "
        # Re-read the list rather than word-splitting $_KGP_EXTS: unquoted, a
        # glob-like extension (`*`) would expand against the filesystem.
        _kgp_gone=$(_kgp_missing "$(_kgp_list extensions "$_KGP_COV_HEAD")" "$(_kgp_list extensions)")
        [ -n "$_kgp_gone" ] && _KGP_NARROWED="${_KGP_NARROWED}extensions removed: ${_kgp_gone}; "
        _kgp_gone=$(_kgp_missing "$_KGP_EXCL" "$(_kgp_list exclude "$_KGP_COV_HEAD")")
        [ -n "$_kgp_gone" ] && _KGP_NARROWED="${_KGP_NARROWED}excludes added: ${_kgp_gone}; "
        if [ -n "$_KGP_NARROWED" ]; then
          echo "Advisory: KG product-graph — this commit narrows coverage.yaml (${_KGP_NARROWED% }), so files it used to check are no longer checked. Logged as an override." >&2
          log_override "pre-commit-gates" "kg-product-scope-narrowed"
          warn "kg_product_scope_narrowed"
        fi
      fi
    fi

    # In scope = under a root AND extension in the set AND not excluded.
    # Globs are matched with `case`, where `*` crosses `/` (packages/*/src/content
    # matches at any depth for its `*`), and set -f keeps them from expanding
    # against the filesystem in the `for` loops. An exclude ending in / is a
    # directory: it matches that directory at the top or at any depth.
    _kgp_in_scope() {
      local p="$1" ext r x
      ext="${p##*.}"
      [ "$ext" = "$p" ] && return 1
      case "$_KGP_EXTS" in *" $ext "*) ;; *) return 1 ;; esac
      case "$p" in
        *.test.*|*.spec.*|*.d.ts) return 1 ;;
        __tests__/*|*/__tests__/*|__fixtures__/*|*/__fixtures__/*) return 1 ;;
        generated/*|*/generated/*|dist/*|*/dist/*|build/*|*/build/*) return 1 ;;
      esac
      set -f
      for x in $_KGP_EXCL; do
        case "$x" in
          */) case "$p" in "$x"*|*/"$x"*) set +f; return 1 ;; esac ;;
          *)  case "$p" in $x) set +f; return 1 ;; esac
              case "${p##*/}" in $x) set +f; return 1 ;; esac ;;
        esac
      done
      for r in $_KGP_ROOTS; do
        case "$p" in $r/*) set +f; return 0 ;; esac
      done
      set +f
      return 1
    }

    # --- the staged change set, in scope only (NUL-separated) ---
    _KGP_AM=""; _KGP_RN=""; _KGP_DEL=""
    while IFS= read -r -d '' _kgp_st; do
      _kgp_a=""; _kgp_b=""
      case "$_kgp_st" in
        R*|C*) IFS= read -r -d '' _kgp_a || true; IFS= read -r -d '' _kgp_b || true ;;
        *)     IFS= read -r -d '' _kgp_a || true ;;
      esac
      case "$_kgp_st" in
        R*)
          if _kgp_in_scope "$_kgp_b"; then
            _KGP_AM="${_KGP_AM}${_kgp_b}
"
            _KGP_RN="${_KGP_RN}${_kgp_a}	${_kgp_b}
"
          elif _kgp_in_scope "$_kgp_a"; then
            _KGP_DEL="${_KGP_DEL}${_kgp_a}
"
          fi
          ;;
        C*) _kgp_in_scope "$_kgp_b" && _KGP_AM="${_KGP_AM}${_kgp_b}
" ;;
        D)  _kgp_in_scope "$_kgp_a" && _KGP_DEL="${_KGP_DEL}${_kgp_a}
" ;;
        *)  _kgp_in_scope "$_kgp_a" && _KGP_AM="${_KGP_AM}${_kgp_a}
" ;;
      esac
    done < <(git diff --cached -M --name-status -z 2>/dev/null)

    if [ -z "$_KGP_ROOTS" ] || [ "$_KGP_EXTS" = "  " ]; then
      echo "Advisory: KG product-graph gate is inert — coverage.yaml declares no roots or no extensions, so no file is in scope. Declare them (block '  - src/app' or inline [src/app, src/components])." >&2
      warn "kg_product_inert"
    fi

    if [ -n "$_KGP_AM$_KGP_DEL" ]; then
      # --- exemption matrix: any hit → advisory, never block ---
      _KGP_EXEMPT=""
      _KGP_STYPE=$(get_session_type 2>/dev/null || echo "unknown")
      if [ "$_KGP_STYPE" = "audit" ]; then
        _KGP_EXEMPT="audit_session"
      elif [ "$_KGP_STYPE" = "taskgroup" ] && ls "$REPO_ROOT/.claude/.state/tg-"*"-brief-"*".kg-delta.yaml" > /dev/null 2>&1; then
        _KGP_EXEMPT="parallel_tg_delta"
      elif [ "${REPO_OS_SKIP_KG_GATE:-0}" = "1" ]; then
        if [ "$IS_NO_REVIEW_BACKSTOP" = false ]; then
          log_override "pre-commit-gates" "REPO_OS_SKIP_KG_GATE"
          _KGP_EXEMPT="skip_kg_gate_override"
        else
          log_override "pre-commit-gates" "REPO_OS_SKIP_KG_GATE_IGNORED_HEADLESS"
          echo "Advisory: REPO_OS_SKIP_KG_GATE=1 is ignored in headless/auto mode — the KG product-graph gate is still enforced." >&2
        fi
      fi

      _KGP_IDX=$(mktemp "${TMPDIR:-/tmp}/kg-index-graph.XXXXXX"); _KG_TMPFILES="$_KG_TMPFILES $_KGP_IDX"
      _KGP_GRAPH_STATE="none"
      if _kg_index_graph "$_KGP_IDX"; then
        _KGP_GRAPH_STATE="index"
      elif git cat-file -e "HEAD:$_KG_GRAPH_REL" 2>/dev/null; then
        _KGP_GRAPH_STATE="deleted"
      fi

      _KGP_MSGS=""
      _KGP_COMMITTED_INVALID=false
      _kgp_say() { _KGP_MSGS="${_KGP_MSGS}         - $1
"; }

      if [ -n "$_KGP_EXEMPT" ]; then
        echo "Advisory: KG product-graph gate exempt ($_KGP_EXEMPT) — product-graph.yaml was not checked for this commit's product files." >&2
        warn "kg_product_advisory"
        log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "warn" "$START_MS" "kg_product_exempt" "$_KGP_EXEMPT"
      elif [ "$_KGP_COV_STATE" = "deleted" ]; then
        _kgp_say "this commit deletes docs/ai/knowledge-graph/coverage.yaml while changing files it puts in scope — commit the deletion on its own, or keep the file"
      elif [ "$_KGP_GRAPH_STATE" = "deleted" ]; then
        _kgp_say "this commit deletes docs/ai/knowledge-graph/product-graph.yaml while changing product files in coverage.yaml's scope — restore it"
      elif [ "$_KGP_GRAPH_STATE" = "none" ]; then
        echo "Advisory: KG product-graph gate — coverage.yaml is declared but docs/ai/knowledge-graph/product-graph.yaml does not exist, so these product files were not checked. NEXT: bash .claude/tools/kg-seed.sh --target product, describe the nodes, then git add docs/ai/knowledge-graph/product-graph.yaml." >&2
        log_override "pre-commit-gates" "kg-product-graph-absent"
        warn "kg_product_graph_absent"
      elif [ "$_KG_GRAPH_INVALID" = true ]; then
        :   # already blocked by the schema gate above, with the real error
      elif ! bash "$_KG_VALIDATOR" --strict --file "$_KGP_IDX" > /dev/null 2>&1; then
        # Not staged, so the schema gate did not run — but the committed graph
        # itself is broken, and coverage read from it would be fiction.
        echo "GATE-RECOVERABLE: KG product-graph — product-graph.yaml (as committed) fails kg-validate.sh --strict, so coverage cannot be judged. NEXT: bash .claude/tools/kg-validate.sh --strict, fix it, then git add docs/ai/knowledge-graph/product-graph.yaml." >&2
        _KGP_COMMITTED_INVALID=true
        block "kg_product_graph_invalid"
        log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "kg_product_graph_invalid"
      else
        # One record per node: path<TAB>status<TAB>description. Reads what the
        # validator accepts: double- or single-quoted or bare scalars, trailing
        # comments on bare ones, and folded/literal (>-, |) descriptions. This
        # is a second reader of the same grammar kg-validate.sh checks (see its
        # "Grammar contract" header): change one, check the other.
        _KGP_NODES=$(awk '
          function val(s,  v) {
            v = s; sub(/^[^:]*:[[:space:]]*/, "", v)
            if (v ~ /^"/)      { sub(/^"/, "", v); sub(/"[[:space:]]*(#.*)?$/, "", v) }
            else if (v ~ /^'\''/) { sub(/^'\''/, "", v); sub(/'\''[[:space:]]*(#.*)?$/, "", v) }
            else               { sub(/[[:space:]]+#.*$/, "", v); sub(/[[:space:]]+$/, "", v) }
            return v
          }
          function flush() { if (inode && path != "") printf "%s\t%s\t%s\n", path, status, desc; inode = 0; inblock = 0; path = status = desc = "" }
          /^edges:/ { flush(); exit }
          /^  - id: / { flush(); inode = 1; next }
          inblock && /^      / { line = $0; sub(/^[[:space:]]+/, "", line); desc = (desc == "") ? line : desc " " line; next }
          { inblock = 0 }
          inode && /^    path:/   { path = val($0) }
          inode && /^    status:/ { status = val($0) }
          inode && /^    description:/ {
            d = val($0)
            if (d ~ /^[>|][-+]?$/) { desc = ""; inblock = 1 } else desc = d
          }
          END { flush() }' "$_KGP_IDX")

        # The path goes through ENVIRON, not `awk -v`, which would interpret a
        # backslash in it and never match the node.
        _kgp_live_rows() { printf '%s\n' "$_KGP_NODES" | KGP_P="$1" awk -F'\t' '$1 == ENVIRON["KGP_P"] && $2 != "stale"'; }

        while IFS= read -r _kgp_p; do
          [ -n "$_kgp_p" ] || continue
          _kgp_rows=$(_kgp_live_rows "$_kgp_p")
          if [ -z "$_kgp_rows" ]; then
            _kgp_say "$_kgp_p has no node (a stale one does not count) — add one (bash .claude/tools/kg-cover.sh --target product $_kgp_p scaffolds it), then describe it"
            continue
          fi
          _kgp_desc=$(printf '%s\n' "$_kgp_rows" | head -1 | cut -f3)
          if [ "$_kgp_desc" = "Product source file" ]; then
            _kgp_say "$_kgp_p has a node, but its description is the seeder default \"Product source file\" — say what the file does"
          elif [ "${#_kgp_desc}" -lt 20 ]; then
            _kgp_say "$_kgp_p has a node, but its description (\"$_kgp_desc\") is under 20 characters — say what the file does"
          fi
        done <<EOF
$_KGP_AM
EOF
        while IFS="$(printf '\t')" read -r _kgp_old _kgp_new; do
          [ -n "$_kgp_old" ] || continue
          if [ -n "$(_kgp_live_rows "$_kgp_old")" ]; then
            _kgp_say "$_kgp_old was renamed to $_kgp_new, but a node still points at $_kgp_old — update that node's path (do not add a second node), or mark it status: stale"
          fi
        done <<EOF
$_KGP_RN
EOF
        while IFS= read -r _kgp_p; do
          [ -n "$_kgp_p" ] || continue
          if [ -n "$(_kgp_live_rows "$_kgp_p")" ]; then
            _kgp_say "$_kgp_p was deleted, but its node is still active — remove the node or mark it status: stale"
          fi
        done <<EOF
$_KGP_DEL
EOF

        # FRESH: the graph staged with this commit, or this session's marker.
        if ! printf '%s\n' "$_KGP_NAMES" | grep -qxF "$_KG_GRAPH_REL" \
           && ! _validate_state_session_id "$STATE_DIR/kg-updated"; then
          _kgp_say "product files changed but product-graph.yaml is not staged and this session has no kg-updated marker — refresh the touched nodes (last_verified, description)"
        fi
      fi

      if [ -n "$_KGP_MSGS" ]; then
        echo "GATE-RECOVERABLE: KG product-graph — this commit's product files and product-graph.yaml disagree:" >&2
        printf '%s' "$_KGP_MSGS" >&2
        echo "       NEXT: fix the above, then git add docs/ai/knowledge-graph/product-graph.yaml and retry. (override: REPO_OS_SKIP_KG_GATE=1, interactive only)" >&2
        if [ "$IS_NO_REVIEW_BACKSTOP" = true ]; then
          _KGP_ESC_DIR="$(get_escalations_dir)"
          if [ -d "$_KGP_ESC_DIR" ]; then
            _KGP_ESC_SID="${REPO_OS_SESSION_ID:-$(date -u +%Y%m%d-%H%M%S)}"
            printf 'escalation:\n  id: "esc-%s-%s"\n  queue_entry_id: "%s"\n  type: "gate-failure"\n  severity: "blocking"\n  phase_at_exit: "commit"\n  tag_at_exit: "agent"\n  message: "KG product-graph gate blocked — product files and product-graph.yaml disagree"\n  created_at: "%s"\n  resolved: false\n  resolution: ""\n' \
              "$_KGP_ESC_SID" "$(date -u +%Y%m%d-%H%M%S)" "$_KGP_ESC_SID" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
              > "$_KGP_ESC_DIR/kg-product-fail-$(date -u +%Y%m%d-%H%M%S).yaml" 2>/dev/null || true
          fi
        fi
        block "kg_product_violation"
        log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "block" "$START_MS" "kg_product_violation"
      elif [ -z "$_KGP_EXEMPT" ] && [ "$_KGP_GRAPH_STATE" = "index" ] \
           && [ "$_KG_GRAPH_INVALID" = false ] && [ "$_KGP_COMMITTED_INVALID" = false ]; then
        # The marker means "this session's graph agreed with its product files".
        # Never written for an exempt, graph-less, or invalid-graph commit.
        _KGP_SID="$(peek_session_id "$REPO_ROOT")"
        printf 'timestamp: %s\nsession_id: %s\nresult: PASSED\n' \
          "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$_KGP_SID" > "$STATE_DIR/kg-updated" 2>/dev/null || true
        log_hook_event "pre-commit-gates" "PreToolUse" "Bash" "allow" "$START_MS" "kg_product_passed"
      fi
      rm -f "$_KGP_IDX"
    fi
  fi
  rm -f "$_KGP_COV"
fi

# ============================================================
# Evidence Manifest Integrity Check (advisory — never blocks)
# Runs after all gates so functional-verified is already written (A3.4).
# Gated on SKIP_STATE to mirror the state-check block above.
# ============================================================
if [ "$SKIP_STATE" = false ]; then
  compare_manifest 2>&1 | grep -v '^$' >&2 || true
fi

# ============================================================
# Final exit
# ============================================================
if [ "$FAILED" -ne 0 ]; then
  _blocked
fi

REASON="pass"
[ "${REPO_OS_RECOVER:-0}" = "1" ] && REASON="recover_override"
[ -n "$WARN_REASONS" ] && REASON="${REASON:+$REASON }$WARN_REASONS"
_finish "$REASON"
