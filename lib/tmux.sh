# shellcheck shell=bash
# =====================================================================
# TMUX: the other half
# =====================================================================
# A dispatch types the name of a program into the shell of the role's pane. The run writes its own
# result, and a watchdog does if it cannot.
#
#   .current-<role>  the current run; a watchdog whose run is no longer named here stands down
#   .pid-<role>      the shell of its pane

# ---- session inventory and prompt detection ----
list_sessions() { tmux list-sessions -F '#{session_name}' 2>/dev/null || true ; }

# pane_alive <pane_id> — does this tmux pane still exist?
# tmux never recycles a pane id (%1 is retired when its pane dies; the next pane
# gets %2), so an id that still resolves is the SAME pane arkestra recorded —
# there is no risk of addressing a different worker by a reused id. A pane the
# watchdog respawned keeps its id and stays valid, which is what we want: same
# slot, fresh shell. Anything else means the pane is gone for good.
pane_alive() {
  [ -n "${1:-}" ] || return 1
  tmux list-panes -a -F '#{pane_id}' 2>/dev/null | grep -qx -- "$1"
}

# shell_in_front <pid> — is this shell at its prompt, with nothing running in front?
shell_in_front() {
  # shellcheck disable=SC2046
  set -- $(ps -o pgid= -o tpgid= -p "$1" 2>/dev/null)
  [ "$#" -eq 2 ] && [ "$1" = "$2" ]
}

# pane_busy <pid> — does something run in front of this shell? If ps cannot tell, no.
pane_busy() {
  # shellcheck disable=SC2046
  set -- $(ps -o pgid= -o tpgid= -p "$1" 2>/dev/null)
  [ "$#" -eq 2 ] && [ "$1" != "$2" ]
}

# pane_blocked_reason <pane_id> — if a stalled pane is sitting on an interactive
# prompt, echo a short description of it; otherwise echo nothing.
#
# WHY: "no progress" has two very different causes, and the orchestrator needs
# them apart. A WEDGED worker (deadlock, stuck network call) is arkestra's
# problem — retry it, swap the model. A BLOCKED worker is waiting for a human
# who is never coming, because dispatch runs headless. Workers get auto-approve
# flags, but those do not cover every prompt a CLI can raise: trust-this-folder
# dialogs, login/OAuth re-prompts, and update nags all still block. Reporting
# both as a bare "hung" hides a fix the user could apply in seconds.
#
# We only look at the BOTTOM of the pane: an interactive prompt is always the
# last thing drawn, whereas the same words scrolled past in narration ("I'll ask
# whether to proceed…") are just text. Matching the whole pane would turn a
# worker that merely *discussed* a prompt into a false blocked report.
pane_blocked_reason() { tmux capture-pane -p -t "$1" 2>/dev/null | prompt_reason; }

# tmux_title <pane> <name> — a line on top of a tmux pane: its name, and the team's folder on
# the right, as much of it as there is room for: the path, its last part, or nothing (tmux
# would cut it anywhere). tmux before 3.2 cannot tell and shows the name; before 3.0, no line.
tmux_title() {
  # 9 = the spaces around both texts, and a piece of the line at either end and between them
  local fits='#{e|>=|:#{pane_width},#{e|+|:9,#{e|+|:#{w:@arkestra_name},#{%s:@arkestra_path}}}}' path last
  # shellcheck disable=SC2059  # it is a format
  { path=$(printf "$fits" w); last=$(printf "$fits" "w;b"); }
  tmux set -p -t "$1" @arkestra_name "$2" 2>/dev/null \
    && tmux setw -t "$1" pane-border-format " #[bold]#{@arkestra_name}#[nobold] #[align=right]#[fg=colour8]#{?$path, #{@arkestra_path} ,#{?$last, #{b:@arkestra_path} ,}}" 2>/dev/null \
    && tmux setw -t "$1" pane-border-status top 2>/dev/null || true
}

# =====================================================================
# style_session — modern status bar + pane borders for the arkestra session.
# Uses omarchy terminal palette slots (colour1..8) so it tracks the theme.
# =====================================================================
style_session() {
  local s="$SESSION"
  local left_len=$(( ${#s} + 14 ))
  [ "$left_len" -lt 32 ] && left_len=32
  [ "$left_len" -gt 80 ] && left_len=80
  # session-scoped chrome
  tmux set -t "$s" mouse on
  tmux set -t "$s" status-position top
  tmux set -t "$s" status-justify left
  tmux set -t "$s" status-style "bg=colour0,fg=colour8"
  tmux set -t "$s" status-left  " #[fg=colour4,bold]arkestra: #S#[default]   "
  tmux set -t "$s" status-left-length "$left_len"
  tmux set -t "$s" status-right "#[fg=colour8]%H:%M "
  tmux set -t "$s" status-right-length 10
  tmux set -t "$s" pane-active-border-style "fg=colour2"
  tmux set -t "$s" pane-border-style "fg=colour8"
  tmux set -t "$s" automatic-rename off
  tmux set -t "$s" allow-rename off
}
# style_windows — how the team's windows look in that bar. Window by window, once all are
# there: set globally, it would change the user's other sessions as well.
style_windows() {
  local w
  for w in $(tmux list-windows -t "$SESSION" -F '#{window_id}'); do
    tmux setw -t "$w" window-status-format         "#[fg=colour8] #W #[default]"
    tmux setw -t "$w" window-status-current-format "#[fg=colour2,bold] #W #[default]"
    tmux setw -t "$w" window-status-separator " "
    tmux setw -t "$w" window-status-activity-style "none"
    tmux setw -t "$w" window-status-bell-style "none"
  done
}

# launch_tmux <roles> <repo> <workspace> — one tmux session per team. SESSION is a name that is
# free (resolve_session), so nothing of the user's is in the way.
launch_tmux() {
  local repo="$2" ws="$3" out="$3/.agent-out" lead wid first
  # The lead is its pane's command, not typed into a shell, so nothing of it is in the scrollback.
  tmux new-session -d -s "$SESSION" -n w0 -c "$ws" "bash $(shquote "$out/.orch.sh")"
  tmux set -t "$SESSION" @arkestra_root "$repo"
  tmux set -t "$SESSION" @arkestra_workspace "$ws"
  tmux set -t "$SESSION" @arkestra_path "$(short_path "$ws")"
  style_session
  lead=$(tmux display -p -t "$SESSION:w0" '#{pane_id}')
  lead_note "$out" pane "$lead"
  tmux_title "$lead" "$(pane_name lead "$ORCH")"

  # what a worker's pane starts with: the banner is output, never a typed command, so it cannot
  # echo or wrap
  idle_cmd() { echo "clear; cat $(shquote "$out/.banner-$1"); exec ${SHELL:-/bin/zsh}"; }
  split_idle() {  # role  target  flags... -> the new pane's id
    local role="$1" tgt="$2"; shift 2
    tmux split-window -P -F '#{pane_id}' "$@" -t "$tgt" -c "$ws" "$(idle_cmd "$role")"
  }
  record() {  # role  pane
    resolved "$1"
    team_write "$out" "$1" "$2" "$T_CLI" "$T_MODEL"
    tmux_title "$2" "$(pane_name "$1" "$T_CLI")"
  }

  # shellcheck disable=SC2086
  set -- $1
  if [ "$#" -le 2 ]; then
    [ "$#" -lt 1 ] || record "$1" "$(split_idle "$1" "$SESSION:w0" -h -p 50)"
    [ "$#" -lt 2 ] || record "$2" "$(split_idle "$2" "$SESSION:w0.1" -v -p 50)"
    tmux rename-window -t "$SESSION:w0" "$(tab_name Orchestrator "$@")"
    tmux select-pane -t "$SESSION:0.0"           # the lead (by number, as w0 has another name now)
  else
    record "$1" "$(split_idle "$1" "$SESSION:0" -h -p 50)"
    tmux rename-window -t "$SESSION:0" "$(tab_name Orchestrator "$1")"; shift
    while [ "$#" -gt 0 ]; do
      first="$1"
      wid=$(tmux new-window -P -F '#{window_id}' -t "$SESSION" -c "$ws" "$(idle_cmd "$first")")
      record "$first" "$(tmux display -p -t "$wid" '#{pane_id}')"; shift
      tmux rename-window -t "$wid" "$(tab_name "$first" ${1:+"$1"})"
      if [ "$#" -gt 0 ]; then record "$1" "$(split_idle "$1" "$wid" -h -p 50)"; shift; fi
    done
  fi
  style_windows
}

# tmux_type <pane> <command> — into its shell. A pane that is scrolled back takes the keys for
# itself, so it leaves that first. (-q is not in every tmux.)
tmux_type() {
  tmux copy-mode -q -t "$1" 2>/dev/null || tmux send-keys -t "$1" -X cancel 2>/dev/null || true
  tmux send-keys -t "$1" "$2" Enter
}

# tmux_dispatch <role> <pane> <harness> <model> <task> <out>
tmux_dispatch() {
  local role="$1" pane="$2" harness="$3" model="$4" task="$5" out="$6"
  # Is the pane still there? A human may have closed it. Look before touching anything: a
  # dispatch that cannot run must leave the last result alone.
  team_load "$out" || die "the team's tmux session is gone — nothing dispatched; $(restart_hint)"
  if ! is_open "$role" "$out"; then
    reopen "$role" "$out" || die "tmux could not open a pane for the $(role_name "$role") — nothing dispatched"
    pane=$(pane_id "$role" "$out")
  fi
  local pane_pid; pane_pid=$(tmux display -p -t "$pane" '#{pane_pid}' 2>/dev/null || true)
  tmux_ready "$role" "$pane_pid" "$out"

  # Give this run a name, and write it down BEFORE the old result goes. The previous
  # run's watchdog may still be around, and to it a missing .done means "my worker is
  # still busy": it would report this run as hung, and interrupt it.
  local mark="$out/.current-$role" run view="" cmd
  run="$$-$(date +%s)"
  keep_run "$role" "$out"
  tree_before "$role" "$out"
  echo "$run" > "$mark"; echo "$pane_pid" > "$out/.pid-$role"
  rm -f "$out/$role.done" "$out/$role.out" "$out/.waker-$role"
  if has_view "$harness"; then view=1; new_view "$role" "$out" "$harness"; else new_view "$role" "$out"; fi
  tmux_title "$pane" "$(pane_name "$role" "$harness")"
  dispatched "$role" "$out" "$harness" "$model" "$task"

  # The run's program. The pane is sent only its name: a terminal takes in no more than
  # 1 KB of typed text at a time while the shell is still busy, and the rest of a longer
  # command would be lost. Result:
  #   <role>.out    everything the worker showed, as plain text
  #   <role>.done   line 1 = exit code, line 2 = the worker's SUMMARY, or its last line
  # The lead reads .done (tiny), and opens .out only when it needs detail.
  {
    printf '#!/usr/bin/env bash\ntrap cut=1 INT\n'
    run_tools "$role" "$out" "$CHECK"
    if [ -n "$view" ]; then
      view_script "$role" "$task"
      declare -f view_collect
    else
      # Under a PTY (pty_wrap), so the CLI keeps its colors in the pane. The typescript
      # goes to .out.raw.
      cmd=$(worker_cmd "$harness" "$model" "$(compose_task "$role" "$task")")
      run_banner_for "$role" "$harness" "$model" "$task" > "$out/.runhdr-$role"
      # shellcheck disable=SC2016  # for the program, not for us
      printf 'empty=%s\ncat "$out/.runhdr-$role"\n%s\nec=$?\n' "$(shquote "$EMPTY_RUN")" \
        "$(pty_wrap "trap : INT; $cmd 2>&1" "$(shquote "$out/$role.out.raw")")"
      cat <<'EOF'
# Strip, in order: color and cursor escapes; carriage returns; backspace/EOT bytes; the
# "^D" that BSD script starts with, and the lines util-linux's puts around it all. As bytes:
# sed would stop at one that is no UTF-8.
view_collect() {
  LC_ALL=C sed -E -e "s/$(printf '\033')\[[0-9;]*[a-zA-Z]//g; s/$(printf '\r')//g; s/[$(printf '\010\004')]//g; 1s/^\^D//" \
    -e '1{/^Script started on /d;}' -e '${/^Script done on /d;}' "$out/$role.out.raw" 2>/dev/null | valid > "$out/$role.out"
  if [ "$ec" = 0 ] && ! grep -q '[^[:space:]]' "$out/$role.out"; then ec=1; echo "$empty" | tee "$out/$role.out"; fi
  # the LAST summary line: a CLI that echoes its prompt shows our request first
  sum=$(sed -n 's/^[[:space:]]*SUMMARY: *//p' "$out/$role.out" | tail -n 1)
  [ -n "$sum" ] || sum=$(grep -v '^[[:space:]]*$' "$out/$role.out" | tail -n 1)
}
EOF
    fi
    printf 'mark=%s run=%s\n' "$(shquote "$mark")" "$(shquote "$run")"
    cat <<'EOF'
# Once the watchdog has given up on this run, or the role has another one, a late
# finish must not report over that. Moved into place, so `wait` never reads half.
mine() { [ "$(cat "$mark" 2>/dev/null)" = "$run" ]; }
mine || exit 0
view_collect "$role" "$out"      # an empty answer turns into a failure here
wrap_up
mine || exit 0
[ ! -f "$out/.view-$role" ] || view_collect "$role" "$out"      # with what wrap_up added
put_result "$role" "$run" "$out" "$ec" "$sum"
EOF
  } > "$out/.run-$role.tmp"
  mv -f "$out/.run-$role.tmp" "$out/.run-$role.sh"     # new inode: bash reads a running script as it goes
  tmux_type "$pane" "clear; bash $(shquote "$out/.run-$role.sh")"
  tmux_start_supervisor "$role" "$pane" "$run" "$out"

  say_dispatched "$role" "$pane" "$out"
}

# tmux_ready <role> <pane pid> <out> — refuse to type into a pane that is not at its
# shell. A worker at work would get the text as input, or run the task after its own and
# report into the new one's files; an editor the user opened there would, too.
tmux_ready() {
  local role="$1" i=0 run age name; name=$(role_name "$1")
  run=$(cat "$3/.current-$role" 2>/dev/null || true)
  if [ -n "$run" ] && [ ! -f "$3/$role.done" ]; then
    case "$run" in
      "ended "*) ! supervisor_alive "$(cat "$3/.sup-$role" 2>/dev/null || true)" \
                   || die "the $name hung and is being ended — nothing dispatched; run: $INVOKE wait $role" ;;
      *) age=$(( $(date +%s) - ${run##*-} ))           # typed a moment ago: not started yet
         if pane_busy "$2" || [ "$age" -lt 5 ]; then
           die "the $name is still working — nothing dispatched; run: $INVOKE wait $role"
         fi ;;
    esac
  fi
  # the result is there a moment before the pane is back at its shell
  while pane_busy "$2"; do
    i=$((i+1)); [ "$i" -le 25 ] || die "something is running in the $name pane — nothing dispatched; quit it first"
    sleep 0.2
  done
}

tmux_start_supervisor() {  # role  pane  run  out
  ( set +e; trap '' HUP; tmux_supervise "$1" "$2" "$3" "$4" ) >/dev/null 2>&1 </dev/null &
  echo "$!" > "$4/.sup-$1"
}

# tmux_result <role> <run> <out> <code> <summary>
tmux_result() { late_result "$3/.current-$1" "$@" || true; }

# tmux_supervise <role> <pane> <run> <out> — the watchdog: follow one run to its result.
# Even with auto-approve flags, a worker can hang (a prompt the flag failed to suppress,
# a deadlock, a stuck network call) — then .done never appears and the orchestrator
# waits forever. So silence is timed, and hang_verdict decides when it has lasted too
# long (see limits); past the wall-clock cap (ARKESTRA_TIMEOUT) less is enough, but a
# worker that keeps showing progress is never ended for being slow, unless
# ARKESTRA_HARD_STRICT=1 makes the cap absolute.
# PROGRESS IS MEASURED FROM TWO SOURCES, and either one counts:
#   1. the pane's visible content (tmux capture-pane), and
#   2. the size of the live output file: the events, or the typescript (.out.raw).
# For a typescript the pane is the reliable one. BSD `script` (macOS) BLOCK-buffers
# it: a worker printing a line a second leaves .out.raw at 0 bytes for minutes.
# Watching the file alone killed healthy macOS workers as "hung" — measured: 20s of
# visible per-second output with .out.raw still empty. Events are written at once,
# also those that show nothing in the pane, such as a model thinking.
tmux_supervise() {
  local role="$1" pane="$2" run="$3" out="$4"
  local d="$out/$role.done" mark="$out/.current-$role" pane_pid
  local hard="${ARKESTRA_TIMEOUT:-300}" view="" grows="$out/$role.out.raw"
  local now sig last_sig="" quiet late reason verdict="" code=124 seen="" who=""
  pane_pid=$(cat "$out/.pid-$role" 2>/dev/null)
  if [ -f "$out/.view-$role" ]; then view=1; grows="$out/$role.events.jsonl"; fi
  limits "$role" "$out"
  now=$(date +%s)
  local deadline=$(( now + hard )) last_change="$now"
  # A new tmux server hands out the same pane numbers again, so go by the process:
  # what looks like our pane may be another team's.
  same_pane() { [ "$(tmux display -p -t "$pane" '#{pane_pid}' 2>/dev/null)" = "$pane_pid" ]; }

  # Over when the run has its result, or is no longer the role's current one (the role
  # got a new task, or the team was stopped).
  while [ ! -f "$d" ] && [ "$(cat "$mark" 2>/dev/null)" = "$run" ]; do
    if ! same_pane; then
      code=1; verdict="CLOSED: the pane was closed before the worker finished"; break
    fi
    now=$(date +%s)
    note_procs "$role" "$out"
    if [ -s "$out/.who-$role" ] && [ "$(head -n 1 "$out/.who-$role")" != "$who" ]; then      # another took over
      who=$(head -n 1 "$out/.who-$role"); limits "$role" "$out"; tmux_title "$pane" "$(pane_name "$role" "$who")"
      last_sig=""; [ "${ARKESTRA_HARD_STRICT:-0}" = 1 ] || deadline=$(( now + hard ))      # its time begins now
    fi
    # PROGRESS SIGNATURE: the pane's visible content plus the size of the output.
    # cksum over capture-pane is cheap and changes on any redraw — including a
    # spinner tick, which is exactly the "still thinking" evidence a
    # size-based check misses while script buffers.
    # With events, only they are progress: the pane has a clock that runs by itself.
    sig=$(size_of "$grows")
    [ -z "$view" ] || seen="$sig"
    [ -n "$view" ] || sig="$sig|$(tmux capture-pane -p -t "$pane" 2>/dev/null | cksum 2>/dev/null)"
    if [ -f "$out/.checking-$role" ]; then sig="$sig|check"; fi
    if [ "$sig" != "$last_sig" ]; then last_sig="$sig"; last_change="$now"; fi
    quiet=$(( now - last_change ))
    late=0; [ "$now" -lt "$deadline" ] || late=1
    if [ "$late" = 1 ] && [ "${ARKESTRA_HARD_STRICT:-0}" = 1 ]; then
      verdict="TIMEOUT: exceeded the ${hard}s cap"; break
    fi
    # Look for a prompt first: a pane frozen ON A PROMPT is blocked on a human, not
    # wedged, and that is the difference between "retry it" and "go approve
    # something". The sentinel's line 2 is what `wait` prints to the orchestrator, so
    # the distinction has to be carried there. (A step view cannot show one.)
    if [ -z "$view" ] && [ "$quiet" -ge "$L_SOON" ] && reason=$(pane_blocked_reason "$pane"); then
      verdict="BLOCKED: waiting on $reason after ${quiet}s (headless worker: no one can answer it)"; break
    fi
    if verdict=$(hang_verdict "$role" "$out" "$quiet" "$late" "$seen"); then break; fi
    verdict=""
    sleep 3
  done

  # If WE declared the hang (not a clean finish), reclaim the pane: SIGINT the
  # stuck process so the pane's shell survives and returns to its idle banner —
  # otherwise a zombie worker would eat the next dispatch's keystrokes. Marking the
  # run as ended first keeps the interrupted worker from writing a result of its own.
  # Escalate to respawn only if C-c doesn't land the pane back at idle within a
  # couple seconds. The result comes LAST: the lead may dispatch the moment it is
  # there, and must not find a pane that is still being cleaned up.
  [ -n "$verdict" ] && [ ! -f "$d" ] && [ "$(cat "$mark" 2>/dev/null)" = "$run" ] || return 0
  echo "ended $run" > "$mark"
  note_procs "$role" "$out"
  if same_pane; then tmux send-keys -t "$pane" C-c 2>/dev/null || true; sleep 2; fi
  end_procs "$role" "$out"
  if same_pane; then
    now=0; until shell_in_front "$pane_pid" || [ "$now" -ge 10 ]; do now=$((now+1)); sleep 0.1; done
    # Is the pane back at its shell? Ask the terminal which process group is in
    # front. The NAME of the front process will not do: the worker's wrapper is a
    # bash as well, so a worker that ignores Ctrl-C used to pass for an idle shell.
    if same_pane && ! shell_in_front "$pane_pid"; then
      # still wedged -> hard reclaim: respawn the pane to a fresh idle shell that
      # re-shows the role's banner (same as launch).
      tmux respawn-pane -k -t "$pane" \
        "clear; cat $(shquote "$out/.banner-$role") 2>/dev/null; exec ${SHELL:-/bin/zsh}" 2>/dev/null
    fi
  fi
  [ -z "$view" ] || [ -s "$out/$role.out" ] || view_collect "$role" "$out"
  tmux_result "$role" "ended $run" "$out" "$code" "$verdict"
}

# tmux_wait <role> <out> — block until .done exists
tmux_wait() {
  local role="$1" out="$2" mark="$2/.current-$1" d="$2/$1.done" i=0 run name; name=$(role_name "$1")
  [ -f "$d" ] || [ -f "$mark" ] || die "nothing has been dispatched to the $name yet"
  while [ ! -f "$d" ]; do
    run=$(cat "$mark" 2>/dev/null) || die "the team was stopped, or the $name got another task, while waiting for it"
    # Without a watchdog nothing would ever end a run whose worker is gone (a reboot, a
    # killed process group), so make sure there is one, now and every 5s or so.
    if [ $(( i % 10 )) -eq 0 ] && ! supervisor_alive "$(cat "$out/.sup-$role" 2>/dev/null)" && [ ! -f "$d" ]; then
      case "$run" in
        "ended "*) tmux_result "$role" "$run" "$out" 124 "STALL: the worker hung and was ended" ;;
        *) tmux_start_supervisor "$role" "$(pane_id "$role" "$out")" "$run" "$out" ;;
      esac
    fi
    i=$((i+1)); sleep 0.5
  done
}

# tmux_teams — tmux sessions that are teams, by the mark that launch puts on them
tmux_teams() {
  tmux list-sessions -F '#{session_name}:#{@arkestra_root}' 2>/dev/null | sed -n 's/^\([^:]*\):..*/\1/p' || true
}

# tmux_stop_team <session> — end it. From inside it, that would end us before the
# clean-up, so then only the other panes go now, and TMUX_OWN tells the caller to end
# the session last (as rex_stop_team does with REX_OWN).
TMUX_OWN=""
tmux_stop_team() {
  local t="$1" p panes
  panes=$(tmux list-panes -s -t "=$t" -F '#{pane_id}' 2>/dev/null || true)
  if [ -n "${TMUX:-}" ] && printf '%s\n' "$panes" | grep -qxF -- "${TMUX_PANE:-none}"; then
    for p in $panes; do
      [ "$p" = "$TMUX_PANE" ] || tmux kill-pane -t "$p" 2>/dev/null || true
    done
    TMUX_OWN="$t"
  else
    tmux kill-session -t "=$t" 2>/dev/null || { ui_err "could not stop $t"; return 1; }
  fi
  printf "  ${GREEN}✓${NC} stopped ${B}%s${NC}\n" "$t" >&2
}
# tmux_owns_out <session> <workspace> — is that .agent-out this team's?
tmux_owns_out() {
  local r panes out="$2/.agent-out"; panes=$(tmux list-panes -s -t "=$1" -F '#{pane_id}' 2>/dev/null || true)
  for r in $(team_roles "$out"); do
    if [ -n "$panes" ] && printf '%s\n' "$panes" | grep -qxF -- "$(pane_id "$r" "$out")"; then return 0; fi
  done
  return 1
}
