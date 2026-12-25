# shellcheck shell=bash
# =====================================================================
# `arkestra stop` — end the chosen team, then prune its worktree and .agent-out
# (--keep-out leaves sentinels/PANES.md for inspection). Only teams that arkestra
# launched are ever offered: the same server holds whatever else the user works on.
# =====================================================================
# left_trees <repo> — worktrees of teams that do not run any more, as targets for stop
left_trees() {
  local d
  own_trees "$1" | while IFS= read -r d; do [ -n "$(team_in "$d")" ] || printf 'tree:%s\n' "$d"; done
}
say_left() {
  [ -z "$1" ] || printf "  left by teams that no longer run: %s. To finish that: %s stop, in a terminal\n" \
    "$(printf '%s\n' "$1" | sed 's|.*/|.worktrees/|' | some_of)" "$INVOKE" >&2
}

# team_here <team> <top of this checkout> — is it a team of this project? Also from another of its worktrees.
team_here() {
  local here there; there=$(team_field "$1" root)
  [ -n "$2" ] && [ -n "$there" ] || return 1          # git takes "" for the folder we are in
  here=$(canonical_dir "$(main_checkout "$2")") && there=$(canonical_dir "$(main_checkout "$there")") &&
    [ "$here" = "$there" ]
}
# stop_stranger <team> — the only team that runs is that of another project. Whoever types `stop` may
# not know that, so this asks, and just Enter leaves it alone. A script cannot answer: it is refused.
stop_stranger() {
  local name where pick
  name=$(session_options "$1" | cut -f1); where=$(short_path "$(team_field "$1" workspace)")
  where="${where:-an unknown folder}"
  can_ask || die "the only team that runs, $name, works in $where and not here — nothing stopped. To stop it: $INVOKE stop --current, in that folder"
  pick=$(ui_choose "the only team that runs is $name, in $where. Stop that one?" "no, it goes on
yes, stop it")
  case "$pick" in [yY]*) return 0 ;; *) return 1 ;; esac
}

cmd_stop() {
  local keep_out=0 all=0 current=0 assume_yes=0
  while [ "$#" -gt 0 ]; do case "$1" in
    --keep-out) keep_out=1 ;; --all) all=1 ;; --current) current=1 ;;
    --yes|-y) assume_yes=1 ;;
  esac; shift; done
  [ "$all" = 1 ] && [ "$current" = 1 ] && die "stop --current cannot be combined with --all"
  # A lead that ran into an error has "restarted" its team, which ended it as well.
  if in_lead && [ "$current" = 0 ]; then
    die "you lead a team, and this would end it and you — nothing stopped. If something does not work, tell the user. Only if they asked you to end this team: $INVOKE stop --current"
  fi

  rex_look
  local sessions targets="" top="" left=""
  sessions=$(team_list); top=$(git rev-parse --show-toplevel 2>/dev/null || true)
  [ -z "$top" ] || left=$(left_trees "$top")
  if [ "$current" = 1 ]; then
    local root count
    [ -n "$top" ] || die "stop --current must run inside a git repo"
    root=$(canonical_dir "$top") || die "cannot resolve repo path: $top"
    targets=$(current_arkestra_sessions "$sessions" "$root" || true)
    [ -n "$targets" ] || targets=$(printf '%s\n' "$left" | grep -xF "tree:$top" || true)
    count=$(printf '%s\n' "$targets" | grep -c . || true)     # grep fails on 0
    case "$count" in
      0) printf "  ${GRAY}no arkestra session for current repo: %s${NC}\n" "$top" >&2; say_left "$left"; return 0 ;;
      1) : ;;
      *) printf "  ${RED}✗${NC} stop --current matched multiple sessions for ${B}%s${NC}; nothing stopped.\n" "$top" >&2
         session_options "$targets" | cut -f1 | sed 's/^/    /' >&2
         exit 1 ;;
    esac
  elif [ "$all" = 1 ]; then targets="$sessions"
  else
    # what a team has left is a question, so it is only offered where somebody can answer
    targets="$sessions"
    ! can_ask || targets=$(printf '%s\n%s\n' "$sessions" "$left" | sed '/^$/d')
    if [ "$(printf '%s\n' "$targets" | grep -c .)" -gt 1 ]; then
      targets=$(team_pick "stop which team? (or --all)" "$targets")
      [ -n "$targets" ] || { printf "  ${DIM}cancelled.${NC}\n" >&2; return 0; }
    elif [ -n "$targets" ] && ! team_here "$targets" "$top" && ! stop_stranger "$targets"; then
      printf "  ${DIM}cancelled: nothing has changed.${NC}\n" >&2; return 0
    fi
  fi
  if [ -z "$targets" ]; then printf "  ${GRAY}no running teams.${NC}\n" >&2; say_left "$left"; return 0; fi

  # First all questions, and the end of each team right after its own; then what became of its
  # files. On another file handle, as the questions are answered on stdin.
  local t root ws owned runs i=0 n=0
  local roots wss plans dos
  while IFS= read -r t <&3; do
    [ -n "$t" ] || continue
    # what belongs to the team has to be asked while it still exists
    ws=$(team_field "$t" workspace); root=$(team_field "$t" root); owned=0 runs=1
    case "$t" in
      session:*) if rex_owns_out "$t" "$ws"; then owned=1; fi ;;
      tree:*)    owned=1 runs=0 ;;
      *)         if tmux_owns_out "$t" "$ws"; then owned=1; fi ;;
    esac
    PLAN="" DECISION=remove
    if [ -n "$ws" ] && [ -d "$ws" ]; then finish_ask "$root" "$ws" "$owned" "$keep_out" "$assume_yes" "$runs"; fi
    if [ "$DECISION" = cancel ]; then printf "  ${DIM}cancelled: nothing has changed.${NC}\n" >&2; continue; fi
    if [ "$owned" = 1 ]; then end_team_procs "$ws/.agent-out"; runs "$ws/.agent-out" total >&2 || true; fi
    case "$t" in session:*) rex_stop_team "$t" ;; tree:*) : ;; *) tmux_stop_team "$t" ;; esac || continue
    case "$t" in session:*) rm -f "${REX_STATE:?}/${t#session:}" ;; esac
    roots[n]="$root" wss[n]="$ws" plans[n]="$PLAN" dos[n]="$DECISION"; n=$((n+1))
  done 3<<EOF
$targets
EOF
  while [ "$i" -lt "$n" ]; do
    [ -z "${wss[i]}" ] || finish_do "${roots[i]}" "${wss[i]}" "${plans[i]}" "${dos[i]}" "$assume_yes"
    i=$((i+1))
  done
  # Last, because it ends this process too. From /, as our directory may be gone.
  if [ -n "$REX_OWN" ]; then cd / && rex_cli kill "$REX_OWN" >/dev/null 2>&1; fi
  if [ -n "$TMUX_OWN" ]; then cd / && tmux kill-session -t "=$TMUX_OWN" 2>/dev/null; fi
}
