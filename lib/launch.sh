# shellcheck shell=bash
# =====================================================================
# LAUNCH: compose the brief, then build the panes (launch_rex, or the tmux
# half below); all workers run in the SHARED workspace.
# =====================================================================
launch() {
  local roles="$1" repo="$2" ws="$3"
  ignore_scratch "$repo"
  local out="$ws/.agent-out"; mkdir -p "$out"
  : > "$out/PANES.md"   # role -> pane map the orchestrator reads to dispatch
  local r; for r in $PRIORITY; do forget_runs "$r" "$out"; done      # of an earlier team
  rm -f "${out:?}/.down"
  last_run "$out" > "$out/.log-before"
  rm -f "${out:?}/.lead" "${out:?}/PLAN" "${out:?}/.log-plan"      # and what it was working towards

  lead_note "$out" cli "$ORCH"; lead_note "$out" name "$SESSION"; lead_note "$out" root "$repo"
  lead_note "$out" team "$SESSION, $(date +%s)"
  # shellcheck disable=SC2086
  layout_new $roles > "$out/.layout"
  # the lead must dispatch only to roles that are on this team
  local rr rm rh
  for rr in $roles; do
    eval "rm=\${RESOLVED_$rr}"; eval "rh=\${RESOLVED_H_$rr}"
    printf '%s %s %s\n' "$rr" "$rh" "$rm"
  done | write_brief "$out"
  lead_settings "$out"

  rm -f "${out:?}/REX" "${out:?}/.wakes" "${out:?}/.news" "${out:?}/.lead-session"
  lead_script "$out" "$(lead_command "$out")"
  open_team "$roles" "$repo" "$ws"
  team_ready "team launched"
}

# forget_runs <role> <out> — a new start for this role. What its last run left is kept in log/.
forget_runs() {
  keep_run "$1" "$2"
  # Its watchdog first, or it would report the end that comes now as a result. Without
  # these it stands down.
  rm -f "${2:?}/.current-$1" "${2:?}/.block-$1" "${2:?}/.open-$1" "${2:?}/.log-$1" "${2:?}/.who-$1" "${2:?}/$1.blocked" \
    "${2:?}/.wake-$1" "${2:?}/.waker-$1" "${2:?}/.waiter-$1"
  [ -f "$2/$1.done" ] || end_procs "$1" "$2"
  rm -f "${2:?}/.sup-$1"
}

# open_team <roles> <repo> <workspace> — a session with a pane for the lead, which runs
# .orch.sh, and one for each role.
open_team() {
  local roles="$1" repo="$2" ws="$3" out="$3/.agent-out"
  if [ "$MUX" = rex ]; then launch_rex "$roles" "$repo" "$ws"; return; fi

  # SESSION is already a unique name (resolve_session); do NOT kill siblings.
  # Start the orchestrator as the pane command instead of typing it with
  # send-keys; this keeps the launch command out of visible scrollback.
  tmux new-session -d -s "$SESSION" -n w0 -c "$ws" "bash $(shquote "$out/.orch.sh")"
  tmux set -t "$SESSION" @arkestra_root "$repo"
  tmux set -t "$SESSION" @arkestra_workspace "$ws"
  tmux set -t "$SESSION" @arkestra_path "$(short_path "$ws")"
  style_session                                       # modern status bar + pane borders
  local lead; lead=$(tmux display -p -t "$SESSION:w0" '#{pane_id}')
  lead_note "$out" pane "$lead"
  tmux_title "$lead" "$(pane_name lead "$ORCH")"

  set -- $roles
  local n=$#

  # idle_cmd: the shell command a worker pane LAUNCHES with — print the banner,
  # then exec an interactive shell. The banner is program OUTPUT, never a typed
  # command, so it can't echo or wrap (the old `send-keys cat` bug).
  idle_cmd() {
    local role="$1" model harness
    eval "model=\${RESOLVED_$role}"; eval "harness=\${RESOLVED_H_$role}"
    banner_for "$role" "$harness" "$model" > "$out/.banner-$role"
    echo "clear; cat $(shquote "$out/.banner-$role"); exec ${SHELL:-/bin/zsh}"
  }
  record() {  # role  pane_id
    local role="$1" pid="$2" model harness
    eval "model=\${RESOLVED_$role}"; eval "harness=\${RESOLVED_H_$role}"
    printf '%-7s pane=%s  harness=%s  model=%s\n' "$role" "$pid" "$harness" "$model" >> "$out/PANES.md"
    tmux_title "$pid" "$(pane_name "$role" "$harness")"
  }
  # split a pane and run the worker's idle command; echo the NEW pane's id.
  split_idle() {  # role  target  flags...
    local role="$1" tgt="$2"; shift 2
    tmux split-window -P -F '#{pane_id}' "$@" -t "$tgt" -c "$ws" "$(idle_cmd "$role")"
  }

  if [ "$n" -le 2 ]; then
    [ "$n" -ge 1 ] && record "$1" "$(split_idle "$1" "$SESSION:w0" -h -p 50)"
    [ "$n" -eq 2 ] && record "$2" "$(split_idle "$2" "$SESSION:w0.1" -v -p 50)"
    tmux rename-window -t "$SESSION:w0" "$(tab_name Orchestrator "$@")"
    tmux select-pane -t "$SESSION:0.0"           # focus orchestrator (by index; w0 renamed above)
  else
    record "$1" "$(split_idle "$1" "$SESSION:0" -h -p 50)"
    tmux rename-window -t "$SESSION:0" "$(tab_name Orchestrator "$1")"; shift
    local win=1
    while [ "$#" -gt 0 ]; do
      local r1="$1" r2=""
      local wid; wid=$(tmux new-window -P -F '#{window_id}' -t "$SESSION" -c "$ws" "$(idle_cmd "$1")")
      record "$1" "$(tmux display -p -t "$wid" '#{pane_id}')"
      shift
      [ "$#" -gt 0 ] && { r2="$1"; record "$1" "$(split_idle "$1" "$wid" -h -p 50)"; shift; }
      tmux rename-window -t "$wid" "$(tab_name "$r1" ${r2:+"$r2"})"
      win=$((win+1))
    done
  fi
  style_windows
}

# team_ready <title> — and how to get there
team_ready() {
  if [ "$MUX" = rex ]; then
    ui_title "$1" "in Rex"
    printf "  ${GREEN}✓${NC} session  ${B}%s${NC}  ${GRAY}(in Rex's session list, or: %s attach %s)${NC}\n" "$SESSION" "$INVOKE" "$SESSION" >&2
    printf "  ${GRAY}·${NC} stop     ${DIM}%s stop${NC}\n" "$INVOKE" >&2
    return 0
  fi
  ui_title "$1"
  printf "  ${GREEN}✓${NC} attach   ${B}tmux attach -t %s${NC}\n" "$SESSION" >&2
  printf "  ${GRAY}·${NC} next window ${DIM}Ctrl-b n${NC}   ${GRAY}·${NC} zoom ${DIM}Ctrl-b z${NC}   ${GRAY}·${NC} stop ${DIM}%s stop${NC}\n" "$INVOKE" >&2
}

# auto_name -> lowest free <repo>-<N>
auto_name() { local i=1; while session_exists "${SESSION_PREFIX}-$i"; do i=$((i+1)); done; echo "$i"; }

# resolve_session [name] -> echoes a UNIQUE session name. Given a name, uses
# <repo>-<name> (must be free). Otherwise prompts (default = next free number).
resolve_session() {
  local want="$1"
  if [ -z "$want" ]; then
    local def; def=$(auto_name)
    want=$(ui_input "team name:" "$def")        # Enter keeps the auto number
    [ -n "$want" ] || want="$def"
  fi
  local n="${SESSION_PREFIX}-${want}"
  session_exists "$n" && die "a team named '$n' is already running (stop it first, or pick another name)"
  echo "$n"
}
