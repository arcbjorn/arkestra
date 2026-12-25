#!/usr/bin/env bats
#
# END-TO-END: launch -> dispatch -> wait
#
# Every other test in this suite exercises a pure function. These drive the real
# thing: a real tmux server, real panes, a real PTY capture, real sentinel files.
# That matters because the commands users actually run (launch, cmd_dispatch,
# cmd_wait) are where the wiring lives — pane ids landing in PANES.md, the
# send-keys command surviving quoting, `script` producing a readable typescript,
# the exit code making it back out. A unit test cannot see any of that.
#
# The agent CLIs are stubbed, so nothing here needs claude/codex/pi installed and
# no model is ever called. tmux itself is real; the tests skip without it.
#
# shards: 16

load helpers

setup() {
  command -v tmux >/dev/null 2>&1 || need tmux
  arkestra_setup

  make_repo

  # A tmux server private to this test: its own socket name, so a developer's
  # own sessions are never listed, targeted, or killed by the suite.
  TMUX_SOCK="arkestra-test-$$-${BATS_TEST_NUMBER:-0}"
  export TMUX_SOCK
  when_gone command tmux -L "$TMUX_SOCK" kill-server
  # Shadow tmux with a wrapper that pins -L. arkestra calls plain `tmux`
  # everywhere, so this is how the tests isolate the server without the script
  # needing a test-only flag.
  stub_cli tmux "exec $(command -v tmux) -L \"$TMUX_SOCK\" \"\$@\""

  SESSION_UNDER_TEST="arktest-${BATS_TEST_NUMBER:-0}"
}

teardown() {
  if [ -n "${TMUX_SOCK:-}" ]; then
    command tmux -L "$TMUX_SOCK" kill-server 2>/dev/null || true
    # kill-server leaves the socket file behind; remove it so repeated runs do
    # not litter the tmux socket dir with hundreds of dead entries.
    rm -f "${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)/$TMUX_SOCK" 2>/dev/null || true
  fi
  # A test that added worktrees leaves git admin data behind; prune before the
  # rm so a stale entry cannot confuse a later `git worktree` call.
  [ -n "${REPO:-}" ] && git -C "$REPO" worktree prune 2>/dev/null
  [ -n "${REPO:-}" ] && rm -rf "$REPO"
  arkestra_teardown
}

# ark_in_repo <args...> — run arkestra from inside the workspace. dispatch and
# wait resolve the repo from the current directory (the orchestrator always runs
# in the workspace), so the tests have to honor that too.
ark_in_repo() {
  ( let_go_of_bats; cd "$REPO" && env PATH="$PATH" HOME="$HOME" bash "$ARKESTRA" "$@" )
}

# stub_worker <body> — the agent CLI a dispatched worker runs.
stub_worker() { stub_cli fakecli "$1"; }

# launch_team <roles> [<workspace>] — drive launch() directly with resolved roles, skipping
# the interactive pickers (workspace, orchestrator, pre-flight confirm) that a
# human answers. Everything after that point is the real code path.
launch_team() {
  local roles="$1" ws="${2:-$REPO}" assigns="" r
  for r in $roles; do
    assigns="$assigns RESOLVED_$r=m1; RESOLVED_H_$r=${WORKER_CLI:-fakecli};"
  done
  run env PATH="$PATH" HOME="$HOME" bash -c "
    source '$ARKESTRA'
    SESSION='$SESSION_UNDER_TEST'; ORCH='claude'; HAS_GUM=0
    $assigns
    launch '$roles' '$REPO' '$ws' >/dev/null 2>&1
  "
  [ "$status" -eq 0 ]
}
live() { command tmux -L "$TMUX_SOCK" has-session -t "=$1" 2>/dev/null; }
shows() { command tmux -L "$TMUX_SOCK" capture-pane -p -t "$(pane_of "$1")" | grep -q -- "$2"; }
pane_of() { sed -n "s/^$1 .*pane=\([^ ]*\).*/\1/p" "$REPO/.agent-out/PANES.md"; }

# await_done <role> [secs] — block until the sentinel lands, like `wait` does.
await_done() {
  within "${2:-30}" test -f "$REPO/.agent-out/$1.done"
}

# ---------------------------------------------------------------------------
# what came of it
# ---------------------------------------------------------------------------

@test "the result says which files changed, whatever the worker says" {
  stub_cli claude 'exec sleep 600'
  stub_worker '[ -f made.txt ] || { echo new > made.txt; echo more >> f.txt; }; echo "SUMMARY: did a lot"'
  launch_team "impl"
  echo "not the worker's" > mine.txt; mv mine.txt "$REPO/"
  local before; before=$(find "$REPO/.git" -type f | wc -l)
  run ark_in_repo dispatch --wait impl "task"
  [ "$status" -eq 0 ]
  [[ "$output" == *"changed: 2 files +2: f.txt +1, made.txt +1"* ]] || { echo "$output"; false; }
  # nothing is left behind, not in the repository either
  [ "$(find "$REPO/.git" -type f | wc -l)" = "$before" ]
  [ ! -e "$REPO/.agent-out/.tree-impl" ]
  run ark_in_repo dispatch --wait impl "again"
  [[ "$output" == *"done  did a lot"*"changed: no files"* ]] || { echo "$output"; false; }
}

@test "the git role's result counts its commits" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo 1 > a; git add a; git commit -qm "feat(a): add a"; echo 2 > b; git add b; git commit -qm "feat(b): add b"; echo "SUMMARY: committed"'
  launch_team "git"
  run ark_in_repo dispatch --wait git "commit these files: a, b"
  [[ "$output" == *"committed: 2 commits"* && "$output" != *"changed:"* ]] || { echo "$output"; false; }
}

@test "a task is done only if its check succeeds" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "$*" > task.txt; echo "SUMMARY: made it"'
  launch_team "impl"
  run ark_in_repo dispatch impl "make it" --check "grep -q 'make it' task.txt" --wait
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"✓ Implementer done  made it"*"check: ok, grep -q 'make it' task.txt"* ]] || { echo "$output"; false; }
  grep -q "run to check your work.*grep -q 'make it' task.txt" "$REPO/task.txt"      # the worker knows it

  run ark_in_repo dispatch --wait --check "echo fine; echo 'Error: 2 is not 3'; echo bye; exit 7" impl "make it"
  [ "$status" -eq 1 ] || { echo "$status $output"; false; }
  [[ "$output" == *"✗ Implementer CHECK FAILED  made it"*"exit 7: Error: 2 is not 3"*"HALT"*"impl.check"* ]] || { echo "$output"; false; }
  grep -q bye "$REPO/.agent-out/impl.check"
}

@test "no check after a failed run, and a long check is not a hang" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'case "$*" in *bad*) exit 4 ;; esac; echo "SUMMARY: ok"'
  launch_team "impl"
  run ark_in_repo dispatch --wait --check "touch checked" impl "bad"
  [ "$status" -eq 4 ] || { echo "$status $output"; false; }
  [ ! -e "$REPO/checked" ]
  export ARKESTRA_STALL=2
  ark_in_repo dispatch --check "sleep 7" impl "good"
  within 5 grep -q sleep "$REPO/.agent-out/.checking-impl"
  run ark_in_repo status
  [[ "$output" == *"Implementer"*"works"*"check: sleep 7"* ]] || { echo "$output"; false; }
  run ark_in_repo wait impl
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "a worker that could not do its task has not succeeded" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "SUMMARY: NOT DONE: there is no such file"'
  launch_team "impl"
  run ark_in_repo dispatch --wait impl "task"
  [ "$status" -eq 1 ]
  [[ "$output" == *"✗ Implementer NOT DONE  there is no such file"* ]] || { echo "$output"; false; }
}

@test "what a reader found reaches the lead in full, a writer's words do not" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "a.js:3 is wrong"; echo "b.js:9 as well"; case "$*" in *long*) seq 1 3000 ;; esac; echo "SUMMARY: two findings"'
  launch_team "arch impl"
  run ark_in_repo dispatch --wait arch "review"
  [[ "$output" == *"✓ Architect done  two findings"*"a.js:3 is wrong"*"b.js:9 as well"* ]] || { echo "$output"; false; }
  run ark_in_repo dispatch --wait arch "a long review"
  [[ "$output" == *"lines: .agent-out/arch.answer.md"* && "$output" != *"b.js:9"* ]] || { echo "$output"; false; }
  grep -q "b.js:9" "$REPO/.agent-out/arch.answer.md"
  run ark_in_repo dispatch --wait impl "write"
  [[ "$output" == *"two findings"* && "$output" != *"b.js:9"* ]] || { echo "$output"; false; }
}

@test "wait takes several roles, or the first that is finished" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'case "$*" in *slow*) sleep 4 ;; *bad*) exit 3 ;; esac; echo "SUMMARY: ok"'
  launch_team "arch logs"
  run ark_in_repo wait
  [[ "$status" -ne 0 && "$output" == *"nothing to wait for"* ]] || { echo "$output"; false; }

  ark_in_repo dispatch arch "slow"; ark_in_repo dispatch logs "quick"
  run ark_in_repo wait --any
  [ "$status" -eq 0 ]
  [[ "$output" == *"Investigator done"*"no result yet: Architect (then"* && "$output" != *"Architect done"* ]] || { echo "$output"; false; }
  run ark_in_repo wait --any arch logs                     # logs is known by now
  [[ "$output" == *"Architect done"* && "$output" != *"Investigator"* ]] || { echo "$output"; false; }

  ark_in_repo dispatch arch "bad"; ark_in_repo dispatch logs "quick"
  run ark_in_repo wait                                     # all that work
  [ "$status" -eq 3 ] || { echo "$status $output"; false; }
  [[ "$output" == *"Architect FAILED (exit 3)"*"Investigator done"* ]] || { echo "$output"; false; }
}

@test "status tells what everybody does, and touches nothing" {
  stub_cli claude 'exec sleep 600'
  stub_cli codex 'echo "$RUNS"; exec sleep 30'
  WORKER_CLI=codex launch_team "arch impl logs"
  sed -i.bak '/^arch/!s/harness=codex/harness=fakecli/' "$REPO/.agent-out/PANES.md"
  stub_worker 'echo "SUMMARY: broke"; exit 2'
  ark_in_repo dispatch arch "task"
  ark_in_repo dispatch impl "task"; await_done impl
  within 10 grep -q "npm test" "$REPO/.agent-out/arch.events.jsonl"
  within 10 test ! -e "$REPO/.agent-out/.procs-impl"      # a run clears up after its result
  # but for what a watchdog may be writing at this moment
  files() { ls -a "$REPO/.agent-out" | grep -v '\.tmp$'; }
  local before; before=$(files)
  run ark_in_repo status
  [ "$status" -eq 0 ]
  [[ "$output" == *"Architect "*"works, "*"codex"*"run npm test"*"Implementer "*"FAILED (exit 2)"*"broke"*"Investigator "*"idle"* ]] || { echo "$output"; false; }
  diff <(echo "$before") <(files)
}

@test "a command that Grok would have asked about is named in the result" {
  stub_cli claude 'exec sleep 600'
  stub_cli grok 'case "$*" in *--help*) exit ;; esac
echo "{\"type\":\"text\",\"data\":\"I will change it.\"}"
echo "{\"type\":\"end\",\"stopReason\":\"cancelled\"}"
echo "permission required: Execute \`sed -i s/a/b/ f\` was not run" >&2; exit 1'
  WORKER_CLI=grok launch_team "coding"
  ark_in_repo dispatch coding "task"
  run ark_in_repo wait coding
  [ "$status" -eq 1 ]
  [[ "$output" == *"Engineer FAILED (exit 1)"*"permission required: Execute "*"sed -i s/a/b/ f"*"was not run"* ]] || { echo "$output"; false; }
}

# ---------------------------------------------------------------------------
# launch
# ---------------------------------------------------------------------------

@test "the tabs of a tmux team have the full names, commands take both" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "SUMMARY: ok"'
  launch_team "arch coding impl logs git"
  run tmux list-windows -t "=$SESSION_UNDER_TEST" -F '#{window_name}'
  [ "$output" = $'Orchestrator + Architect\nEngineer + Implementer\nInvestigator + Git Operator' ] || { echo "$output"; false; }
  run ark_in_repo dispatch "Git Operator" "commit it"
  [[ "$output" == *"dispatched Git Operator -> "*"wait git;"* ]] || { echo "$output"; false; }
  run ark_in_repo wait git-operator
  [[ "$output" == *"✓ Git Operator done  ok"* ]] || { echo "$output"; false; }
}

@test "every tmux pane has its role and CLI on top, and the folder on the right" {
  stub_cli claude 'exec sleep 600'; stub_cli codex 'exit 0'
  stub_worker 'exit 0'
  launch_team "arch coding impl"
  local at p; at=$(source_arkestra; short_path "$REPO"); [ -n "$at" ]
  tops() { tmux list-panes -s -t "=$SESSION_UNDER_TEST" -F '#{pane-border-status} #{@arkestra_name} | #{@arkestra_path}'; }
  run tops
  [ "$output" = "top Arkestra Orchestrator · Claude | $at"$'\n'"top Architect · fakecli | $at"$'\n'"top Engineer · fakecli | $at"$'\n'"top Implementer · fakecli | $at" ] || { echo "$output"; false; }
  # the whole path if there is room for it, else the folder's name, else only the pane's
  tmux new-session -d -s "$SESSION_UNDER_TEST-w" -x 60 "exec sleep 600"
  p=$(tmux display -p -t "=$SESSION_UNDER_TEST-w:" '#{pane_id}')
  ( source_arkestra; tmux_title "$p" "Architect · Codex" )
  tmux set -t "$SESSION_UNDER_TEST-w" @arkestra_path "~/projects/a,b/app"
  top() { tmux resize-window -t "=$SESSION_UNDER_TEST-w:" -x "$1"; tmux display -p -t "$p" "$(tmux show -wv -t "$p" pane-border-format)" | sed 's/#\[[^]]*\]//g'; }
  [ "$(top 44)" = " Architect · Codex  ~/projects/a,b/app " ] || { top 44; echo "44"; false; }
  [ "$(top 43)" = " Architect · Codex  app " ] || { top 43; false; }
  [ "$(top 29)" = " Architect · Codex  app " ] || { top 29; false; }
  [ "$(top 28)" = " Architect · Codex " ] || { top 28; false; }
  tmux kill-session -t "=$SESSION_UNDER_TEST-w"
  ark_in_repo model arch codex m2
  run tops
  [[ "$output" == *"top Architect · Codex | $at"* ]] || { echo "$output"; false; }
}

@test "the log keeps every task, also those that were overwritten" {
  stub_worker 'case "$*" in *third*) exec sleep 60 ;; *second*) echo "SUMMARY: broke"; exit 2 ;; esac; echo x > new.txt; echo "first output"; echo "SUMMARY: made it"'
  launch_team "impl arch"
  run ark_in_repo log
  [[ "$output" == *"no task"* ]] || false
  ark_in_repo dispatch impl $'GOAL  The first task\nwith more lines' >/dev/null 2>&1; await_done impl
  ark_in_repo dispatch impl "the second task" >/dev/null 2>&1; await_done impl
  ark_in_repo dispatch arch "the third task" >/dev/null 2>&1
  run ark_in_repo log
  [[ "$output" == *"1 "*"Implementer "*"✓ The first task"*"made it · 1 file +1"*"2 "*"✗ the second task"*"broke"*"3 "*"Architect "*"▶ the third task"*"3 tasks: 1 done, 1 failed, 1 at work"* ]] \
    || { echo "$output"; false; }
  # the first one in full, though its files are gone
  run ark_in_repo log 1
  [[ "$output" == *"with more lines"*"first output"*"exit code 0"* ]] || { echo "$output"; false; }
  run ark_in_repo log 9
  [ "$status" -ne 0 ]
  # what a lead gets to see again after its context was compacted
  run bash "$REPO/.agent-out/.wake.sh" log
  [[ "$output" == *"has done so far"*"The first task"* ]] || { echo "$output"; false; }

  run ark_in_repo stop --all --yes --keep-out
  [[ "$output" == *"3 tasks: 1 done, 1 failed, 1 "* ]] || { echo "$output"; false; }
  # the next team starts from nothing; the old folders stay
  launch_team "impl"
  run ark_in_repo log
  [[ "$output" == *"no task"* ]] || { echo "$output"; false; }
  ark_in_repo dispatch impl "its first" >/dev/null 2>&1; await_done impl
  run ark_in_repo log
  [[ "$output" == *"4 "*"its first"*"1 task: 1 done"* && "$output" != *"The first task"* ]] || { echo "$output"; false; }
}

@test "bytes that are no text do not get in the way" {
  # BSD sed and awk stop at them: a good run counted as empty, and the team could not be stopped
  stub_worker 'printf "caf\351 \377\n"; echo "SUMMARY: made it"'
  launch_team "impl"
  ark_in_repo dispatch impl "task" >/dev/null 2>&1; await_done impl
  [ "$(done_line 1)" = 0 ] && [ "$(done_line 2)" = "made it" ] || { cat "$REPO/.agent-out/impl.done"; false; }
  printf 'caf\351 \377\n' >> "$REPO/.agent-out/impl.done"; printf '\377\n' >> "$REPO/.agent-out/log/1/task"
  run ark_in_repo log
  [[ "$output" == *"1 task: 1 done"* ]] || { echo "$output"; false; }
  ark_in_repo stop --all --yes
  [ ! -d "$REPO/.agent-out" ]
}

@test "the lead's pane shows who works on what" {
  stub_cli claude 'exec sleep 600'
  stub_cli codex 'echo "$RUNS"; exec sleep 30'
  WORKER_CLI=codex launch_team "arch impl logs"
  local f="$REPO/.agent-out/lead.json" line
  [ "$(jq -r '.statusLine.type' "$f")" = command ]
  line=$(jq -r '.statusLine.command' "$f")
  [ -z "$(cd / && bash -c "$line")" ]           # nothing to tell yet, and it does not matter where
  sed -i.bak '/^arch/!s/harness=codex/harness=fakecli/' "$REPO/.agent-out/PANES.md"
  stub_worker 'echo "SUMMARY: 100% broke"; exit 2'
  ark_in_repo dispatch arch "task"; ark_in_repo dispatch impl "task"; await_done impl
  within 10 grep -q "npm test" "$REPO/.agent-out/arch.events.jsonl"
  run bash -c "cd / && $line | sed 's/$(printf '\033')\[[0-9;]*m//g'"
  [[ "$output" == "▶ Architect "*"s  run npm test"$'\n'"Implementer FAILED (exit 2) · Investigator idle" ]] || { echo "$output"; false; }
}

@test "a status line of the user's own is left alone" {
  stub_cli claude 'exec sleep 600'
  mkdir -p "$HOME/.claude"; echo '{"statusLine": {"type": "command", "command": "mine"}}' > "$HOME/.claude/settings.json"
  launch_team "impl"
  jq -e '.hooks.Stop and (has("statusLine") | not)' "$REPO/.agent-out/lead.json"
}

@test "launch creates a pane per role and records it in PANES.md" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'exit 0'
  launch_team "impl"

  [ -f "$REPO/.agent-out/PANES.md" ]
  grep -q '^impl ' "$REPO/.agent-out/PANES.md"
  # the recorded pane must be a real, live tmux pane — this is the link the
  # whole dispatch path depends on.
  local pane
  pane=$(sed -n 's/^impl .*pane=\([^ ]*\).*/\1/p' "$REPO/.agent-out/PANES.md")
  [ -n "$pane" ]
  command tmux -L "$TMUX_SOCK" list-panes -a -F '#{pane_id}' | grep -qx "$pane"
}

@test "launch records the harness and model for each role" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'exit 0'
  launch_team "impl git"

  grep -q 'harness=fakecli' "$REPO/.agent-out/PANES.md"
  grep -q 'model=m1' "$REPO/.agent-out/PANES.md"
  # one line per role, no gaps
  [ "$(grep -c . "$REPO/.agent-out/PANES.md")" -eq 2 ]
}

@test "launch git-ignores its own scratch paths" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'exit 0'
  launch_team "impl"
  [ -z "$(git -C "$REPO" status --porcelain)" ]       # and not by changing .gitignore
}

@test "the Claude lead may wait for an hour, and is marked as the lead" {
  stub_cli claude 'printf "%s\n" "$ARKESTRA_ORCH" "$@" > claude.args; exec sleep 600'
  stub_worker 'exit 0'
  launch_team "impl"
  within 10 test -s "$REPO/claude.args"
  [ "$(sed -n 1p "$REPO/claude.args")" = claude ]
  local f; f=$(sed -n '/^--settings$/{n;p;}' "$REPO/claude.args")
  [ "$(jq -r '.env | .BASH_DEFAULT_TIMEOUT_MS, .BASH_MAX_TIMEOUT_MS' "$f" | sort -u)" = 3600000 ]
}

# ---------------------------------------------------------------------------
# dispatch -> wait, the loop the orchestrator actually drives
# ---------------------------------------------------------------------------

@test "a dispatched worker runs and its summary reaches the sentinel" {
  stub_cli claude 'exec sleep 600'
  # The SUMMARY line is deliberately NOT last: dispatch falls back to `tail -n1`
  # when it finds no SUMMARY, so a worker whose summary is also its final line
  # would pass either way and the assertion would prove nothing.
  stub_worker 'echo "working..."; echo TOUCHED > "$PWD/touched.txt"; echo "SUMMARY: created touched.txt"; echo "trailing chatter"; exit 0'
  launch_team "impl"

  run ark_in_repo dispatch impl "do the thing"
  [ "$status" -eq 0 ]
  await_done impl || { echo "no sentinel; pane:"; command tmux -L "$TMUX_SOCK" capture-pane -p -t "$(sed -n 's/^impl .*pane=\([^ ]*\).*/\1/p' "$REPO/.agent-out/PANES.md")"; return 1; }

  # the worker really executed, in the workspace
  [ -f "$REPO/touched.txt" ]
  # line 1 = exit code, line 2 = the worker's SUMMARY with its prefix stripped
  [ "$(sed -n 1p "$REPO/.agent-out/impl.done")" = "0" ]
  [ "$(sed -n 2p "$REPO/.agent-out/impl.done")" = "created touched.txt" ]
}

@test "wait reports success and exits 0" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "SUMMARY: all good"; exit 0'
  launch_team "impl"
  ark_in_repo dispatch impl "task" >/dev/null 2>&1
  await_done impl

  run ark_in_repo wait impl
  [ "$status" -eq 0 ]
  [[ "$output" == *"all good"* ]]
}

@test "wait mirrors a failing worker's exit code" {
  # The orchestrator branches on this code, so it has to be the worker's own —
  # not a generic 1.
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "SUMMARY: could not parse the config"; exit 3'
  launch_team "impl"
  ark_in_repo dispatch impl "task" >/dev/null 2>&1
  await_done impl

  run ark_in_repo wait impl
  [ "$status" -eq 3 ]
  [[ "$output" == *"FAILED"* ]]
  [[ "$output" == *"could not parse the config"* ]]
}

@test "the full output is captured, de-ANSI'd, for inspection" {
  stub_cli claude 'exec sleep 600'
  # emit color escapes like a real CLI does under a PTY
  stub_worker 'printf "\033[31mred line\033[0m\n"; echo "SUMMARY: done"; exit 0'
  launch_team "impl"
  ark_in_repo dispatch impl "task" >/dev/null 2>&1
  await_done impl

  [ -f "$REPO/.agent-out/impl.out" ]
  grep -q "red line" "$REPO/.agent-out/impl.out"
  # the cleaned copy must carry no escape sequences for the orchestrator/tooling
  ! grep -q "$(printf '\033')" "$REPO/.agent-out/impl.out"
}

@test "a task containing quotes survives the trip to the worker" {
  # The task crosses shquote -> send-keys -> the pane shell -> the CLI. A
  # mis-quote here shows up as the worker seeing stray flags.
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "got: $*" > "$PWD/args.txt"; echo "SUMMARY: ok"; exit 0'
  launch_team "impl"
  ark_in_repo dispatch impl "don't \"break\" it" >/dev/null 2>&1
  await_done impl

  grep -q "don't" "$REPO/args.txt"
  grep -q 'break' "$REPO/args.txt"
}

@test "a long task arrives whole, also while the pane's shell is still busy" {
  # A terminal takes 1 KB of typed text while nobody reads it; the rest used to be lost.
  stub_cli claude 'exec sleep 600'
  stub_worker 'for a; do :; done; printf "%s" "$a" > got.txt; echo "SUMMARY: read it"'
  launch_team "impl"
  command tmux -L "$TMUX_SOCK" send-keys -t "$(pane_of impl)" 'sleep 2' Enter
  local task; task="$(printf 'line %s of a long task; ' $(seq 1 200))END"
  ark_in_repo dispatch impl "$task" >/dev/null 2>&1
  await_done impl 20
  [[ "$(cat "$REPO/got.txt")" == *"line 200 of a long task; END"* ]] || { wc -c "$REPO/got.txt"; false; }
}

@test "a second dispatch is refused while the first still works" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'sleep 4; echo "SUMMARY: the first"'
  launch_team "impl"
  ark_in_repo dispatch impl "one" >/dev/null 2>&1
  local n
  for n in 1 2; do                                   # at once, and when it is well under way
    run ark_in_repo dispatch impl "two"
    [ "$status" -ne 0 ]
    [[ "$output" == *"still working"*"wait impl"* ]] || { echo "$output"; false; }
    sleep 1.5
  done
  run ark_in_repo wait impl
  [ "$status" -eq 0 ]
  [[ "$output" == *"the first"* ]] || { echo "$output"; false; }
  stub_worker 'echo "SUMMARY: the second"'
  ark_in_repo dispatch impl "two" >/dev/null 2>&1      # at once after the result
  run ark_in_repo wait impl
  [[ "$output" == *"the second"* ]] || { echo "$output"; false; }
}

@test "dispatch leaves a pane alone while the user runs something in it" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "SUMMARY: ok"'
  launch_team "impl"
  command tmux -L "$TMUX_SOCK" send-keys -t "$(pane_of impl)" 'cat > typed.txt' Enter
  within 10 test -e "$REPO/typed.txt"
  run ark_in_repo dispatch impl "task"
  [ "$status" -ne 0 ]
  [[ "$output" == *"something is running in the Implementer pane"* ]] || { echo "$output"; false; }
  [ ! -s "$REPO/typed.txt" ]
}

@test "wait recovers when the watchdog was killed" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'sleep 600'
  launch_team "impl"
  ark_in_repo dispatch impl "task" >/dev/null 2>&1
  kill -9 "$(cat "$REPO/.agent-out/.sup-impl")"
  command tmux -L "$TMUX_SOCK" kill-pane -t "$(pane_of impl)"
  ( let_go_of_bats; cd "$REPO" && exec bash "$ARKESTRA" wait impl ) > "$FAKE_HOME/wait.log" 2>&1 &
  await_done impl 15 || { kill $!; echo "still waiting"; false; }
  wait $! || true
  grep -q CLOSED "$FAKE_HOME/wait.log"
}

@test "the git role keeps the user's keys, others do not" {
  # a codex with a sandbox that works, which the others have to be put in
  printf '#!/usr/bin/env bash\n[ "$1" = sandbox ] && { echo hidden; exit; }\nprintf "%%s\\n" "$*" > args.txt; echo "$SAYS"; echo "$ENDS"\n' > "$BIN_DIR/codex"
  chmod +x "$BIN_DIR/codex"
  stub_cli claude 'exec sleep 600'
  WORKER_CLI=codex launch_team "impl git"
  ark_in_repo dispatch impl "task" >/dev/null 2>&1; await_done impl
  grep -qF '.ssh"="deny"' "$REPO/args.txt"
  ark_in_repo dispatch git "task" >/dev/null 2>&1; await_done git
  grep -q -- '-s workspace-write' "$REPO/args.txt"
}

# ---------------------------------------------------------------------------
# the wake-up: a Claude lead's hooks bring it the results
# ---------------------------------------------------------------------------

# as_lead <args...> — run arkestra the way the Claude lead does
as_lead() { ARKESTRA_ORCH=claude ark_in_repo "$@"; }

@test "a result comes to the Claude lead by itself, once" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'sleep 2; printf "\033[31mred\033[0m\nSUMMARY: all done\n"'
  launch_team "impl logs"
  lead_hook "$REPO" SessionStart                      # Claude Code is up, and runs hooks
  run as_lead dispatch impl "task"
  [[ "$output" == *"come to you by itself"* && "$output" != *"wait impl"* ]] || { echo "$output"; false; }

  run lead_hook "$REPO" PostToolUse logs      # this one has nothing to do
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run lead_hook "$REPO" PostToolUse impl
  [ "$status" -eq 2 ] || { echo "exit $status: $output"; false; }      # 2 wakes Claude
  [ "$output" = $'✓ Implementer done  all done\n  changed: no files' ] || { echo "$output"; false; }
  run lead_hook "$REPO" Stop impl
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a failure is brought to the lead with what to do about it" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "SUMMARY: no such file"; exit 7'
  launch_team "impl"
  lead_hook "$REPO" SessionStart
  as_lead dispatch impl "task" >/dev/null 2>&1
  run lead_hook "$REPO" Stop
  [ "$status" -eq 2 ]
  [[ "$output" == *"Implementer FAILED (exit 7)"*"no such file"*"HALT"* ]] || { echo "$output"; false; }
}

@test "a lead that waits by itself is not told a second time" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'sleep 3; echo "SUMMARY: ok"'
  launch_team "impl"
  lead_hook "$REPO" SessionStart
  as_lead dispatch impl "task" >/dev/null 2>&1
  lead_hook "$REPO" PostToolUse > "$FAKE_HOME/hook.log" 2>&1 &
  local hook=$! rc=0
  run as_lead wait impl
  [ "$status" -eq 0 ]
  wait "$hook" || rc=$?
  [ "$rc" = 0 ] && [ ! -s "$FAKE_HOME/hook.log" ] || { echo "exit $rc"; cat "$FAKE_HOME/hook.log"; false; }
}

@test "a watcher of the last task does not report the next one" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "SUMMARY: ok"'
  launch_team "impl"
  lead_hook "$REPO" SessionStart
  as_lead dispatch impl "one" >/dev/null 2>&1; await_done impl
  # the first result was never fetched; both hooks run for the second task
  as_lead dispatch impl "two" >/dev/null 2>&1
  lead_hook "$REPO" PostToolUse > "$FAKE_HOME/a" 2>&1 & local a=$!
  lead_hook "$REPO" Stop > "$FAKE_HOME/b" 2>&1 & local b=$!
  wait "$a" || true; wait "$b" || true
  [ "$(cat "$FAKE_HOME/a" "$FAKE_HOME/b" | grep -c 'Implementer done')" = 1 ]
}

@test "stopping the team ends its hooks without a word" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'sleep 600'
  launch_team "impl"
  lead_hook "$REPO" SessionStart
  as_lead dispatch impl "task" >/dev/null 2>&1
  lead_hook "$REPO" Stop > "$FAKE_HOME/hook.log" 2>&1 &
  local hook=$! rc=0
  sleep 1
  ark_in_repo stop --yes >/dev/null 2>&1
  wait "$hook" || rc=$?
  [ "$rc" != 2 ]
}

@test "without its hooks the lead is told to wait, and so is Codex" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "SUMMARY: ok"'
  launch_team "impl"
  run as_lead dispatch impl "task"                    # hooks are switched off: no mark
  [[ "$output" == *"wait impl"* ]] || { echo "$output"; false; }
  await_done impl
  lead_hook "$REPO" SessionStart
  ARKESTRA_ORCH=codex run ark_in_repo dispatch impl "task"
  [[ "$output" == *"wait impl"* ]] || { echo "$output"; false; }
  await_done impl
  run ark_in_repo dispatch impl "task"                # a person
  [[ "$output" == *"wait impl"* ]] || { echo "$output"; false; }
}

@test "a lead cannot start a second writer, a second reader is fine" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'sleep 3; echo "SUMMARY: ok"'
  launch_team "coding impl logs"
  as_lead dispatch impl "task" >/dev/null 2>&1
  run as_lead dispatch coding "task"
  [ "$status" -ne 0 ]
  [[ "$output" == *"the Implementer is still working"* ]] || { echo "$output"; false; }
  run as_lead dispatch logs "task"
  [ "$status" -eq 0 ]
  await_done impl
  run as_lead dispatch coding "task"
  [ "$status" -eq 0 ]
}

@test "dispatch refuses a role that is not on the team" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'exit 0'
  launch_team "impl"
  run ark_in_repo dispatch logs "task"
  [ "$status" -ne 0 ]
  [[ "$output" == *"the Investigator is not on this team"*"arkestra add logs"* ]] || { echo "$output"; false; }
}

@test "without its session a dispatch fails, and the last result stays" {
  # PANES.md outlives the panes it names, and the old result must survive a dispatch that
  # cannot run.
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "SUMMARY: first run"; exit 0'
  launch_team "impl"
  ark_in_repo dispatch impl "first" >/dev/null 2>&1
  await_done impl

  command tmux -L "$TMUX_SOCK" kill-session -t "=$SESSION_UNDER_TEST"
  run ark_in_repo dispatch impl "second"
  [ "$status" -ne 0 ]
  [[ "$output" == *"session is gone"*"arkestra restore"* ]] || { echo "$output"; false; }
  # the previous result is still there to read
  [ -f "$REPO/.agent-out/impl.done" ]
  [ "$(sed -n 2p "$REPO/.agent-out/impl.done")" = "first run" ]
}

# ---------------------------------------------------------------------------
# a team that changes, and panes that were closed
# ---------------------------------------------------------------------------

T() { command tmux -L "$TMUX_SOCK" "$@"; }
# tabs — what is really there: "Orchestrator + Architect | Engineer", from left to right and
# from top to bottom
tabs() {
  T list-panes -s -t "=$SESSION_UNDER_TEST" -F '#{window_index} #{pane_left} #{pane_top} #{@arkestra_name}' \
    | sort -n -k1,1 -k2,2 -k3,3 | sed -e 's/ · .*//' -e 's/Arkestra //' \
    | awk '{ w = $1; $1 = $2 = $3 = ""; sub(/^ +/, ""); printf "%s%s", (NR == 1 ? "" : w == last ? " + " : " | "), $0; last = w } END { print "" }'
}
tab_names() { T list-windows -t "=$SESSION_UNDER_TEST" -F '#{window_name}' | tr '\n' '|'; }
close_pane() { local r; for r in "$@"; do T kill-pane -t "$(pane_of "$r")"; done; }
lead_pane() { sed -n 's/^pane=//p' "$REPO/.agent-out/.lead"; }
ALL="Orchestrator + Architect | Engineer + Implementer | Investigator + Git Operator"
# stub_lead <what> — a stand-in for Claude that writes down how it was started
stub_lead() { stub_cli claude "printf '%s\n' \"\$*\" | tr '\n' ' ' >> '$FAKE_HOME/lead.log'; echo >> '$FAKE_HOME/lead.log'; $1"; }
lead_start() { tail -n 1 "$FAKE_HOME/lead.log"; }
starts() { [ "$(grep -c . "$FAKE_HOME/lead.log")" = "$1" ]; }

@test "a closed pane comes back in its place with the next task" {
  stub_lead 'exec sleep 600'
  stub_worker 'echo "SUMMARY: made it"'
  launch_team "arch coding impl logs git"
  [ "$(tabs)" = "$ALL" ] || { tabs; false; }
  close_pane coding
  run ark_in_repo status
  [[ "$output" == *"Engineer "*"closed"*"Implementer "*"idle"*"arkestra restore"* ]] || { echo "$output"; false; }
  local active; active=$(T display -p -t "=$SESSION_UNDER_TEST:" '#{window_index}')
  run ark_in_repo dispatch --wait coding "task"
  [[ "$status" -eq 0 && "$output" == *"Engineer done"*"made it"* ]] || { echo "$output"; false; }
  [ "$(tabs)" = "$ALL" ] || { tabs; false; }
  [ "$(T display -p -t "=$SESSION_UNDER_TEST:" '#{window_index}')" = "$active" ]      # nobody is taken elsewhere
  run ark_in_repo status
  [[ "$output" != *closed* ]] || { echo "$output"; false; }
}

@test "restore opens again whatever was closed, each in its place" {
  stub_lead 'exec sleep 600'
  stub_worker 'sleep 600'
  launch_team "arch coding impl logs git"
  local impl; impl=$(pane_of impl)
  ark_in_repo dispatch coding "task"
  within 10 test -s "$REPO/.agent-out/.procs-coding"
  close_pane arch coding logs git; T kill-pane -t "$(lead_pane)"
  [ "$(tabs)" = Implementer ] || { tabs; false; }
  run ark_in_repo restore
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(tabs)" = "$ALL" ] || { tabs; echo "$output"; false; }
  [ "$(tab_names)" = "Orchestrator + Architect|Engineer + Implementer|Investigator + Git Operator|" ] || { tab_names; false; }
  [ "$(pane_of impl)" = "$impl" ]
  # the run that went with its pane has a result, and the pane is free
  run ark_in_repo wait coding
  [[ "$status" -ne 0 && "$output" == *"CLOSED"* ]] || { echo "$output"; false; }
  stub_worker 'echo "SUMMARY: again"'
  run ark_in_repo dispatch --wait coding "task"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ark_in_repo restore
  [[ "$status" -eq 0 && "$output" == *"nothing was closed"* ]] || { echo "$output"; false; }
  [ "$(tabs)" = "$ALL" ]
}

@test "with two workers the lead gets its half back" {
  stub_lead 'exec sleep 600'
  launch_team "coding impl"
  [ "$(tabs)" = "Orchestrator + Engineer + Implementer" ] || { tabs; false; }
  T kill-pane -t "$(lead_pane)"
  ark_in_repo restore
  [ "$(tabs)" = "Orchestrator + Engineer + Implementer" ] || { tabs; false; }
  [ "$(T display -p -t "$(lead_pane)" '#{pane_height}')" = "$(T display -p -t "$(lead_pane)" '#{window_height}')" ] \
    || [ "$(T display -p -t "$(lead_pane)" '#{pane_height}')" -ge $(( $(T display -p -t "$(lead_pane)" '#{window_height}') - 1 )) ]
  close_pane coding
  ark_in_repo restore
  [ "$(tabs)" = "Orchestrator + Engineer + Implementer" ] || { tabs; false; }
}

@test "the lead comes back with its conversation, and hears what it missed" {
  stub_lead 'exec sleep 600'
  stub_worker 'sleep 2; echo "SUMMARY: made it"'
  launch_team "impl"; within 10 starts 1
  had_conversation "$REPO" abc-1
  as_lead dispatch impl "task" >/dev/null 2>&1
  lead_hook "$REPO" Stop > "$FAKE_HOME/lost" 2>&1 &      # waits for the result, for a lead that is gone
  local hook=$! rc=0
  T kill-pane -t "$(lead_pane)"
  await_done impl; wait "$hook" || rc=$?
  [ "$rc" = 0 ] && [ ! -s "$FAKE_HOME/lost" ]
  run ark_in_repo status
  [[ "$output" == *"Orchestrator "*closed* ]] || { echo "$output"; false; }
  run ark_in_repo restore
  [[ "$status" -eq 0 && "$output" == *"back: the orchestrator"*"goes on with its conversation"* ]] || { echo "$output"; false; }
  within 10 starts 2
  [[ "$(lead_start)" == *"--resume abc-1 "*"the Implementer (finished)"*"come to you by themselves"* ]] || { lead_start; false; }
  # its first turn has come to an end
  run lead_hook "$REPO" Stop
  [[ "$status" -eq 2 && "$output" == *"Implementer done  made it"* ]] || { echo "$output"; false; }
}

@test "a lead that has quit starts again in its own pane" {
  stub_lead "[ \"\$(grep -c . '$FAKE_HOME/lead.log')\" = 1 ] || case \"\$*\" in *--resume*) echo 'No conversation found'; exit 1 ;; *) exec sleep 600 ;; esac"
  launch_team "impl"
  had_conversation "$REPO" abc-1
  within 10 test ! -e "$REPO/.agent-out/.lead-up"
  local pane; pane=$(lead_pane)
  within 5 eval 'T capture-pane -p -J -t "$pane" | grep -q "To go on where it stopped: bash restore"'
  run ark_in_repo status
  [[ "$output" == *"Orchestrator "*ended* ]] || { echo "$output"; false; }
  run ark_in_repo restore
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # its CLI did not find the conversation after all, so it began a new one
  within 10 starts 3
  sed -n 2p "$FAKE_HOME/lead.log" | grep -q -- '--resume abc-1'
  [[ "$(lead_start)" != *--resume* ]]
  [ "$(lead_pane)" = "$pane" ] && [ "$(tabs)" = "Orchestrator + Implementer" ] || { tabs; false; }
  run ark_in_repo restore
  [[ "$output" == *"nothing was closed"* ]] || { echo "$output"; false; }
}

@test "the whole team comes back when nothing is left of it" {
  stub_lead 'exec sleep 600'
  stub_worker 'echo "SUMMARY: made it"'
  launch_team "arch impl git"; within 10 starts 1
  had_conversation "$REPO" abc-1
  ark_in_repo dispatch --wait impl "the first task"
  stub_worker 'sleep 600'
  ark_in_repo dispatch git "the second task"
  within 10 test -s "$REPO/.agent-out/.procs-git"
  T kill-server; within 10 test ! -e "$REPO/.agent-out/.procs-git" || true
  run ark_in_repo status
  [[ "$output" == *"not running any more"*"arkestra restore"* ]] || { echo "$output"; false; }
  run ark_in_repo restore
  [[ "$status" -eq 0 && "$output" == *"the team is back"* ]] || { echo "$output"; false; }
  [ "$(tabs)" = "Orchestrator + Architect | Implementer + Git Operator" ] || { tabs; false; }
  within 10 starts 2
  [[ "$(lead_start)" == *"--resume abc-1 "*"the Git Operator (finished)"* ]] || { lead_start; false; }
  run ark_in_repo log
  [[ "$output" == *"the first task"*"made it"*"the second task"*"CLOSED"* ]] || { echo "$output"; false; }
  stub_worker 'echo "SUMMARY: once more"'
  run ark_in_repo dispatch --wait impl "the third task"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "roles join and leave a team that is at work" {
  stub_lead 'exec sleep 600'
  stub_worker 'sleep 600'
  stub_cli pi 'case "$1" in --list-models) printf "provider model\nopenai small\n" ;; *) echo "SUMMARY: hello" ;; esac'
  mkdir -p "$HOME/.config/arkestra"; printf 'impl pi openai/small\nlogs pi openai/small\ncoding pi gone\n' > "$HOME/.config/arkestra/agents.conf"
  launch_team "arch git"
  lead_hook "$REPO" SessionStart
  ark_in_repo dispatch git "task"
  local git; git=$(pane_of git)
  run ark_in_repo add coding
  [[ "$status" -ne 0 && "$output" == *"nothing added"* ]] || { echo "$output"; false; }
  run ark_in_repo add impl Investigator
  [[ "$status" -eq 0 && "$output" == *"the Implementer is on the team: pi · openai/small"* ]] || { echo "$output"; false; }
  # (the two workers of a small team share the lead's tab, and stay there)
  [ "$(tabs)" = "Orchestrator + Architect + Implementer + Git Operator | Investigator" ] \
    || [ "$(tabs)" = "Orchestrator + Architect + Implementer + Investigator + Git Operator" ] || { tabs; false; }
  [ "$(pane_of git)" = "$git" ]
  [ "$(cut -d ' ' -f 1 "$REPO/.agent-out/PANES.md" | tr '\n' ' ')" = "arch impl logs git " ]
  grep -q '  - impl: the Implementer (pi · openai/small)' "$REPO/.agent-out/ORCHESTRATOR.md"

  # the lead hears of it with the user's next message, once, and can use it, wake-up included
  run lead_hook "$REPO" UserPromptSubmit
  [[ "$output" == *"News from arkestra"*"added the Implementer (impl, pi · openai/small)"*"added the Investigator"* ]] || { echo "$output"; false; }
  run lead_hook "$REPO" UserPromptSubmit
  [ -z "$output" ]
  export ARKESTRA_VIEW=raw
  as_lead dispatch logs "task" >/dev/null 2>&1
  run lead_hook "$REPO" Stop logs
  [[ "$status" -eq 2 && "$output" == *"Investigator done  hello"* ]] || { echo "$output"; false; }

  run ark_in_repo remove git
  [[ "$status" -ne 0 && "$output" == *"the Git Operator is still working"* ]] || { echo "$output"; false; }
  T send-keys -t "$(pane_of impl)" 'sleep 500' Enter
  within 5 eval 'ps -o args= -t "$(T display -p -t "$(pane_of impl)" "#{pane_tty}")" | grep -q "^sleep 500"'
  run ark_in_repo remove impl
  [[ "$status" -ne 0 && "$output" == *"something is running in the Implementer pane"* ]] || { echo "$output"; false; }
  run ark_in_repo remove logs arch
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(tabs)" = "Orchestrator + Implementer + Git Operator" ] || { tabs; false; }
  run ark_in_repo dispatch logs "task"
  [[ "$status" -ne 0 && "$output" == *"not on this team"* ]] || { echo "$output"; false; }
  # a command that the lead runs brings the news as well
  run as_lead status
  [[ "$output" == *"removed the Architect"*"removed the Investigator"*"Implementer "* ]] || { echo "$output"; false; }
  refute grep -q 'logs: the' "$REPO/.agent-out/ORCHESTRATOR.md"
}

@test "restore finds its way with nothing but a pane of the user's own" {
  stub_lead 'exec sleep 600'
  launch_team "arch impl git"
  T new-window -d -t "=$SESSION_UNDER_TEST:" 'exec sleep 600'
  close_pane arch impl git; T kill-pane -t "$(lead_pane)"
  run ark_in_repo restore
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(tabs)" = " | Orchestrator + Architect | Implementer + Git Operator" ] || { tabs; false; }
}

@test "a role can be removed from its own pane" {
  stub_lead 'exec sleep 600'
  launch_team "coding impl"
  local pane; pane=$(pane_of impl)
  T send-keys -t "$pane" "bash '$ARKESTRA' remove impl" Enter
  within 15 eval '! T list-panes -a -F "#{pane_id}" | grep -qx "$pane"'
  [ "$(tabs)" = "Orchestrator + Engineer" ] || { tabs; false; }
  [ "$(cut -d ' ' -f 1 "$REPO/.agent-out/PANES.md")" = coding ]
  [ ! -L "$REPO/.agent-out/.dispatching" ]
}

@test "without room beside its neighbor a pane gets a tab of its own" {
  stub_lead 'exec sleep 600'
  stub_worker 'echo "SUMMARY: made it"'
  launch_team "arch coding impl git"
  close_pane coding
  T resize-window -t "$(T display -p -t "$(pane_of impl)" '#{window_id}')" -x 2 -y 2
  run ark_in_repo dispatch --wait coding "task"
  [[ "$status" -eq 0 && "$output" == *"made it"* ]] || { echo "$output"; false; }
  [ "$(tabs)" = "Orchestrator + Architect | Engineer | Implementer | Git Operator" ] || { tabs; false; }
}

# ---------------------------------------------------------------------------
# watchdog: hang detection and pane recovery
# ---------------------------------------------------------------------------
#
# A worker that blocks on a prompt no one can answer is arkestra's worst case:
# without the watchdog the orchestrator waits forever. These drive the whole
# recovery — detect, classify, write the sentinel, reclaim the pane — and then
# prove the role is usable again, which is the part that actually matters. A
# reclaimed pane that still holds a zombie would silently eat the next
# dispatch's keystrokes.
#
# ARKESTRA_STALL is turned down so the test does not wait out the 90s default.

@test "a worker blocked on a prompt is detected and reported as BLOCKED" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "Do you want to proceed? [y/N]"; sleep 600'
  launch_team "impl"

  ARKESTRA_STALL=6 ARKESTRA_TIMEOUT=60 ark_in_repo dispatch impl "hang" >/dev/null 2>&1
  await_done impl 40

  [ "$(sed -n 1p "$REPO/.agent-out/impl.done")" = "124" ]
  # classified as a prompt, not a generic wedge — this is what tells the lead a
  # human must approve something rather than to retry.
  [[ "$(sed -n 2p "$REPO/.agent-out/impl.done")" == BLOCKED:* ]]
}

@test "a hung worker's pane is reclaimed and serves the next dispatch" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "Do you want to proceed? [y/N]"; sleep 600'
  launch_team "impl"

  ARKESTRA_STALL=6 ARKESTRA_TIMEOUT=60 ark_in_repo dispatch impl "hang" >/dev/null 2>&1
  await_done impl 40

  # Right away, with no pause: the result must not be out before the pane is
  # ready, or the clean-up hits the task that the lead sends next.
  stub_worker 'echo "SUMMARY: recovered"; exit 0'
  ark_in_repo dispatch impl "second task" >/dev/null 2>&1
  await_done impl 30
  [ "$(sed -n 1p "$REPO/.agent-out/impl.done")" = "0" ]
  [ "$(sed -n 2p "$REPO/.agent-out/impl.done")" = "recovered" ]
}

# A worker whose command has a session of its own, as those of most CLIs do: no Ctrl-C
# and no closed pane reaches it. It writes down its process ID.
stub_detached() {
  stub_worker "perl -MPOSIX=setsid -e 'if (fork) { wait } else { setsid(); exec qw(sh -c), q(echo \$\$ > go; exec sleep 60) }'"
}
# began <role> — its command runs, and the watchdog has seen it
began() { within 10 test -s "$REPO/go" && within 15 grep -q "^$(cat "$REPO/go") " "$REPO/.agent-out/.procs-$1"; }
ended() { refute kill -0 "$(cat "$REPO/go")" 2>/dev/null && rm -f "$REPO/go"; }

@test "nothing of a run goes on after it was cut off" {
  # at the limit
  stub_detached
  launch_team "impl"
  ARKESTRA_TIMEOUT=2 ARKESTRA_HARD_STRICT=1 ark_in_repo dispatch impl "one" >/dev/null 2>&1
  await_done impl
  [ "$(done_line 1)" = 124 ]
  ended

  # Ctrl-C by the person in front of it; the pane serves the next task
  ark_in_repo dispatch impl "two" >/dev/null 2>&1
  began impl
  command tmux -L "$TMUX_SOCK" send-keys -t "$(pane_of impl)" C-c
  await_done impl
  [ "$(done_line 1)" = 130 ] || { cat "$REPO/.agent-out/impl.done"; false; }
  ended
}

@test "closing the pane or stopping the team ends all of a run" {
  stub_detached
  launch_team "impl"
  ark_in_repo dispatch impl "one" >/dev/null 2>&1
  began impl
  command tmux -L "$TMUX_SOCK" kill-pane -t "$(pane_of impl)"
  await_done impl
  [[ "$(done_line 2)" == CLOSED* ]] || { cat "$REPO/.agent-out/impl.done"; false; }
  ended
  ark_in_repo stop --all --yes >/dev/null 2>&1

  launch_team "impl"
  ark_in_repo dispatch impl "two" >/dev/null 2>&1
  within 10 test -s "$REPO/go"
  ark_in_repo stop --all --yes --keep-out >/dev/null 2>&1
  ended
}

@test "a hung worker that ignores Ctrl-C does not keep the pane" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'trap "" INT; while :; do sleep 1; done'
  launch_team "impl"
  ARKESTRA_STALL=4 ark_in_repo dispatch impl "hang" >/dev/null 2>&1
  await_done impl 30
  [ "$(sed -n 1p "$REPO/.agent-out/impl.done")" = "124" ]
  stub_worker 'echo "SUMMARY: recovered"'
  ark_in_repo dispatch impl "second task" >/dev/null 2>&1
  await_done impl 15
  [ "$(sed -n 2p "$REPO/.agent-out/impl.done")" = "recovered" ]
}

# A watchdog outlives its run by up to a stall window. It used to know only a file
# name and a pane number, and both get used again. In these tests the second worker
# is silent long enough for the FIRST run's watchdog (4s) to go off.

@test "the watchdog of an earlier task leaves the next one alone" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "SUMMARY: quick"'
  launch_team "impl"
  ARKESTRA_STALL=4 ark_in_repo dispatch impl "one" >/dev/null 2>&1
  await_done impl 20
  stub_worker 'sleep 9; echo "SUMMARY: slow"'
  ark_in_repo dispatch impl "two" >/dev/null 2>&1
  run ark_in_repo wait impl
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"slow"* ]]
}

@test "the watchdog of a stopped team leaves the next team alone" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'sleep 600'
  launch_team "impl"
  ARKESTRA_STALL=4 ark_in_repo dispatch impl "one" >/dev/null 2>&1
  ark_in_repo stop --yes >/dev/null 2>&1
  stub_worker 'sleep 9; echo "SUMMARY: slow"'
  launch_team "impl"
  ark_in_repo dispatch impl "two" >/dev/null 2>&1
  run ark_in_repo wait impl
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "the watchdog of a stopped team leaves another repo's team alone" {
  # With --keep-out the old run's files stay, and once the server has gone the new
  # one hands out the same pane numbers again.
  stub_cli claude 'exec sleep 600'
  stub_worker 'sleep 600'
  launch_team "impl"
  ARKESTRA_STALL=4 ark_in_repo dispatch impl "one" >/dev/null 2>&1
  ark_in_repo stop --keep-out >/dev/null 2>&1
  local first="$REPO"
  make_repo
  stub_worker 'sleep 9; echo "SUMMARY: slow"'
  launch_team "impl"
  [ "$(cat "$REPO/.agent-out/PANES.md")" = "$(cat "$first/.agent-out/PANES.md")" ]
  ark_in_repo dispatch impl "two" >/dev/null 2>&1
  run ark_in_repo wait impl
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  rm -rf "${first:?}"
}

@test "closing a worker's pane ends its run at once" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'sleep 600'
  launch_team "impl"
  ark_in_repo dispatch impl "task" >/dev/null 2>&1       # default limits: 90s
  command tmux -L "$TMUX_SOCK" kill-pane -t "$(sed -n 's/^impl .*pane=\([^ ]*\).*/\1/p' "$REPO/.agent-out/PANES.md")"
  await_done impl 10
  run ark_in_repo wait impl
  [ "$status" -eq 1 ]
  [[ "$output" == *"CLOSED"* ]]
}

@test "stopping the team ends a wait" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'sleep 600'
  launch_team "impl"
  ark_in_repo dispatch impl "task" >/dev/null 2>&1
  ( let_go_of_bats; cd "$REPO" && exec bash "$ARKESTRA" wait impl ) > "$FAKE_HOME/wait.log" 2>&1 &
  local waiter=$!
  sleep 1
  ark_in_repo stop --yes >/dev/null 2>&1
  wait_over() { ! kill -0 "$waiter" 2>/dev/null; }
  within 10 wait_over || { kill "$waiter"; echo "still waiting"; return 1; }
  grep -qE 'team was stopped|CLOSED' "$FAKE_HOME/wait.log"
}

@test "a slow but working worker is not killed as hung" {
  # The regression that mattered on macOS: BSD `script` block-buffers its
  # typescript, so a worker printing a line a second leaves .out.raw at 0 bytes
  # and a file-only stall check kills it mid-task. Progress is read from the
  # pane, so steady visible output must survive well past the stall window.
  stub_cli claude 'exec sleep 600'
  stub_worker 'for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do echo "thinking $i"; sleep 1; done; echo "SUMMARY: finished"; exit 0'
  launch_team "impl"

  # 9s, since on a very busy machine a line can be late by some seconds
  ARKESTRA_STALL=9 ARKESTRA_TIMEOUT=120 ark_in_repo dispatch impl "slow work" >/dev/null 2>&1
  await_done impl 60

  # it ran to completion instead of being declared hung at 9s
  [ "$(sed -n 1p "$REPO/.agent-out/impl.done")" = "0" ] || { cat "$REPO/.agent-out/impl.done"; false; }
  [ "$(sed -n 2p "$REPO/.agent-out/impl.done")" = "finished" ]
}

# ---------------------------------------------------------------------------
# workers that report their steps (render.jq)
# ---------------------------------------------------------------------------

pane_shows() { command tmux -L "$TMUX_SOCK" capture-pane -p -t "$(sed -n 's/^impl .*pane=\([^ ]*\).*/\1/p' "$REPO/.agent-out/PANES.md")" | grep -q -- "$1"; }
done_line() { sed -n "$1p" "$REPO/.agent-out/impl.done"; }

@test "steps are shown in the pane and saved as plain text" {
  stub_cli claude 'exec sleep 600'
  stub_cli codex 'printf "%s\n" "$*" > args.txt; echo "$RUNS"; echo "$RAN"; echo "$SAYS"; echo "$ENDS"'
  WORKER_CLI=codex launch_team "impl"
  ark_in_repo dispatch impl "it's \"quoted\" \$HOME" >/dev/null 2>&1
  await_done impl
  [ "$(done_line 1)" = 0 ]
  [ "$(done_line 2)" = "tests pass" ]
  grep -qF "it's \"quoted\" \$HOME" "$REPO/args.txt"
  within 5 pane_shows "DONE"
  pane_shows "npm test .*ok"
  grep -q "npm test .*ok" "$REPO/.agent-out/impl.out"
  ! grep -q -e "$(printf '\033')" -e '"type"' "$REPO/.agent-out/impl.out"
}

@test "ARKESTRA_VIEW=raw, or no usable jq, shows the CLI's own output" {
  stub_cli claude 'exec sleep 600'
  stub_cli codex 'case "$*" in *--json*) echo "$SAYS" ;; *) echo "native output"; echo "SUMMARY: native" ;; esac'
  WORKER_CLI=codex launch_team "impl"
  ARKESTRA_VIEW=raw ark_in_repo dispatch impl "task" >/dev/null 2>&1
  await_done impl
  [ "$(done_line 2)" = native ]
  stub_cli jq 'exit 3'
  ark_in_repo dispatch impl "task" >/dev/null 2>&1
  await_done impl
  [ "$(done_line 2)" = native ]
}

@test "a quiet command is not a hang, a command without end is" {
  stub_cli claude 'exec sleep 600'
  stub_cli codex 'echo "$RUNS"; sleep 9; echo "$RAN"; echo "$SAYS"; echo "$ENDS"'
  WORKER_CLI=codex launch_team "impl"
  ARKESTRA_STALL=3 ARKESTRA_TIMEOUT=4 ark_in_repo dispatch impl "task" >/dev/null 2>&1
  await_done impl
  [ "$(done_line 1)" = 0 ] || { cat "$REPO/.agent-out/impl.done"; return 1; }

  stub_cli codex 'echo "$RUNS"; sleep 300'
  ARKESTRA_STALL=2 ARKESTRA_COMMAND=4 ark_in_repo dispatch impl "task" >/dev/null 2>&1
  await_done impl
  [ "$(done_line 1)" = 124 ]
  [[ "$(done_line 2)" == "STALL: no result for "*"npm test" ]]
  # what it did until then is there to read, and the pane serves the next task
  grep -q "npm test" "$REPO/.agent-out/impl.out"
  stub_cli codex 'echo "$SAYS"; echo "$ENDS"'
  ark_in_repo dispatch impl "task" >/dev/null 2>&1
  await_done impl
  [ "$(done_line 2)" = "tests pass" ]
}

@test "a clock beside a long step shows that the pane is not stuck" {
  stub_cli claude 'exec sleep 600'
  stub_cli codex 'echo "$RUNS"; sleep 14; echo "$RAN"; echo "$SAYS"; echo "$ENDS"'
  WORKER_CLI=codex launch_team "impl"
  ark_in_repo dispatch impl "task" >/dev/null 2>&1
  within 14 shows impl "npm test  *1[0-3]s"
  await_done impl
  shows impl "npm test  *ok 1[2-9]"                       # its result takes the place
  refute grep -q "$(printf '\033')" "$REPO/.agent-out/impl.out"
}

@test "a worker survives the view breaking off" {
  stub_cli claude 'exec sleep 600'
  # a jq that passes the check and the result, but dies while it shows the steps
  stub_cli jq 'case "$*" in *"mode view"*) read -r _; exit 5 ;; esac; exec '"$(command -v jq)"' "$@"'
  stub_cli codex 'echo "$RUNS"; sleep 1; for i in 1 2 3 4 5 6 7 8 9; do echo "$RAN"; done; echo "$SAYS"; echo "$ENDS"'
  WORKER_CLI=codex launch_team "impl"
  ark_in_repo dispatch impl "task" >/dev/null 2>&1
  await_done impl
  [ "$(done_line 1)" = 0 ]
  [ "$(done_line 2)" = "tests pass" ]
}

@test "a run that failed or never answered is not a success" {
  stub_cli claude 'exec sleep 600'
  stub_cli codex 'echo "$RUNS"; echo "$RAN"; echo "$ENDS"'
  stub_worker 'exit 0'
  WORKER_CLI=codex launch_team "impl"
  ark_in_repo dispatch impl "task" >/dev/null 2>&1
  await_done impl
  [ "$(done_line 1)" = 1 ]
  [[ "$(done_line 2)" == EMPTY:* ]]
  # the same for a CLI that shows its own output
  sed 's/harness=codex/harness=fakecli/' "$REPO/.agent-out/PANES.md" > "$REPO/p" && mv "$REPO/p" "$REPO/.agent-out/PANES.md"
  ark_in_repo dispatch impl "task" >/dev/null 2>&1
  await_done impl
  [ "$(done_line 1)" = 1 ]
  [[ "$(done_line 2)" == EMPTY:* ]]
}

# Claude at its limit: at once, or after it has begun (HALFWAY)
@test "of two tasks for one role at the same moment one is done, and the other is refused" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'sleep 2; echo x >> ran.txt; echo "SUMMARY: did it"'
  launch_team "impl"
  local a b; ark_in_repo dispatch impl "one" > "$HOME/a" 2>&1 & a=$!
  ark_in_repo dispatch impl "two" > "$HOME/b" 2>&1 & b=$!
  local ok=0; if wait "$a"; then ok=$((ok+1)); fi; if wait "$b"; then ok=$((ok+1)); fi
  [ "$ok" = 1 ] || { cat "$HOME/a" "$HOME/b"; false; }
  cat "$HOME/a" "$HOME/b" | grep -q "still working — nothing dispatched" || { cat "$HOME/a" "$HOME/b"; false; }
  run ark_in_repo wait impl
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(grep -c x "$REPO/ran.txt")" = 1 ]
  [ ! -L "$REPO/.agent-out/.dispatching" ]
  # one that was killed in the middle does not keep the others out
  ( exit 0 ) & wait "$!"; ln -s "$!" "$REPO/.agent-out/.dispatching"
  run ark_in_repo dispatch --wait impl "three"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "a pane that is scrolled back still gets its task" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "SUMMARY: did it"'
  launch_team "impl"
  tmux copy-mode -t "$(pane_of impl)"
  [ "$(tmux display -p -t "$(pane_of impl)" '#{pane_in_mode}')" = 1 ]
  run ark_in_repo dispatch --wait impl "task"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"did it"* ]] || { echo "$output"; false; }
}

@test "another model does not type into a pane that is in use, nor over a result" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "SUMMARY: did it"'
  launch_team "impl"
  within 10 shows impl idle
  tmux send-keys -t "$(pane_of impl)" "cat > typed.txt" Enter
  within 10 test -f "$REPO/typed.txt"
  ark_in_repo model impl codex m2
  sleep 0.5; [ ! -s "$REPO/typed.txt" ]
  tmux send-keys -t "$(pane_of impl)" C-c
  ark_in_repo model impl fakecli m1                        # free again: it shows who it is now
  within 10 shows impl "m1"
  ark_in_repo dispatch --wait impl "task"
  within 10 shows impl "did it"
  ark_in_repo model impl codex m2
  sleep 0.5; shows impl "did it"
}

@test "the look of the team's windows is not that of other sessions" {
  stub_cli claude 'exec sleep 600'; stub_worker 'exit 0'
  tmux new-session -d -s mine 'sleep 600'
  local was; was=$(tmux show -gwv window-status-format)
  launch_team "arch coding impl logs"
  [ "$(tmux show -gwv window-status-format)" = "$was" ]
  local w n=0
  for w in $(tmux list-windows -t "$SESSION_UNDER_TEST" -F '#{window_id}'); do
    n=$((n+1)); [ "$(tmux show -wv -t "$w" window-status-format)" = "#[fg=colour8] #W #[default]" ]
  done
  [ "$n" -gt 1 ]
}

at_limit() {
  stub_cli claude 'case "$*" in *--help*) exit 0 ;; *"-p "*) : ;; *) exec sleep 600 ;; esac
echo "claude $*" >> "$HOME/asked"
case "$*" in *HALFWAY*) echo half > "$PWD/half.txt"; echo "{\"type\":\"assistant\",\"parent_tool_use_id\":null,\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"Bash\",\"input\":{\"command\":\"git add half.txt\"}}]}}" ;; esac
echo "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"result\":\"You have hit your session limit\"}"; exit 1'
}

@test "when a service fails, the next CLI does the task, and the result says so" {
  at_limit
  stub_cli codex 'case "$*" in *--help*) exit 0 ;; esac; echo "codex $*" >> "$HOME/asked"; sleep 4; echo x > "$PWD/new.txt"; echo "$SAYS"; echo "$ENDS"'
  mkdir -p "$HOME/.config/arkestra"; printf 'effort impl high\nfallback impl codex - m 2\n' > "$HOME/.config/arkestra/agents.conf"
  WORKER_CLI=claude launch_team "impl git"
  ark_in_repo dispatch impl "HALFWAY do it" >/dev/null 2>&1
  title() { [ "$(tmux show -p -v -t "$(pane_of impl)" @arkestra_name)" = "$1" ]; }
  within 10 title "Implementer · Codex" || false            # while it works
  run ark_in_repo status
  [[ "$output" == *"Implementer"*"works"*"codex · m 2, for claude"* ]] || { echo "$output"; false; }
  run ark_in_repo wait impl
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"tests pass"*"switched: to codex · m 2, as claude failed: You have hit your session limit"*"changed: 2 files"*"half.txt"*"new.txt"* ]] || { echo "$output"; false; }
  grep -q "claude.*--effort high.*HALFWAY" "$HOME/asked"
  grep -q "codex.*high.*-m m 2 Another agent had this task before you" "$HOME/asked" || { cat "$HOME/asked"; false; }
  # both are in the output, and the log knows who did it
  grep -q "claude cannot go on. codex takes over" "$REPO/.agent-out/impl.out"
  run ark_in_repo log 1
  [[ "$output" == *"Implementer · codex · m 2 ·"* ]] || { echo "$output"; false; }
  grep -q "^impl .*harness=claude  model=m1" "$REPO/.agent-out/PANES.md"        # the role is still Claude's

  # the next task does not try Claude again, and has nothing to go on from
  : > "$HOME/asked"
  run ark_in_repo dispatch --wait impl "another"
  [[ "$output" == *"switched: to codex · m 2, as claude failed 1 min ago: You have"* ]] || { echo "$output"; false; }
  refute grep -q -e claude -e "Another agent" "$HOME/asked"
}

@test "who takes over has all the time for itself" {
  stub_cli claude 'case "$*" in *--help*) exit 0 ;; *"-p "*) : ;; *) exec sleep 600 ;; esac
sleep 7; echo "error: connection timed out" >&2; exit 1'
  stub_cli codex 'case "$*" in *--help*) exit 0 ;; esac; sleep 7; echo "$SAYS"; echo "$ENDS"'
  mkdir -p "$HOME/.config/arkestra"; echo 'fallback impl codex - m2' > "$HOME/.config/arkestra/agents.conf"
  WORKER_CLI=claude launch_team "impl"
  ARKESTRA_STALL=12 ark_in_repo dispatch impl "task"
  run ark_in_repo wait impl
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"switched: to codex"* ]] || { echo "$output"; false; }
}

@test "a CLI that is not installed is passed over, and what the first left running is ended" {
  # only what this test puts there, as a developer may have pi
  [ -x /usr/bin/jq ] || ln -s "$(command -v jq)" "$BIN_DIR/jq"
  PATH="$BIN_DIR:/usr/bin:/bin:/usr/sbin:/sbin"
  ! command -v pi >/dev/null 2>&1 || skip "pi is a part of this system"
  stub_cli claude 'case "$*" in *--help*) exit 0 ;; *"-p "*) : ;; *) exec sleep 600 ;; esac
( trap "" HUP; while :; do echo x >> late.txt; sleep 0.2; done ) >/dev/null 2>&1 </dev/null & echo "$!" > late.pid
sleep 5; echo "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"result\":\"You have hit your session limit\"}"; exit 1'
  stub_cli codex 'case "$*" in *--help*) exit 0 ;; esac; wc -l < late.txt > seen; sleep 1; wc -l < late.txt >> seen; echo "$SAYS"; echo "$ENDS"'
  mkdir -p "$HOME/.config/arkestra"; printf 'fallback impl pi - x/y\nfallback impl codex - m2\n' > "$HOME/.config/arkestra/agents.conf"
  WORKER_CLI=claude launch_team "impl"
  run ark_in_repo dispatch --wait impl "task"
  [ "$status" -eq 0 ] || { kill "$(cat "$REPO/late.pid")"; echo "$output"; false; }
  [[ "$output" == *"to pi · x/y, as claude failed"*"to codex · m2, as pi failed: pi is not installed"* ]] || { echo "$output"; false; }
  [ "$(sort -u "$REPO/seen" | wc -l)" -eq 1 ] || { kill "$(cat "$REPO/late.pid")"; cat "$REPO/seen"; false; }
  refute kill -0 "$(cat "$REPO/late.pid")" 2>/dev/null
}

@test "the Git Operator hands over only what it has not begun, a failed task nobody" {
  at_limit
  stub_cli codex 'case "$*" in *--help*) exit 0 ;; esac; echo "codex $*" >> "$HOME/asked"; case "$*" in *GIVEUP*) echo "$SAYS" | sed "s/SUMMARY: tests pass/SUMMARY: NOT DONE: no api key/" ;; *) echo "$SAYS" ;; esac; echo "$ENDS"'
  mkdir -p "$HOME/.config/arkestra"; printf 'fallback git codex - m2\nfallback impl claude - m3\n' > "$HOME/.config/arkestra/agents.conf"
  WORKER_CLI=claude launch_team "impl git"
  run ark_in_repo dispatch --wait git "HALFWAY"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"session limit"*"switched: to nobody, as claude had already begun"* ]] || { echo "$output"; false; }
  refute grep -q codex "$HOME/asked"
  rm "$REPO/.agent-out/.down"
  run ark_in_repo dispatch --wait git "commit it"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  refute grep -q "Another agent" "$HOME/asked"
  # a worker that gives up has had its chance
  ark_in_repo model impl codex m2 >/dev/null 2>&1; : > "$HOME/asked"
  run ark_in_repo dispatch --wait impl "GIVEUP"
  [ "$status" -eq 1 ]
  [[ "$output" == *"NOT DONE"* && "$output" != *switched* ]] || { echo "$output"; false; }
  refute grep -q claude "$HOME/asked"
}

# ---------------------------------------------------------------------------
# the map (experimental); map.bats has the rest
# ---------------------------------------------------------------------------

@test "the map follows a real team, and the next team starts without it" {
  stub_cli claude 'exec sleep 600'
  stub_cli codex 'case "$*" in *slow*) echo "$RUNS"; exec sleep 60 ;; esac; mkdir -p src; echo "$*" > src/a.js; echo "$SAYS"; echo "$ENDS"'
  WORKER_CLI=codex launch_team "arch impl"
  run ark_in_repo map
  [[ "$output" == *"map --plan"* ]] || { echo "$output"; false; }
  run ark_in_repo map --plan < <(printf '%s\n' 'goal: g' 'one: first part | src/*' 'two: second part | | one')
  [[ "$status" = 0 && "$output" == *"one two"* ]] || { echo "$output"; false; }

  # a task without its part is done all the same, but the lead is told
  run ark_in_repo dispatch arch "look around" --wait
  [[ "$status" = 0 && "$output" == *'no line "PART <id>"'*"(one two)"*"Architect done"* ]] || { echo "$output"; false; }
  run ark_in_repo dispatch impl $'GOAL make it\nPART one' --check "test -s src/a.js" --wait
  [[ "$status" = 0 && "$output" != *"PART"* ]] || { echo "$output"; false; }
  run ark_in_repo map
  [[ "$output" == *"1 of 2 parts done"*"src/a.js"*"test -s src/a.js ok"* ]] || { echo "$output"; false; }

  ark_in_repo dispatch impl $'GOAL slow\nPART two' >/dev/null 2>&1
  within 10 grep -q "npm test" "$REPO/.agent-out/impl.events.jsonl"
  run ark_in_repo map
  [[ "$output" == *"second part"*"works "*"Implementer: run npm test"* ]] || { echo "$output"; false; }

  ark_in_repo stop --all --yes --keep-out >/dev/null 2>&1
  launch_team "impl"
  run ark_in_repo map
  [[ "$output" == *"map --plan"* && "$output" != *"first part"* ]] || { echo "$output"; false; }
}

@test "the map in a pane keeps up, takes a new size, and q leaves the pane as it was" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'mkdir -p src; echo x > src/a.js; echo "SUMMARY: made it"'
  launch_team "impl"
  screen() { tmux capture-pane -p -t =watch: | grep -q -- "$1"; }
  gone() { ! screen "$1"; }
  tmux new-session -d -s watch -x 120 -y 30 -c "$REPO" "echo before; bash '$ARKESTRA' map; echo \"left with \$?\"; stty -a | tr ' ;' '\n\n' | grep -x echo; exec sleep 60"
  within 10 screen "map --plan"
  ark_in_repo map --plan < <(printf '%s\n' 'goal: the goal' 'one: first part | src/*' 'two: second part | | one') >/dev/null
  within 10 screen "0 of 2 parts done"
  within 10 screen "▶"
  ark_in_repo dispatch impl $'GOAL make it\nPART one' --check true --wait >/dev/null 2>&1
  within 10 screen "1 of 2 parts done"
  tmux resize-window -t =watch: -x 50 -y 30
  within 10 screen "▼"
  tmux send-keys -t =watch: x; sleep 0.3; gone "left with"
  tmux send-keys -t =watch: q
  within 5 screen "left with 0"
  screen before; within 5 screen '^echo$'
  gone "first part"
}

# ---------------------------------------------------------------------------
# the whole thing, as a person runs it
# ---------------------------------------------------------------------------

@test "from the command line to a finished task to stop" {
  # Nothing is bypassed here: arguments, prompts, pre-flight, a real harness's
  # command line, the result, and the cleanup.
  stub_cli claude 'exec sleep 600'
  stub_cli opencode 'case "$1" in
  models) echo good/model ;;
  run) case "$*" in *--help*) echo "  --standalone"; exit ;; esac
    printf "%s\n" "$@" > oc.args
    echo "{\"type\":\"text\",\"part\":{\"type\":\"text\",\"text\":\"SUMMARY: did it\"}}"
    echo "{\"type\":\"step_finish\",\"part\":{\"reason\":\"stop\",\"tokens\":{}}}" ;;
esac'
  ln -s "$ARKESTRA" "$BIN_DIR/ark"        # installed, it is a link too
  # answers: Enter = this checkout, y = launch
  run bash -c "printf '\ny\n' | ( cd '$REPO' && '$BIN_DIR/ark' --coding good/model --name api --orch claude )"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local s; s="$(basename "$REPO" | tr '.:' '__')-api"
  command tmux -L "$TMUX_SOCK" has-session -t "=$s"
  # the lead has its instructions, knows who is on the team, and what to type
  grep -q '^You orchestrate a team' "$REPO/.agent-out/ORCHESTRATOR.md"
  grep -q '^    ark dispatch <role>' "$REPO/.agent-out/ORCHESTRATOR.md"
  grep -q 'coding: the Engineer (opencode · good/model)' "$REPO/.agent-out/ORCHESTRATOR.md"
  run grep -c '{{' "$REPO/.agent-out/ORCHESTRATOR.md"
  [ "$output" = 0 ]

  ark_in_repo dispatch coding "do the thing" >/dev/null 2>&1
  run ark_in_repo wait coding
  [ "$status" -eq 0 ]
  [[ "$output" == *"did it"* ]]
  grep -qx -- '--dangerously-skip-permissions' "$REPO/oc.args"
  grep -qx -- '--standalone' "$REPO/oc.args"
  grep -qx 'good/model' "$REPO/oc.args"

  # the same name again is refused while it runs
  run bash -c "printf '\ny\n' | ( cd '$REPO' && '$BIN_DIR/ark' --coding good/model --name api --orch claude )"
  [ "$status" -ne 0 ]
  [[ "$output" == *"already running"* ]]

  run ark_in_repo stop --current
  [ "$status" -eq 0 ]
  run command tmux -L "$TMUX_SOCK" has-session -t "=$s"
  [ "$status" -ne 0 ]
  [ ! -d "$REPO/.agent-out" ]
}

@test "stop --current leaves the team of another repo alone" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'exit 0'
  launch_team "impl"
  local first="$REPO"
  make_repo; SESSION_UNDER_TEST="$SESSION_UNDER_TEST-b"; launch_team "impl"
  run ark_in_repo stop --current --keep-out
  [ "$status" -eq 0 ] || { echo "rc=$status $output"; return 1; }
  run command tmux -L "$TMUX_SOCK" list-sessions -F '#{session_name}'
  [ "$output" = "${SESSION_UNDER_TEST%-b}" ]
  # --keep-out: the results stay for inspection
  [ -f "$REPO/.agent-out/PANES.md" ]
  rm -rf "${first:?}"
}

@test "stop, run by the lead, ends its own team and nothing else" {
  # Two teams in worktrees of one repo, and a session of the user's. The lead's first
  # attempt is the one it should not make.
  local a="$REPO/.worktrees/agents-a" b="$REPO/.worktrees/agents-b"
  git -C "$REPO" worktree add -q -b agents/a "$a" master
  git -C "$REPO" worktree add -q -b agents/b "$b" master
  stub_cli claude "while [ ! -f '$FAKE_HOME/go' ] || [ \"\$PWD\" != '$a' ]; do sleep 0.2; done
bash '$ARKESTRA' stop --yes > '$FAKE_HOME/stop.log' 2>&1
bash '$ARKESTRA' stop --current >> '$FAKE_HOME/stop.log' 2>&1; sleep 600"
  stub_worker 'exit 0'
  launch_team "impl" "$b"; local other="$SESSION_UNDER_TEST"
  SESSION_UNDER_TEST="$SESSION_UNDER_TEST-a"; launch_team "impl" "$a"
  command tmux -L "$TMUX_SOCK" new-session -d -s mine 'sleep 600'
  touch "$FAKE_HOME/go"
  gone() { ! live "$SESSION_UNDER_TEST"; }
  within 20 gone || { cat "$FAKE_HOME/stop.log"; false; }
  grep -q 'you lead a team' "$FAKE_HOME/stop.log"
  [ ! -d "$a" ]
  refute git -C "$REPO" rev-parse -q --verify agents/a
  live "$other"; live mine
  [ -f "$b/.agent-out/PANES.md" ]
  # and --all, by a person, means all teams
  run ark_in_repo stop --all
  refute live "$other"
  live mine
  [ ! -d "$b" ]
}

# answer <number> <command...> — run an arkestra command as in a terminal, with that answer
answer() {
  local a="$1"; shift
  ( let_go_of_bats; cd "$REPO" && env PATH="$PATH" HOME="$HOME" bash -c "source '$ARKESTRA'; HAS_GUM=0; can_ask() { true; }; $* < <(printf '$a')" )
}

@test "stop asks before it ends a team, so the team can go on" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo made > made.txt; git add made.txt; git commit -qm "feat: make it"; echo "SUMMARY: made it"'
  run bash -c "cd '$REPO' && source '$ARKESTRA' && new_tree '$REPO' login 2>/dev/null"
  local ws="$REPO/.worktrees/login"
  launch_team "git" "$ws"
  # everything from the main checkout
  run ark_in_repo dispatch --wait git "commit it"
  [[ "$status" -eq 0 && "$output" == *"the team in .worktrees/login"*"made it"* ]] || { echo "$output"; false; }

  run answer '4\n' cmd_stop
  [[ "$output" == *"1 commit on agents/login"*"feat: make it"*"cancel, the team goes on"*"nothing has changed"* ]] || { echo "$output"; false; }
  live "$SESSION_UNDER_TEST"
  run answer '1\n' cmd_stop
  [[ "$output" == *"stopped"*"merged 1 commit of agents/login into master"*"removed .worktrees/login"* ]] || { echo "$output"; false; }
  refute live "$SESSION_UNDER_TEST"
  [ -f "$REPO/made.txt" ]; [ ! -e "$ws" ]
}

@test "stop does not end the only team if it is that of another project" {
  # whoever types it in the wrong folder would lose a team at work somewhere else
  stub_cli claude 'exec sleep 600'
  stub_worker 'exit 0'
  launch_team "impl"
  local first="$REPO" args
  make_repo
  for args in "stop" "stop --yes"; do      # nobody can answer
    # shellcheck disable=SC2086
    run ark_in_repo $args
    [[ "$status" -ne 0 && "$output" == *"$SESSION_UNDER_TEST, works in"*"${first##*/}"*"nothing stopped"* ]] || { echo "$args: $output"; false; }
  done
  for args in '\n' '1\n' 'what\n'; do
    run answer "$args" cmd_stop --yes
    [[ "$status" -eq 0 && "$output" == *"Stop that one?"*"nothing has changed"* ]] || { echo "$args: $output"; false; }
  done
  # nor from a folder without a repository
  run bash -c "cd '$FAKE_HOME' && bash '$ARKESTRA' stop </dev/null"
  [[ "$status" -ne 0 && "$output" == *"nothing stopped"* ]] || { echo "$output"; false; }
  live "$SESSION_UNDER_TEST"; [ -f "$first/.agent-out/PANES.md" ]
  run answer '2\n' cmd_stop
  [[ "$status" -eq 0 && "$output" == *"stopped"* ]] || { echo "$output"; false; }
  refute live "$SESSION_UNDER_TEST"
  rm -rf "${first:?}"
}

@test "stop asks nothing in another worktree of the same project" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'exit 0'
  launch_team "impl"
  git -C "$REPO" worktree add -q -b mine "$FAKE_HOME/mine" master
  run bash -c "cd '$FAKE_HOME/mine' && bash '$ARKESTRA' stop </dev/null"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  refute live "$SESSION_UNDER_TEST"
}

@test "a team that was kept at the end goes on after restore, from the main checkout" {
  stub_lead 'exec sleep 600'
  stub_worker 'echo wip > wip.txt; echo "SUMMARY: half of it"'
  run bash -c "cd '$REPO' && source '$ARKESTRA' && new_tree '$REPO' login 2>/dev/null"
  local ws="$REPO/.worktrees/login"
  launch_team "impl" "$ws"
  run ark_in_repo dispatch --wait impl "task"
  run ark_in_repo stop
  [[ "$output" == *"1 file not committed: wip.txt"*"kept .worktrees/login"* ]] || { echo "$output"; false; }
  refute live "$SESSION_UNDER_TEST"
  run ark_in_repo restore
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  live "$SESSION_UNDER_TEST"
  # with all that it did before
  run ark_in_repo log
  [[ "$output" == *"Implementer"*"half of it"* ]] || { echo "$output"; false; }
  grep -q "on the branch agents/login" "$ws/.agent-out/ORCHESTRATOR.md"
}

@test "a second team is told that the checkout is taken" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'exit 0'
  launch_team "impl"
  run bash -c "source '$ARKESTRA'; team_in '$REPO'"
  [ "$output" = "$SESSION_UNDER_TEST" ]
  command tmux -L "$TMUX_SOCK" kill-session -t "=$SESSION_UNDER_TEST"
  run bash -c "source '$ARKESTRA'; team_in '$REPO'"
  [ -z "$output" ]
}

@test "uninstall leaves running teams alone and says so" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'exit 0'
  SESSION_UNDER_TEST=arkestra-1; launch_team "impl"
  mkdir -p "$HOME/.grok"
  printf '[profiles.mine]\n\n# arkestra: keeps\n[profiles.arkestra]\n# arkestra: end\n' > "$HOME/.grok/sandbox.toml"
  run bash "$BATS_TEST_DIRNAME/../install.sh" --uninstall </dev/null
  [[ "$output" == *"still running in tmux"* ]] || { echo "$output"; false; }
  live arkestra-1
  # what it had added to Grok's settings goes, what was there stays
  [ "$(grep -c . "$HOME/.grok/sandbox.toml")" = 1 ]
  grep -q mine "$HOME/.grok/sandbox.toml"
}

# ---------------------------------------------------------------------------
# worktree workspace
# ---------------------------------------------------------------------------
#
# A team can run in a fresh worktree instead of the current checkout — the mode
# that keeps agent edits off your branch. It is also the one place where
# "workspace" and "repo root" are different directories: launch writes
# .agent-out into the WORKSPACE, while dispatch/wait resolve it from the current
# directory. Those agree only because the panes are opened with -c <workspace>,
# so the orchestrator's cwd is the worktree and `rev-parse --show-toplevel`
# returns the worktree, not the main checkout. If that ever drifts, dispatch
# silently looks for PANES.md in the wrong tree.

@test "a team in a worktree keeps its state in the worktree" {
  git -C "$REPO" worktree add -q -b agents/wt "$REPO/.worktrees/agents-wt" master
  local ws="$REPO/.worktrees/agents-wt"

  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "cwd=$PWD" > cwd.txt; echo "SUMMARY: ran in the worktree"; exit 0'

  run env PATH="$PATH" HOME="$HOME" bash -c "
    source '$ARKESTRA'
    SESSION='$SESSION_UNDER_TEST'; ORCH='claude'; HAS_GUM=0
    RESOLVED_impl=m1; RESOLVED_H_impl=fakecli
    launch impl '$REPO' '$ws' >/dev/null 2>&1
  "
  [ "$status" -eq 0 ]

  # state belongs to the workspace, not the main checkout
  [ -f "$ws/.agent-out/PANES.md" ]
  [ ! -f "$REPO/.agent-out/PANES.md" ]

  # the orchestrator dispatches from the workspace
  ( let_go_of_bats; cd "$ws" && env PATH="$PATH" HOME="$HOME" bash "$ARKESTRA" dispatch impl "task" >/dev/null 2>&1 )
  within 30 test -f "$ws/.agent-out/impl.done"

  [ "$(sed -n 1p "$ws/.agent-out/impl.done")" = "0" ]
  # and the worker really ran inside the worktree, not the main checkout
  grep -q "agents-wt" "$ws/cwd.txt"
  [ ! -f "$REPO/cwd.txt" ]
}
