# shellcheck shell=bash
# =====================================================================
# THE LEAD: its instructions, its program, its conversation
# =====================================================================
# pick_orchestrator [forced] -> echoes the orchestrator CLI for pane 0. claude is
# the default; codex is the alternative. A non-empty [forced] (from --orch) skips
# the prompt. The chosen CLI must exist on PATH (workers don't need the orch CLI).
pick_orchestrator() {
  local forced="${1:-}"
  if [ -n "$forced" ]; then
    case "$forced" in claude|codex) echo "$forced"; return ;;
      *) die "--orch must be claude or codex (got '$forced')" ;; esac
  fi
  local pick
  pick=$(ui_choose "who orchestrates? (Enter = claude)" "$(printf '● claude  (default)\n○ codex')")
  case "$pick" in *codex*) echo codex ;; *) echo claude ;; esac
}

# lead_ready <claude|codex> — is it there, and logged in as far as it can tell? That takes it a
# tenth of a second. If it says nothing within two, it counts as ready.
lead_ready() {
  local f pid i=0 said
  command -v "$1" >/dev/null 2>&1 || return 1
  f=$(mktemp "${TMPDIR:-/tmp}/arkestra.XXXXXX") || return 0
  if [ "$1" = claude ]; then claude auth status > "$f" 2>/dev/null </dev/null & pid=$!
  else codex login status > "$f" 2>&1 </dev/null & pid=$!; fi
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 40 ]; do i=$((i+1)); sleep 0.05; done
  kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
  said=$(tr -d ' ' < "$f"); rm -f "$f"
  case "$said" in *'"loggedIn":false'*|[Nn]otloggedin*) return 1 ;; esac
}

#   .lead          what `restore` has to know: cli, pane, the team's name and repo, and the
#                  mark in the instructions ("team") by which Codex' conversation is found
#   .orch.sh       the program of its pane
#   .lead-up       pid of that program, only there while the lead runs
#   .lead-session  what Claude Code says about the conversation when it begins
#   .news          what the lead has to be told about the team
lead_field() { sed -n "s/^$2=//p" "$1/.lead" 2>/dev/null || true; }      # out  key
lead_note() {  # out  key  value
  { grep -v "^$2=" "$1/.lead" 2>/dev/null || true; printf '%s=%s\n' "$2" "$3"; } > "$1/.lead.tmp" && mv -f "$1/.lead.tmp" "$1/.lead"
}
brief_of() { if [ "$ORCH" = codex ]; then echo "$1/ORCHESTRATOR-CODEX.md"; else echo "$1/ORCHESTRATOR.md"; fi; }

# write_brief <out> — the lead's instructions, with the roles on its team, so that it gives
# tasks to nobody else. On stdin a line for each: role, CLI, model.
# Claude keeps the strict delegation prompt, while Codex gets a lead/reviewer prompt of its
# own. One file avoids multiline shell-quoting, and claude rejects mixing an inline prompt
# with the file flag.
write_brief() {
  local out="$1" brief src r cli model; brief=$(brief_of "$out"); src="$(self_dir)/${brief##*/}"
  # Without its brief the lead would do the work itself, so do not start one.
  [ -f "$src" ] || die "the lead's instructions are missing: $src"
  {
    # {{INVOKE}} -> the command this install answers to (arkestra / ark), so the lead
    # dispatches via a command that exists here.
    sed "s|{{INVOKE}}|$INVOKE|g" "$src"
    printf '\nTHIS TEAM (%s) has exactly these roles — dispatch ONLY to them, never any other:\n' "$(lead_field "$out" team)"
    while read -r r cli model; do
      printf '  - %s: the %s (%s · %s)\n' "$r" "$(role_name "$r")" "$cli" "$model"
    done
    printf 'The user may change the team while you work. News from arkestra then says so, and "%s status" lists who is on it now: look there before you say that a role is missing.\n' "$INVOKE"
    printf 'If a task needs a role that is not on the team, tell the user (do NOT dispatch it). If they want it on the team: %s add <role>\n' "$INVOKE"
    where_it_works "${out%/.agent-out}"
  } > "$brief.tmp"
  mv -f "$brief.tmp" "$brief"
}
# where_it_works <workspace> — what the lead has to know about the branch, to put in there
where_it_works() {
  local base on; on=$(git -C "$1" symbolic-ref -q --short HEAD 2>/dev/null || true)
  printf '\nWHERE THIS TEAM WORKS: in %s, %s.\n' "$1" "$([ -n "$on" ] && echo "on the branch $on" || echo 'on no branch (a detached HEAD)')"
  if ! own_tree "$1"; then
    printf 'That is the own checkout of the user, so there is nothing to merge. Do not switch branches there unless the user asks for it.\n'; return 0
  fi
  base=$(tree_field "$1" base)
  printf 'That is a git worktree which belongs to this team alone. Commits stay on its branch, and what is not committed is in no branch at all.\n'
  [ -z "$base" ] || printf 'The branch was made from %s. Bring the commits there with "%s merge", but only if the user asks for it; never check out %s here, and leave the other folders of this repository alone.\n' "$base" "$INVOKE" "$base"
}

# team_brief <out> — the same for the team as it is now
team_brief() {
  local r
  for r in $(team_roles "$1"); do on_team "$r" "$1" && printf '%s %s %s\n' "$r" "$T_CLI" "$T_MODEL"; done | write_brief "$1"
}

# lead_command <out> [<conversation> [<first words>]] — how the lead is started. It gets its
# brief via each CLI's native instruction surface. Claude has a system-prompt file flag.
# Codex runs in auto mode (-a never) with full filesystem access so it can control the
# multiplexer's socket for dispatch/model/stop, and uses invocation-scoped
# developer_instructions so the TUI stays idle for the human's actual first task instead of
# arkestra's control brief.
# ARKESTRA_ORCH tells the commands it runs that a lead runs them (in_lead).
lead_command() {
  local brief id="${2:-}" say=""; brief=$(shquote "$(brief_of "$1")")
  [ -z "${3:-}" ] || say=" $(shquote "$3")"
  case "$ORCH" in
    codex) printf 'ARKESTRA_ORCH=codex codex %s-a never -s danger-full-access -c developer_instructions="$(cat %s)"%s%s' \
             "${id:+resume }" "$brief" "${id:+ $id}" "$say" ;;
    *)     printf 'ARKESTRA_ORCH=claude claude --settings %s --append-system-prompt-file %s%s%s' \
             "$(shquote "$1/lead.json")" "$brief" "${id:+ --resume $id}" "$say" ;;
  esac
}

# lead_script <out> <command> [<other command>] — write .orch.sh. The other command is for a
# conversation that the CLI does not find after all: it says so and ends at once.
lead_script() {
  local out="$1" v val
  {
    echo '#!/usr/bin/env bash'
    # A Rex pane gets a fresh login environment, a tmux pane that of the server. Hand over the
    # PATH that passed pre-flight and arkestra's own settings, or `arkestra dispatch` could be
    # missing, or behave differently, in the lead's shell.
    printf 'export PATH=%s\n' "$(shquote "$PATH")"
    if [ "$MUX" = rex ]; then
      # a pane is not told when it runs on a server other than the default one
      printf 'export REX_SERVER=%s\n' "$(shquote "$REX_ENDPOINT")"
      # REX_* is hidden from the commands some orchestrators run (Codex); `stop`
      # needs to know which pane it is in.
      echo 'export ARKESTRA_BLOCK="${REX_BLOCK:-}"'
    fi
    for v in ARKESTRA_INVOKE ARKESTRA_STALL ARKESTRA_COMMAND ARKESTRA_TIMEOUT ARKESTRA_HARD_STRICT ARKESTRA_VIEW ARKESTRA_PRIVATE \
             XDG_CONFIG_HOME XDG_STATE_HOME; do
      eval "val=\${$v:-}"
      if [ -n "$val" ]; then printf 'export %s=%s\n' "$v" "$(shquote "$val")"; fi
    done
    echo 'trap : INT'      # Ctrl-C ends the orchestrator, not the pane
    printf 'up=%s\necho "$$" > "$up"\nclear\n' "$(shquote "$out/.lead-up")"
    if [ -n "${3:-}" ]; then
      printf 'began=$(date +%%s)\n%s || [ $(( $(date +%%s) - began )) -gt 8 ] || {\n%s\n}\n' "$2" "$3"
    else printf '%s\n' "$2"; fi
    printf 'rm -f "$up"\n'
    printf '[ ! -d %s ] || printf "\\n  The orchestrator has ended. Its team is still there. To go on where it stopped: %%s restore\\n\\n" %s\n' \
      "$(shquote "$out")" "$(shquote "$INVOKE")"
    printf 'exec %s\n' "$(shquote "${SHELL:-/bin/sh}")"
  } > "$out/.orch.sh.tmp"
  mv -f "$out/.orch.sh.tmp" "$out/.orch.sh"      # new inode: bash reads a running script as it goes
  echo "starting $(date +%s)" > "$out/.lead-up"
}

# lead_runs <out> — does it? It has a moment to start. Of a team from before .lead nobody
# can tell, so yes.
lead_runs() {
  local up; [ -f "$1/.lead" ] || return 0
  up=$(cat "$1/.lead-up" 2>/dev/null || true)
  case "$up" in
    "") return 1 ;;
    starting*) [ $(( $(date +%s) - ${up#starting } )) -lt 20 ] ;;
    *) kill -0 "$up" 2>/dev/null || return 1
       case "$(ps -o args= -p "$up" 2>/dev/null || true)" in ""|*.orch.sh*) return 0 ;; *) return 1 ;; esac ;;
  esac
}

# lead_conversation <out> — the id of the one it had, if that can be continued. There is none
# before the user has said something.
lead_conversation() {
  local id="" f team
  case "$ORCH" in
    codex)
      # Codex tells nobody its id, but what it was told is in the file: the mark of this team
      team=$(lead_field "$1" team); [ -n "$team" ] || return 0
      f=$(find "${CODEX_HOME:-$HOME/.codex}/sessions" -name 'rollout-*.jsonl' -newer "$1/.log-before" \
            -exec grep -lF -- "THIS TEAM ($team)" {} + 2>/dev/null | while read -r f; do
              # the lead's own, not one of the helpers that it starts
              ! head -n 1 "$f" | grep -qE '"source": ?"cli"' || printf '%s\n' "$f"
            done | tr '\n' '\0' | xargs -0 ls -t 2>/dev/null | head -n 1) || true
      id=$(printf '%s' "${f##*/}" | sed -n -E 's/^rollout-.*-([0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12})\.jsonl$/\1/p') ;;
    *)
      id=$(json_field session_id < "$1/.lead-session" 2>/dev/null) || id=""
      case "$id" in ""|*[!0-9a-zA-Z-]*) return 0 ;; esac
      ls "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"/projects/*/"$id.jsonl" >/dev/null 2>&1 || id="" ;;
  esac
  printf '%s' "$id"
}

# tell_lead <out> <text> — what has changed, unless it has just done that itself. It gets to
# know with the user's next message (Claude, by a hook) or with the next command it runs.
tell_lead() { in_lead || printf '%s\n' "$2" >> "$1/.news"; }
lead_news() {
  # whoever gets to rename the file is the one to tell it
  mv "$1/.news" "$1/.news.$$" 2>/dev/null || return 0
  echo "News from arkestra about your team:"; sed 's/^/- /' "$1/.news.$$"; rm -f "$1/.news.$$"
}

hear_news() {  # <command> — in front of what a lead gets to read anyway
  in_lead || return 0
  case "$1" in dispatch|wait|status|log) lead_news "$(out_here 2>/dev/null)" ;; esac
}

# lead_settings <out> — settings for the Claude lead, on top of the user's own:
#   env     Claude Code ends a command after 2 minutes unless the model asks for more, 10
#           at most. `wait` may take as long as the worker does.
#   hooks   the wake-up. After every command and at the end of every turn, one hook per
#           role looks whether that role has a new task (.wake-<role>). If so it stays,
#           in the background, and brings the result: with asyncRewake, exit code 2 hands
#           the hook's stderr to Claude, and wakes it if it is idle. See cmd_wake.
#           There is one for every role, as one can join the team later.
#           SessionStart leaves a mark, because hooks can be switched off: without it
#           `dispatch` tells the lead to call `wait`. It also notes which conversation this
#           is (.lead-session), so that `restore` can go on with it.
#           UserPromptSubmit brings what the user has changed about the team (lead_news).
lead_settings() {
  local out="$1" r hooks="" cmd line=""
  {
    printf '#!/usr/bin/env bash\nout=%s\n' "$(shquote "$out")"
    # the usual case, many times an hour: nothing to do, and nothing loaded for it
    declare -f lead_news
    printf 'case "$1" in line|log) : ;; news) lead_news "$out"; exit 0 ;;\n'
    printf 'start) touch "$out/.wakes"; cat > "$out/.lead-session"; exit 0 ;;\n'
    printf '*) [ -f "$out/.wake-$1" ] || exit 0; set -- wake "$1" ;; esac\n'
    printf '[ "$1" != log ] || echo "What this team has done so far, according to arkestra:"\n'
    printf 'cd "${out%%/*}" && ARKESTRA_INVOKE=%s exec bash %s "$@"\n' \
      "$(shquote "$INVOKE")" "$(shquote "$(self_dir)/arkestra.sh")"
  } > "$out/.wake.sh"
  json_str() { printf '"%s"' "$(printf '%s' "$1" | sed 's/[\\"]/\\&/g')"; }
  for r in $PRIORITY; do
    cmd=$(json_str "bash $(shquote "$out/.wake.sh") $r")
    hooks="$hooks${hooks:+, }{\"type\": \"command\", \"command\": $cmd, \"asyncRewake\": true, \"timeout\": 86400}"
  done
  # A status line that the user has set up stays: ours would replace it.
  if ! grep -qs '"statusLine"' "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json" \
         "${out%/*}/.claude/settings.json" "${out%/*}/.claude/settings.local.json"; then
    line="
  \"statusLine\": {\"type\": \"command\", \"command\": $(json_str "bash $(shquote "$out/.wake.sh") line"), \"refreshInterval\": 5},"
  fi
  cat > "$out/lead.json" <<EOF
{
  "env": {"BASH_DEFAULT_TIMEOUT_MS": "3600000", "BASH_MAX_TIMEOUT_MS": "3600000"},$line
  "hooks": {
    "SessionStart": [
      {"hooks": [{"type": "command", "command": $(json_str "bash $(shquote "$out/.wake.sh") start")}]},
      {"matcher": "compact", "hooks": [{"type": "command", "command": $(json_str "bash $(shquote "$out/.wake.sh") log")}]}
    ],
    "UserPromptSubmit": [{"hooks": [{"type": "command", "command": $(json_str "bash $(shquote "$out/.wake.sh") news")}]}],
    "PostToolUse": [{"matcher": "Bash", "hooks": [$hooks]}],
    "Stop": [{"hooks": [$hooks]}]
  }
}
EOF
}

# lead_state <out> — up, ended (its pane is still there) or closed. Call team_load first.
lead_state() {
  if ! is_open lead "$1"; then echo closed; elif lead_runs "$1"; then echo up; else echo ended; fi
}

# lead_again <out> — write what the lead's pane has to run so that it goes on where it was, and
# say in SAY what the user should know about that. The tasks whose results never reached it
# are named in its first message, as only a lead that has said something is told of results.
SAY=""
lead_again() {
  local out="$1" id r open="" words="" n; SAY=""
  ORCH=$(lead_field "$out" cli)
  [ -n "$ORCH" ] || { ORCH=claude; [ ! -f "$out/ORCHESTRATOR-CODEX.md" ] || ORCH=codex; }
  command -v "$ORCH" >/dev/null 2>&1 || die "$ORCH (orchestrator) is required"
  id=$(lead_conversation "$out")
  [ -n "$(lead_field "$out" team)" ] || lead_note "$out" team "$(date +%s)"      # a team from before there was a .lead
  team_brief "$out"; lead_settings "$out"
  for r in $(team_roles "$out"); do
    [ -f "$out/.open-$r" ] || continue
    open="$open${open:+, }the $(role_name "$r") ($([ -f "$out/$r.done" ] && echo finished || echo "at work"))"
    rm -f "${out:?}/.waker-$r" "${out:?}/.waiter-$r"
    if [ "$ORCH" = claude ] && [ -f "$out/.wakes" ]; then : > "$out/.wake-$r"; fi
  done
  if [ -n "$open" ]; then
    words="This is arkestra, not the user: your pane was closed, and you are back. You have not got the results of these workers yet: $open."
    if [ "$ORCH" = claude ] && [ -f "$out/.wakes" ]; then words="$words They come to you by themselves: end your turn now, do not wait."
    else words="$words Get them with: $INVOKE wait --any"; fi
  fi
  if [ -n "$id" ]; then SAY="It goes on with its conversation."
  else
    n=$(last_run "$out")
    SAY="It starts with an empty conversation, as there is none to go on with."
    if [ "$n" -gt "$(cat "$out/.log-before" 2>/dev/null || echo 0)" ]; then
      echo "You take over a team that was at work before you. What it did so far: $INVOKE log" >> "$out/.news"
    fi
  fi
  if [ -n "$id" ]; then lead_script "$out" "$(lead_command "$out" "$id" "$words")" "$(lead_command "$out" "" "$words")"
  else lead_script "$out" "$(lead_command "$out" "" "$words")"; fi
}

# lead_reopen <out> <state> — run that: in a new pane in the lead's place, or in the one it
# has if only the CLI has ended. If this is that pane, LEAD_HERE tells the caller to do it.
LEAD_HERE=""
lead_reopen() {
  local out="$1" id old cmd name; name=$(pane_name lead "$ORCH"); old=$(pane_id lead "$out")
  cmd="exec bash $(shquote "$out/.orch.sh")"
  if [ "$2" = ended ]; then
    if [ "$old" = "$(own_pane)" ]; then LEAD_HERE=1; ui_ok "back: the orchestrator"; return 0; fi
    if [ "$MUX" = rex ]; then
      rex_probe "$old"
      if [ -z "$P_EXIT" ]; then
        is_shell_name "$P_FG" || lead_busy "$out"
        rex_cli send -s "$REX_SES" -b "$old" "$cmd" >/dev/null 2>&1 \
          && rex_cli send-key -s "$REX_SES" -b "$old" enter >/dev/null 2>&1 || die "Rex could not start the orchestrator"
        id="$old"
      else PLACE=below; ANCHOR="$old"; COLUMN=""; fi      # its shell has ended as well
    else
      ! pane_busy "$(tmux display -p -t "$old" '#{pane_pid}' 2>/dev/null)" || lead_busy "$out"
      tmux_type "$old" "$cmd"; id="$old"
    fi
  else place_for lead "$out" "$(layout_of "$out")"; fi
  if [ -z "${id:-}" ]; then
    id=$(open_pane lead "$out" "$name" "$cmd" --interactive) || { rm -f "${out:?}/.lead-up"; die "could not open a pane for the orchestrator"; }
    [ "$2" != ended ] || rex_cli block close -s "$REX_SES" "$old" >/dev/null 2>&1 || true
  fi
  [ -n "$(lead_field "$out" cli)" ] || lead_note "$out" cli "$ORCH"
  lead_note "$out" pane "$id"
  name_tab lead "$out"
  # that is where the user wants to go on
  if [ "$MUX" = rex ]; then rex_cli block focus -s "$REX_SES" "$id" >/dev/null 2>&1 || true
  else tmux select-window -t "$(tab_of lead "$out")" 2>/dev/null && tmux select-pane -t "$id" 2>/dev/null || true; fi
  ui_ok "back: the orchestrator"
}
lead_busy() { rm -f "${1:?}/.lead-up"; die "something else is running in the orchestrator's pane; quit it first, then: $INVOKE restore"; }
