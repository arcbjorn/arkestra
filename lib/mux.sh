# shellcheck shell=bash
# =====================================================================
# MULTIPLEXER: Rex first, tmux as the fallback
# =====================================================================
# A team runs on Rex whenever a Rex server on this machine answers, and on tmux
# otherwise. ARKESTRA_MUX=rex|tmux (or --mux) forces one. Only LAUNCH decides:
# after that the pane ids in PANES.md say which multiplexer a team lives on, so
# dispatch/wait/model follow the team whatever the variable says later.
MUX="tmux"            # set by select_mux at launch

# select_mux — decide where this launch goes. Sets MUX.
select_mux() {
  case "${ARKESTRA_MUX:-auto}" in
    rex)  rex_detect true || die "cannot use Rex: $REX_WHY"; MUX=rex ;;
    tmux) command -v tmux >/dev/null 2>&1 || die "tmux is not installed"; MUX=tmux ;;
    auto)
      if rex_detect; then MUX=rex
      elif command -v tmux >/dev/null 2>&1; then
        MUX=tmux
        # silent when Rex simply is not there; explain when it is but was passed over
        [ -z "$REX_BIN" ] || printf "  ${YELLOW}!${NC} ${DIM}using tmux: %s${NC}\n" "$REX_WHY" >&2
      elif [ -n "$REX_BIN" ] && rex_detect true; then MUX=rex      # the only option: start it
      else die "needs Rex (https://www.superlogical.com/rex) or tmux — $REX_WHY"; fi ;;
    *) die "the multiplexer must be rex, tmux or auto (got '$ARKESTRA_MUX')" ;;
  esac
}

# session_exists <name> — is the name taken on the multiplexer we launch on?
session_exists() {
  if [ "$MUX" = rex ]; then rex_sessions | cut -f2- | grep -qxF -- "$1"
  else tmux has-session -t "=$1" 2>/dev/null; fi
}

# team_load <out> — which panes does the team have now? Sets MUX, REX_SES or SESSION, and OPEN,
# a line for each pane: its id, its tab, its name. Fails if the session is not there.
OPEN=""
team_load() {
  OPEN=""
  if [ -f "$1/REX" ]; then
    MUX=rex
    ( rex_load_team "$1" ) 2>/dev/null || return 1
    rex_load_team "$1"
    OPEN=$(rex_cli 'do' -s "$REX_SES" -e 'for _, b in ipairs(rex.session.list_blocks{}.blocks) do
      if b.window_id then print(b.block_id .. " " .. b.window_id .. " " .. (b.label or "")) end end' 2>/dev/null) || OPEN=""
  else
    MUX=tmux
    SESSION=$(tmux list-sessions -F '#{session_name}:#{@arkestra_workspace}' 2>/dev/null \
      | awk -v w="${1%/.agent-out}" '{i=index($0, ":")} substr($0, i+1)==w {print substr($0, 1, i-1); exit}' || true)
    [ -z "$SESSION" ] || OPEN=$(tmux list-panes -s -t "=$SESSION" -F '#{pane_id} #{window_id} #{@arkestra_name}' 2>/dev/null) || OPEN=""
  fi
  [ -n "$OPEN" ]
}
# pane_id <role> <out> — its pane, or the one it had. "lead" is one, too.
pane_id() {
  local id
  if [ "$1" != lead ]; then sed -n "s/^$1 .*pane=\([^ ]*\).*/\1/p" "$2/PANES.md" 2>/dev/null || true; return 0; fi
  id=$(lead_field "$2" pane)
  [ -n "$id" ] || id=$(printf '%s\n' "$OPEN" | awk '$3=="Arkestra" && $4=="Orchestrator" {print $1; exit}')
  printf '%s\n' "$id"
}
# tab_of <role> <out> — the tab its pane is in; nothing if that is closed. Call team_load first.
tab_of() { printf '%s\n' "$OPEN" | awk -v p="$(pane_id "$1" "$2")" 'p != "" && $1==p {print $2; exit}'; }
is_open() { [ -n "$(tab_of "$1" "$2")" ]; }

# own_pane — the pane this command runs in
own_pane() {
  if [ "$MUX" = rex ]; then printf '%s' "${REX_BLOCK:-${ARKESTRA_BLOCK:-}}"
  elif [ -n "${TMUX:-}" ]; then printf '%s' "${TMUX_PANE:-}"; fi
}

# open_pane <role> <out> <name> <command> [<flags for Rex>] — in its place (see place_for);
# echoes its id. The pane that the user is in stays the active one.
open_pane() {
  local out="$2" ws="${2%/.agent-out}" name="$3" cmd="$4" id tab p top
  if [ "$MUX" = rex ]; then
    # shellcheck disable=SC2086
    id=$(rex_open "$name" "$ws" "${PLACE:-tab:$(role_name "$1")}" "$ANCHOR" ${5:-} -- sh -c "$cmd") || return 1
    top="$ANCHOR"
    for p in $COLUMN; do rex_cli block move -s "$REX_SES" "$p" below "$top" >/dev/null 2>&1 || true; top="$p"; done
    printf '%s' "$id"; return 0
  fi
  set -- -d -P -F '#{pane_id}' -c "$ws"
  case "$PLACE" in
    left)  id=$(tmux split-window "$@" -h -b ${COLUMN:+-f} -p 50 -t "$ANCHOR" "$cmd") ;;
    right) id=$(tmux split-window "$@" -h -p 50 -t "$ANCHOR" "$cmd") ;;
    above) id=$(tmux split-window "$@" -v -b -p 50 -t "$ANCHOR" "$cmd") ;;
    below) id=$(tmux split-window "$@" -v -p 50 -t "$ANCHOR" "$cmd") ;;
    *) false ;;
  esac 2>/dev/null || {      # a tab of its own, also if there is no room to split one once more
    tab=$(printf '%s\n' "$OPEN" | awk -v p="$ANCHOR" 'p == "" {t = $2} p != "" && ($1==p || $2==p) {t = $2; exit} END {print t}')
    id=$(tmux new-window "$@" -a -t "$tab" "$cmd") || return 1
    # not every tmux can put a window in front of another one, but all can swap them
    case "$PLACE" in before|left|above) tmux swap-window -d -s "$(tmux display -p -t "$id" '#{window_id}')" -t "$tab" ;; esac
  }
  tmux_title "$id" "$name"
  printf '%s' "$id"
}

# name_tab <role> <out> — the tab this role is in gets the names of all that are in it now
name_tab() {
  local r tab names=""
  team_load "$2" || return 0
  tab=$(tab_of "$1" "$2"); [ -n "$tab" ] || return 0
  for r in lead $PRIORITY; do
    [ "$(tab_of "$r" "$2")" = "$tab" ] || continue
    if [ "$r" = lead ]; then names="Orchestrator"; else names="$names${names:+ + }$(role_name "$r")"; fi
  done
  if [ "$MUX" = rex ]; then rex_cli window rename -s "$REX_SES" "$tab" "$names" >/dev/null 2>&1 || true
  else tmux rename-window -t "$tab" "$names" 2>/dev/null || true; style_windows; fi
}

# open_idle <role> <out> <cli> — a pane that shows the role's banner above a plain shell, where
# .layout wants it; echoes its id
open_idle() {
  open_pane "$1" "$2" "$(pane_name "$1" "$3")" \
    "clear; cat $(shquote "$2/.banner-$1") 2>/dev/null; exec $(shquote "${SHELL:-/bin/sh}")"
}

# reopen <role> <out> — a closed pane, back in its place. Call team_load first.
reopen() {
  local role="$1" out="$2" id cli
  settle "$role" "$out"
  cli=$(sed -n "s/^$role .*harness=\([^ ]*\).*/\1/p" "$out/PANES.md")
  place_for "$role" "$out" "$(layout_of "$out")"
  id=$(open_idle "$role" "$out" "$cli") || return 1
  panes_update "$role" "$id" - - "$out/PANES.md"
  name_tab "$role" "$out"
}
