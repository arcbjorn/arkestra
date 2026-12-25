# shellcheck shell=bash
# =====================================================================
# `arkestra wait <role>` — BLOCK until the role's .done exists, then print
# its two lines and exit with the worker's own exit code. This is the
# orchestrator's ONE move after dispatch: a single blocking call instead of a
# poll loop in Claude's context (which burns tokens re-reading state). The
# dispatch watchdog guarantees a .done appears within the timeout, so this can
# never hang forever. Output is deliberately tiny and fixed-format.
#   exit 0  -> success   nonzero -> the worker failed   124 -> timed out/hung
#   exit 75 -> (Rex) alive, but waiting for a human to answer it in its pane
# =====================================================================
cmd_wait() {
  local any="" roles="" open="" r one rc=0 repo out
  while [ "$#" -gt 0 ]; do
    case "$1" in --any) any=1 ;; -*) die "wait [--any] [<role>...]" ;; *) roles="$roles $(role_id "$1")" ;; esac; shift
  done
  repo=$(git rev-parse --show-toplevel 2>/dev/null) || die "not in a git repo"
  out="$repo/.agent-out"
  # PANES.md confirms the role is on this team; otherwise there's nothing to wait on.
  for r in $roles; do
    awk -v r="$r" '$1==r{f=1} END{exit !f}' "$out/PANES.md" 2>/dev/null \
      || die "role '$r' not on the running team (no $r line in PANES.md)"
  done
  for r in ${roles:-$PRIORITY}; do [ ! -f "$out/.open-$r" ] || open="$open $r"; done
  if [ -z "$roles" ]; then
    [ -n "$open" ] || die "wait [--any] [<role>...] — nothing to wait for: every result has been reported"
    roles="$open"
  elif [ -n "$any" ] && [ -n "$open" ]; then roles="$open"; fi      # not the same one twice
  # While the lead waits, the hooks keep quiet; what `wait` has reported is old news.
  if wakes_lead "$out"; then for r in $roles; do echo "$$" > "$out/.waiter-$r"; done; fi
  if [ -n "$any" ]; then wait_any "$roles" "$out"; return; fi
  for r in $roles; do
    one=0; await_result "$r" "$out" || one=$?
    if [ "$one" = 0 ]; then reported "$r" "$out"; show_result "$r" "$out" || one=$?; fi
    [ "$rc" != 0 ] || rc="$one"
  done
  return "$rc"
}

# wait_any <roles> <out> — the first of them that has a result, or needs a human
wait_any() {
  local tmp r p rc="" left="" pids=""
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/arkestra.XXXXXX")
  for r in $1; do
    ( rc=0; await_result "$r" "$2" > "$tmp/$r.txt" 2>&1 || rc=$?; echo "$rc" > "$tmp/$r.rc" ) &
    pids="$pids $r:$!"
  done
  while [ -z "$rc" ]; do
    for p in $pids; do
      r="${p%%:*}"
      kill -0 "${p#*:}" 2>/dev/null || { rc=$(cat "$tmp/$r.rc" 2>/dev/null || echo 1); break; }
    done
    [ -n "$rc" ] || sleep 0.2
  done
  for p in $pids; do
    [ "${p%%:*}" != "$r" ] || continue
    left="$left${left:+, }$(role_name "${p%%:*}")"
    kill "${p#*:}" 2>/dev/null || true; wait "${p#*:}" 2>/dev/null || true
  done
  cat "$tmp/$r.txt" >&2
  rm -rf "${tmp:?}"
  if [ "$rc" = 0 ]; then reported "$r" "$2"; show_result "$r" "$2" || rc=$?; fi
  [ -z "$left" ] || printf "  ${GRAY}no result yet: %s (then: %s wait --any)${NC}\n" "$left" "$INVOKE"
  return "$rc"
}

# wakes_lead <out> — does a result come to the lead by itself? Only to a Claude lead, and
# only if its hooks run.
wakes_lead() { [ "${ARKESTRA_ORCH:-}" = claude ] && [ -f "$1/.wakes" ]; }

# cmd_wake <role> — not a command for people: the Claude lead's hooks run it (see
# lead_settings). Waits for the role's result in the background and hands it over.
#   .wake-<role>    there is something to wait for. Holds the question that the lead has
#                   been told about already, if its worker is waiting for a human
#   .waker-<role>   pid of the watcher whose word counts; gone once the lead knows
#   .waiter-<role>  pid of a `wait` that the lead runs itself
# Exit code 2 wakes the lead; anything else is silent.
cmd_wake() {
  local role="${1:-}" out told text rc=0
  out="$(git rev-parse --show-toplevel 2>/dev/null)/.agent-out"
  # several hooks may look at once; whoever gets to rename the file is the one
  mv "$out/.wake-$role" "$out/.wake-$role.$$" 2>/dev/null || return 0
  told=$(cat "$out/.wake-$role.$$"); rm -f "$out/.wake-$role.$$"
  echo "$$" > "$out/.waker-$role"
  while [ -n "$told" ] && [ ! -f "$out/$role.done" ] && [ "$(cat "$out/$role.blocked" 2>/dev/null)" = "$told" ]; do sleep 1; done

  text=$(await_result "$role" "$out" 2>&1) || rc=$?
  if [ "$rc" != 0 ] && [ "$rc" != 75 ]; then return 0; fi                    # the team was stopped
  if [ "$(cat "$out/.waker-$role" 2>/dev/null)" != "$$" ]; then return 0; fi     # already known, or replaced
  if supervisor_alive "$(cat "$out/.waiter-$role" 2>/dev/null || true)"; then return 0; fi
  rm -f "$out/.waker-$role"
  lead_runs "$out" || return 0      # it is gone, and `restore` lets the next one know
  if [ "$rc" = 0 ]; then rm -f "$out/.open-$role"; text=$(show_result "$role" "$out" 2>&1) || true; fi
  printf '%s\n' "$text" | sed "s/$(printf '\033')\[[0-9;]*m//g" >&2
  return 2
}

# await_result <role> <out> — block until it is there, or return 75: waits for a human.
# Block in this subprocess — NOT in the orchestrator's context. The watchdog writes a 124
# sentinel if the worker hangs, so this is bounded.
await_result() {
  if grep -q "^$1 .*pane=block:" "$2/PANES.md"; then rex_wait "$1" "$2"
  else tmux_wait "$1" "$2"; fi
}

# read_result <role> <out> — sets R_CODE and R_SUM from .done, and R_WORD, what to call it.
# A worker that says "NOT DONE" has ended well, but its task is not done: that is a failure.
read_result() {
  R_CODE=$(sed -n 1p "$2/$1.done" 2>/dev/null); R_CODE="${R_CODE:-1}"
  R_SUM=$(sed -n 2p "$2/$1.done" 2>/dev/null)
  case "$R_CODE:$R_SUM" in
    [01]:"NOT DONE"*) R_CODE=1; R_WORD="NOT DONE"; R_SUM=$(printf '%s' "$R_SUM" | sed 's/^NOT DONE[: -]*//') ;;
    0:*)           R_WORD="done" ;;
    124:BLOCKED:*) R_WORD="BLOCKED ON A PROMPT" ;;
    124:*)         R_WORD="TIMED OUT/HUNG" ;;
    *) if sed 1,2d "$2/$1.done" 2>/dev/null | grep -q '^check: FAILED'; then R_WORD="CHECK FAILED"
       else R_WORD="FAILED (exit $R_CODE)"; fi ;;
  esac
}

# show_result <role> <out> — tell it in a few lines, and return the worker's exit code
show_result() {
  local role="$1" out="$2" log=".agent-out/$1.out" name; name=$(role_name "$1")
  read_result "$role" "$out"
  if [ "$R_CODE" = 0 ]; then
    printf "${GREEN}✓ %s done${NC}  %s\n" "$name" "$R_SUM"
    sed -e 1,2d -e 's/^/  /' "$out/$role.done"
    writes "$role" || show_answer "$role" "$out"
    return 0
  fi
  {
    printf "${RED}✗ %s %s${NC}  %s\n" "$name" "$R_WORD" "$R_SUM"
    sed -e 1,2d -e 's/^/  /' "$out/$role.done"
    [ "$R_WORD" != "CHECK FAILED" ] || log=".agent-out/$role.check"
    # They need different responses from the lead: a prompt no headless worker can answer,
    # and everything else.
    if [ "$R_WORD" = "BLOCKED ON A PROMPT" ]; then
      printf "  ${YELLOW}↳ The worker is waiting for input nobody can give. Tell the user what to approve (check the %s pane); retrying the same task will block again.${NC}\n" "$name"
    elif [ "${ARKESTRA_ORCH:-}" = codex ]; then
      printf "  ${YELLOW}↳ Decide next step: inspect %s, retry narrower, swap model, or ask.${NC}\n" "$log"
    else
      printf "  ${YELLOW}↳ HALT: do NOT do this work yourself. Report it; inspect %s only if needed.${NC}\n" "$log"
    fi
  } >&2
  # exit code mirrors the worker so a caller (or the orchestrator) can branch on it.
  return "$R_CODE"
}

# show_answer <role> <out> — what a reader found, in full: that is its work, and 15 words
# do not hold it. Asking for a file costs the lead another request, so a long answer is
# all that is left in one.
show_answer() {
  local f="$2/$1.answer.md" n
  if [ ! -f "$f" ]; then [ ! -f "$2/$1.out" ] || cp "$2/$1.out" "$f"; fi      # a CLI without events
  n=$(grep -c '[^[:space:]]' "$f" 2>/dev/null) || return 0
  [ "$n" -gt 1 ] || return 0
  if [ "$(size_of "$f")" -le 6000 ]; then
    printf "\nThe %s's answer, in full (also in .agent-out/%s.answer.md):\n\n" "$(role_name "$1")" "$1"; cat "$f"
  else
    printf "  its answer, %s lines: .agent-out/%s.answer.md\n" "$n" "$1"
  fi
}
