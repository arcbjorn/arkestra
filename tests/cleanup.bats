#!/usr/bin/env bats
#
# CLEANUP SAFETY
#
# `arkestra stop` prunes a team's throwaway worktrees and agents/* branches with
# `worktree remove --force` and `branch -D` — the flags that override git's
# refusals. Before the plan/execute split this ran blind, and it could destroy
# agent output for good: uncommitted files in a worktree are UNRECOVERABLE (they
# never reach the object store, so there is no reflog and no `fsck --lost-found`
# entry), and a committed agents/* branch is left dangling until gc.
#
# These tests build REAL git repos in a temp dir, so they exercise the actual
# git behavior rather than a stub of it. They are the regression net for the two
# loss cases plus the scoping rule that keeps a user's own worktrees safe.

load helpers

setup() {
  arkestra_setup
  REPO="$(mktemp -d)"
  git -C "$REPO" init -q .
  git -C "$REPO" config user.email t@example.com
  git -C "$REPO" config user.name tester
  echo base > "$REPO/f.txt"
  git -C "$REPO" add -A
  git -C "$REPO" commit -q -m "chore: init"
}

teardown() {
  # Remove worktree admin data first so rm -rf cannot leave git confused.
  git -C "$REPO" worktree prune 2>/dev/null || true
  rm -rf "$REPO"
  arkestra_teardown
}

# add_worktree <name> [branch] — a worktree at .worktrees/<name> on agents/<n>
add_worktree() {
  local name="$1" br="${2:-agents/$1}"
  git -C "$REPO" worktree add -q -b "$br" "$REPO/.worktrees/$name" master
}

# ---------------------------------------------------------------------------
# planning: what would be deleted, and is any of it unsaved
# ---------------------------------------------------------------------------

@test "cleanup_plan lists a clean worktree and its merged branch" {
  add_worktree agents-a
  source_arkestra
  run cleanup_plan "$REPO" 1
  [ "$status" -eq 0 ]
  [[ "$output" == *"WORKTREE"*"agents-a"*"clean"* ]]
  [[ "$output" == *"BRANCH"*"agents/agents-a"*"merged"* ]]
}

@test "cleanup_plan marks a worktree with uncommitted files dirty" {
  add_worktree agents-b
  echo "unsaved work" > "$REPO/.worktrees/agents-b/wip.txt"
  source_arkestra
  run cleanup_plan "$REPO" 1
  [[ "$output" == *"agents-b"*"dirty:1"* ]]
}

@test "cleanup_plan counts untracked files as dirty" {
  # An agent that created new files but never committed is the exact case that
  # is unrecoverable, so untracked must count — `status --porcelain` includes it.
  add_worktree agents-c
  echo x > "$REPO/.worktrees/agents-c/new1.txt"
  echo y > "$REPO/.worktrees/agents-c/new2.txt"
  source_arkestra
  run cleanup_plan "$REPO" 1
  [[ "$output" == *"agents-c"*"dirty:2"* ]]
}

@test "cleanup_plan marks a branch with its own commits unmerged" {
  add_worktree agents-d
  echo result > "$REPO/.worktrees/agents-d/r.txt"
  git -C "$REPO/.worktrees/agents-d" add -A
  git -C "$REPO/.worktrees/agents-d" commit -q -m "feat: agent work"
  source_arkestra
  run cleanup_plan "$REPO" 1
  [[ "$output" == *"BRANCH"*"agents/agents-d"*"unmerged"* ]]
}

@test "cleanup_plan calls a branch merged when its work is on another branch" {
  # Reachability is tested against EVERY non-agents branch, not a hardcoded
  # master: a team is branched off whatever was checked out at launch.
  add_worktree agents-e
  echo result > "$REPO/.worktrees/agents-e/r.txt"
  git -C "$REPO/.worktrees/agents-e" add -A
  git -C "$REPO/.worktrees/agents-e" commit -q -m "feat: agent work"
  # a non-agents branch that contains the agent's commit
  git -C "$REPO" branch keepit agents/agents-e
  source_arkestra
  run cleanup_plan "$REPO" 1
  [[ "$output" == *"agents/agents-e"*"merged"* ]]
}

@test "cleanup_plan reports .agent-out only when not kept" {
  mkdir -p "$REPO/.agent-out"
  touch "$REPO/.agent-out/PANES.md"
  source_arkestra
  run cleanup_plan "$REPO" 0
  [[ "$output" == *"OUTDIR"*".agent-out"* ]]
  run cleanup_plan "$REPO" 1
  [[ "$output" != *"OUTDIR"* ]]
}

@test "plan_at_risk fires on unsaved work and not on scratch" {
  source_arkestra
  run plan_at_risk "$(printf 'WORKTREE\t/w\tclean\nBRANCH\tagents/x\tmerged\n')"
  [ "$status" -ne 0 ]
  # .agent-out is arkestra's own scratch, rebuilt each launch — never a risk.
  run plan_at_risk "$(printf 'OUTDIR\t/r/.agent-out\tpresent\n')"
  [ "$status" -ne 0 ]
  run plan_at_risk "$(printf 'WORKTREE\t/w\tdirty:3\n')"
  [ "$status" -eq 0 ]
  run plan_at_risk "$(printf 'BRANCH\tagents/x\tunmerged\n')"
  [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# the two loss cases: stopping must NOT destroy work unattended
# ---------------------------------------------------------------------------

@test "uncommitted agent work survives a non-interactive stop" {
  add_worktree agents-f
  echo "2 hours of refactoring" > "$REPO/.worktrees/agents-f/wip.txt"
  source_arkestra
  # No tty: confirm_destructive answers NO, so nothing is deleted. This is the
  # case that was previously unrecoverable.
  run cleanup_arkestra_repo "$REPO" 1 0
  [ -f "$REPO/.worktrees/agents-f/wip.txt" ]
  [ "$(cat "$REPO/.worktrees/agents-f/wip.txt")" = "2 hours of refactoring" ]
}

@test "unmerged agent commits survive a non-interactive stop" {
  add_worktree agents-g
  echo result > "$REPO/.worktrees/agents-g/r.txt"
  git -C "$REPO/.worktrees/agents-g" add -A
  git -C "$REPO/.worktrees/agents-g" commit -q -m "feat: agent work"
  source_arkestra
  run cleanup_arkestra_repo "$REPO" 1 0
  run git -C "$REPO" rev-parse --verify agents/agents-g
  [ "$status" -eq 0 ]
}

@test "explicit --yes deletes the at-risk work" {
  add_worktree agents-h
  echo wip > "$REPO/.worktrees/agents-h/wip.txt"
  source_arkestra
  run cleanup_arkestra_repo "$REPO" 1 1
  [ ! -d "$REPO/.worktrees/agents-h" ]
  run git -C "$REPO" rev-parse --verify agents/agents-h
  [ "$status" -ne 0 ]
}

@test "a clean team is pruned with no confirmation" {
  # The common case must stay frictionless: nothing is at risk, so stopping
  # cleans up even with no tty to answer a prompt.
  add_worktree agents-i
  source_arkestra
  run cleanup_arkestra_repo "$REPO" 1 0
  [ ! -d "$REPO/.worktrees/agents-i" ]
  run git -C "$REPO" rev-parse --verify agents/agents-i
  [ "$status" -ne 0 ]
}

# ---------------------------------------------------------------------------
# scoping: only arkestra's own throwaway state is ever touched
# ---------------------------------------------------------------------------

@test "a user's own worktree and branch are never touched" {
  git -C "$REPO" worktree add -q -b my-feature "$REPO/.worktrees/my-feature" master
  echo "my own work" > "$REPO/.worktrees/my-feature/mine.txt"
  add_worktree agents-j
  source_arkestra
  run cleanup_arkestra_repo "$REPO" 1 1
  # arkestra's is gone; the user's is intact, and .worktrees survives because
  # rmdir refuses a non-empty directory.
  [ ! -d "$REPO/.worktrees/agents-j" ]
  [ -f "$REPO/.worktrees/my-feature/mine.txt" ]
  run git -C "$REPO" rev-parse --verify my-feature
  [ "$status" -eq 0 ]
}

@test "cleanup_plan is silent for a repo with no agent state" {
  source_arkestra
  run cleanup_plan "$REPO" 1
  [ -z "$output" ]
}

@test "cleanup_plan tolerates a missing or empty repo path" {
  source_arkestra
  run cleanup_plan "" 0
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run cleanup_plan "/nonexistent/path/xyz" 0
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# ---------------------------------------------------------------------------
# execute does exactly what it was handed
# ---------------------------------------------------------------------------

@test "cleanup_execute acts only on the plan it is given" {
  # Two worktrees exist, but the plan names one — the other must be left alone.
  # This is why execute takes the plan rather than re-deriving it: what the user
  # approved is exactly what runs.
  add_worktree agents-k
  add_worktree agents-l
  source_arkestra
  cleanup_execute "$REPO" "$(printf 'WORKTREE\t%s\tclean\n' "$REPO/.worktrees/agents-k")"
  [ ! -d "$REPO/.worktrees/agents-k" ]
  [ -d "$REPO/.worktrees/agents-l" ]
}
