#!/usr/bin/env bats
#
# WHERE A TEAM WORKS: the checkout, another branch, or a worktree of its own
#
# From the question at launch to what becomes of the worktree at the end, in real git
# repositories. What `stop` must never delete is in cleanup.bats. tmux and Rex are stubbed.
#
# shards: 4

load helpers

setup() {
  arkestra_setup
  make_repo
  ln -s "$(command -v git)" "$BIN_DIR/git"
  PATH="$BIN_DIR:/usr/bin:/bin"
  stub_cli tmux 'exit 1'            # no server
  stub_cli claude 'exit 0'
}
teardown() { rm -rf "${REPO:?}" "$REPO-other"; arkestra_teardown; }

ark() { ( cd "${1:?}" && shift && bash "$ARKESTRA" "$@" ); }
# with <bash code> — run it in the repo with arkestra's functions loaded; can_ask: as in a terminal
with() { ( cd "$REPO" && bash -c "source '$ARKESTRA'; can_ask() { true; }; $1" ); }
# choose <answer> [<name of the team>] [<folder>] — answer the question where to work, and do it.
# Says what arkestra said, and in the last line where the team is and to which checkout that belongs.
choose() {
  local at="${3:-$REPO}"
  with "cd '$at'; where=\$(printf '%s\n' '$1' | pick_workspace '$at') || exit; make_workspace \"\$where\" '$at' '${2:-1}'; echo; echo \"\$WORK \$WORK_ROOT\"" 2>&1
}
last() { printf '%s\n' "$output" | tail -n 1; }
says() { [[ "$output" == *"$1"* ]] || { echo "status $status: $output"; false; }; }
hides() { [[ "$output" != *"$1"* ]] || { echo "status $status: $output"; false; }; }
g() { git -C "$REPO" "$@"; }
# commit <folder> <file> [<text>] — a commit that adds it
commit() { echo "${3:-$2}" > "$1/$2"; git -C "$1" add "$2"; git -C "$1" commit -q -m "feat: add $2"; }
# tree <name> [<from>] — a worktree as arkestra makes one. Sets T.
tree() { with "new_tree '${2:-$REPO}' '$1'" >/dev/null 2>&1; T="$REPO/.worktrees/$1"; [ -d "$T" ]; }
# finish <answer> [<yes>] [<1 if the team runs>] — stop's part: ask what should become of T, and do it
finish() {
  with "end() { finish_ask '$REPO' '$T' 1 0 '${2:-0}' '${3:-1}'; echo \"decision: \$DECISION\"; [ \$DECISION = cancel ] || finish_do '$REPO' '$T' \"\$PLAN\" \$DECISION '${2:-0}'; }
    end < <(printf '$1\n')" 2>&1
}
branch_there() { g rev-parse -q --verify "refs/heads/$1" >/dev/null; }

# ---------------------------------------------------------------------------
# the question at launch
# ---------------------------------------------------------------------------

@test "Enter keeps the team in the current checkout" {
  run choose ''
  [ "$(last)" = "$REPO $REPO" ] || { echo "$output"; false; }
  [ ! -e "$REPO/.worktrees" ]
}

@test "picking a branch checks it out; what belongs to a team is not offered" {
  g branch feature; tree busy; g branch agents/kept
  run choose ''
  says "○ feature"
  says "○ agents/kept"                    # its team is finished and has left it to the user
  hides "○ agents/busy"
  run choose 3                            # agents/kept, feature
  [ "$(last)" = "$REPO $REPO" ] || { echo "$output"; false; }
  [ "$(g symbolic-ref --short HEAD)" = feature ]
  # a name can be typed as well, and one that does not exist starts nothing
  run choose master
  [ "$(g symbolic-ref --short HEAD)" = master ]
  run choose nope
  [ "$status" -ne 0 ]; says "no branch 'nope'"
}

@test "hundreds of branches do not make the question slow" {
  local i; i=$(g rev-parse HEAD)
  seq 400 | sed "s|.*|create refs/heads/b/& $i|" | g update-ref --stdin
  SECONDS=0
  run choose b/77
  [ "$SECONDS" -le 5 ] || { echo "$SECONDS s"; false; }
  says "○ b/400"
  [ "$(g symbolic-ref --short HEAD)" = b/77 ]
}

@test "a branch that is open in another worktree is worked on there" {
  git -C "$REPO" worktree add -q -b other "$REPO-other"
  run choose ''
  says "○ other  (open in "
  run choose 2
  [ "$(last)" = "$REPO-other $REPO-other" ] || { echo "$output"; false; }
  [ "$(g symbolic-ref --short HEAD)" = master ]
  # not where a team is at work
  run with "team_in() { [ \"\$1\" = '$REPO' ] || echo api; }; printf '\n' | pick_workspace '$REPO'"
  hides "○ other"
  # and if that folder was deleted by hand, the branch is free
  rm -rf "$REPO-other"
  run choose 2
  [ "$(last)" = "$REPO $REPO" ] || { echo "$output"; false; }
  [ "$(g symbolic-ref --short HEAD)" = other ]
}

@test "a new worktree has the name of the team, and leaves the checkout alone" {
  run choose 2 login
  [ "$(last)" = "$REPO/.worktrees/login $REPO" ] || { echo "$output"; false; }
  [ -f "$REPO/.worktrees/login/f.txt" ]
  [ "$(git -C "$REPO/.worktrees/login" symbolic-ref --short HEAD)" = agents/login ]
  [ "$(g symbolic-ref --short HEAD)" = master ]
  [ -z "$(g status --porcelain)" ]
  # a name that is taken gets a number; a number alone gets a word; the rest is made safe
  run choose 2 login; [ "$(last)" = "$REPO/.worktrees/login-2 $REPO" ] || { echo "$output"; false; }
  run choose 2 7; [ "$(last)" = "$REPO/.worktrees/team-7 $REPO" ] || { echo "$output"; false; }
  run choose 2 '..Fix it: a/b..lock.lock'; [ "$(last)" = "$REPO/.worktrees/Fix-it-a-b $REPO" ] || { echo "$output"; false; }
  run choose 2 'логин'; [ "$(last)" = "$REPO/.worktrees/team $REPO" ] || { echo "$output"; false; }
  # one that git still lists, although its folder was deleted by hand, is no obstacle
  rm -rf "$REPO/.worktrees/team-7"; g branch -D agents/team-7 >/dev/null 2>&1 || g update-ref -d refs/heads/agents/team-7
  run choose 2 7; [ "$(last)" = "$REPO/.worktrees/team-7 $REPO" ] || { echo "$output"; false; }
}

@test "a detached HEAD can be worked on in a new worktree" {
  g checkout -q --detach
  run choose 3 x
  [ "$(git -C "$REPO/.worktrees/x" rev-parse HEAD)" = "$(g rev-parse HEAD)" ]
  # nobody can say later where it should be merged
  run ark "$REPO/.worktrees/x" merge
  [ "$status" -ne 0 ]
}

@test "what a new worktree would not have is said before it is chosen" {
  echo more >> "$REPO/f.txt"; echo new > "$REPO/new.txt"
  run choose ''
  says "+ new worktree off master  (without what is not committed here: 2 files)"
  run choose 2 x
  says "not in there: 2 files not committed in "
  [ ! -e "$REPO/.worktrees/x/new.txt" ]
  [ -f "$REPO/new.txt" ]
}

@test "a checkout with a team at work in it is not offered to a second one" {
  local busy="team_in() { [ \"\$1\" != '$REPO' ] || echo api; }"
  # the only choice left is a tree of its own ...
  run with "$busy; printf '1\n' | pick_workspace '$REPO' 2>/dev/null"
  [ "$output" = new ]
  # ... and Enter, which is "this checkout" otherwise, starts nothing
  run with "$busy; printf '\n' | pick_workspace '$REPO'"
  [ "$status" -ne 0 ]
  says "works in this checkout"; says "nothing launched"
}

@test "a second team started from the first one's worktree does not get one inside it" {
  tree first
  run with "cd '$T'; team_in() { [ \"\$1\" != '$T' ] || echo first; }; where=\$(printf '1\n' | pick_workspace '$T'); make_workspace \"\$where\" '$T' second; echo \"\$WORK \$WORK_ROOT\""
  [ "$(last)" = "$REPO/.worktrees/second $REPO" ] || { echo "$output"; false; }
  # it goes on from where the first one is, and both have the name of the project
  [ "$(with "tree_field '$REPO/.worktrees/second' base")" = agents/first ]
  [ "$(with "cd '$T'; set_prefix; echo \$SESSION_PREFIX")" = "$(basename "$REPO" | tr . _)" ]
}

@test "in a submodule the worktree is made in the submodule" {
  local outer="$REPO-other"
  git init -q -b main "$outer"
  git -C "$outer" -c protocol.file.allow=always submodule --quiet add "$REPO" sub
  run choose 2 x "$outer/sub"
  [ "$(last)" = "$outer/sub/.worktrees/x $outer/sub" ] || { echo "$output"; false; }
}

@test "a launch that is called off leaves nothing behind" {
  # the question before the launch is answered with no; the second time, tmux cannot open a pane
  stub_cli pi 'printf "provider model\nopenai small\n"'
  run bash -c "cd '$REPO' && printf '2\nn\n' | bash '$ARKESTRA' impl --name x --orch claude --mux tmux --impl openai/small"
  says "cancelled"
  [ ! -e "$REPO/.worktrees" ]
  refute branch_there agents/x
  run bash -c "cd '$REPO' && printf 'y\n' | bash '$ARKESTRA' impl --worktree --name x --orch claude --mux tmux --impl openai/small"
  says "worktree .worktrees/x on the branch agents/x"
  [ "$status" -ne 0 ]
  [ ! -e "$REPO/.worktrees" ]
  refute branch_there agents/x
}

@test "the scratch folders are ignored once, below what was there" {
  local f="$REPO/.git/info/exclude"
  printf 'node_modules' > "$f"                      # no newline at the end
  with "ignore_scratch '$REPO'; ignore_scratch '$REPO'"
  grep -qx 'node_modules' "$f"
  [ "$(grep -cx '.agent-out/' "$f")" -eq 1 ]
  # the project's own files stay as they are, and a new worktree starts out clean
  [ ! -e "$REPO/.gitignore" ]
  tree w
  mkdir "$T/.agent-out"; touch "$T/.agent-out/x"
  [ -z "$(git -C "$T" status --porcelain)" ]
  [ -z "$(g status --porcelain)" ]
}

# ---------------------------------------------------------------------------
# files that git ignores
# ---------------------------------------------------------------------------

@test "a new worktree gets the ignored files that .worktreeinclude names, and no others" {
  printf '.env*\ndata/\n*.key\nsecret\n' > "$REPO/.gitignore"
  printf '# as in .gitignore\n.env*\n!.env.old\ndata/\nf.txt\nnotes\n-T.key\n' > "$REPO/.worktreeinclude"
  g add .gitignore .worktreeinclude; g commit -q -m "chore: ignore"
  mkdir -p "$REPO/data/deep" "$REPO/app"
  echo A=1 > "$REPO/.env"; echo old > "$REPO/.env.old"; echo B=2 > "$REPO/app/.env.local"
  echo x > "$REPO/data/deep/a file"; echo "it's" > "$REPO/data/-odd"$'\n'"name"; echo k > "$REPO/my.key"; echo n > "$REPO/notes"; echo dash > "$REPO/-T.key"
  chmod 600 "$REPO/.env"
  tree x
  [ "$(cat "$T/.env")" = A=1 ]
  [ "$(cat "$T/app/.env.local")" = B=2 ]
  [ "$(cat "$T/-T.key")" = dash ]
  [ "$(cat "$T/data/deep/a file")" = x ]
  [ -f "$T/data/-odd"$'\n'"name" ]
  [ "$(find "$T/.env" -perm 600)" = "$T/.env" ]
  # taken out again, not named, or not ignored by git
  [ ! -e "$T/.env.old" ]; [ ! -e "$T/my.key" ]; [ ! -e "$T/notes" ]
  # what is only a copy does not keep the worktree alive; what was changed does
  run finish '' ; says "decision: remove"
  [ ! -e "$T" ]
  tree x; echo A=2 > "$T/.env"
  run finish 'cancel'; says "1 file that git ignores: .env"
}

@test "from another worktree of the user's, the main checkout has what is missing" {
  printf '.env\n.local\n' > "$REPO/.gitignore"; printf '.env\n.local\n' > "$REPO/.worktreeinclude"
  g add .; g commit -q -m "chore: ignore"
  g worktree add -q -b other "$REPO-other"
  echo main > "$REPO/.env"; echo main > "$REPO/.local"; echo other > "$REPO-other/.env"
  tree x "$REPO-other"
  [ "$(cat "$T/.env")" = other ]
  [ "$(cat "$T/.local")" = main ]
}

@test "an .env that stays behind is mentioned" {
  echo .env > "$REPO/.gitignore"; g add .; g commit -q -m "chore: ignore"
  run choose 2 a; hides ".worktreeinclude"
  echo A=1 > "$REPO/.env"
  run choose 2 b; says "git ignores .env, so it is not in there"
}

# ---------------------------------------------------------------------------
# the commands find the team from the main checkout
# ---------------------------------------------------------------------------

panes() { mkdir -p "$1/.agent-out"; echo "impl pane=%1 harness=claude model=sonnet" > "$1/.agent-out/PANES.md"; }

@test "status, log and the like find the team in its worktree" {
  tree login
  run ark "$REPO" status
  says "no team is running here"
  panes "$T"
  run ark "$REPO" status
  says "the team in .worktrees/login:"; says "Implementer"
  # also from another worktree, but a team in the folder itself comes first
  g worktree add -q -b other "$REPO-other"
  run ark "$REPO-other" status; says "the team in .worktrees/login:"
  panes "$REPO"
  run ark "$REPO" status; hides ".worktrees/login"; says "Implementer"
}

@test "with several teams it is asked which, or said where they are" {
  tree a; panes "$T"; tree b; panes "$T"
  run ark "$REPO" status
  [ "$status" -ne 0 ]; says ".worktrees/a, .worktrees/b"
  run with "go_to_team status < <(printf '2\n'); pwd"
  [ "$(last)" = "$REPO/.worktrees/b" ] || { echo "$output"; false; }
  # one that runs comes before what others have left, except for restore, which is for those too
  run with "team_in() { case \"\$1\" in */a) echo a ;; esac; }; go_to_team status; pwd"
  [ "$(last)" = "$REPO/.worktrees/a" ] || { echo "$output"; false; }
  run with "team_in() { case \"\$1\" in */a) echo a ;; esac; }; go_to_team restore < <(printf '2\n'); pwd"
  says ".worktrees/b  (not running)"
  [ "$(last)" = "$REPO/.worktrees/b" ] || { echo "$output"; false; }
}

@test "a lead never ends up with another team" {
  tree login; panes "$T"
  run with "ARKESTRA_ORCH=claude; go_to_team status; pwd"
  [ "$output" = "$REPO" ]
}

# ---------------------------------------------------------------------------
# what the lead is told
# ---------------------------------------------------------------------------

@test "the lead's instructions say on which branch it is and where that came from" {
  tree login
  run with "where_it_works '$T'"
  says "$T, on the branch agents/login"; says "made from master"; says "merge\", but only if the user asks"
  run with "where_it_works '$REPO'"
  says "on the branch master"; says "nothing to merge"
}

# ---------------------------------------------------------------------------
# merging
# ---------------------------------------------------------------------------

@test "merge brings the commits to the branch it was made from, and the team goes on" {
  tree login; panes "$T"
  run ark "$REPO" merge
  says "nothing to merge"
  commit "$T" a; commit "$T" b; echo wip > "$T/wip"
  run ark "$REPO" merge
  [ "$status" -eq 0 ]
  says "merged 2 commits of agents/login into master"; says "1 file not committed"
  [ -f "$REPO/b" ]; [ ! -e "$REPO/wip" ]
  grep -q "The user has merged what is committed on agents/login into master" "$T/.agent-out/.news"
  [ "$(git -C "$T" symbolic-ref --short HEAD)" = agents/login ]
  # with commits on both sides there is one more, in the form that a hook may ask for
  commit "$T" c; commit "$REPO" d
  run ark "$T" merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(g log -1 --format=%s)" = "chore(merge): agents/login into master" ]
  [ -f "$REPO/c" ]
}

@test "a merge that git cannot do alone leaves everything as it was" {
  tree login; panes "$T"
  commit "$T" f.txt theirs; commit "$REPO" f.txt mine; echo wip > "$REPO/wip"
  local before; before=$(g rev-parse HEAD)
  run ark "$REPO" merge
  [ "$status" -ne 0 ]
  says "changed the same places"; says "f.txt"; says "git merge agents/login"
  [ "$(g rev-parse HEAD)" = "$before" ]
  [ "$(cat "$REPO/f.txt")" = mine ]; [ -f "$REPO/wip" ]
  refute g rev-parse -q --verify MERGE_HEAD
  # the same if a file that is not committed is in the way
  g reset -q --hard HEAD~1; echo unsaved > "$REPO/f.txt"
  run ark "$REPO" merge
  [ "$status" -ne 0 ]; says "git did not merge"
  [ "$(cat "$REPO/f.txt")" = unsaved ]
}

@test "a branch that is open nowhere can be merged into as well" {
  tree login; panes "$T"; commit "$T" a
  g checkout -q -b elsewhere
  commit "$REPO" e
  run ark "$REPO" merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  g cat-file -e master:a
  [ "$(g symbolic-ref --short HEAD)" = elsewhere ]; [ ! -e "$REPO/a" ]
  [ "$(ls -A "$REPO/.worktrees")" = login ]
}

@test "nothing is merged under another team, or before a writer has finished" {
  tree login; commit "$T" a
  run with "team_in() { echo api; }; merge_tree '$T'"
  [ "$status" -ne 0 ]; says "team api is at work"
  [ ! -e "$REPO/a" ]
  panes "$T"; : > "$T/.agent-out/.current-impl"
  run with "cd '$T'; ARKESTRA_ORCH=claude; cmd_merge"
  [ "$status" -ne 0 ]; says "still working"
  [ ! -e "$REPO/a" ]
  # and in the user's own checkout there is nothing to merge
  panes "$REPO"
  run ark "$REPO" merge
  [ "$status" -ne 0 ]; says "nothing to merge"
}

# ---------------------------------------------------------------------------
# what becomes of it at the end
# ---------------------------------------------------------------------------

@test "at the end the commits are shown, and can be merged" {
  tree login; commit "$T" a; commit "$T" b
  run finish 1
  says "2 commits on agents/login"; says "feat: add a"
  says "decision: merge"; says "merged 2 commits"; says "removed .worktrees/login"
  [ -f "$REPO/b" ]; [ ! -e "$T" ]
  refute branch_there agents/login
}

@test "or the branch stays, and only the worktree goes" {
  tree login; commit "$T" a
  run finish 2
  says "decision: branch"; says "its work is on the branch agents/login"
  [ ! -e "$T" ]; [ ! -e "$REPO/a" ]
  branch_there agents/login
  # from then on it is a branch like any other
  run choose ''; says "○ agents/login"
}

@test "or all of it stays, or goes, or the team goes on" {
  tree login; commit "$T" a
  run finish 3; says "decision: keep"; says "kept .worktrees/login"; [ -d "$T" ]
  run finish 5; says "decision: cancel"; [ -d "$T" ]
  run finish ''; says "decision: cancel"; [ -d "$T" ]
  run finish '4\nn'; says "decision: cancel"; [ -d "$T" ]
  run finish '4\ny'; says "decision: remove"
  [ ! -e "$T" ]; refute branch_there agents/login
}

@test "what is not committed cannot be merged, so the rest stays" {
  tree login; commit "$T" a; echo wip > "$T/wip"
  run finish 1
  says "merge agents/login into master  (the rest stays in the worktree)"
  hides "keep the branch"
  [ -f "$REPO/a" ]; [ -f "$T/wip" ]
  says "kept .worktrees/login"
}

@test "a merge that fails keeps the worktree" {
  tree login; commit "$T" f.txt theirs; commit "$REPO" f.txt mine
  run finish 1
  says "decision: merge"; says "kept .worktrees/login"
  [ -d "$T" ]; branch_there agents/login
}

@test "a branch that somebody made in there is the one that has the work" {
  tree login; git -C "$T" checkout -q -b feature/login; commit "$T" a
  run finish ''
  says "decision: remove"; says "its work is on the branch feature/login"
  [ ! -e "$T" ]; branch_there feature/login; refute branch_there agents/login
}

@test "what was merged in another way needs no question" {
  local way
  for way in rebase squash remote; do
    tree login; commit "$T" "$way-a"; commit "$T" "$way-b"
    case "$way" in
      rebase) commit "$REPO" "$way-c"; g cherry-pick agents/login~1 agents/login >/dev/null 2>&1 ;;
      squash) g merge -q --squash agents/login >/dev/null 2>&1; g commit -q -m "feat: all of it (#1)"; commit "$REPO" "$way-c" ;;
      remote) g init -q --bare "$REPO-other"; g remote add origin "$REPO-other"; g push -q origin agents/login 2>/dev/null ;;
    esac
    run finish ''
    says "decision: remove"; hides "saved nowhere else"
    [ ! -e "$T" ] || { echo "$way: $output"; false; }
    refute branch_there agents/login
  done
}

@test "a part of it, or an empty commit, does not count as merged" {
  tree login; commit "$T" a; commit "$T" b
  g cherry-pick agents/login~1 >/dev/null 2>&1
  run finish ''; says "decision: cancel"
  tree empty; git -C "$T" commit -q --allow-empty -m "chore: a note"
  run finish ''; says "decision: cancel"
  # changes that only a merge commit has are not in the list that git compares
  tree evil; commit "$T" x; git -C "$T" checkout -q -b side HEAD~1; commit "$T" y
  git -C "$T" checkout -q agents/evil; git -C "$T" merge -q --no-commit side >/dev/null 2>&1 || true
  echo by-hand > "$T/z"; git -C "$T" add z; git -C "$T" commit -q -m "chore: merge"
  g branch -D side >/dev/null 2>&1 || true
  g cherry-pick "$(git -C "$T" log --format=%H --no-merges master..agents/evil -- x)" "$(git -C "$T" log --format=%H --no-merges master..agents/evil -- y)" >/dev/null 2>&1
  run finish ''; says "decision: cancel"
}

@test "what a worker writes while the team ends is noticed" {
  tree login
  run with "finish_ask '$REPO' '$T' 1 0 0 1; echo late > '$T/late.txt'; finish_do '$REPO' '$T' \"\$PLAN\" \$DECISION 0"
  says "something was still written"
  [ -f "$T/late.txt" ]
}

# ---------------------------------------------------------------------------
# stop, and what teams have left
# ---------------------------------------------------------------------------

@test "stop also finishes what a team that is gone has left" {
  tree login; commit "$T" a
  # nobody can answer here: it only says so
  run ark "$REPO" stop
  says "no running teams"; says ".worktrees/login"; [ -d "$T" ]
  run ark "$REPO" stop --all
  says ".worktrees/login"; [ -d "$T" ]
  run with "cmd_stop < <(printf '1\n')"
  says "merged 1 commit"
  [ -f "$REPO/a" ]; [ ! -e "$T" ]
}

@test "with nothing unsaved in it, it is still asked" {
  tree login
  run with "cmd_stop < <(printf '\n')"
  says "All in it is saved elsewhere"; says "nothing has changed"; [ -d "$T" ]
  run with "cmd_stop < <(printf '1\n')"
  [ ! -e "$T" ]
}

@test "stop --current in such a folder means that one" {
  tree a; tree login; commit "$T" a
  run ark "$T" stop --current
  says "kept .worktrees/login"; [ -d "$T" ]
  run ark "$T" stop --current --yes
  [ ! -e "$T" ]; [ -d "$REPO/.worktrees/a" ]
}

@test "launching says what was left" {
  tree login
  run choose ''
  says "left by teams that no longer run: "; says ".worktrees/login"
}
