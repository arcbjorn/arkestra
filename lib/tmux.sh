# shellcheck shell=bash
# =====================================================================
# TMUX: the other half
# =====================================================================
# A dispatch types the name of a program into the shell of the role's pane. The run writes its own
# result, and a watchdog does if it cannot.
#
#   .current-<role>  the current run; a watchdog whose run is no longer named here stands down
#   .pid-<role>      the shell of its pane

list_sessions() { tmux list-sessions -F '#{session_name}' 2>/dev/null || true ; }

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

# tmux_supervise <role> <pane> <run> <out> — the watchdog: follow one run to its result (watch_judge
# decides). Nobody can answer a prompt here, so a worker that waits at one is ended as well.
# PROGRESS IS MEASURED FROM TWO SOURCES, and either one counts:
#   1. the pane's visible content, which changes on any redraw, and
#   2. the size of the live output file: the events, or the typescript (.out.raw).
# For a typescript the pane is the reliable one. BSD `script` (macOS) BLOCK-buffers
# it: a worker printing a line a second leaves .out.raw at 0 bytes for minutes.
# Watching the file alone killed healthy macOS workers as "hung" — measured: 20s of
# visible per-second output with .out.raw still empty. Events are written at once,
# also those that show nothing in the pane, such as a model thinking.
tmux_supervise() {
  local role="$1" pane="$2" run="$3" out="$4" mark="$4/.current-$1" now looks code=124 why=""
  watch_begin "$role" "$out" "$(date +%s)"
  # Over when the run has its result, or is no longer the role's current one (the role
  # got a new task, or the team was stopped).
  while [ ! -f "$out/$role.done" ] && [ "$(cat "$mark" 2>/dev/null)" = "$run" ]; do
    if ! same_pane "$role" "$pane" "$out"; then code=1; why="$CLOSED_RUN"; break; fi
    now=$(date +%s)
    note_procs "$role" "$out"
    if watch_new_cli "$now"; then tmux_title "$pane" "$(pane_name "$role" "$W_CLI")"; fi
    # With events, only they are progress: the pane has a clock that runs by itself.
    if [ -f "$out/.view-$role" ]; then looks=$(size_of "$out/$role.events.jsonl")
    else looks="$(size_of "$out/$role.out.raw")|$(tmux_screen "$pane" | cksum 2>/dev/null)"; fi
    watch_judge "$now" "$looks" "" tmux_screen "$pane"
    why="$W_END"
    [ -z "$W_ASKS" ] || why="BLOCKED: waiting on $W_ASKS after ${W_QUIET}s (headless worker: no one can answer it)"
    [ -z "$why" ] || break
    sleep 3
  done
  [ -n "$why" ] && [ ! -f "$out/$role.done" ] && [ "$(cat "$mark" 2>/dev/null)" = "$run" ] || return 0

  # Marking the run as ended first keeps the interrupted worker from writing a result of its own.
  # The result comes LAST: the lead may dispatch the moment it is there, and must not find a pane
  # that is still being cleaned up.
  echo "ended $run" > "$mark"
  tmux_reclaim "$role" "$pane" "$out"
  tmux_result "$role" "ended $run" "$out" "$code" "$why"
}
tmux_screen() { tmux capture-pane -p -t "$1" 2>/dev/null; }
# same_pane <role> <pane> <out> — is that still the pane of this run? A new tmux server hands out
# the same numbers again, so go by the process: what looks like ours may be another team's.
same_pane() { [ "$(tmux display -p -t "$2" '#{pane_pid}' 2>/dev/null)" = "$(cat "$3/.pid-$1" 2>/dev/null)" ]; }

# tmux_reclaim <role> <pane> <out> — end the worker, so that the pane is back at its shell, or it
# would eat what the next dispatch types.
tmux_reclaim() {
  local pid i=0; pid=$(cat "$3/.pid-$1" 2>/dev/null)
  note_procs "$1" "$3"
  if same_pane "$@"; then tmux send-keys -t "$2" C-c 2>/dev/null || true; sleep 2; fi
  end_procs "$1" "$3"
  if same_pane "$@"; then
    # Ask the terminal which process group is in front. The NAME of the front process will not
    # do: the worker's wrapper is a bash as well, so one that ignores Ctrl-C used to pass for an
    # idle shell.
    until shell_in_front "$pid" || [ "$i" -ge 10 ]; do i=$((i+1)); sleep 0.1; done
    # still wedged: a new shell in the same pane, with the role's banner as at launch
    if same_pane "$@" && ! shell_in_front "$pid"; then
      tmux respawn-pane -k -t "$2" \
        "clear; cat $(shquote "$3/.banner-$1") 2>/dev/null; exec ${SHELL:-/bin/zsh}" 2>/dev/null
    fi
  fi
  if [ -f "$3/.view-$1" ] && [ ! -s "$3/$1.out" ]; then view_collect "$1" "$3"; fi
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
