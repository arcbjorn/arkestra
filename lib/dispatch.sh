# shellcheck shell=bash
# =====================================================================
# `arkestra dispatch <role> "<task>"` — the ORCHESTRATOR uses this to run a
# real headless task in a role's pane. Looks up the pane+model from PANES.md,
# sends the headless command (which writes .agent-out/<role>.done on exit).
# =====================================================================

EFFORT=""      # how hard the worker should think, for this dispatch (see effort_for)
CHAIN=""       # who may do the task, for this dispatch (see chain_for)
SWITCHED=""    # why the first of them is not the one the pane stands for
CHECK=""       # a command that must succeed after the run, for this dispatch
WAITS=""       # `dispatch --wait`: the result is waited for right away
DISPATCHED=0   # ... and this is its exit code

# one_dispatch <out> — wait for our turn. A dispatch looks whether pane and files are free, and
# marks them as taken up to a second later; to another one in between they would look free as
# well. The lock is a link that "points" to the process which holds it: made in one step, and
# it tells whether its owner is still there.
LOCK=""
one_dispatch() {
  local lock="$1/.dispatching" i=0 pid
  until ln -sn "$$" "$lock" 2>/dev/null; do
    pid=$(readlink "$lock" 2>/dev/null || true)
    if [ -n "$pid" ] && ! supervisor_alive "$pid"; then
      [ "$(readlink "$lock" 2>/dev/null || true)" != "$pid" ] || rm -f "$lock"
      continue
    fi
    i=$((i+1)); [ "$i" -le 300 ] || die "another command has been changing this team for a minute — nothing done; try again"
    sleep 0.2
  done
  LOCK="$lock"; trap next_dispatch EXIT
}
next_dispatch() { [ -z "$LOCK" ] || rm -f "$LOCK"; LOCK=""; }

cmd_dispatch() {
  local role="" task="" waits="" effort=""
  # the options count wherever they stand: leads put them before the task and after it
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --wait)   waits=1 ;;
      --check)  shift; CHECK="${1:-}"; [ -n "$CHECK" ] || die "--check needs a command" ;;
      --effort) shift; effort="${1:-}"
                is_effort "$effort" || die "--effort is $EFFORTS" ;;
      *) if [ -n "$role" ]; then task="$task${task:+ }$1"
         else case "$1" in -*) die "dispatch: unknown option '$1'" ;; esac; role="$1"; fi ;;
    esac
    [ "$#" -eq 0 ] || shift
  done
  [ -n "$role" ] && [ -n "$task" ] || die "dispatch [--wait] [--check \"<command>\"] [--effort low|medium|high|xhigh] <role> \"<task>\""
  role=$(role_id "$role")
  local repo; repo=$(git rev-parse --show-toplevel 2>/dev/null) || die "not in a git repo"
  local out="$repo/.agent-out"
  [ ! -f "$out/PANES.md" ] || one_dispatch "$out"
  local line; line=$(awk -v r="$role" '$1==r{print; exit}' "$out/PANES.md" 2>/dev/null || true)
  if [ -z "$line" ] && is_role "$role" && [ -s "$out/PANES.md" ]; then
    die "the $(role_name "$role") is not on this team — nothing dispatched. If the user wants it: $INVOKE add $role"
  fi
  [ -n "$line" ] || die "role '$role' not found in PANES.md (is the team running?)"
  local pane harness model
  pane=$(echo "$line"    | sed -E 's/.*pane=([^ ]+).*/\1/')
  harness=$(echo "$line" | sed -E 's/.*harness=([^ ]+).*/\1/')
  model=$(echo "$line"   | sed -E 's/.*model=(.+)$/\1/')   # model is last; may contain spaces
  # Two writers in one tree ruin each other's work. A lead that is woken, not blocked, is
  # free to start one too early.
  if in_lead && writes "$role"; then
    local w; w=$(writer_at_work "$role" "$out")
    [ -z "$w" ] || die "the $(role_name "$w") is still working on the shared files — nothing dispatched, as the $(role_name "$role") would write there too; dispatch again once that result is there"
  fi
  # committing and pushing takes the user's keys and logins
  if [ "$role" = git ]; then local ARKESTRA_PRIVATE=show COMMITS=1; fi
  CHAIN=$(chain_for "$role" "$harness" "$model" "$out" "$effort")
  local own cli="$harness" was="$model"
  read -r harness own model <<EOF
$CHAIN
EOF
  EFFORT="${own#-}"
  if [ "$cli $was" != "$harness $model" ]; then
    SWITCHED="to $harness · $model, as $cli failed $(awk -F '\t' -v c="$cli" -v m="$was" -v now="$(date +%s)" '
      $2==c && $3==m { l = int((now - $1) / 60 + 1) " min ago: " $4 } END { print l }' "$out/.down")"
  fi
  if [ -n "$effort" ] && [ -z "$(harness_spec "$harness" effort x)" ]; then
    printf "  ${YELLOW}!${NC} %s cannot be told how hard to think — --effort does nothing here\n" "$harness" >&2
  fi
  WAITS="$waits"
  case "$pane" in
    block:*) rex_dispatch "$role" "$pane" "$harness" "$model" "$task" "$out" ;;
    *)       tmux_dispatch "$role" "$pane" "$harness" "$model" "$task" "$out" ;;
  esac
  next_dispatch
  [ "$role" = git ] || map_hint "$task" "$out"
  if [ -n "$waits" ]; then cmd_wait "$role" || DISPATCHED=$?; fi
}

# compose_task <role> <task> — the text a worker is actually given: the task, the
# commit contract for the git role, and the SUMMARY request every result needs.
compose_task() {
  local role="$1" task="$2"
  # GIT ROLE: the worker has no /commit slash-command, and the orchestrator must
  # NOT reason about messages/branches. So we bake the commit contract into the
  # task here: ONE commit per file/folder (NOT git add -A into one lump),
  # single-line conventional message, <=50 chars, NO body/description.
  local ftask="$task"
  if [ "$role" = git ]; then
    ftask="$task

COMMIT RULE (follow exactly; do NOT think, just apply):
- Commit ONLY the files the task names, if it names any. Leave every other change as it is: do not commit, stash, discard or reset it.
- ONE commit per file OR per folder. NEVER lump everything into a single commit. Do NOT 'git add -A' then commit once.
- A folder may be one commit ONLY if every file in it is the exact same change (e.g. a rename); otherwise commit file by file.
- For each: stage just that file/folder (git add <path>) then commit it before staging the next.
- Message format: <type>(<scope>): <description>  — types: feat fix docs style ref test chore
- SINGLE LINE ONLY. No body, no description, no extra paragraphs. Max 50 chars total. Lowercase. No trailing period.
- Use: git commit -m \"<message>\"  (one -m only; never a second -m or a heredoc body)."
  fi
  # A reader's answer is its work, and the lead gets it word for word.
  if ! writes "$role"; then
    ftask="$ftask

Your last message is handed on as it is, so put everything you found into it: the most important first, with file:line, no more than about 60 lines."
  fi
  if [ -n "$CHECK" ]; then
    ftask="$ftask

When you are finished, this command is run to check your work, and it must succeed: $CHECK"
  fi
  # ask the worker to end with a one-line summary so .done carries a real signal.
  ftask="$ftask

When done, print a final line starting with SUMMARY: that states in <=15 words what you changed or found. If you could not do the task, make that line \"SUMMARY: NOT DONE: \" and the reason."
  printf '%s' "$ftask"
}

# dispatched <role> <out> — a new run: note when it began, and that nobody knows its result
dispatched() {
  date +%s > "$2/.since-$1"; : > "$2/.open-$1"
  new_run "$@"
}
# reported <role> <out> — now the lead knows
reported() { local f; for f in open wake waker waiter; do rm -f "${2:?}/.$f-$1"; done; }

writes() { case "$1" in coding|impl|git) return 0 ;; *) return 1 ;; esac; }
# writer_at_work <role> <out> — another role that writes and has no result yet
writer_at_work() {
  local r
  for r in $PRIORITY; do
    if [ "$r" != "$1" ] && writes "$r" && [ ! -f "$2/$r.done" ] \
       && { [ -f "$2/.current-$r" ] || [ -f "$2/.block-$r" ]; }; then echo "$r"; return 0; fi
  done
}

# say_dispatched <role> <where> <out> — and what the lead has to do next
say_dispatched() {
  local next="then: $INVOKE wait $1"
  if [ -n "$WAITS" ]; then next="waiting for its result"
  elif wakes_lead "$3"; then
    : > "$3/.wake-$1"
    next="its result will come to you by itself: end your turn, do not wait"
  fi
  limits "$1" "$3"
  printf "${GREEN}dispatched${NC} %s -> %s  ${GRAY}(%s; hung after %ss of silence)${NC}\n" "$(role_name "$1")" "$2" "$next" "$L_STALL"
}
