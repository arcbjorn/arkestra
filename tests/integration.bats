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
# shards: 11

load helpers

setup() {
  command -v tmux >/dev/null 2>&1 || need tmux
  arkestra_setup

  make_repo

  # A tmux server private to this test: its own socket name, so a developer's
  # own sessions are never listed, targeted, or killed by the suite.
  TMUX_SOCK="arkestra-test-$$-${BATS_TEST_NUMBER:-0}"
  export TMUX_SOCK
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

# launch_team <roles> — drive launch() directly with resolved roles, skipping
# the interactive pickers (workspace, orchestrator, pre-flight confirm) that a
# human answers. Everything after that point is the real code path.
launch_team() {
  local roles="$1" assigns="" r
  for r in $roles; do
    assigns="$assigns RESOLVED_$r=m1; RESOLVED_H_$r=${WORKER_CLI:-fakecli};"
  done
  run env PATH="$PATH" HOME="$HOME" bash -c "
    source '$ARKESTRA'
    SESSION='$SESSION_UNDER_TEST'; ORCH='claude'; HAS_GUM=0
    $assigns
    launch '$roles' '$REPO' '$REPO' >/dev/null 2>&1
  "
  [ "$status" -eq 0 ]
}

# await_done <role> [secs] — block until the sentinel lands, like `wait` does.
await_done() {
  within "${2:-30}" test -f "$REPO/.agent-out/$1.done"
}

# ---------------------------------------------------------------------------
# launch
# ---------------------------------------------------------------------------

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
  grep -q '.agent-out/' "$REPO/.gitignore"
  grep -q '.worktrees/' "$REPO/.gitignore"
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

@test "dispatch refuses a role that is not on the team" {
  stub_cli claude 'exec sleep 600'
  stub_worker 'exit 0'
  launch_team "impl"
  run ark_in_repo dispatch logs "task"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not found in PANES.md"* ]]
}

@test "dispatch to a killed pane fails without destroying the last result" {
  # The pane-liveness guard: PANES.md outlives the pane it names, and the old
  # sentinels must survive a dispatch that cannot run.
  stub_cli claude 'exec sleep 600'
  stub_worker 'echo "SUMMARY: first run"; exit 0'
  launch_team "impl"
  ark_in_repo dispatch impl "first" >/dev/null 2>&1
  await_done impl

  local pane
  pane=$(sed -n 's/^impl .*pane=\([^ ]*\).*/\1/p' "$REPO/.agent-out/PANES.md")
  command tmux -L "$TMUX_SOCK" kill-pane -t "$pane"

  run ark_in_repo dispatch impl "second"
  [ "$status" -ne 0 ]
  [[ "$output" == *"is gone"* ]]
  # the previous result is still there to read
  [ -f "$REPO/.agent-out/impl.done" ]
  [ "$(sed -n 2p "$REPO/.agent-out/impl.done")" = "first run" ]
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
  stub_worker 'for i in 1 2 3 4 5 6 7 8 9 10; do echo "thinking $i"; sleep 1; done; echo "SUMMARY: finished"; exit 0'
  launch_team "impl"

  ARKESTRA_STALL=5 ARKESTRA_TIMEOUT=120 ark_in_repo dispatch impl "slow work" >/dev/null 2>&1
  await_done impl 45

  # it ran to completion instead of being declared hung at 5s
  [ "$(sed -n 1p "$REPO/.agent-out/impl.done")" = "0" ]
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

# ---------------------------------------------------------------------------
# the whole thing, as a person runs it
# ---------------------------------------------------------------------------

@test "from the command line to a finished task to stop" {
  # Nothing is bypassed here: arguments, prompts, pre-flight, a real harness's
  # command line, the result, and the cleanup.
  stub_cli claude 'exec sleep 600'
  stub_cli opencode 'case "$1" in
  models) echo good/model ;;
  run) printf "%s\n" "$@" > oc.args; echo "SUMMARY: did it" ;;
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
  grep -q 'coding (opencode · good/model)' "$REPO/.agent-out/ORCHESTRATOR.md"
  run grep -c '{{' "$REPO/.agent-out/ORCHESTRATOR.md"
  [ "$output" = 0 ]

  ark_in_repo dispatch coding "do the thing" >/dev/null 2>&1
  run ark_in_repo wait coding
  [ "$status" -eq 0 ]
  [[ "$output" == *"did it"* ]]
  grep -qx -- '--dangerously-skip-permissions' "$REPO/oc.args"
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
