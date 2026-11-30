# Decision t-0089 — Hardening cleanup: small follow-ups, commits from elsewhere, registry liveness

**Status:** Accepted
**Date:** 2026-11-23
**Files:** `.claude/.automation/lib/project-registry.sh`, `.claude/.automation/lib/milestone-plan.sh`,
`.claude/.automation/lib/work-order-manager.sh`, `.claude/.automation/queue-cli.sh`,
`.claude/hooks/pre-commit-gates.sh`, `.claude/hooks/_branch-name-helper.sh`,
`.claude/hooks/bash-guard.sh`, `.claude/hooks/_analytics-helper.sh`, `AI.md`, `docs/ai/workflow.md`.

## Triggers

- type: file
- path: `\.claude/\.automation/lib/(project-registry|milestone-plan|work-order-manager)\.sh`
- keywords: `git_foreign_commits, _pid_still_ours, _pid_start_time, pid_start, _pr_file_mode`

## Context

Earlier security reviews left LOW findings on R1 (t-0079), R2 (t-0080), R5 (t-0082) and R6
(t-0083). t-0088 recorded more ways commits from elsewhere reach a work branch without the commit
gate. The session registry's `kill -0` liveness test cannot tell a session's process from an
unrelated one that later got its PID. An orphaned record can then block every write of the next
session on that branch. The operator chose to close all of it in one unit.

## Decision

1. **R1, the project registry.**
   - The registry is rewritten through `mktemp` in its own directory, not the guessable
     `$f.tmp.$$`.
   - It keeps its mode. A new registry gets the mode a plain write would have given it. The mode
     is read with GNU `stat -c` first, then BSD `stat -f`, and checked to be octal.
   - A registry that is a symlink is refused on write, and still read. Before, `mv` replaced the
     link with a regular file and left its target stale.
   - `queue-cli edit` of `project` or `milestone.*` already checks every field before writing
     any. A failed registry auto-add is now reported instead of swallowed.
2. **R2, milestone plans and work orders.**
   - Work orders quote their free-text fields (label, project, milestone name) with the escaping
     queue entries use, and `_load_work_order` unquotes them. Older unquoted files still read.
   - `wo_edit` refuses a value with a newline itself.
   - `milestone_plan_apply` gives each staged file its target's mode before the move, so the
     registry and work orders keep theirs. A mode that cannot be read leaves the staged file as it
     is rather than failing the apply.
   - The two `tr` forks per name are kept. Bash 3.2 has no builtin lowercase, and a
     per-character loop would be slower and harder to read.
3. **R5, the findings file.** The close-commit scan reads `git diff --raw`, so each change
   carries its new mode. `docs/spec/review-findings/*.yaml` must be a plain `100644` file: a
   symlink, an executable or a mode change is refused, with the mode named.
4. **R6, compiled specs.** A close commit may not add a file inside a compiled version that
   already exists in HEAD. A new version is still compile's to add, and `manifest.json` stays
   editable.
5. **Commits from elsewhere (bash-guard Gate 8, work branches only).**
   `git_foreign_commits` in `_branch-name-helper.sh` reads every part of the command, and reads
   each part's arguments as words. Option order, bundled short options (`-fB`), attached values
   (`-Bwork`, `--force-create=work`) and quoting therefore do not hide the start point.
   - **Refused:**
     - `git pull`, unless it is exactly `origin main`.
     - `git rebase`, unless its only upstream is exactly `main` or `origin/main` and it has no
       `--onto`, `--exec`/`-x`, `-i`/`--interactive` or `--root`. `--abort`, `--continue`,
       `--skip` and `--quit` are fine.
     - `git am` (`--abort`, `--quit` and `--skip` are fine).
     - `git update-ref` whose ref (the first argument after any `-m <msg>`) is `refs/heads/*`,
       `HEAD` or `@`, and `git update-ref --stdin`.
     - `git fetch --update-head-ok` / `-u`.
     - Short options are read letter by letter, so bundled forms (`-ix`, `-fu`, `-fq`) count like
       separate flags.
   - **Checked against the branch:** `git reset <target>`, `checkout -B <name> <start>`,
     `switch -C` and `branch -f <name> <start>`.
     - bash-guard asks git once whether the target is a commit and already on the branch. A path
       (`git reset file.txt`) or an own earlier commit is allowed; a commit from another branch is
       refused.
     - A computed target (`$(...)`, `$SHA`) is refused, because it cannot be checked: name the
       commit.
     - A move after an earlier part switched to another branch (`git checkout other &&
       git checkout -B work HEAD`) is refused too, because "already on the branch" cannot be
       judged before the switch runs. `git checkout -b <new>` without a start point does not
       count as a switch.
   - **Same as t-0088:** the same overrides and logging, the same taskgroup-merge exemption, and
     the same "after a switch to main" rule. The refusal points at `merge --no-commit --no-ff` /
     `cherry-pick -n` and a normal commit.
   - `_bnh_parts` now removes quotes around single words before treating quoted text containing a
     space as prose, so `"work" "other"` is two words.
6. **Registry liveness (`_analytics-helper.sh`).**
   - `register_session` records `pid_start`, the process start time in epoch seconds: now minus
     the elapsed time `ps -o etime=` reports (BSD and procps both have it). `lstart` is not used:
     on Linux it is derived from boot time and can shift after an NTP step or a suspend.
   - `_pid_still_ours <pid> <start>` is live only when `kill -0` succeeds and, if a start time was
     recorded, the process's start time is within 10 seconds of it. A reused pid started far later. `sweep_stale_sessions` (all three arms),
     `is_session_active`, `check_session_overlap` and `_session_is_live`'s legacy-sidecar test
     use it, so an orphan whose PID was reused is reaped.
   - `_record_pid_start` reads only the first `pid_start` line, since two hooks of one session
     can both append it.
   - `ps` is refused inside the Bash sandbox, where `init_phase` and so `register_session` often
     run. So `check_session_overlap`, run by the unsandboxed hooks, fills in its own session's
     missing start time the first time it runs.
   - A start time that cannot be read at check time keeps `kill -0`'s answer, so a live session
     is never evicted for want of `ps`. A record written before this change has no start time and
     keeps plain `kill -0`.

## Consequences

- Tests:
  - **registry:** `test-project-registry.sh`;
  - **work orders and modes:** `test-milestone-plan.sh`;
  - **gate-conformance:** findings mode, a compiled-version addition, and the rebase probe;
  - **`test-branch-names.sh`:** the `git_foreign_commits` cases;
  - **layer3:** the reset, `checkout -B`, rebase, pull and `am` refusals against a real second
    branch;
  - **layer1b:** liveness, with the start-time reader stubbed, since `ps` cannot run in the
    sandbox.

## Known limits

- **Liveness depends on `ps`.** It is only as good as `ps` in the hook's environment.
  - Where `ps` is refused everywhere, records keep `kill -0` behaviour.
  - The real `ps` path is exercised only outside the sandbox. The suites test the logic with a
    stub.
- **The t-0087 and t-0088 text-matcher limits** apply to the new refusals too. Hidden git
  commands are not seen.
- **Rebasing the branch's own commits is refused too:** `git rebase -i HEAD~3`, and any
  rebase with `--onto`, `--exec` or `--root`. Only a plain rebase onto main passes. Agents do not
  run interactive rebases; the refusal names the alternatives.
- **Not covered:** `git symbolic-ref HEAD`, `git replay`, `git commit-tree`, and changing a
  remote's URL before `git pull origin main`.
- **`git branch -f <other> <start>`** is judged against the current branch: the start must already
  be on it, so moving a different branch forward to main is refused too. Over-blocking, with the
  usual override.
- **The start time is appended once:** `check_session_overlap` appends `pid_start` to its own
  record instead of rewriting it, since other writers may be updating a live session's record.
  Where `ps` is refused for hooks too, the attempt repeats on each check: a cost, not a fault.
- **Pulls without a named remote:** `git pull` with a configured upstream other than main is
  refused even when it is the branch's own remote copy. Agents do not push work branches, so this
  errs toward refusing.
