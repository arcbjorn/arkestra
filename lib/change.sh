# shellcheck shell=bash
# =====================================================================
# `arkestra add`, `remove`, `restore` — change a team while it works, or bring back what was
# closed. The lead keeps its context: it is told what has changed (tell_lead).
# =====================================================================
# roles_from <command> <names...> — the short names; dies if one is none
roles_from() {
  local what="$1" r id roles=""; shift
  for r in "$@"; do
    id=$(role_id "$r")
    case "$r" in lead|[Oo]rchestrator) die "the orchestrator is always on the team. If its pane is closed: $INVOKE restore" ;; esac
    is_role "$id" || die "$what <role>... — roles: $PRIORITY"
    roles="$roles $id"
  done
  [ -n "$roles" ] || die "$what <role>... — roles: $PRIORITY"
  # shellcheck disable=SC2086
  order_roles $roles
}

cmd_add() {
  local out r id cli model line new="" lay roles
  roles=$(roles_from add "$@") || exit $?
  out=$(team_out) || exit $?
  for r in $roles; do [ -n "$(pane_id "$r" "$out")" ] || new="$new $r"; done
  team_load "$out" || die "the team is not running — $(restart_hint)"
  if [ -n "$new" ]; then preflight "$new" "nothing added" || exit $?; fi
  one_dispatch "$out"
  for r in $roles; do
    team_load "$out" || die "the team is not running — $(restart_hint)"
    line=$(awk -v r="$r" '$1==r' "$out/PANES.md")
    if [ -n "$line" ]; then
      if is_open "$r" "$out"; then ui_ok "the $(role_name "$r") is on the team already"
      elif reopen "$r" "$out"; then ui_ok "the $(role_name "$r") is back"
      else die "could not open a pane for the $(role_name "$r")"; fi
      continue
    fi
    eval "model=\${RESOLVED_$r:-}"; eval "cli=\${RESOLVED_H_$r:-}"
    [ -n "$cli" ] || die "the $(role_name "$r") has just left the team — nothing added"
    lay=$(layout_of "$out" | layout_add "$r")
    banner_for "$r" "$cli" "$model" > "$out/.banner-$r"
    place_for "$r" "$out" "$lay"
    id=$(open_idle "$r" "$out" "$cli") || die "could not open a pane for the $(role_name "$r") — nothing added"
    printf '%s\n' "$lay" > "$out/.layout"
    panes_put "$r" "$id" "$cli" "$model" "$out/PANES.md"
    name_tab "$r" "$out"; team_brief "$out"
    tell_lead "$out" "The user has added the $(role_name "$r") ($r, $cli · $model) to the team. From now on you can dispatch to it like to the others."
    ui_ok "the $(role_name "$r") is on the team: $cli · $model"
  done
  layout_of "$out" | layout_show
}

# cmd_remove <role>... — never one at work, nor something that the user has opened in its pane
cmd_remove() {
  local out r id name roles own="" n mate
  roles=$(roles_from remove "$@") || exit $?
  out=$(team_out) || exit $?
  one_dispatch "$out"
  for r in $roles; do [ -n "$(pane_id "$r" "$out")" ] || die "the $(role_name "$r") is not on this team — nothing removed"; done
  for r in $roles; do
    name=$(role_name "$r"); id=$(pane_id "$r" "$out")
    [ "$(team_roles "$out" | grep -c .)" -gt 1 ] || die "the $name is the only one left — nothing removed. To end the team: $INVOKE stop"
    if team_load "$out" && is_open "$r" "$out"; then
      [ -f "$out/$r.done" ] || { [ ! -f "$out/.block-$r" ] && [ ! -f "$out/.current-$r" ]; } \
        || die "the $name is still working — nothing removed. Wait for its result, or close its pane first"
      if [ "$id" = "$(own_pane)" ]; then own="$id"
      elif [ "$MUX" = rex ]; then
        rex_probe "$id"
        [ -n "$P_EXIT" ] || is_shell_name "$P_FG" || die "the $name pane is running '$P_FG' — nothing removed; quit it first"
        rex_cli block close -s "$REX_SES" "$id" >/dev/null 2>&1 || die "Rex could not close the $name pane — nothing removed"
      else
        ! pane_busy "$(tmux display -p -t "$id" '#{pane_pid}' 2>/dev/null)" || die "something is running in the $name pane — nothing removed; quit it first"
        tmux kill-pane -t "$id" 2>/dev/null || die "tmux could not close the $name pane — nothing removed"
      fi
    fi
    n=$(cat "$out/.log-$r" 2>/dev/null || true)
    [ -f "$out/.open-$r" ] || n=""      # a result that the lead does not know yet
    forget_runs "$r" "$out"; rm -f "${out:?}/$r.done"
    mate=$(layout_of "$out" | awk -v r="$r" '{ for (i = 1; i <= NF; i++) if ($i == r) { $i = ""; print; exit } }')
    layout_of "$out" | layout_drop "$r" > "$out/.layout.tmp"; mv -f "$out/.layout.tmp" "$out/.layout"
    panes_put "$r" "" "" "" "$out/PANES.md"
    for id in $mate; do name_tab "$id" "$out"; done
    team_brief "$out"
    tell_lead "$out" "The user has removed the $name ($r) from the team. Do not dispatch to it any more.${n:+ What came of its last task: $INVOKE log $n}"
    ui_ok "the $name has left the team${n:+; what came of its last task: $INVOKE log $n}"
  done
  layout_of "$out" | layout_show
  [ -n "$own" ] || return 0      # last, because it ends this process too
  next_dispatch
  if [ "$MUX" = rex ]; then rex_cli block close -s "$REX_SES" "$own" >/dev/null 2>&1; else tmux kill-pane -t "$own"; fi
}

cmd_restore() {
  local out r back="" missing="" lead say
  [ "$#" -eq 0 ] || die "restore — brings back every pane that was closed, and the orchestrator. It takes no names"
  out=$(team_out) || exit $?
  one_dispatch "$out"
  if ! team_load "$out"; then restore_team "$out"; return; fi
  for r in $(team_roles "$out"); do is_open "$r" "$out" || missing="$missing $r"; done
  for r in $missing; do
    team_load "$out" || true
    reopen "$r" "$out" || die "could not open a pane for the $(role_name "$r")"
    back="$back${back:+, }the $(role_name "$r")"
  done
  team_load "$out" || true
  lead=$(lead_state "$out")
  [ -z "$back" ] || ui_ok "back: $back"
  if [ "$lead" = up ]; then
    [ -n "$back" ] || ui_ok "nothing was closed: the whole team is there"
  else
    lead_again "$out"; say="$SAY"
    lead_reopen "$out" "$lead"
    [ -z "$say" ] || printf "    ${DIM}%s${NC}\n" "$say" >&2
  fi
  layout_of "$out" | layout_show
  [ -z "$LEAD_HERE" ] || { next_dispatch; exec bash "$out/.orch.sh"; }
}

# restore_team <out> — nothing is left of the session: every pane was closed, or the computer
# was restarted. The same team again, with what it has done so far.
restore_team() {
  local out="$1" ws="${1%/.agent-out}" root roles r line cli model mux=tmux old
  roles=$(team_roles "$out" | tr '\n' ' ')
  if [ -f "$out/REX" ] || grep -q 'pane=block:' "$out/PANES.md"; then mux=rex; fi
  if [ "$mux" = rex ]; then
    # A server that does not answer may still have the team.
    rex_detect true || die "cannot use Rex, where this team was: $REX_WHY"
    if [ -f "$out/REX" ]; then
      rex_load_team "$out"
      if rex_sessions | cut -f 1 | grep -qxF -- "$REX_SES"; then die "the team's Rex session is there, but does not answer; try again"; fi
      rm -f "${REX_STATE:?}/${REX_SES#session:}"
    fi
  fi
  ARKESTRA_MUX=$mux select_mux
  for r in $roles; do
    settle "$r" "$out"
    line=$(awk -v r="$r" '$1==r{print; exit}' "$out/PANES.md")
    cli=$(printf '%s' "$line" | sed -E 's/.*harness=([^ ]+).*/\1/'); model=$(printf '%s' "$line" | sed -E 's/.*model=(.+)$/\1/')
    eval "RESOLVED_$r=\"\$model\""; eval "RESOLVED_H_$r=\"\$cli\""
  done
  root=$(lead_field "$out" root); [ -d "$root" ] || root="$ws"
  SESSION=$(lead_field "$out" name)
  if [ -z "$SESSION" ] || session_exists "$SESSION"; then SESSION="$SESSION_PREFIX-$(auto_name)"; fi
  lead_again "$out"
  # shellcheck disable=SC2086
  layout_new $roles > "$out/.layout"
  old=$(cat "$out/PANES.md"); : > "$out/PANES.md"; rm -f "${out:?}/REX"
  if ! { ( open_team "$roles" "$root" "$ws" ) && team_load "$out"; }; then
    printf '%s\n' "$old" > "$out/PANES.md"; rm -f "${out:?}/.lead-up"
    die "the team could not be brought back"
  fi
  lead_note "$out" name "$SESSION"
  team_ready "the team is back"
  printf "  ${GRAY}·${NC} ${DIM}The orchestrator: %s${NC}\n" "$SAY" >&2
}

# =====================================================================
# `arkestra model [<role>] [[<harness>] <model>]` — change a LIVE team's worker
# model without restarting. Workers are stateless per-dispatch (dispatch reads
# harness/model from PANES.md each time), so rewriting PANES.md is enough — the
# orchestrator (pane 0) keeps all its context. Refreshes the worker's banner too.
# =====================================================================

cmd_model() {
  local role="${1:-}" a2="${2:-}" a3="${3:-}"
  local repo; repo=$(git rev-parse --show-toplevel 2>/dev/null) || die "not in a git repo"
  local panes="$repo/.agent-out/PANES.md"
  [ -f "$panes" ] || die "no running team found ($panes missing)"
  if [ -z "$role" ]; then
    local picked_role
    picked_role=$(ui_choose "worker to retarget:" "$(live_role_options "$panes")")
    role=$(choice_value "$picked_role")
    [ -n "$role" ] || die "nothing picked"
  fi
  role=$(role_id "$role")

  local line; line=$(awk -v r="$role" '$1==r{print; exit}' "$panes" 2>/dev/null)
  [ -n "$line" ] || die "role '$role' not on the running team (no $role line in PANES.md)"

  # Supported shapes:
  #   model
  #   model coding
  #   model coding <model>
  #   model coding opencode
  #   model coding opencode <model>
  local harness model pane current_harness current_model
  pane=$(printf '%s' "$line" | sed -E 's/.*pane=([^ ]+).*/\1/')
  current_harness=$(printf '%s' "$line" | sed -E 's/.*harness=([^ ]+).*/\1/')
  current_model=$(printf '%s' "$line" | sed -E 's/.*model=(.+)$/\1/')
  if [ -n "$a3" ]; then
    harness="$a2"
    model="$a3"
  elif [ -n "$a2" ]; then
    if is_harness "$a2"; then
      harness="$a2"
      if [ "$harness" = "$current_harness" ]; then
        model=$(pick_model_for_harness "$harness" "$current_model")
      else
        model=$(pick_model_for_harness "$harness")
      fi
    else
      harness="$current_harness"
      model="$a2"
    fi
  else
    harness=$(pick_harness_for_role "$role" "$current_harness")
    if [ "$harness" = "$current_harness" ]; then
      model=$(pick_model_for_harness "$harness" "$current_model")
    else
      model=$(pick_model_for_harness "$harness")
    fi
  fi

  valid_for "$harness" "$model" || printf "  ${YELLOW}!${NC} ${DIM}%s may not list '%s' — dispatching anyway${NC}\n" "$harness" "$model" >&2

  # rewrite ONLY this role's line; "-" keeps the pane, which a Rex dispatch may
  # have replaced since we read it.
  panes_update "$role" - "$harness" "$model" "$panes"
  # whoever asks for it by name wants it tried again, also if its service has just failed
  local down="$repo/.agent-out/.down"
  if [ -f "$down" ]; then
    awk -F '\t' -v c="$harness" -v m="$model" '!($2==c && $3==m)' "$down" > "$down.tmp" && mv -f "$down.tmp" "$down"
  fi

  # refresh the idle banner so the pane shows the new model (cosmetic but honest).
  local out="$repo/.agent-out"
  banner_for "$role" "$harness" "$model" > "$out/.banner-$role"
  case "$pane" in
    block:*) rex_refresh_banner "$role" "$out" "$harness" ;;
    *) tmux_title "$pane" "$(pane_name "$role" "$harness")"
       # not over a run that can still be read, nor into what somebody has opened there
       [ -f "$out/.current-$role" ] || pane_busy "$(tmux display -p -t "$pane" '#{pane_pid}' 2>/dev/null)" \
         || tmux_type "$pane" "clear; cat $(shquote "$out/.banner-$role")" 2>/dev/null || true ;;
  esac

  printf "  ${GREEN}✓${NC} ${B}%s${NC} ${GRAY}→${NC} ${CYAN}%s${NC} ${GRAY}·${NC} %s  ${DIM}(next dispatch uses it; orchestrator context kept)${NC}\n" \
    "$(role_name "$role")" "$harness" "$model" >&2
}
