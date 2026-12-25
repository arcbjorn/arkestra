# shellcheck shell=bash
# =====================================================================
# THE WATCHDOG: is it still at work?
# =====================================================================
# ---- telling a hang from work, for both multiplexers ------------------
# limits <role> <out> — how long this run may be silent, in seconds:
#   L_STALL  then it counts as hung      L_LATE  enough once it is past the cap
#   L_SOON   time to look whether it sits at a prompt
# Most CLIs show nothing while the model thinks, some nothing until they are done, so
# for them silence is normal and only a long one means anything.
limits() {
  local cli; cli=$(cat "$2/.view-$1" 2>/dev/null || true)
  if [ -n "${ARKESTRA_STALL:-}" ]; then L_STALL="$ARKESTRA_STALL"; L_LATE=$(( L_STALL / 2 ))
  elif [ -n "$cli" ] && [ -n "$(harness_spec "$cli" thinks)" ]; then L_STALL=90; L_LATE=45
  else L_STALL=600; L_LATE=600; fi
  [ "$L_LATE" -ge 1 ] || L_LATE=1
  L_SOON=90; [ "$L_STALL" -ge 90 ] || L_SOON="$L_STALL"
}

# in_flight <role> <out> — the command that is running right now, if the worker says so,
# or the check after it
in_flight() {
  if [ -f "$2/.checking-$1" ]; then cat "$2/.checking-$1" 2>/dev/null || true; return 0; fi
  local cli; cli=$(cat "$2/.view-$1" 2>/dev/null) || return 0
  render state "$cli" "${2%/.agent-out}" < "$2/$1.events.jsonl" 2>/dev/null || true
}

# hang_verdict <role> <out> <seconds silent> <1 if past the cap> — why this run should be
# ended, or status 1 to leave it alone. A running command is work, however quiet it
# is: a test suite says nothing for minutes. It has a limit of its own.
hang_verdict() {
  local quiet="$3" doing limit="$L_STALL" late="$L_LATE"
  [ "$quiet" -ge "$L_STALL" ] || { [ "$4" = 1 ] && [ "$quiet" -ge "$L_LATE" ]; } || return 1
  doing=$(in_flight "$1" "$2")
  # Look again: if a long command ended after its silence was measured, nothing is running
  # now, and by the short limit a healthy worker would seem to hang.
  if [ -f "$2/$1.done" ] || { [ -n "${5:-}" ] && [ "$(size_of "$2/$1.events.jsonl")" != "$5" ]; }; then return 1; fi
  if [ -n "$doing" ]; then
    limit="${ARKESTRA_COMMAND:-600}"; [ "$limit" -ge "$L_STALL" ] || limit="$L_STALL"
    late="$limit"
  fi
  if [ "$quiet" -ge "$limit" ]; then
    if [ -n "$doing" ]; then echo "STALL: no result for ${quiet}s from: $doing"
    else echo "STALL: no sign of life for ${quiet}s (worker hung)"; fi
  elif [ "$4" = 1 ] && [ "$quiet" -ge "$late" ]; then
    echo "TIMEOUT: exceeded ${ARKESTRA_TIMEOUT:-300}s cap and quiet ${quiet}s (worker wedged)"
  else return 1; fi
}
size_of() { wc -c < "$1" 2>/dev/null | tr -d ' ' || true; }

# prompt_reason — the classifier itself: terminal text on stdin, reason on stdout.
# Shared by both multiplexers; only how the text is read differs. It must match how
# a CLI ASKS, not a word that work is full of: "login" alone took a worker editing
# login.ts for one that wants a password. Our own header is skipped, because it
# repeats the task, and the task may well be about a prompt.
prompt_reason() {
  local tail
  tail=$(awk '/^╰─ *$/{n=0; next} {l[n++]=$0} END{for(i=0;i<n;i++) print l[i]}' \
           | grep -v '^[[:space:]]*$' | tail -6) || return 1
  [ -n "$tail" ] || return 1
  # Lowercase once so the patterns stay readable (bash 3.2: use tr, not ${x,,}).
  local low; low=$(printf '%s' "$tail" | tr '[:upper:]' '[:lower:]')
  case "$low" in
    *"do you trust"*|*"trust the contents"*) echo "a trust-this-directory prompt" ;;
    *"do you want to proceed"*|*"do you want to allow"*) echo "a permission prompt" ;;
    *"[y/n]"*|*"(y/n)"*|*"yes/no"*) echo "a yes/no prompt" ;;
    *"press enter"*|*"enter to confirm"*|*"esc to cancel"*) echo "a confirmation prompt" ;;
    *"please log in"*|*"please login"*|*"please sign in"*|*"please authenticate"*|\
    *"log in to continue"*|*"login to continue"*|*"sign in to continue"*|*"sign in with"*|*"log in with"*|\
    *"not logged in"*|*"login required"*|*"authentication required"*|\
    *"enter your api key"*|*"paste your api key"*|*"enter api key"*|*"api key:") echo "a login/auth prompt" ;;
    *"update available"*|*"update now"*) echo "an update prompt" ;;
    *) return 1 ;;
  esac
}

# supervisor_alive <pid> — and still one of ours: after a reboot the recorded pid
# may belong to some other program, and trusting it would make `wait` hang.
supervisor_alive() {
  local args
  [ -n "$1" ] && kill -0 "$1" 2>/dev/null || return 1
  args=$(ps -o args= -p "$1" 2>/dev/null) || return 0      # cannot tell: believe it
  case "$args" in ""|*dispatch*|*wait*|*wake*|*" restore"*|*" add "*|*" remove "*) return 0 ;; *) return 1 ;; esac
}

# settle <role> <out> — its pane is closed: make sure that a run which was going on there has a
# result. Its watchdog looks every few seconds; if there is none, nobody else would.
settle() {
  local role="$1" out="$2" i=0 text="CLOSED: the pane was closed before the worker finished"
  [ ! -f "$out/$role.done" ] && { [ -f "$out/.block-$role" ] || [ -f "$out/.current-$role" ]; } || return 0
  while [ "$i" -lt 60 ] && [ ! -f "$out/$role.done" ] && supervisor_alive "$(cat "$out/.sup-$role" 2>/dev/null || true)"; do
    i=$((i+1)); sleep 0.2
  done
  [ ! -f "$out/$role.done" ] || return 0
  end_procs "$role" "$out"
  if [ -f "$out/.block-$role" ]; then rex_result "$role" "$(cat "$out/.block-$role")" "$out" 1 "$text"
  else tmux_result "$role" "$(cat "$out/.current-$role")" "$out" 1 "$text"; fi
}

# =====================================================================
# ENDING A RUN FOR GOOD
# =====================================================================
# A worker that was cut off must not go on: the lead may send the next one right away.
# Closing its pane, or Ctrl-C there, is not enough. Many CLIs run their commands in a
# process group of their own, which the terminal's signals do not reach. So while a run
# works, its watchdog keeps a list of all that runs below the pane's program, in
# .procs-<role>, and whatever is left of it then is ended. A run that ends by itself keeps
# its background jobs.

# procs <list> [<pid>] — what of that list still runs, and everything below it, as lines
# "pid start-time". By the time we know them from strangers that got the same number
# later. Leaves out <pid> and what is only below that: the one who asks.
procs() {
  TZ=UTC0 LC_ALL=C ps -ax -o pid= -o ppid= -o stat= -o lstart= 2>/dev/null | awk -v me="${2:-0}" '
    NR == FNR { p = $1; $1 = ""; seed[p] = $0; next }
    $3 !~ /^Z/ { p = $1; up[p] = $2; $1 = $2 = $3 = ""; sub(/^  /, ""); born[p] = $0 }
    END { for (p in seed) if (p != me && (p in up) && born[p] == seed[p]) live[p]
          do { more = 0
               for (p in up) if (p != me && !(p in live) && (up[p] in live)) { live[p]; more = 1 }
          } while (more)
          for (p in live) print p born[p] }' "$1" - 2>/dev/null
}
# proc_line <pid> — how a process is written on such a list. A run's program begins with it.
proc_line() { TZ=UTC0 LC_ALL=C ps -o pid= -o lstart= -p "$1" 2>/dev/null | awk '{ $1 = $1; print }'; }
# note_procs <role> <out> — bring the list up to date
note_procs() {
  local f="$2/.procs-$1" now
  now=$(procs "$f") || return 0
  [ -n "$now" ] && printf '%s\n' "$now" > "$f.tmp" || return 0
  # not if the run ended in the meantime, and took its list away
  if [ -f "$f" ]; then mv -f "$f.tmp" "$f"; else rm -f "$f.tmp"; fi
}
# end_procs <role> <out> [<pid>] — end what is left: ask first, and two seconds later insist
end_procs() {
  local f="$2/.procs-$1" sig i left=""
  [ -s "$f" ] || return 0
  [ -n "${3:-}" ] || note_procs "$1" "$2"
  for sig in TERM KILL; do
    i=0
    while [ "$i" -lt 20 ]; do
      left=$(procs "$f" "${3:-}" | cut -d ' ' -f 1); [ -n "$left" ] || break 2
      # shellcheck disable=SC2086
      [ "$i" -gt 0 ] || kill "-$sig" $left 2>/dev/null || true
      i=$((i+1)); sleep 0.1
    done
  done
  rm -f "$f"
}
# end_team_procs <out> — the same for all roles of a team that is stopped. Its watchdogs
# stand down first: without a current run there is nothing to report.
end_team_procs() {
  local role p=""
  rm -f "${1:?}"/.block-* "${1:?}"/.current-*
  # what has a result has ended by itself, and may leave a server running
  for role in $PRIORITY; do [ -f "$1/$role.done" ] || { end_procs "$role" "$1" & p="$p $!"; }; done
  # shellcheck disable=SC2086
  [ -z "$p" ] || wait $p || true
}
