# shellcheck shell=bash
# =====================================================================
# WHICH TEAMS THERE ARE
# =====================================================================
# set_prefix — scope session names to the current repo. tmux session names allow
# no '.'/':', so sanitize the basename; fall back to "arkestra" outside a repo.
set_prefix() {
  local repo; repo=$(git rev-parse --show-toplevel 2>/dev/null) || return 0
  local b; b=$(basename "${repo%/.worktrees/*}" | tr '.:' '__')      # also from a team's own worktree
  [ -n "$b" ] && SESSION_PREFIX="$b"
}

# team_field <team> root|workspace — a team is session:<id> on Rex, or a tmux session's
# name. The colon after that name matters: show-options wants a pane.
team_field() {
  case "$1" in
    session:*) rex_team_field "$1" "$2" ;;
    tree:*) if [ "$2" = root ]; then main_checkout "${1#tree:}"; else printf '%s\n' "${1#tree:}"; fi ;;
    *) tmux show-options -qv -t "=$1:" "@arkestra_$2" 2>/dev/null || true ;;
  esac
}

# team_matches_repo <team> <root> — was it launched for that repo or worktree?
team_matches_repo() {
  local f d
  for f in root workspace; do
    d=$(canonical_dir "$(team_field "$1" "$f")") || continue
    if [ "$d" = "$2" ]; then return 0; fi
  done
  return 1
}

current_arkestra_sessions() {
  local sessions="$1" root="$2" s
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    if team_matches_repo "$s" "$root"; then printf '%s\n' "$s"; fi
  done <<EOF
$sessions
EOF
}

session_options() {
  local sessions="$1" s out=""
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    local win attached state
    case "$s" in session:*)
      out=$(printf '%s\n%s\tRex\t%s' "$out" "$(rex_label "$s")" "$(rex_team_field "$s" workspace)"); continue ;;
    tree:*) out=$(printf '%s\n%s\tnot running, left its worktree' "$out" ".worktrees/${s##*/}"); continue ;; esac
    win=$(tmux list-windows -t "=$s" -F '#{window_name}' 2>/dev/null | head -1)
    attached=$(tmux display-message -p -t "=$s:" '#{session_attached}' 2>/dev/null || echo 0)
    if [ "${attached:-0}" -gt 0 ]; then state="attached"; else state="detached"; fi
    out=$(printf '%s\n%s\t%s\t%s' "$out" "$s" "$state" "${win:-unknown}")
  done <<EOF
$sessions
EOF
  printf '%s\n' "$out" | sed '/^$/d'
}

# team_list — what stop (teams) and sessions (all) can act on, one per line: Rex teams as
# session:<id>, tmux sessions by name (a tmux name cannot contain a colon).
# ARKESTRA_MUX limits it to one of the two, except that a Rex team's own lead
# (ARKESTRA_BLOCK) always sees Rex, whatever the user's shell profile says.
# Call rex_look first; it cannot be done here, in a subshell.

team_list() {   # [all] — all: with the tmux sessions that are not teams
  if [ -n "$REX_ENDPOINT" ]; then rex_teams; fi
  if [ "${ARKESTRA_MUX:-auto}" = rex ]; then return 0; fi
  if [ "${1:-}" = all ]; then list_sessions; else tmux_teams; fi
}

# team_pick <header> <teams> — let the user choose one; echoes it as team_list does.
# Matched by row, not by name: a Rex team and a tmux session may share one.
team_pick() {
  local opts line n
  opts=$(session_options "$2")
  line=$(ui_choose "$1" "$opts")
  [ -n "$line" ] || return 0
  n=$(printf '%s\n' "$opts" | grep -nxF -- "$line" | head -1 | cut -d: -f1)
  if [ -n "$n" ]; then printf '%s\n' "$2" | sed -n "${n}p"
  else rex_team_id "$line" || printf '%s' "${line%%$'\t'*}"; fi      # a typed name
}

# =====================================================================
# `arkestra sessions` — list running teams (and tmux sessions) and go to one.
# Rex: show it in the app. tmux: inside an existing client we switch-client
# (attach refuses to nest); from a plain shell, attach. Pass a name to skip the
# picker.
# =====================================================================
cmd_sessions() {
  local want="$*"
  rex_look
  local sessions; sessions=$(team_list all)
  if [ -z "$sessions" ]; then printf "  ${GRAY}no running sessions.${NC}\n" >&2; return 0; fi

  local target=""
  if [ -n "$want" ]; then
    target=$(rex_team_id "$want") || {
      target="$want"
      [ "${ARKESTRA_MUX:-auto}" != rex ] && tmux has-session -t "=$target" 2>/dev/null || die "no session '$target'"
    }
  elif [ "$(printf '%s\n' "$sessions" | grep -c .)" = 1 ]; then
    target="$sessions"                                 # only one running
  else
    target=$(team_pick "attach session" "$sessions")
    [ -n "$target" ] || { printf "  ${DIM}cancelled.${NC}\n" >&2; return 0; }
  fi

  case "$target" in session:*) rex_show "$target" "$(rex_label "$target")"; return ;; esac

  if [ -n "${TMUX:-}" ]; then exec tmux switch-client -t "=$target"
  else exec tmux attach -t "=$target"; fi
}
