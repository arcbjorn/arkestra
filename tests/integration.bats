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

load helpers

setup() {
  command -v tmux >/dev/null 2>&1 || skip "tmux not installed"
  arkestra_setup

  REPO="$(mktemp -d)"
  git -C "$REPO" init -q .
  git -C "$REPO" config user.email t@example.com
  git -C "$REPO" config user.name tester
  echo base > "$REPO/f.txt"
  git -C "$REPO" add -A
  git -C "$REPO" commit -q -m "chore: init"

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
  ( cd "$REPO" && env PATH="$PATH" HOME="$HOME" bash "$ARKESTRA" "$@" )
}

# stub_worker <body> — the agent CLI a dispatched worker runs.
stub_worker() { stub_cli fakecli "$1"; }

# launch_team <roles> — drive launch() directly with resolved roles, skipping
# the interactive pickers (workspace, orchestrator, pre-flight confirm) that a
# human answers. Everything after that point is the real code path.
launch_team() {
  local roles="$1" assigns="" r
  for r in $roles; do
    assigns="$assigns RESOLVED_$r=m1; RESOLVED_H_$r=fakecli;"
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
  local role="$1" limit="${2:-30}" i=0
  while [ "$i" -lt "$limit" ]; do
    [ -f "$REPO/.agent-out/$role.done" ] && return 0
    sleep 1; i=$((i+1))
  done
  return 1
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

  # give the reclaim (C-c, then respawn if needed) time to land
  sleep 4
  local pane
  pane=$(sed -n 's/^impl .*pane=\([^ ]*\).*/\1/p' "$REPO/.agent-out/PANES.md")
  # back to an idle shell, not still inside the worker
  local cur
  cur=$(command tmux -L "$TMUX_SOCK" display -p -t "$pane" '#{pane_current_command}')
  case "$cur" in bash|zsh|sh|-bash|-zsh) : ;; *) echo "pane still running: $cur"; return 1 ;; esac

  # and the role really is usable again
  stub_worker 'echo "SUMMARY: recovered"; exit 0'
  ark_in_repo dispatch impl "second task" >/dev/null 2>&1
  await_done impl 30
  [ "$(sed -n 1p "$REPO/.agent-out/impl.done")" = "0" ]
  [ "$(sed -n 2p "$REPO/.agent-out/impl.done")" = "recovered" ]
}

@test "a slow but working worker is not killed as hung" {
  # The regression that mattered on macOS: BSD `script` block-buffers its
  # typescript, so a worker printing a line a second leaves .out.raw at 0 bytes
  # and a file-only stall check kills it mid-task. Progress is read from the
  # pane, so steady visible output must survive well past the stall window.
  stub_cli claude 'exec sleep 600'
  stub_worker 'for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo "thinking $i"; sleep 1; done; echo "SUMMARY: finished"; exit 0'
  launch_team "impl"

  ARKESTRA_STALL=5 ARKESTRA_TIMEOUT=120 ark_in_repo dispatch impl "slow work" >/dev/null 2>&1
  await_done impl 45

  # it ran to completion instead of being declared hung at 5s
  [ "$(sed -n 1p "$REPO/.agent-out/impl.done")" = "0" ]
  [ "$(sed -n 2p "$REPO/.agent-out/impl.done")" = "finished" ]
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
  ( cd "$ws" && env PATH="$PATH" HOME="$HOME" bash "$ARKESTRA" dispatch impl "task" >/dev/null 2>&1 )
  local i=0
  while [ "$i" -lt 30 ] && [ ! -f "$ws/.agent-out/impl.done" ]; do sleep 1; i=$((i+1)); done

  [ "$(sed -n 1p "$ws/.agent-out/impl.done")" = "0" ]
  # and the worker really ran inside the worktree, not the main checkout
  grep -q "agents-wt" "$ws/cwd.txt"
  [ ! -f "$REPO/cwd.txt" ]
}
