#!/usr/bin/env bats
#
# END-TO-END ON REX: launch -> dispatch -> wait -> stop
#
# The Rex counterpart of integration.bats: a real Rex server, real panes, real
# processes. The server is private to this file (own socket, state and config,
# throwaway HOME). Skipped when Rex is not installed; ARKESTRA_TEST_REX=<path>
# runs it against a particular build.
#
# shards: 10

load helpers

# Only Superlogical's rex answers `version` with an API revision.
find_rex() {
  local c="${ARKESTRA_TEST_REX:-$(command -v rex 2>/dev/null || true)}"
  [ -n "$c" ] && "$c" version 2>/dev/null | grep -q '^api: revision' && printf '%s' "$c"
}

setup_file() {
  REAL_REX=$(find_rex) || return 0
  # Short path on purpose: a unix socket path is limited to ~104 bytes on macOS.
  REX_LAB=$(mktemp -d /tmp/arkrex.XXXXXX)
  export REAL_REX REX_LAB
  mkdir -p "$REX_LAB/home"; echo '-- test' > "$REX_LAB/init.lua"
  env -u REX_SERVER -u REX_SESSION -u REX_BLOCK -u REX_CLIENT -u ARKESTRA_MUX HOME="$REX_LAB/home" \
    "$REAL_REX" server run --listen "unix://$REX_LAB/s" --state-dir "$REX_LAB/state" \
    --config "$REX_LAB/init.lua" > "$REX_LAB/log" 2>&1 3>&- &
  echo "$!" > "$REX_LAB/pid"
  when_gone teardown_file
  local i=0
  until lab whoami >/dev/null 2>&1; do
    i=$((i+1)); [ "$i" -lt 50 ] || { cat "$REX_LAB/log" >&2; return 1; }
    sleep 0.2
  done
}

teardown_file() {
  [ -n "${REX_LAB:-}" ] && [ -f "$REX_LAB/pid" ] || return 0
  kill "$(cat "$REX_LAB/pid")" 2>/dev/null || true
  rm -rf "${REX_LAB:?}"
}

setup() {
  [ -n "${REX_LAB:-}" ] || need rex
  arkestra_setup
  export ARKESTRA_MUX=rex
  # The only rex the code under test can find is pinned to the private server and
  # refuses to talk to any other. tmux is stubbed out, so `stop --all` cannot
  # reach a developer's sessions either.
  stub_cli rex "
if [ \"\${2:-}\" = -S ] && [ \"\${3:-}\" != 'unix://$REX_LAB/s' ]; then echo \"wrong server: \$3\" >&2; exit 99; fi
[ \"\${1:-}\" = version ] && exec '$REAL_REX' version
[ \"\${2:-}\" = -S ] && exec '$REAL_REX' \"\$@\"
exec '$REAL_REX' -S 'unix://$REX_LAB/s' \"\$@\""
  stub_cli tmux 'exit 1'
  stub_cli claude 'exec sleep 600'

  make_repo
  WS="$REPO"
  TEAM="arktest-${BATS_TEST_NUMBER:-0}"
}

teardown() {
  [ -n "${REPO:-}" ] || return 0
  local s
  for s in $(lab 'do' -e 'for _, s in ipairs(rex.call("session.list").sessions) do print(s.session_id) end'); do
    lab kill "$s" >/dev/null 2>&1 || true
  done
  rm -rf "${REPO:?}"
  arkestra_teardown
}

lab() { "$REAL_REX" --autostart=false -S "unix://$REX_LAB/s" "$@"; }
ark() { ( let_go_of_bats; cd "$WS" && bash "$ARKESTRA" "$@" ); }
stub_worker() { stub_cli fakecli "$1"; }

# launch_team <roles> — drive launch() with resolved roles, skipping the pickers
# a human answers. Everything after that point is the real code path.
launch_team() {
  local roles="$1" assigns="" r
  for r in $roles; do assigns="$assigns RESOLVED_$r=m1; RESOLVED_H_$r=${WORKER_CLI:-fakecli};"; done
  run bash -c "
    source '$ARKESTRA'
    HAS_GUM=0; ORCH=claude; SESSION='$TEAM'; $assigns
    select_mux; launch '$roles' '$REPO' '$WS'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}
team() { sed -n 's/^session=//p' "$WS/.agent-out/REX"; }
pane_of() { sed -n "s/^$1 .*pane=\([^ ]*\).*/\1/p" "$WS/.agent-out/PANES.md"; }
type_in() { lab send -s "$(team)" -b "$1" "$2"; lab send-key -s "$(team)" -b "$1" enter; }

pane_live() { lab block call -s "$(team)" -b "$1" process >/dev/null 2>&1; }
pane_gone() { ! pane_live "$1"; }
session_live() { lab window ls -s "$1" >/dev/null 2>&1; }
session_gone() { ! session_live "$1"; }
runs_sleep() { lab block call -s "$(team)" -b "$1" process | grep -q '"sleep"'; }
# what the pane's program last said about itself; Rex shows it on the tab
told() { lab 'do' -s "$(team)" "block=$1" -e 'local s = rex.block.call("com.superlogical.terminal", "program_status", {block_id = rex.args.block})
  for _, r in ipairs(s.records) do print(r.state, r.msg) end' | grep -q "$2"; }
shows() { lab capture -s "$(team)" -b "$1" | grep -q -- "$2"; }
process_gone() { ! kill -0 "$1" 2>/dev/null; }

# ---------------------------------------------------------------------------
# launch
# ---------------------------------------------------------------------------

@test "launch opens a live pane per role and records it" {
  stub_worker 'exit 0'
  launch_team "impl git"
  [ "$(grep -c . "$WS/.agent-out/PANES.md")" -eq 2 ]
  [[ "$(pane_of impl)" == block:* ]]
  pane_live "$(pane_of impl)"
  pane_live "$(pane_of git)"
  local id; id=$(team)
  [ -f "$HOME/.local/state/arkestra/rex/${id#session:}" ]
}

@test "two workers share the lead's tab; more go two per tab" {
  stub_worker 'exit 0'
  launch_team "impl git"
  run lab window ls -s "$(team)"
  [[ "$output" == *"Orchestrator + Implementer + Git Operator"* ]] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | grep -c ' + ')" -eq 1 ]

  TEAM="$TEAM-b"; launch_team "arch coding impl logs git"
  run lab window ls -s "$(team)"
  [[ "$output" == *"Orchestrator + Architect"*"Engineer + Implementer"*"Investigator + Git Operator"* ]] || { echo "$output"; false; }
}

@test "every pane has its role, its CLI and the folder on top, the lead's too" {
  name_of() { lab block inspect -s "$(team)" "$1" | sed -n 's/^label: //p'; }
  names() { local b; for b in $(lab 'do' -s "$(team)" -e 'for _, b in ipairs(rex.session.list_blocks{}.blocks) do print(b.block_id) end'); do name_of "$b"; done; }
  stub_cli claude 'printf "\033]2;Claude Code\007"; exec sleep 600'       # it calls its pane something else
  stub_cli codex 'exit 0'
  stub_worker 'echo hello'
  launch_team "impl git"
  local at; at=$(source_arkestra; short_path "$WS"); [ -n "$at" ]
  run names
  [ "$(printf '%s\n' "$output" | sort)" = "Arkestra Orchestrator · Claude · $at"$'\n'"Git Operator · fakecli · $at"$'\n'"Implementer · fakecli · $at" ] || { echo "$output"; false; }

  ark dispatch impl "task"; ark wait impl                  # the task gets a new pane
  [ "$(name_of "$(pane_of impl)")" = "Implementer · fakecli · $at" ]
  ark model git codex m2                                   # another CLI, in an idle pane
  [ "$(name_of "$(pane_of git)")" = "Git Operator · Codex · $at" ]
  lab block close -s "$(team)" "$(pane_of impl)"           # and in a tab of its own
  ark dispatch impl "task"
  [ "$(name_of "$(pane_of impl)")" = "Implementer · fakecli · $at" ]
  lab window ls -s "$(team)" | grep -q ' Implementer '
}

@test "the lead's pane gets this install's PATH and settings" {
  stub_worker 'exit 0'
  stub_cli claude 'env > orch.tmp; mv orch.tmp orch.env; exec sleep 600'
  export ARKESTRA_STALL=77
  launch_team "impl"
  within 10 test -s "$WS/orch.env"
  grep -q "^PATH=$BIN_DIR:" "$WS/orch.env"
  grep -q '^ARKESTRA_STALL=77$' "$WS/orch.env"
  grep -q '^ARKESTRA_BLOCK=block:' "$WS/orch.env"
  grep -q "^REX_SERVER=unix://$REX_LAB/s$" "$WS/orch.env"
}

# ---------------------------------------------------------------------------
# dispatch -> wait
# ---------------------------------------------------------------------------

@test "a worker's result, output and exit code come back" {
  stub_worker 'echo "working..."; pwd > touched.txt; printf "\033[31mred line\033[0m\n"; echo "SUMMARY: created touched.txt"; echo "trailing chatter"'
  launch_team "impl"
  local before; before=$(pane_of impl)
  ark dispatch impl "do the thing"
  run ark wait impl
  [ "$status" -eq 0 ]
  [[ "$output" == *"created touched.txt"* ]]
  [ "$(cat "$WS/touched.txt")" = "$WS" ]
  [ "$(sed -n 1p "$WS/.agent-out/impl.done")" = 0 ]
  # clean text only: the worker's lines, no escapes, none of arkestra's header
  [ "$(sed -n 1p "$WS/.agent-out/impl.out")" = "working..." ]
  grep -qx "red line" "$WS/.agent-out/impl.out"
  # the run got a pane of its own, in the place of the idle one
  [ "$(pane_of impl)" != "$before" ]
  pane_live "$(pane_of impl)"
  pane_gone "$before"
}

@test "wait exits with the failing worker's own code" {
  stub_worker 'echo "SUMMARY: could not parse the config"; exit 3'
  launch_team "impl"
  ark dispatch impl "task"
  run ark wait impl
  [ "$status" -eq 3 ]
  [[ "$output" == *"FAILED (exit 3)"*"could not parse the config"* ]]
}

@test "a worker that exits instantly is still reported" {
  stub_worker 'exit 5'
  launch_team "impl"
  ark dispatch impl "task"
  run ark wait impl
  [ "$status" -eq 5 ]
}

@test "quotes, dollars, backticks and newlines reach the worker intact" {
  stub_worker 'printf "%s" "$*" > args.txt; echo ok'
  launch_team "impl"
  ark dispatch impl "don't \"break\" \$HOME \`id\`
second line"
  ark wait impl
  grep -qF "don't \"break\" \$HOME \`id\`" "$WS/args.txt"
  grep -qx "second line" "$WS/args.txt"
}

@test "two workers dispatched at once both report" {
  stub_worker 'sleep 1; echo "SUMMARY: ok"'
  launch_team "arch logs"
  ark dispatch arch "a" & local one=$!
  ark dispatch logs "b" & local two=$!
  wait $one; wait $two
  ark wait arch
  ark wait logs
  pane_live "$(pane_of arch)"
  pane_live "$(pane_of logs)"
}

@test "a second dispatch is refused while the first still works" {
  stub_worker 'sleep 3; echo "SUMMARY: first"'
  launch_team "impl"
  ark dispatch impl "first"
  run ark dispatch impl "second"
  [ "$status" -ne 0 ]
  [[ "$output" == *"still working"* ]]
  run ark wait impl
  [ "$status" -eq 0 ]
  [[ "$output" == *"first"* ]]
}

@test "dispatch leaves a pane alone while the user runs something in it" {
  stub_worker 'exit 0'
  launch_team "impl"
  local p; p=$(pane_of impl)
  type_in "$p" "sleep 300"
  within 10 runs_sleep "$p"
  run ark dispatch impl "task"
  [ "$status" -ne 0 ]
  [[ "$output" == *"running 'sleep'"* ]]
  pane_live "$p"
}

# tabs — what is really there: "Orchestrator + Architect | Engineer", from left to right and
# from top to bottom
tabs() {
  lab window ls -s "$(team)" --json | jq -r '[.windows[] | (reduce .layers[].blocks[] as $b ({}; .[$b.block_id] = ($b.label | split(" · ")[0] | sub("Arkestra "; "")))) as $n
    | [.layers[] | select(.kind == "tiled") | .layout | .. | .block_id? // empty | $n[.]] | join(" + ")] | join(" | ")'
}
tab_names() { lab window ls -s "$(team)" --json | jq -r '[.windows[].label] | join("|")'; }
close_pane() { local r; for r in "$@"; do lab block close -s "$(team)" "$(pane_of "$r")"; done; }
lead_pane() { sed -n 's/^pane=//p' "$WS/.agent-out/.lead"; }
ALL="Orchestrator + Architect | Engineer + Implementer | Investigator + Git Operator"
stub_lead() { stub_cli claude "printf '%s\n' \"\$*\" | tr '\n' ' ' >> '$FAKE_HOME/lead.log'; echo >> '$FAKE_HOME/lead.log'; $1"; }
lead_start() { tail -n 1 "$FAKE_HOME/lead.log"; }
starts() { [ "$(grep -c . "$FAKE_HOME/lead.log")" = "$1" ]; }

@test "a closed pane comes back in its place with the next task" {
  stub_worker 'echo "SUMMARY: made it"'
  launch_team "arch coding impl logs git"
  [ "$(tabs)" = "$ALL" ] || { tabs; false; }
  close_pane coding logs git
  run ark status
  [[ "$output" == *"Engineer "*closed*"Implementer "*idle*"Investigator "*closed*"arkestra restore"* ]] || { echo "$output"; false; }
  run ark dispatch --wait coding "task"
  [[ "$status" -eq 0 && "$output" == *"made it"* ]] || { echo "$output"; false; }
  [ "$(tabs)" = "Orchestrator + Architect | Engineer + Implementer" ] || { tabs; false; }
  ark dispatch --wait git "task"; ark dispatch --wait logs "task"
  [ "$(tabs)" = "$ALL" ] || { tabs; false; }
  [ "$(tab_names)" = "Orchestrator + Architect|Engineer + Implementer|Investigator + Git Operator" ] || { tab_names; false; }
}

@test "restore opens again whatever was closed, and the lead goes on" {
  stub_lead 'exec sleep 600'
  stub_worker 'sleep 600'
  launch_team "arch coding impl logs git"; within 10 starts 1
  had_conversation "$WS" abc-1
  local impl; impl=$(pane_of impl)
  ark dispatch coding "task"
  within 10 test -s "$WS/.agent-out/.procs-coding"
  close_pane arch coding logs git; lab block close -s "$(team)" "$(lead_pane)"
  [ "$(tabs)" = Implementer ] || { tabs; false; }
  run ark restore
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(tabs)" = "$ALL" ] || { tabs; echo "$output"; false; }
  [ "$(tab_names)" = "Orchestrator + Architect|Engineer + Implementer|Investigator + Git Operator" ] || { tab_names; false; }
  [ "$(pane_of impl)" = "$impl" ]
  within 10 starts 2
  [[ "$(lead_start)" == *"--resume abc-1 "*"the Engineer (finished)"* ]] || { lead_start; false; }
  run ark wait coding
  [[ "$status" -ne 0 && "$output" == *CLOSED* ]] || { echo "$output"; false; }
  run ark restore
  [[ "$output" == *"nothing was closed"* ]] || { echo "$output"; false; }
}

@test "a lead that has quit starts again in its own pane" {
  stub_lead "[ \"\$(grep -c . '$FAKE_HOME/lead.log')\" = 1 ] || exec sleep 600"
  launch_team "coding impl"
  within 10 test ! -e "$WS/.agent-out/.lead-up"
  local pane; pane=$(lead_pane)
  within 5 eval 'lab capture -s "$(team)" -b "$pane" | grep -q "The orchestrator has ended"'
  run ark restore
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  within 10 starts 2
  [ "$(lead_pane)" = "$pane" ]
  # and in its own half, if the pane is gone: two workers stand below each other beside it
  lab block close -s "$(team)" "$pane"
  ark restore
  within 10 starts 3
  [ "$(tabs)" = "Orchestrator + Engineer + Implementer" ] || { tabs; false; }
  lab window ls -s "$(team)" --json | jq -e --arg p "$(lead_pane)" '.windows[0].layers[0].layout.split | .direction == "horizontal" and .before.block_id == $p'
}

@test "the whole team comes back when nothing is left of it" {
  stub_lead 'exec sleep 600'
  stub_worker 'echo "SUMMARY: made it"'
  launch_team "arch impl git"; within 10 starts 1
  had_conversation "$WS" abc-1
  ark dispatch --wait impl "the first task"
  local old; old=$(team); lab kill "$old"
  run ark status
  [[ "$output" == *"not running any more"*"arkestra restore"* ]] || { echo "$output"; false; }
  run ark restore
  [[ "$status" -eq 0 && "$output" == *"the team is back"* ]] || { echo "$output"; false; }
  [ "$(team)" != "$old" ]
  [ "$(tabs)" = "Orchestrator + Architect | Implementer + Git Operator" ] || { tabs; false; }
  within 10 starts 2
  [[ "$(lead_start)" == *"--resume abc-1"* ]] || { lead_start; false; }
  run ark log
  [[ "$output" == *"the first task"*"made it"* ]] || { echo "$output"; false; }
  run ark dispatch --wait impl "the second task"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ark stop --current
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "roles join and leave a team that is at work" {
  stub_worker 'sleep 600'
  stub_cli pi 'case "$1" in --list-models) printf "provider model\nopenai small\n" ;; *) echo "SUMMARY: hello" ;; esac'
  mkdir -p "$HOME/.config/arkestra"; printf 'impl pi openai/small\nlogs pi openai/small\ncoding pi openai/small\n' > "$HOME/.config/arkestra/agents.conf"
  launch_team "arch impl git"
  ark dispatch git "task"
  local git; git=$(pane_of git)
  run ark add logs
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(tabs)" = "Orchestrator + Architect | Implementer + Investigator + Git Operator" ] || { tabs; false; }
  run ark add coding
  [ "$(tabs)" = "Orchestrator + Architect | Engineer | Implementer + Investigator + Git Operator" ] || { tabs; echo "$output"; false; }
  [ "$(tab_names)" = "Orchestrator + Architect|Engineer|Implementer + Investigator + Git Operator" ] || { tab_names; false; }
  [ "$(pane_of git)" = "$git" ]
  ARKESTRA_VIEW=raw run ark dispatch --wait logs "task"
  [[ "$status" -eq 0 && "$output" == *hello* ]] || { echo "$output"; false; }
  run ark remove git
  [[ "$status" -ne 0 && "$output" == *"still working"* ]] || { echo "$output"; false; }
  ark remove logs arch
  [ "$(tabs)" = "Orchestrator | Engineer | Implementer + Git Operator" ] || { tabs; false; }
  ark add arch >/dev/null 2>&1 || true      # (its CLI is not installed here)
  ARKESTRA_ORCH=claude run ark status
  [[ "$output" == *"News from arkestra"*"added the Investigator"*"removed the Architect"* ]] || { echo "$output"; false; }
}

@test "when the session is gone, dispatch fails and keeps the last result" {
  stub_worker 'echo "SUMMARY: first run"'
  launch_team "impl"
  ark dispatch impl "first"; ark wait impl
  lab kill "$(team)"
  run ark dispatch impl "second"
  [ "$status" -ne 0 ]
  [[ "$output" == *"session is gone"* ]]
  [ "$(sed -n 2p "$WS/.agent-out/impl.done")" = "first run" ]
}

@test "closing the pane of a running worker ends the wait" {
  stub_worker 'sleep 300'
  launch_team "impl"
  ark dispatch impl "task"
  lab block close -s "$(team)" "$(pane_of impl)"
  run ark wait impl
  [ "$status" -eq 1 ]
  [[ "$output" == *"CLOSED"* ]]
}

@test "wait recovers when the supervisor was killed" {
  stub_worker 'sleep 3; echo "SUMMARY: survived"'
  launch_team "impl"
  ark dispatch impl "task"
  kill -9 "$(cat "$WS/.agent-out/.sup-impl")"
  run ark wait impl
  [ "$status" -eq 0 ]
  [[ "$output" == *"survived"* ]]
}

@test "a recorded pid that now belongs to another program is not trusted" {
  source_arkestra
  sleep 60 & local other=$!
  run supervisor_alive "$other"
  kill "$other"
  [ "$status" -ne 0 ]
  run supervisor_alive ""
  [ "$status" -ne 0 ]
}

@test "all of a long output is kept, and the last summary counts" {
  stub_worker 'echo "SUMMARY: an early guess"; i=0; while [ $i -lt 3000 ]; do i=$((i+1)); echo "line $i"; done
printf "%0300d\n" 7; echo "SUMMARY: the real one"'
  launch_team "impl"
  ark dispatch impl "task"
  run ark wait impl
  [[ "$output" == *"the real one"* ]]
  [ "$(grep -c '^line ' "$WS/.agent-out/impl.out")" -eq 3000 ]
  # a line wider than the pane is one line again
  [ "$(awk 'length == 300' "$WS/.agent-out/impl.out" | grep -c '^0.*7$')" -eq 1 ]
}

@test "without a summary the last line is used" {
  stub_worker 'echo first; echo "last words"; echo'
  launch_team "impl"
  ark dispatch impl "task"
  run ark wait impl
  [[ "$output" == *"last words"* ]]
}

@test "a worker killed from outside counts as failed" {
  stub_worker 'echo "$PPID" > runner.pid; sleep 300'
  launch_team "impl"
  ark dispatch impl "task"
  within 10 test -s "$WS/runner.pid"
  kill -9 "$(cat "$WS/runner.pid")"
  run ark wait impl
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED"* ]]
}

@test "a server that is briefly unreachable does not cost the run" {
  stub_worker 'sleep 3; echo "SUMMARY: made it"'
  launch_team "impl"
  ark dispatch impl "task"
  cp "$BIN_DIR/rex" "$BIN_DIR/rex.real"; stub_cli rex 'exit 4'
  sleep 2
  mv "$BIN_DIR/rex.real" "$BIN_DIR/rex"
  run ark wait impl
  [ "$status" -eq 0 ]
  [[ "$output" == *"made it"* ]]
}

@test "a server that stays away ends the wait, and dispatch changes nothing" {
  stub_worker 'sleep 300'
  launch_team "impl"
  ARKESTRA_STALL=3 ark dispatch impl "task"
  cp "$BIN_DIR/rex" "$BIN_DIR/rex.real"; stub_cli rex 'exit 4'
  run ark wait impl
  [ "$status" -eq 1 ]
  [[ "$output" == *"LOST"* ]]
  run ark dispatch impl "again"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not answering"* ]]
  [[ "$(sed -n 2p "$WS/.agent-out/impl.done")" == LOST* ]]
  mv "$BIN_DIR/rex.real" "$BIN_DIR/rex"
}

@test "wait before any dispatch says so instead of hanging" {
  stub_worker 'exit 0'
  launch_team "impl"
  run ark wait impl
  [ "$status" -ne 0 ]
  [[ "$output" == *"nothing has been dispatched to the Implementer yet"* ]]
}

# ---------------------------------------------------------------------------
# prompts and hangs
# ---------------------------------------------------------------------------

@test "a worker that reports a prompt is not killed: answer it and it goes on" {
  stub_worker 'msg=$(printf "Run npm install?" | base64)
printf "\033]7501;state=blocked:app=fakecli:kind=permission:msg=%s\033\\" "$msg"
read -r a; printf "\033]7501;state=working:app=fakecli\033\\"; echo "SUMMARY: answered $a"'
  launch_team "impl"
  # both limits pass while it waits: only the prompt keeps this worker alive
  ARKESTRA_STALL=4 ARKESTRA_TIMEOUT=4 ark dispatch impl "task"
  run ark wait impl
  [ "$status" -eq 75 ]
  [[ "$output" == *"WAITING FOR A HUMAN"*"permission: Run npm install?"* ]]
  [ ! -f "$WS/.agent-out/impl.done" ]

  type_in "$(pane_of impl)" "yes"
  run ark wait impl
  [ "$status" -eq 0 ]
  [[ "$output" == *"answered yes"* ]]
}

@test "the Claude lead hears of a question once, and then of the result" {
  stub_worker 'msg=$(printf "Run npm install?" | base64)
printf "\033]7501;state=blocked:app=fakecli:kind=permission:msg=%s\033\\" "$msg"
read -r a; printf "\033]7501;state=working:app=fakecli\033\\"; echo "SUMMARY: answered $a"'
  launch_team "impl"
  lead_hook "$WS" SessionStart
  ARKESTRA_ORCH=claude ark dispatch impl "task"
  run lead_hook "$WS" PostToolUse
  [ "$status" -eq 2 ]
  [[ "$output" == *"WAITING FOR A HUMAN"*"Run npm install?"*"by itself"* ]] || { echo "$output"; false; }
  # its turn ends: the next hook goes on from there, and has nothing new to say yet
  lead_hook "$WS" Stop > "$FAKE_HOME/hook.log" 2>&1 &
  local hook=$! rc=0
  sleep 5
  [ ! -s "$FAKE_HOME/hook.log" ] || { cat "$FAKE_HOME/hook.log"; false; }
  type_in "$(pane_of impl)" "yes"
  wait "$hook" || rc=$?
  [ "$rc" = 2 ]
  grep -q 'Implementer done  answered yes' "$FAKE_HOME/hook.log"
}

# 6s and not less: the prompt has to appear within it, also on a busy machine.
@test "a prompt that is only visible on screen is recognized too" {
  stub_worker 'echo "Do you want to proceed? [y/N]"; read -r a; echo "SUMMARY: got $a"'
  launch_team "impl"
  ARKESTRA_STALL=6 ark dispatch impl "task"
  run ark wait impl
  [ "$status" -eq 75 ] || { echo "exit $status: $output"; return 1; }
  [[ "$output" == *"a permission prompt"* ]]
  type_in "$(pane_of impl)" "y"
  run ark wait impl
  [ "$status" -eq 0 ]
  [[ "$output" == *"got y"* ]]
}

@test "an answered prompt is not reported again after its supervisor died" {
  stub_worker 'echo "Do you want to proceed? [y/N]"; read -r a; echo "SUMMARY: got $a"'
  launch_team "impl"
  ARKESTRA_STALL=6 ark dispatch impl "task"
  within 20 test -f "$WS/.agent-out/impl.blocked"
  kill -9 "$(cat "$WS/.agent-out/.sup-impl")"
  type_in "$(pane_of impl)" "y"
  run ark wait impl
  [ "$status" -eq 0 ]
  [[ "$output" == *"got y"* ]]
}

@test "a worker waiting for a human can be given up on by dispatching again" {
  stub_worker 'echo "Do you want to proceed? [y/N]"; read -r a'
  launch_team "impl"
  ARKESTRA_STALL=6 ark dispatch impl "task"
  within 20 test -f "$WS/.agent-out/impl.blocked"
  stub_worker 'echo "SUMMARY: other task"'
  ark dispatch impl "something else"
  run ark wait impl
  [ "$status" -eq 0 ]
  [[ "$output" == *"other task"* ]]
}

@test "ARKESTRA_HARD_STRICT ends a waiting worker at the cap" {
  stub_worker 'echo "Do you want to proceed? [y/N]"; read -r a'
  launch_team "impl"
  ARKESTRA_HARD_STRICT=1 ARKESTRA_TIMEOUT=3 ark dispatch impl "task"
  run ark wait impl
  [ "$status" -eq 124 ]
}

@test "a hung worker is killed, reported, and its role is usable again" {
  # ignores every polite signal, like a wedged CLI
  stub_worker 'trap "" INT TERM HUP; echo "$$" > worker.pid; echo "connecting"; while :; do sleep 1; done'
  launch_team "impl"
  ARKESTRA_STALL=4 ark dispatch impl "task"
  run ark wait impl
  [ "$status" -eq 124 ]
  [[ "$output" == *"STALL"* ]]
  grep -q "connecting" "$WS/.agent-out/impl.out"
  within 5 process_gone "$(cat "$WS/worker.pid")"
  # another pane is in its place
  pane_live "$(pane_of impl)"
  lab block inspect -s "$(team)" "$(pane_of impl)" | grep -q "^label: Implementer · fakecli"

  stub_worker 'echo "SUMMARY: recovered"'
  ark dispatch impl "again"
  run ark wait impl
  [ "$status" -eq 0 ]
  [[ "$output" == *"recovered"* ]]
}

@test "a slow worker that keeps printing outlives both limits" {
  stub_worker 'for i in 1 2 3 4 5 6 7 8; do echo "thinking $i"; sleep 1; done; echo "SUMMARY: finished"'
  launch_team "impl"
  ARKESTRA_STALL=5 ARKESTRA_TIMEOUT=4 ark dispatch impl "task"
  run ark wait impl
  [ "$status" -eq 0 ]
  [[ "$output" == *"finished"* ]]
}

# ---------------------------------------------------------------------------
# workers that report their steps (render.jq)
# ---------------------------------------------------------------------------

@test "steps are shown in the pane and saved as plain text" {
  stub_cli codex 'printf "%s\n" "$*" > args.txt; echo "$RUNS"; sleep 3; echo "$RAN"; echo "$SAYS"; echo "$ENDS"'
  WORKER_CLI=codex launch_team "impl"
  ark dispatch impl "fix it"
  within 5 told "$(pane_of impl)" "working.*Implementer: npm test"      # the tab has the current step
  run ark wait impl
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"tests pass"* ]]
  grep -q -- "--json" "$WS/args.txt"
  within 5 shows "$(pane_of impl)" "npm test .*ok"
  shows "$(pane_of impl)" "DONE"
  grep -q "npm test .*ok" "$WS/.agent-out/impl.out"
  ! grep -q -e "$(printf '\033')" -e '"type"' "$WS/.agent-out/impl.out"
}

@test "what changed and the check come with the result" {
  stub_worker 'echo new > made.txt; echo "the last words"'
  launch_team "impl"
  run ark dispatch --wait --check "grep new made.txt" impl "task"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # without a SUMMARY its last line counts, not what arkestra wrote below that
  [[ "$output" == *"✓ Implementer done  the last words"*"changed: 1 file +1: made.txt +1"*"check: ok, grep new made.txt"* ]] || { echo "$output"; false; }
  within 5 shows "$(pane_of impl)" "check  *grep new made.txt: ok"
  run ark dispatch impl "task" --wait --check "echo 'not ok 3'; exit 5"
  [ "$status" -eq 1 ] || { echo "$status $output"; false; }
  [[ "$output" == *"✗ Implementer CHECK FAILED"*"exit 5: not ok 3"* ]] || { echo "$output"; false; }
  run ark status
  [[ "$output" == *"Implementer "*"CHECK FAILED"* ]] || { echo "$output"; false; }
}

# A worker whose command has a session of its own, as those of most CLIs do: no Ctrl-C
# and no closed pane reaches it. It writes down its process ID.
stub_detached() {
  stub_worker "perl -MPOSIX=setsid -e 'if (fork) { wait } else { setsid(); exec qw(sh -c), q(echo \$\$ > go; exec sleep 60) }'"
}
# began <role> — its command runs, and the watchdog has seen it
began() { within 10 test -s "$WS/go" && within 15 grep -q "^$(cat "$WS/go") " "$WS/.agent-out/.procs-$1"; }
ended() { refute kill -0 "$(cat "$WS/go")" 2>/dev/null && rm -f "$WS/go"; }

@test "nothing of a run goes on after it was cut off" {
  # at the limit
  stub_detached
  launch_team "arch impl coding"
  ARKESTRA_TIMEOUT=2 ARKESTRA_HARD_STRICT=1 ark dispatch arch "one"
  run ark wait arch
  [ "$status" -eq 124 ]
  ended

  # when its pane is closed
  ark dispatch impl "two"
  began impl
  lab block close -s "$(team)" "$(pane_of impl)"
  run ark wait impl
  [[ "$output" == *CLOSED* ]] || { echo "$output"; false; }
  ended

  # when the team is stopped
  ark dispatch coding "three"
  within 10 test -s "$WS/go"
  ark stop --all --yes --keep-out
  ended
}

@test "the log keeps every task, also those that were overwritten" {
  stub_worker 'case "$*" in *second*) echo "SUMMARY: broke"; exit 2 ;; esac; echo "first output"; echo "SUMMARY: made it"'
  launch_team "impl"
  ark dispatch --wait impl "the first task"
  ark dispatch --wait impl "the second task" || true
  run ark log
  [[ "$output" == *"✓ the first task"*"made it"*"✗ the second task"*"broke"*"2 tasks: 1 done, 1 failed"* ]] || { echo "$output"; false; }
  run ark log 1
  [[ "$output" == *"first output"*"exit code 0"* ]] || { echo "$output"; false; }
}

@test "giving up on a worker that asks leaves nothing of it, and all of the next run" {
  # it is slow to go, and something it started does not listen
  stub_worker "perl -MPOSIX=setsid -e 'setsid(); exec qw(sh -c), q(trap : TERM; echo \$\$ > go; while :; do sleep 1; done)' & trap 'sleep 1.5; exit 0' TERM; echo 'Do you want to proceed? [y/N]'; read -r a"
  launch_team "impl"
  ARKESTRA_STALL=4 ark dispatch impl "one"
  run ark wait impl
  [ "$status" -eq 75 ]
  began impl
  stub_worker 'sleep 3; echo changed > f.txt; echo "SUMMARY: other task"'
  ark dispatch impl "two"
  ended
  run ark wait impl
  [[ "$output" == *"other task"*"changed: "*"f.txt +1"* ]] || { echo "$output"; false; }
}

@test "a run that is cut off still tells what it left behind" {
  stub_worker 'echo half > half.txt; exec sleep 60'
  launch_team "impl"
  ARKESTRA_STALL=3 ark dispatch impl "task"
  run ark wait impl
  [ "$status" -eq 124 ]
  [[ "$output" == *"HUNG"*"changed: 1 file +1: half.txt +1"* ]] || { echo "$output"; false; }
}

@test "a quiet command is not a hang, a command without end is" {
  # the "worker" is silent for 7s, twice the stall limit, inside one command
  stub_cli codex 'echo "$RUNS"; sleep 7; echo "$RAN"; echo "$SAYS"; echo "$ENDS"'
  WORKER_CLI=codex launch_team "impl"
  ARKESTRA_STALL=3 ARKESTRA_TIMEOUT=4 ark dispatch impl "task"
  run ark wait impl
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }

  stub_cli codex 'echo "$RUNS"; sleep 300'
  ARKESTRA_STALL=2 ARKESTRA_COMMAND=4 ark dispatch impl "task"
  run ark wait impl
  [ "$status" -eq 124 ]
  [[ "$output" == *"no result for"*"npm test"* ]] || { echo "$output"; return 1; }
  grep -q "npm test" "$WS/.agent-out/impl.out"
}

@test "a run that failed or never answered is not a success" {
  stub_cli codex 'echo "{\"type\":\"turn.failed\",\"error\":{\"message\":\"usage limit reached\"}}"'
  WORKER_CLI=codex launch_team "impl"
  ark dispatch impl "task"
  run ark wait impl
  [ "$status" -eq 1 ]
  [[ "$output" == *"usage limit reached"* ]]

  stub_cli codex 'echo "error: not logged in" >&2; exit 7'
  ark dispatch impl "task"
  run ark wait impl
  [ "$status" -eq 7 ]
  [[ "$output" == *"error: not logged in"* ]]
}

# Claude at its limit: at once, or after it has begun (HALFWAY)
@test "of two tasks at the same moment one is done, and the other is refused" {
  stub_worker 'sleep 2; echo x >> ran.txt; echo "SUMMARY: did it"'
  launch_team "impl coding"
  at_once() {      # <role> <role>
    local a b ok=0; rm -f "$WS/ran.txt"
    ARKESTRA_ORCH=claude ark dispatch "$1" "one" > "$HOME/a" 2>&1 & a=$!
    ARKESTRA_ORCH=claude ark dispatch "$2" "two" > "$HOME/b" 2>&1 & b=$!
    if wait "$a"; then ok=$((ok+1)); fi; if wait "$b"; then ok=$((ok+1)); fi
    [ "$ok" = 1 ] || { cat "$HOME/a" "$HOME/b"; return 1; }
    cat "$HOME/a" "$HOME/b" | grep -q "is still working.*nothing dispatched" || { cat "$HOME/a" "$HOME/b"; return 1; }
    run ark wait
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(grep -c x "$WS/ran.txt")" = 1 ]
  }
  at_once impl impl
  at_once impl coding            # two that write in the same files
}

at_limit() {
  stub_cli claude 'case "$*" in *--help*) exit 0 ;; *"-p "*) : ;; *) exec sleep 600 ;; esac
echo "claude $*" >> "$HOME/asked"
case "$*" in *HALFWAY*) echo half > "$PWD/half.txt"; echo "{\"type\":\"assistant\",\"parent_tool_use_id\":null,\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"Bash\",\"input\":{\"command\":\"git add half.txt\"}}]}}" ;; esac
echo "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"result\":\"You have hit your session limit\"}"; exit 1'
}

@test "when a service fails, the next CLI does the task, and the result says so" {
  at_limit
  stub_cli codex 'sleep 4; echo x > "$PWD/new.txt"; echo "$SAYS"; echo "$ENDS"'
  mkdir -p "$HOME/.config/arkestra"; echo 'fallback impl codex - m2' > "$HOME/.config/arkestra/agents.conf"
  WORKER_CLI=claude launch_team "impl"
  ark dispatch impl "do it"
  on_top() { lab block inspect -s "$(team)" "$(pane_of impl)" | grep -q "^label: $1 · "; }
  within 10 on_top "Implementer · Codex" || false                   # while it works
  run ark status
  [[ "$output" == *"works"*"codex · m2, for claude"* ]] || { echo "$output"; false; }
  run ark wait impl
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"tests pass"*"switched: to codex · m2, as claude failed: You have hit your session limit"*"changed: 1 file"* ]] || { echo "$output"; false; }
  shows "$(pane_of impl)" "claude cannot go on. codex takes over"
  # the next task goes to Codex right away; asked for by name, Claude gets it again
  run ark dispatch --wait impl "another"
  [[ "$output" == *"as claude failed 1 min ago"* ]] || { echo "$output"; false; }
  on_top "Implementer · Codex" || false
  ark model impl claude m1
  ark dispatch impl "a third"
  on_top "Implementer · Claude" || false
}

@test "a worker without events that prints nothing is not a success" {
  stub_worker 'exit 0'
  launch_team "impl"
  ark dispatch impl "task"
  run ark wait impl
  [ "$status" -eq 1 ]
  [[ "$output" == *"EMPTY"* ]]
}

@test "the map (experimental) follows a team in Rex too" {
  stub_cli codex 'case "$*" in *slow*) echo "$RUNS"; exec sleep 60 ;; esac; echo x > a.js; echo "$SAYS"; echo "$ENDS"'
  WORKER_CLI=codex launch_team "impl"
  ark map --plan < <(printf '%s\n' 'goal: g' 'one: first part | a.js' 'two: second part | | one')
  ark dispatch impl $'GOAL make it\nPART one' --check "test -s a.js" --wait
  ark dispatch impl $'GOAL slow\nPART two'
  within 10 grep -q "npm test" "$WS/.agent-out/impl.events.jsonl"
  run ark map
  [[ "$output" == *"1 of 2 parts done"*"second part"*"works "*"Implementer: run npm test"* ]] || { echo "$output"; false; }
}

# ---------------------------------------------------------------------------
# the whole thing, as a person runs it
# ---------------------------------------------------------------------------

@test "from the command line to a finished task to stop" {
  # Nothing is bypassed here: arguments, prompts, pre-flight, a real harness's
  # command line, the result, and the cleanup.
  stub_cli opencode 'case "$1" in
  models) echo good/model ;;
  run) case "$*" in *--help*) echo "  --standalone"; exit ;; esac
    printf "%s\n" "$@" > oc.args
    echo "{\"type\":\"text\",\"part\":{\"type\":\"text\",\"text\":\"SUMMARY: did it\"}}"
    echo "{\"type\":\"step_finish\",\"part\":{\"reason\":\"stop\",\"tokens\":{}}}" ;;
esac'
  launch() { printf '\ny\n' | ark --engineer good/model --name api --orch claude --mux rex "$@"; }
  ARKESTRA_MUX=auto run launch --start
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local s label; s=$(team); label="$(basename "$REPO" | tr '.:' '__')-api"
  session_live "$s"
  # no app is connected here, so --start says where to look
  [[ "$output" == *"open "*"$label"*"session list in Rex"* ]]
  grep -q '^You orchestrate a team' "$WS/.agent-out/ORCHESTRATOR.md"
  grep -q 'coding: the Engineer (opencode · good/model)' "$WS/.agent-out/ORCHESTRATOR.md"

  ark dispatch coding "do the thing"
  run ark wait coding
  [ "$status" -eq 0 ]
  [[ "$output" == *"did it"* ]]
  grep -qx 'good/model' "$WS/oc.args"

  run launch
  [ "$status" -ne 0 ]
  [[ "$output" == *"already running"* ]]

  run ark sessions "$label"
  [ "$status" -eq 0 ]
  [[ "$output" == *"open "*"$label"* ]]
  run ark sessions nope
  [ "$status" -ne 0 ]
  [[ "$output" == *"no session 'nope'"* ]]

  run ark stop --current --keep-out
  [ "$status" -eq 0 ]
  session_gone "$s"
  # --keep-out: the results stay for inspection
  [ "$(sed -n 2p "$WS/.agent-out/coding.done")" = "did it" ]
}

# ---------------------------------------------------------------------------
# model, sessions, stop
# ---------------------------------------------------------------------------

@test "a model change keeps the idle pane and shows there" {
  stub_worker 'exit 0'
  launch_team "impl"
  local p; p=$(pane_of impl)
  ark model impl m2
  [ "$(pane_of impl)" = "$p" ]
  grep -q 'model=m2$' "$WS/.agent-out/PANES.md"
  within 5 shows "$p" m2
}

@test "stop ends the team and cleans up, and nothing else in Rex" {
  stub_worker 'exit 0'
  local mine; mine=$(lab new "my own work" --json -- sleep 600 | grep -oE 'session:[0-9a-f-]+' | head -1)
  launch_team "impl"
  local s; s=$(team)
  run ark stop --all
  [ "$status" -eq 0 ]
  session_gone "$s"
  session_live "$mine"
  [ ! -d "$WS/.agent-out" ]
  [ -z "$(ls "$HOME/.local/state/arkestra/rex")" ]
  # with only the user's own session left there is nothing to offer
  run ark stop
  [[ "$output" == *"no running teams"* ]] || false
  session_live "$mine"
}

@test "stop --current finds the team of this repo only" {
  stub_worker 'exit 0'
  launch_team "impl"
  local first; first=$(team)
  local outer="$REPO"
  REPO="$outer/other"; WS="$REPO"; TEAM="$TEAM-b"; git init -q "$REPO"
  launch_team "impl"
  local second; second=$(team)
  run ark stop --current
  session_gone "$second"
  # the one that is left is not of this repo, so it takes more than `stop` to end it
  run ark stop
  [[ "$status" -ne 0 && "$output" == *"nothing stopped"* ]] || { echo "$output"; false; }
  session_live "$first"
  REPO="$outer"; WS="$outer"
  run ark stop
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  session_gone "$first"
}

@test "a new tmux team in the same workspace retires the old Rex run" {
  # something it started does not listen, so ending it takes longer than noticing its end
  stub_worker "perl -MPOSIX=setsid -e 'setsid(); exec qw(sh -c), q(trap : TERM; echo \$\$ > go; while :; do sleep 1; done)' & sleep 40"
  launch_team "impl"
  ark dispatch impl "task"
  began impl
  # launch() for tmux, up to the point where it needs a tmux server
  run bash -c "source '$ARKESTRA'; MUX=tmux; ORCH=claude; SESSION=x; RESOLVED_impl=m1; RESOLVED_H_impl=fakecli; launch impl '$REPO' '$WS'"
  ended
  sleep 3
  [ ! -f "$WS/.agent-out/impl.done" ]
}

@test "uninstall keeps the list of teams while one is running" {
  stub_worker 'exit 0'
  launch_team "impl"
  local d="$HOME/.local/state/arkestra"
  run env -u XDG_CONFIG_HOME -u XDG_BIN_HOME bash "$BATS_TEST_DIRNAME/../install.sh" --uninstall </dev/null
  [[ "$output" == *"still running in Rex"* ]]
  session_live "$(team)"
  [ -d "$d" ]
  # closed from Rex itself: nothing is running any more, so nothing to keep
  lab kill "$(team)"
  run env -u XDG_CONFIG_HOME -u XDG_BIN_HOME bash "$BATS_TEST_DIRNAME/../install.sh" --uninstall </dev/null
  [ "$status" -eq 0 ]
  [ ! -d "$d" ]
}

@test "stop run by the lead cleans up before it takes itself down" {
  stub_worker 'exit 0'
  stub_cli claude "until [ -f go ]; do sleep 0.2; done
export HOME='$HOME' ARKESTRA_MUX=tmux   # as if set in the user's shell profile
bash '$ARKESTRA' stop --current </dev/null; sleep 600"
  launch_team "impl"
  local s; s=$(team)
  touch "$WS/go"
  within 15 session_gone "$s"
  [ ! -d "$WS/.agent-out" ]
}

@test "in Rex too, stop asks first, merges, and the main checkout finds the team" {
  stub_worker 'echo made > made.txt; git add made.txt; git commit -qm "feat: make it"; echo "SUMMARY: made it"'
  bash -c "cd '$REPO' && source '$ARKESTRA' && new_tree '$REPO' login" >/dev/null 2>&1
  WS="$REPO/.worktrees/login"; launch_team "git"
  WS="$REPO"
  run ark dispatch --wait git "commit it"
  [[ "$status" -eq 0 && "$output" == *"made it"* ]] || { echo "$output"; false; }
  run ark status
  [[ "$output" == *"the team in .worktrees/login"*"Git Operator"*"done"* ]] || { echo "$output"; false; }
  answer() { ( let_go_of_bats; cd "$REPO" && bash -c "source '$ARKESTRA'; HAS_GUM=0; can_ask() { true; }; cmd_stop < <(printf '$1')" ); }
  WS="$REPO/.worktrees/login"; local s; s=$(team)
  run answer '4\n'
  [[ "$output" == *"1 commit on agents/login"*"nothing has changed"* ]] || { echo "$output"; false; }
  session_live "$s"
  run answer '1\n'
  [[ "$output" == *"stopped"*"merged 1 commit"* ]] || { echo "$output"; false; }
  within 10 session_gone "$s"
  [ -f "$REPO/made.txt" ]; [ ! -e "$REPO/.worktrees" ]
}

@test "a worktree team runs there; stop removes it only if nothing is unsaved" {
  stub_worker 'pwd > cwd.txt; echo "SUMMARY: ran"'
  git -C "$REPO" worktree add -q -b agents/w1 "$REPO/.worktrees/agents-w1" master
  git -C "$REPO" worktree add -q -b agents/w2 "$REPO/.worktrees/agents-w2" master
  WS="$REPO/.worktrees/agents-w1"; launch_team "impl"
  ark dispatch impl "task"; ark wait impl
  [ "$(cat "$WS/cwd.txt")" = "$WS" ]
  [ ! -e "$REPO/.agent-out" ]

  # cwd.txt is uncommitted work and nobody is there to confirm: keep it
  ( cd "$REPO" && bash "$ARKESTRA" stop --current </dev/null )
  [ -f "$WS/cwd.txt" ]

  # a clean one goes, with its branch, and leaves the other team's alone
  WS="$REPO/.worktrees/agents-w2"; launch_team "impl"
  ( cd "$REPO" && bash "$ARKESTRA" stop --current </dev/null )
  [ ! -d "$WS" ]
  run git -C "$REPO" rev-parse -q --verify agents/w2
  [ "$status" -ne 0 ]
  git -C "$REPO" rev-parse -q --verify agents/w1
}
