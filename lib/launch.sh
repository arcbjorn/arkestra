# shellcheck shell=bash
# =====================================================================
# LAUNCH: compose the brief, then build the panes (launch_rex, or the tmux
# half below); all workers run in the SHARED workspace.
# =====================================================================
launch() {
  local roles="$1" repo="$2" ws="$3"
  ignore_scratch "$repo"
  local out="$ws/.agent-out"; mkdir -p "$out"
  team_new "$out"
  local r; for r in $PRIORITY; do forget_runs "$r" "$out"; done      # of an earlier team
  rm -f "${out:?}/.down"
  last_run "$out" > "$out/.log-before"
  rm -f "${out:?}/.lead" "${out:?}/PLAN" "${out:?}/.log-plan"      # and what it was working towards

  lead_note "$out" cli "$ORCH"; lead_note "$out" name "$SESSION"; lead_note "$out" root "$repo"
  lead_note "$out" team "$SESSION, $(date +%s)"
  # shellcheck disable=SC2086
  layout_new $roles > "$out/.layout"
  # the lead must dispatch only to roles that are on this team
  for r in $roles; do resolved "$r"; printf '%s %s %s\n' "$r" "$T_CLI" "$T_MODEL"; done | write_brief "$out"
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
  local r out="$3/.agent-out"
  for r in $1; do resolved "$r"; banner_for "$r" "$T_CLI" "$T_MODEL" > "$out/.banner-$r"; done
  if [ "$MUX" = rex ]; then launch_rex "$@"; else launch_tmux "$@"; fi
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
