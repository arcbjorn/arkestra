#!/usr/bin/env bats
#
# WHAT ARKESTRA REFUSES, and that nothing has changed then
#
# "nothing dispatched", "nothing removed", "nothing launched": whoever reads that must be able to
# rely on it. So each of these looks at the team's files, the repo and the settings before and
# after. No team runs here: Rex and tmux are fakes that say what the case needs.
#
# shards: 3

load helpers

setup() {
  arkestra_setup
  make_repo; OUT="$REPO/.agent-out"
  ln -s "$(command -v git)" "$BIN_DIR/git"
  PATH="$BIN_DIR:/usr/bin:/bin"
  stub_cli tmux 'exit 1'            # no server
  stub_cli claude 'exit 0'
  stub_cli pi 'case "$1" in --list-models) printf "provider model\nx m\n" ;; esac'
  ANSWER="" FIRST=""
}
teardown() { rm -rf "${REPO:?}"; arkestra_teardown; }

# all that a command could have changed
state() {
  git -C "$REPO" rev-parse -q --verify HEAD || true
  git -C "$REPO" symbolic-ref HEAD
  git -C "$REPO" for-each-ref; git -C "$REPO" worktree list
  ( cd "$REPO" && find . -path ./.git -prune -o -type f -exec cksum {} + | sort -k 3 )
  ( cd "$HOME" && find . -type f ! -path './rx/*' ! -path './tx/*' -exec cksum {} + | sort -k 3 )
}
# says <text> <args...> — arkestra fails and says that. ANSWER is what is typed in; FIRST is bash
# code that comes before, with arkestra's functions loaded.
says() {
  local text="$1"; shift
  run bash -c "cd '$REPO' && source '$ARKESTRA'; ${FIRST:-:}; main \"\$@\" < <(printf '%s' '$ANSWER')" arkestra "$@"
  [ "$status" -ne 0 ] || { echo "not refused: $*"; echo "$output"; return 1; }
  case "$output" in *"$text"*) : ;; *) echo "did not say '$text':"; echo "$output"; return 1 ;; esac
}
# refuses <text> <args...> — and has changed nothing
refuses() {
  local before; before=$(state)
  says "$@" || return 1
  [ "$(state)" = "$before" ] || { echo "$* has changed something:"; diff <(printf '%s\n' "$before") <(state); return 1; }
}

# team <pane of impl> <pane of logs> <pane of the lead> — with a result of the Implementer
team() {
  mkdir -p "$OUT"
  printf 'impl    pane=%s  harness=pi  model=m\nlogs    pane=%s  harness=pi  model=m\n' "$1" "$2" > "$OUT/PANES.md"
  echo "impl logs" > "$OUT/.layout"
  printf 'cli=claude\nname=arkestra-t\nroot=%s\npane=%s\nteam=t\n' "$REPO" "$3" > "$OUT/.lead"
  printf '0\nSUMMARY: what it did last\n' > "$OUT/impl.done"; echo "its answer" > "$OUT/impl.out"
}

# a_rex — a fake Rex. Its files say what the server answers: open (the panes), sessions, probe
# (exit code, program in front, question, length and text of the screen). What stands in "broken"
# fails.   rex_team — and a team on it
rex_team() { a_rex; team block:2 block:3 block:1; printf 'session=session:1\nserver=unix:///rx\nbin=%s\n' "$BIN_DIR/rex" > "$OUT/REX"; }
a_rex() {
  RX="$HOME/rx"; mkdir "$RX"; : > "$RX/calls"; : > "$RX/broken"; : > "$RX/sessions"
  printf 'block:1 w:1 Arkestra Orchestrator\nblock:2 w:1 Implementer\nblock:3 w:2 Investigator\n' > "$RX/open"
  in_pane zsh
  stub_cli rex "RX='$RX'"'
printf "%s\n" "$*" | tr "\n" " " >> "$RX/calls"; echo >> "$RX/calls"
while read -r w; do case "$*" in *"$w"*) exit 1 ;; esac; done < "$RX/broken"
case "$*" in
  version) echo "api: revision 31 (supports 0 to 31)" ;;
  *whoami*) printf "{\n\"endpoint\": \"unix:///rx\",\n\"server\": {\n\"api_revision\": 31\n}\n}\n" ;;
  *list_blocks*) cat "$RX/open" ;;
  *session.list*) cat "$RX/sessions" ;;
  *" block="*) cat "$RX/probe" ;;
  *" split "*|*" window new "*) echo "{\"window_id\": \"w:9\", \"block_ids\": [\"block:9\"]}" ;;
  *" new "*) echo "{\"session_id\": \"session:1\", \"block_ids\": [\"block:1\"]}" ;;
esac'
}
in_pane() { printf '\n%s\n\n0\n\n' "$1" > "$RX/probe"; }
broken() { printf '%s\n' "$1" > "$RX/broken"; }
asked_rex() { grep -q -- "$1" "$RX/calls"; }

# tmux_team — on a fake tmux, which can answer questions and do nothing
tmux_team() {
  team %2 %3 %1
  TX="$HOME/tx"; mkdir "$TX"; : > "$TX/calls"
  stub_cli tmux "echo \"\$*\" >> '$TX/calls'
case \"\$1\" in
  list-sessions) echo 'arkestra-t:$REPO' ;;
  list-panes) printf '%%1 @1 Arkestra Orchestrator\n%%2 @1 Implementer\n%%3 @2 Investigator\n' ;;
  display) echo 1 ;;
  *) exit 1 ;;
esac"
}
# a launch gets as far as making things: every model is there, and nobody is asked
GO='confirm_launch() { :; }; valid_for() { :; }'

# ---------------------------------------------------------------------------
# a command that was typed wrong says how it goes
# ---------------------------------------------------------------------------

@test "a command without what it needs says how it is used" {
  tmux_team
  refuses 'dispatch [--wait]' dispatch
  refuses 'dispatch [--wait]' dispatch impl
  refuses "--effort is" dispatch impl --effort huge "do it"
  refuses "--effort is" dispatch impl "do it" --effort
  refuses 'wait [--any] [<role>...]' wait --all
  refuses 'log [<number>]' log last
  refuses 'map [--shape right|down|list]' map now
  refuses "--shape is right, down or list" map --shape round
  refuses "--shape is right, down or list" map --shape
}

@test "a role that does not exist is answered with those that do" {
  tmux_team
  source_arkestra
  refuses "add <role>... — roles: $PRIORITY" add
  refuses "add <role>... — roles: $PRIORITY" add logs nobody
  refuses "remove <role>... — roles: $PRIORITY" remove
  refuses "remove <role>... — roles: $PRIORITY" remove logs nobody
  refuses "ping [<role>...] — roles: $PRIORITY" ping impl nobody
  refuses "set <role>: one of $PRIORITY, or all" set
  refuses "set <role>: one of $PRIORITY, or all" set nobody claude opus
}

@test "an option at the end of the line lacks its value" {
  refuses "--name needs a value" impl --name
  refuses "--orch needs a value (claude|codex)" --orch
  refuses "--mux needs a value (rex|tmux)" --mux
  refuses "--impl needs a model" --impl
}

@test "the map says that it needs jq" {
  tmux_team
  FIRST='command() { [ "$2" != jq ] && builtin command "$@"; }' refuses "the map needs jq" map
}

@test "a plan with mistakes is not saved" {
  command -v jq >/dev/null 2>&1 || need jq
  tmux_team; printf 'goal: g\na: one\n' > "$OUT/PLAN"
  ANSWER='goal: g
a: one | | nothere' refuses "not saved: " map --plan
}

# ---------------------------------------------------------------------------
# launch
# ---------------------------------------------------------------------------

@test "a launch needs a multiplexer, and says which" {
  # as if tmux was not there: it may be a part of this system
  FIRST='command() { [ "$2" != tmux ] && builtin command "$@"; }'
  ARKESTRA_MUX=auto refuses "needs Rex (https://www.superlogical.com/rex) or tmux — the rex command is not on PATH" impl
  a_rex; broken whoami
  ARKESTRA_MUX=rex refuses "cannot use Rex: no Rex server is running" impl
}

@test "a launch needs the orchestrator's CLI, and somebody for each role" {
  rm "$BIN_DIR/claude"
  refuses "claude (orchestrator) is required" impl --name t --orch claude
  stub_cli claude 'exit 0'
  refuses "nothing launched" --impl "not/there" --name t --orch claude --worktree
}

@test "a worktree needs a commit to start from" {
  rm -rf "$REPO/.git"; git -C "$REPO" init -q -b master .
  FIRST="$GO" refuses "a worktree starts from a commit, and there is none yet — nothing launched" impl --name t --orch claude --worktree
}

@test "a branch that git cannot check out ends the launch" {
  git -C "$REPO" checkout -q -b other; echo theirs > "$REPO/f.txt"
  git -C "$REPO" commit -q -am "feat: theirs"
  git -C "$REPO" checkout -q master; echo mine > "$REPO/f.txt"      # not committed, and in the way
  ANSWER=other FIRST="$GO" refuses "checkout 'other' failed" impl --name t --orch claude
  [ "$(cat "$REPO/f.txt")" = mine ]
}

@test "where a team is at work, Enter alone does not launch another one" {
  tmux_team
  refuses "no worktree picked — nothing launched" impl --name t2 --orch claude
}

@test "a launch that Rex cannot finish leaves no session and no worktree" {
  a_rex; export ARKESTRA_MUX=rex FIRST="$GO"
  broken " --window "
  refuses "Rex could not create the session" impl --name t --orch claude --worktree
  broken nothing
  FIRST="$GO; rex_first_block() { :; }" refuses "Rex returned no session or pane id" impl --name t --orch claude --worktree
  broken " split "
  refuses "Rex could not open a pane for the Implementer — nothing launched" impl --name t --orch claude --worktree
  asked_rex " kill session:1"
}

# ---------------------------------------------------------------------------
# dispatch
# ---------------------------------------------------------------------------

@test "a task is not started over what the user has open in the pane" {
  rex_team; in_pane vim
  refuses "the Implementer pane is running 'vim' — nothing dispatched; quit it first" dispatch impl "do it"
}

@test "a team whose Rex session is unknown gets no task" {
  rex_team; rm "$OUT/REX"
  refuses "REX is missing — bring it back with: " dispatch impl "do it"
}

@test "a worker that is just being ended gets no task" {
  tmux_team
  rm "$OUT/impl.done"; echo "ended run-1" > "$OUT/.current-impl"; echo 1 > "$OUT/.sup-impl"
  FIRST='supervisor_alive() { [ "$1" = 1 ]; }' \
    refuses "the Implementer hung and is being ended — nothing dispatched" dispatch impl "do it"
}

@test "a command does not wait for its turn forever" {
  tmux_team; ln -s 1 "$OUT/.dispatching"
  local c busy="another command has been changing this team for a minute — nothing done; try again"
  for c in "dispatch impl x" "add git" "remove logs" "restore"; do
    # shellcheck disable=SC2086
    FIRST='supervisor_alive() { :; }; sleep() { :; }; ln() { false; }; preflight() { :; }' refuses "$busy" $c
  done
  [ "$(readlink "$OUT/.dispatching")" = 1 ]      # still the other one's turn
}

# ---------------------------------------------------------------------------
# add, remove, restore, model
# ---------------------------------------------------------------------------

@test "a role whose pane does not open is not on the team" {
  rex_team; broken " split "
  FIRST='valid_for() { :; }' \
    refuses "could not open a pane for the Git Operator — nothing added" add git
}

@test "remove leaves alone what the user has open in the pane" {
  rex_team; in_pane vim
  refuses "the Investigator pane is running 'vim' — nothing removed; quit it first" remove logs
  refute asked_rex "block close"
}

@test "a pane that cannot be closed stays on the team" {
  rex_team; broken "block close"
  refuses "Rex could not close the Investigator pane — nothing removed" remove logs
  asked_rex "block close"
}

@test "a tmux pane that cannot be closed stays on the team" {
  tmux_team
  FIRST='pane_busy() { return 1; }' refuses "tmux could not close the Investigator pane — nothing removed" remove logs
  grep -q "kill-pane -t %3" "$TX/calls"
}

@test "the last role stays" {
  tmux_team; grep impl "$OUT/PANES.md" > "$HOME/one"; mv "$HOME/one" "$OUT/PANES.md"
  refuses "the Implementer is the only one left — nothing removed" remove impl
}

@test "restore does not make a second team while the first may still be there" {
  rex_team; : > "$RX/open"
  broken whoami
  refuses "cannot use Rex, where this team was: no Rex server is running" restore
  broken nothing; printf 'session:1\tarkestra-t\n' > "$RX/sessions"
  refuses "the team's Rex session is there, but does not answer; try again" restore
}

@test "the orchestrator is not started over something else in its pane" {
  rex_team; in_pane vim
  FIRST='lead_runs() { return 1; }' says "something else is running in the orchestrator's pane; quit it first" restore
  refute asked_rex " send "
  in_pane zsh; broken " send "
  FIRST='lead_runs() { return 1; }' says "Rex could not start the orchestrator" restore
  [ "$(grep -c . "$OUT/PANES.md")" = 2 ]
}

@test "restore needs the orchestrator's CLI" {
  tmux_team; rm "$BIN_DIR/claude"
  FIRST='lead_runs() { return 1; }' refuses "claude (orchestrator) is required" restore
}

@test "model changes nothing if nothing was picked" {
  tmux_team
  refuses "nothing picked" model
  refuses "nothing picked" model impl pi
  FIRST='ALL_HARNESSES=nothere' refuses "no supported agent CLI found on PATH" model impl
}

# ---------------------------------------------------------------------------
# a team that others wait for, and several teams
# ---------------------------------------------------------------------------

@test "a wait ends when the team is stopped or its task replaced" {
  local gone="the team was stopped, or the Implementer got another task, while waiting for it"
  tmux_team; rm "$OUT/impl.done"; echo run-1 > "$OUT/.current-impl"
  FIRST="supervisor_alive() { :; }; sleep() { rm -f '$OUT/.current-impl'; }" says "$gone" wait impl
  rm -r "$OUT"
  rex_team; rm "$OUT/impl.done"; echo block:2 > "$OUT/.block-impl"
  FIRST="supervisor_alive() { :; }; sleep() { rm -f '$OUT/.block-impl'; }" says "$gone" wait impl
}

# own_tree_of <team> — a worktree as arkestra makes them
own_tree_of() {
  git -C "$REPO" worktree add -q -b "agents/$1" "$REPO/.worktrees/$1"
  printf 'branch=agents/%s\nbase=master\n' "$1" > "$(git -C "$REPO/.worktrees/$1" rev-parse --absolute-git-dir)/arkestra"
  mkdir "$REPO/.worktrees/$1/.agent-out"
  echo "impl pane=%1 harness=pi model=m" > "$REPO/.worktrees/$1/.agent-out/PANES.md"
}

@test "the lead does not merge while somebody is at work" {
  own_tree_of t; echo run-1 > "$REPO/.worktrees/t/.agent-out/.current-impl"
  FIRST='cd .worktrees/t' ARKESTRA_ORCH=claude \
    refuses "the Implementer is still working on the files — nothing merged" merge
}

@test "of several teams one has to be chosen" {
  own_tree_of a; own_tree_of b
  refuses "2 teams have a worktree of their own here" status
  FIRST='can_ask() { :; }' refuses "no team chosen" status
  ANSWER=nosuch FIRST='can_ask() { :; }' refuses "there is no team in 'nosuch'" status
}
