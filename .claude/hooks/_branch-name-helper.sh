#!/usr/bin/env bash
# _branch-name-helper.sh — the one list of valid branch names, and what a bad
# name should have been (Decision t-0088).
#
# bash-guard checks a name when an agent creates the branch; the push gate's
# B1 checks the branch being pushed. Both read the list here, so they cannot
# disagree. Valid: feature/<x>, fix/<x>, hotfix/<x>, release/<x>,
# experiment/<x>, live-editor-N (digits). main is not a work branch name.
#
# Bash 3.2, builtins only (no external commands).

BRANCH_NAME_PREFIXES="feature/, fix/, hotfix/, release/, experiment/, live-editor-N (digits only)"

# branch_name_valid <name> — 0 when the name follows the convention.
branch_name_valid() {
  local name="${1:-}" n
  case "$name" in
    feature/?*|fix/?*|hotfix/?*|release/?*|experiment/?*) return 0 ;;
    live-editor-?*)
      n="${name#live-editor-}"
      case "$n" in *[!0-9]*) return 1 ;; esac
      return 0 ;;
  esac
  return 1
}

# branch_name_suggest <name> — prints the valid name to use instead. The first
# path segment decides the category and the rest is kept; a name with no
# recognised category keeps all of itself under feature/.
branch_name_suggest() {
  local name="${1:-}" first="" rest
  case "$name" in
    */*) first="${name%%/*}"; rest="${name#*/}" ;;
    *) rest="$name" ;;
  esac
  [ -n "$rest" ] || rest="work"
  case "$first" in
    feature|fix|hotfix|release|experiment) printf '%s/%s\n' "$first" "$rest" ;;
    feat*) printf 'feature/%s\n' "$rest" ;;
    bug*|fix*) printf 'fix/%s\n' "$rest" ;;
    hot*) printf 'hotfix/%s\n' "$rest" ;;
    spike|poc|proto*|exp*|try) printf 'experiment/%s\n' "$rest" ;;
    rel*) printf 'release/%s\n' "$rest" ;;
    *) printf 'feature/%s\n' "${name:-work}" ;;
  esac
}

# --- Reading a command (Decision t-0088) ---
# _bnh_parts <command text> prints the command's parts, one per line, in order:
# a backslash-newline is joined, quoted text containing a space becomes Q (so
# a -m "message", an echo or a heredoc line that mentions git is not read as a
# command), # comments are dropped, and ; & | ( ) a backtick and newlines
# separate parts. Quotes around a single word are kept for the parsers.
_bnh_parts() {
  local t="${1:-}" re nl=$'\n'
  t="${t//\\${nl}/ }"
  # Quoted text that runs is unwrapped first, so its commands are still read:
  # the string after sh -c / bash -c / zsh -c, and a quoted $( ) or backtick.
  re="((^|[[:space:];&|(])(ba|z)?sh[[:blank:]]+-c[[:blank:]]+)(\"([^\"]*)\"|'([^']*)')"
  while [[ "$t" =~ $re ]]; do t="${t/"${BASH_REMATCH[4]}"/ ${BASH_REMATCH[5]}${BASH_REMATCH[6]} }"; done
  re="(\"([^\"]*(\\\$\\(|\`)[^\"]*)\")"
  while [[ "$t" =~ $re ]]; do t="${t/"${BASH_REMATCH[1]}"/ ${BASH_REMATCH[2]} }"; done
  # Quotes around a single word go first, so `"work" "other"` is two words and
  # not one quoted span " " between them (t-0089).
  re="(^|[[:space:]=])(\"([^\"[:space:]]*)\"|'([^'[:space:]]*)')"
  while [[ "$t" =~ $re ]]; do t="${t/"${BASH_REMATCH[1]}${BASH_REMATCH[2]}"/${BASH_REMATCH[1]}${BASH_REMATCH[3]}${BASH_REMATCH[4]}}"; done
  re="(\"[^\"]*[[:space:]][^\"]*\"|'[^']*[[:space:]][^']*')"
  while [[ "$t" =~ $re ]]; do t="${t/"${BASH_REMATCH[1]}"/Q}"; done
  re="(^|[[:space:]])(#[^${nl}]*)"
  while [[ "$t" =~ $re ]]; do t="${t/"${BASH_REMATCH[2]}"/}"; done
  t="${t//;/$nl}"; t="${t//&/$nl}"; t="${t//|/$nl}"
  t="${t//(/$nl}"; t="${t//)/$nl}"; t="${t//\`/$nl}"
  printf '%s\n' "$t"
}

# The start of a git invocation within one part, through git's global options
# (_GCH_OPT from _git-command-helper.sh, which must be sourced first).
_bnh_lead() {
  printf '%s' "(^|[[:space:]/\"'\\\\])git[\"']?([[:space:]]+${_GCH_OPT})*[[:space:]]+[\"']?"
}

# branch_created_name <command text> — prints every branch the command would
# create, one per line, in order:
#   checkout [flags] -b|-B|--orphan <name>    switch [flags] -c|-C|--create|--force-create <name>
#   worktree add [args] -b|-B <name>           branch <name>   (the name alone, no flags)
# Anything else, including git branch with flags or a start point, prints nothing.
_BNH_NAME="[\"']?([^[:space:]\"'-][^[:space:]\"']*)[\"']?"
_BNH_FLAGS="([[:blank:]]+-[^[:space:]]+)*"
branch_created_name() {
  local part lead re
  [ -n "${1:-}" ] && [ -n "${_GCH_OPT:-}" ] || return 0
  lead="$(_bnh_lead)"
  while IFS= read -r part; do
    [ -n "$part" ] || continue
    re="${lead}checkout[\"']?${_BNH_FLAGS}[[:blank:]]+(-b|-B|--orphan)[[:blank:]]+${_BNH_NAME}"
    if [[ "$part" =~ $re ]]; then printf '%s\n' "${BASH_REMATCH[${#BASH_REMATCH[@]}-1]}"; continue; fi
    re="${lead}switch[\"']?${_BNH_FLAGS}[[:blank:]]+(-c|-C|--create|--force-create)[[:blank:]=]+${_BNH_NAME}"
    if [[ "$part" =~ $re ]]; then printf '%s\n' "${BASH_REMATCH[${#BASH_REMATCH[@]}-1]}"; continue; fi
    # worktree add takes its path before or after -b: allow any arguments first.
    re="${lead}worktree[\"']?[[:blank:]]+add([[:blank:]]+[^[:space:]]+)*[[:blank:]]+(-b|-B)[[:blank:]]+${_BNH_NAME}"
    if [[ "$part" =~ $re ]]; then printf '%s\n' "${BASH_REMATCH[${#BASH_REMATCH[@]}-1]}"; continue; fi
    re="${lead}branch[\"']?[[:blank:]]+${_BNH_NAME}[[:blank:]]*$"
    if [[ "$part" =~ $re ]]; then printf '%s\n' "${BASH_REMATCH[${#BASH_REMATCH[@]}-1]}"; fi
  done <<EOF
$(_bnh_parts "$1")
EOF
  return 0
}

# git_commit_bypass <command text> — prints merge, cherry-pick or revert when
# the text runs one that would make its own commit, so the commit gate never
# sees the content (it checks a staged diff, empty before these run). Prints
# nothing for the forms that leave the result for a normal commit or make no
# commit: --no-commit / -n, --squash, --abort, --quit, --skip, and a merge of
# exactly main or origin/main (the base branch, gated already). --continue
# makes the commit, so it counts. (_git-command-helper.sh must be sourced.)
#
# Every part of the command is read, in order (_bnh_parts), so a harmless
# first merge cannot hide a committing second one, and a comment or a quoted
# message cannot supply the flag. A merge after the same command has switched
# to main (`git checkout main && git merge --ff-only x`, the documented
# non-worktree close) is left to bash-guard's merge-on-main rules.
git_commit_bypass() {
  local part lead re args sub on_main=false
  [ -n "${1:-}" ] && [ -n "${_GCH_OPT:-}" ] || return 0
  lead="$(_bnh_lead)"
  while IFS= read -r part; do
    [ -n "$part" ] || continue
    re="${lead}(checkout|switch)[\"']?([[:blank:]].*)?$"
    if [[ "$part" =~ $re ]]; then
      args=" ${BASH_REMATCH[${#BASH_REMATCH[@]}-1]} "
      args="${args//\"/}"; args="${args//\'/}"
      case "$args" in
        *" -- "*) ;;   # restores files; the branch does not change
        *) if [[ "$args" =~ ^([[:blank:]]+-[^[:space:]]+)*[[:blank:]]+main[[:blank:]]*$ ]]; then
             on_main=true
           else
             on_main=false
           fi ;;
      esac
      continue
    fi
    for sub in merge cherry-pick revert; do
      re="${lead}${sub}[\"']?([[:blank:]].*)?$"
      [[ "$part" =~ $re ]] || continue
      [ "$on_main" = false ] || break
      args=" ${BASH_REMATCH[${#BASH_REMATCH[@]}-1]} "
      args="${args//\"/}"; args="${args//\'/}"
      case "$args" in
        *" --no-commit "*|*" --squash "*|*" --abort "*|*" --quit "*|*" --skip "*) break ;;
      esac
      if [ "$sub" = merge ]; then
        re="^([[:blank:]]+(-[^[:space:]]+|Q))*[[:blank:]]+(origin/)?main([[:blank:]]+(-[^[:space:]]+|Q))*[[:blank:]]*$"
      else
        re="[[:blank:]]-n[[:blank:]]"
      fi
      if [[ "$args" =~ $re ]]; then break; fi
      printf '%s\n' "$sub"
      return 0
    done
  done <<EOF
$(_bnh_parts "$1")
EOF
  return 0
}

# git_foreign_commits <command text> — the other ways commits from elsewhere
# land on a work branch without the commit gate (Decision t-0089). Prints one
# line per finding, in order:
#   pull | rebase | am | update-ref | fetch   — refused as they stand
#   ref <target>   — reset / checkout -B / switch -C / branch -f to <target>;
#                    the caller refuses it unless <target> is already on the
#                    current branch (or is not a commit, e.g. reset of a file)
#   moved          — the same, after an earlier part switched to another branch:
#                    "already on the branch" can't be judged before it runs
# Not counted: pull from exactly `origin main`; rebase onto exactly main or
# origin/main with no --onto/--exec/-i/--root; rebase/am --abort/--quit/--skip
# (and rebase --continue: the commits are the branch's own); parts after a
# switch to main.
#
# Arguments are read as words (_bnh_words), so option order, bundled short
# options (-fB), attached values (-Bname, --force-create=name) and quoting do
# not hide the start point.
_bnh_words() {   # <args> — sets _BNH_W (array) to the words of the arguments
  _BNH_W=()
  read -r -a _BNH_W <<_BNH_EOF
$1
_BNH_EOF
}
git_foreign_commits() {
  local part lead re args on_main=false moved=false sub i w name start pos cname cstart short _bf
  [ -n "${1:-}" ] && [ -n "${_GCH_OPT:-}" ] || return 0
  lead="$(_bnh_lead)"
  _ref_or_moved() { if [ "$moved" = true ]; then printf 'moved\n'; else printf 'ref %s\n' "$1"; fi; }
  while IFS= read -r part; do
    [ -n "$part" ] || continue
    re="${lead}(checkout|switch)[\"']?([[:blank:]].*)?$"
    if [[ "$part" =~ $re ]]; then
      args="${BASH_REMATCH[${#BASH_REMATCH[@]}-1]}"
      args="${args//\"/}"; args="${args//\'/}"
      _bnh_words "$args"
      case " $args " in *" -- "*) continue ;; esac   # restores files; the branch does not change
      # Force-create: -B/-C (bundled or attached), --force-create[=name].
      name="" start="" pos="" cname="" cstart=""
      i=0
      while [ "$i" -lt "${#_BNH_W[@]}" ]; do
        w="${_BNH_W[i]}"
        case "$w" in
          --force-create=*) name="${w#*=}" ;;
          --force-create) i=$((i + 1)); name="${_BNH_W[i]:-}" ;;
          --create=*|--orphan=*) cname="${w#*=}" ;;
          -b|-c|--create|--orphan) i=$((i + 1)); cname="${_BNH_W[i]:-}" ;;
          --*) ;;
          -*[BC]*)
            if [ "${w##*[BC]}" != "" ]; then name="${w##*[BC]}"; else i=$((i + 1)); name="${_BNH_W[i]:-}"; fi ;;
          -*) ;;
          *) if [ -n "$name" ] && [ -z "$start" ]; then start="$w"
             elif [ -n "$cname" ] && [ -z "$cstart" ]; then cstart="$w"
             elif [ -z "$name" ] && [ -z "$cname" ] && [ -z "$pos" ]; then pos="$w"; fi ;;
        esac
        i=$((i + 1))
      done
      if [ -n "$name" ]; then
        if [ "$on_main" = false ]; then
          if [ -n "$start" ]; then _ref_or_moved "$start"; elif [ "$moved" = true ]; then printf 'moved\n'; fi
        fi
        continue
      fi
      # A new branch moves HEAD only when it starts somewhere else.
      if [ -n "$cname" ]; then
        if [ -n "$cstart" ]; then on_main=false; moved=true; fi
        continue
      fi
      if [ "$pos" = main ]; then on_main=true; moved=false
      elif [ -n "$pos" ] || [[ " $args " == *" --detach "* ]]; then on_main=false; moved=true
      fi
      continue
    fi
    [ "$on_main" = false ] || continue
    for sub in pull rebase am update-ref reset branch fetch; do
      re="${lead}${sub}[\"']?([[:blank:]].*)?$"
      [[ "$part" =~ $re ]] || continue
      args=" ${BASH_REMATCH[${#BASH_REMATCH[@]}-1]} "
      args="${args//\"/}"; args="${args//\'/}"
      _bnh_words "$args"
      # The words that are not options, in order (stopping at --, except for
      # branch, whose names may follow it), and every short-option letter used
      # (so a bundled -xi or -fq is seen like separate flags).
      pos="" short=""
      # ${a[@]+...}: an empty array is "unbound" under set -u in bash 3.2.
      for w in ${_BNH_W[@]+"${_BNH_W[@]}"}; do
        if [ "$w" = "--" ]; then [ "$sub" = branch ] && continue; break; fi
        case "$w" in
          --*) ;;
          -*) short="$short${w#-}" ;;
          *) pos="${pos:+$pos }$w" ;;
        esac
      done
      case "$sub" in
        pull)
          [ "$pos" = "origin main" ] || printf 'pull\n' ;;
        rebase)
          case "$args" in *" --abort "*|*" --quit "*|*" --skip "*|*" --continue "*|*" --edit-todo "*) break ;; esac
          case "$args" in
            *" --onto"*|*" --exec"*|*" --interactive "*|*" --root "*) printf 'rebase\n'; break ;;
          esac
          case "$short" in *x*|*i*) printf 'rebase\n'; break ;; esac
          case "$pos" in main|origin/main) ;; *) printf 'rebase\n' ;; esac ;;
        am)
          case "$args" in *" --abort "*|*" --quit "*|*" --skip "*|*" --show-current-patch"*) break ;; esac
          printf 'am\n' ;;
        update-ref)
          # The ref being updated is the first argument once -m <msg> is
          # skipped; refs fed on stdin cannot be read, so --stdin is refused.
          case "$args" in *" --stdin "*) printf 'update-ref\n'; break ;; esac
          i=0 w=""
          while [ "$i" -lt "${#_BNH_W[@]}" ]; do
            case "${_BNH_W[i]}" in
              -m) i=$((i + 2)); continue ;;
              -*) i=$((i + 1)); continue ;;
            esac
            w="${_BNH_W[i]}"; break
          done
          case "$w" in refs/heads/*|HEAD|@) printf 'update-ref\n' ;; esac ;;
        fetch)
          case "$args" in *" --update-head-ok "*) printf 'fetch\n'; break ;; esac
          case "$short" in *u*) printf 'fetch\n' ;; esac ;;
        reset)
          if [ -n "$pos" ]; then _ref_or_moved "${pos%% *}"
          elif [ "$moved" = true ]; then printf 'moved\n'
          fi ;;
        branch)
          _bf=false
          case " $args " in *" --force "*) _bf=true ;; esac
          case "$short" in *f*) _bf=true ;; esac
          if [ "$_bf" = true ]; then
            case "$pos" in
              *" "*) _ref_or_moved "${pos#* }" ;;
              ?*) [ "$moved" = false ] || printf 'moved\n' ;;
            esac
          fi ;;
      esac
      break
    done
  done <<EOF
$(_bnh_parts "$1")
EOF
  return 0
}
