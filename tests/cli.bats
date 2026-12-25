#!/usr/bin/env bats
#
# THE COMMAND LINE: arguments, prompts, pre-flight, and what each command says
#
# Everything a person goes through before a team exists, plus the parts of
# dispatch/wait/model/stop that need no live multiplexer. tmux and Rex are
# stubbed, prompts are answered on stdin (ARKESTRA_NO_GUM=1, set by the helpers).
#
# shards: 3

load helpers

setup() {
  arkestra_setup
  make_repo
  # Only stubs and system tools: which agent CLIs the developer has installed
  # must not change what the pickers offer.
  ln -s "$(command -v git)" "$BIN_DIR/git"
  PATH="$BIN_DIR:/usr/bin:/bin"
  stub_cli tmux 'exit 1'            # no server
  stub_cli claude 'exit 0'
  stub_cli opencode 'case "$1" in models) printf "good/model\nother/model\n" ;; esac'
  stub_cli pi 'case "$1" in --list-models) echo asked >> "$HOME/pi.log"; printf "provider model\nopenai small\nopenai large\n" ;; esac'
}
teardown() { rm -rf "${REPO:?}"; arkestra_teardown; }

ark() { ( cd "$REPO" && bash "$ARKESTRA" "$@" ); }
# with <bash code> — run it in the repo with arkestra's functions loaded.
with() { ( cd "$REPO" && bash -c "source '$ARKESTRA'; $1" ); }
# team <line>... — pretend a team is running, with these PANES.md lines.
team() { mkdir -p "$REPO/.agent-out"; printf '%s\n' "$@" > "$REPO/.agent-out/PANES.md"; }

# ---------------------------------------------------------------------------
# help and arguments
# ---------------------------------------------------------------------------

@test "help names the command it was called as" {
  ARKESTRA_INVOKE=ark run ark --help
  [ "$status" -eq 0 ]
  [[ "$output" == *'ark dispatch <role> "<task>"'* ]]
  # every placeholder was filled in
  [[ "$output" != *"@"* ]]
}

@test "the links that install creates work like the script itself" {
  # They used to look for the lead's brief and the installer next to the link.
  # The code is copied: install.sh may offer to install packages, and links it.
  stub_cli tmux '[ "$1" = -V ] && echo "tmux 3"'
  local copy="$FAKE_HOME/src"; mkdir -p "$copy"
  cp "$ARKESTRA" "$(dirname "$ARKESTRA")"/install.sh "$(dirname "$ARKESTRA")"/ORCHESTRATOR*.md "$copy/"
  run bash "$copy/install.sh" </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -L "$HOME/.local/bin/ark" ]
  [[ "$output" != *'\033'* ]]              # colors, not their codes
  # a link to the link, and a relative one, as package managers make them
  ln -s ark "$HOME/.local/bin/ark2"
  run "$HOME/.local/bin/ark2" install </dev/null
  [ "$status" -eq 0 ]
  [[ "$output" == *"arkestra install"* ]]
  run bash -c "source '$HOME/.local/bin/ark2'; self_dir"
  [ "$(cd "$output" && pwd -P)" = "$(cd "$copy" && pwd -P)" ]
  run "$HOME/.local/bin/ark" --help
  [[ "$output" == *'ark dispatch <role> "<task>"'* ]]
  # uninstall takes them away again
  run bash -c "printf 'y\n' | '$HOME/.local/bin/ark' uninstall"
  [ ! -e "$HOME/.local/bin/ark" ] && [ ! -e "$HOME/.local/bin/arkestra" ]
  [ ! -d "$HOME/.config/arkestra" ]
  [ -f "$copy/arkestra.sh" ]
}

@test "version names the commit, but not that of a repository around a copy" {
  run bash "$ARKESTRA" version
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^arkestra\ ([0-9a-f]{7,}\ \(20[0-9-]+\)|of\ unknown\ version) ]] || { echo "$output"; false; }
  cp "$ARKESTRA" "$REPO/arkestra.sh"
  run bash "$REPO/arkestra.sh" --version
  [[ "$output" == "arkestra of unknown version: "* ]] || { echo "$output"; false; }
}

@test "a CLI in the place of a model is explained" {
  run bash -c "cd '$REPO' && bash '$ARKESTRA' --arch claude </dev/null"
  [ "$status" -eq 1 ]
  [[ "$output" == *"--arch takes a model of codex, and claude is another CLI"*"set arch claude <model>"* ]] || { echo "$output"; false; }
}

@test "an unknown argument is named, and nothing is asked" {
  run ark coding --frobnicate </dev/null
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown arg '--frobnicate'"* ]]
}

@test "an option without its value says which one" {
  local o
  for o in --name --orch --mux --coding; do
    run ark "$o" </dev/null
    [ "$status" -ne 0 ]
    [[ "$output" == *"$o needs a "* ]] || { echo "$o: $output"; return 1; }
  done
}

@test "a mistyped --orch is rejected before the first question" {
  run ark coding --orch gemini </dev/null
  [ "$status" -ne 0 ]
  [[ "$output" == *"--orch must be claude or codex (got 'gemini')"* ]]
  [[ "$output" != *"team name"* ]]
}

@test "launching outside a git repo is refused" {
  run bash -c "cd '$FAKE_HOME' && bash '$ARKESTRA' coding </dev/null"
  [ "$status" -ne 0 ]
  [[ "$output" == *"run inside a git repository"* ]]
}

@test "roles come out in a fixed order, once each" {
  run with 'order_roles git coding arch coding bogus'
  [ "$output" = "arch coding git" ]
}

@test "no command ever fails without a word" {
  # `set -e` ends the script at the first failing pipeline, silently. Whatever goes
  # wrong, the person (or the lead) has to be told something.
  try() {
    run ark "$@" </dev/null
    [ "$status" -eq 0 ] || [ -n "$output" ] || { echo "exit $status, no output: $*"; return 1; }
  }
  all() {
    try dispatch; try dispatch impl; try dispatch impl task; try dispatch nope task
    try wait; try wait impl; try wait nope
    try model; try model impl; try model impl m; try model nope m; try model impl pi
    try set; try set nope; try set impl
    try sessions; try sessions nope; try stop; try stop --current; try stop --all
    try map; try map nope; try map --plan; try map --shape
  }
  all                                                       # no team, no files
  team; all                                                 # an empty team file
  team 'impl    pane=%1  harness=pi  model=m'; all          # its tmux is gone
  team 'impl    pane=block:x  harness=pi  model=m'; all     # its Rex is gone
  stub_cli tmux 'case "$1" in list-sessions) echo other-1 ;; attach) echo "not a terminal" >&2; exit 1 ;; *) exit 1 ;; esac'
  all                                                       # a session, but not ours
}

# ---------------------------------------------------------------------------
# prompts
# ---------------------------------------------------------------------------

@test "a list accepts a number or a typed value" {
  run with 'printf "2\n" | ui_choose pick "$(printf "one\ntwo\nthree")" 2>/dev/null'
  [ "$output" = "two" ]
  run with 'printf "my/own-model\n" | ui_choose pick "$(printf "one\ntwo")" 2>/dev/null'
  [ "$output" = "my/own-model" ]
  # nothing there: nothing chosen, rather than some other row
  run with 'printf "9\n" | ui_choose pick "$(printf "one\ntwo")" 2>/dev/null'
  [ -z "$output" ]
}

@test "the lead is Claude unless Codex is picked" {
  run with 'printf "\n" | pick_orchestrator 2>/dev/null'
  [ "$output" = "claude" ]
  run with 'printf "2\n" | pick_orchestrator 2>/dev/null'
  [ "$output" = "codex" ]
  run with 'pick_orchestrator codex </dev/null'
  [ "$output" = "codex" ]
}

@test "a team gets the lowest free number of its repo" {
  stub_cli tmux 'case "$*" in "has-session -t =proj-1"|"has-session -t =proj-2") exit 0 ;; esac; exit 1'
  run with 'SESSION_PREFIX=proj; printf "\n" | resolve_session "" 2>/dev/null'
  [ "$output" = "proj-3" ]
}

@test "a team name that is taken is refused, on either multiplexer" {
  stub_cli tmux 'case "$*" in "has-session -t =proj-api") exit 0 ;; esac; exit 1'
  run with 'SESSION_PREFIX=proj; resolve_session api'
  [ "$status" -ne 0 ]
  [[ "$output" == *"a team named 'proj-api' is already running"* ]]
  run with 'SESSION_PREFIX=proj; MUX=rex; rex_sessions() { printf "session:1\tproj-api\n"; }; resolve_session api'
  [ "$status" -ne 0 ]
  # a name that merely starts the same is free
  run with 'SESSION_PREFIX=proj; MUX=rex; rex_sessions() { printf "session:1\tproj-api\n"; }; resolve_session ap'
  [ "$output" = "proj-ap" ]
}

# ---------------------------------------------------------------------------
# workspace
# ---------------------------------------------------------------------------

@test "Enter keeps the team in the current checkout" {
  run with "printf '\n' | pick_workspace '$REPO' 2>/dev/null"
  [ "$output" = "$REPO" ]
}

@test "picking a branch checks it out; throwaway agent branches are not offered" {
  git -C "$REPO" branch feature
  git -C "$REPO" branch agents/123
  run with "printf '\n' | pick_workspace '$REPO'"
  [[ "$output" == *"feature"* ]]
  [[ "$output" != *"agents/123"* ]]
  run with "printf '2\n' | pick_workspace '$REPO' 2>/dev/null"
  [ "$output" = "$REPO" ]
  [ "$(git -C "$REPO" symbolic-ref --short HEAD)" = "feature" ]
}

@test "a new worktree gets its own branch and leaves the checkout alone" {
  run with "printf '2\n' | pick_workspace '$REPO' 2>/dev/null"
  [[ "$output" == "$REPO/.worktrees/agents-"* ]]
  [ -f "$output/f.txt" ]
  [[ "$(git -C "$output" symbolic-ref --short HEAD)" == agents/* ]]
  [ "$(git -C "$REPO" symbolic-ref --short HEAD)" = "master" ]
}

@test "a detached HEAD can be worked on in a new worktree" {
  git -C "$REPO" checkout -q --detach
  run with "printf '3\n' | pick_workspace '$REPO' 2>/dev/null"
  [[ "$output" == "$REPO/.worktrees/agents-"* ]]
  [ "$(git -C "$output" rev-parse HEAD)" = "$(git -C "$REPO" rev-parse HEAD)" ]
}

@test "the scratch folders are ignored once, below what was there" {
  local f="$REPO/.git/info/exclude"
  printf 'node_modules' > "$f"                      # no newline at the end
  with "ignore_scratch '$REPO'; ignore_scratch '$REPO'"
  grep -qx 'node_modules' "$f"
  [ "$(grep -cx '.agent-out/' "$f")" -eq 1 ]
  # the project's own files stay as they are, and a new worktree starts out clean
  [ ! -e "$REPO/.gitignore" ]
  git -C "$REPO" worktree add -q -b agents/w "$REPO/.worktrees/agents-w" master
  mkdir "$REPO/.worktrees/agents-w/.agent-out"; touch "$REPO/.worktrees/agents-w/.agent-out/x"
  [ -z "$(git -C "$REPO/.worktrees/agents-w" status --porcelain)" ]
  [ -z "$(git -C "$REPO" status --porcelain)" ]
}

@test "a checkout with a team at work in it is not offered to a second one" {
  local busy='team_in() { echo api; }'
  # the only choice left is a tree of its own ...
  run with "$busy; printf '1\n' | pick_workspace '$REPO' 2>/dev/null"
  [[ "$output" == "$REPO/.worktrees/agents-"* ]] || false
  # ... and Enter, which is "this checkout" otherwise, starts nothing
  run with "$busy; printf '\n' | pick_workspace '$REPO'"
  [ "$status" -ne 0 ]
  [[ "$output" == *"works in this checkout"*"nothing launched"* ]] || { echo "$output"; false; }
}

# ---------------------------------------------------------------------------
# pre-flight
# ---------------------------------------------------------------------------

@test "a model comes from the flag, then the saved setting, then the CLI" {
  mkdir -p "$HOME/.config/opencode"
  printf '{ "model": "good/model" }\n' > "$HOME/.config/opencode/opencode.jsonc"
  run with 'probe coding <<< y; echo "got=$RESOLVED_coding"'
  [[ "$output" == *"cli"*"got=good/model"* ]]
  with 'conf_set coding opencode other/model'
  run with 'probe coding <<< y; echo "got=$RESOLVED_coding"'
  [[ "$output" == *"config"*"got=other/model"* ]]
  run with 'OVR_coding=good/model; probe coding <<< y; echo "got=$RESOLVED_coding"'
  [[ "$output" == *"flag"*"got=good/model"* ]]
}

@test "one unavailable model blocks the whole launch and suggests others" {
  run with 'OVR_coding=gone/model; OVR_impl=openai/small; probe "coding impl" <<< y'
  [ "$status" -eq 1 ]
  [[ "$output" == *"gone/model"*"not available for opencode"*"good/model"* ]]
  [[ "$output" == *"nothing launched"* ]]
  [[ "$output" != *"launch this team?"* ]]
}

@test "without names everybody starts whose CLI can be used" {
  stub_cli claude 'exit 0'; stub_cli agy 'exit 0'; stub_cli codex 'exit 0'
  local go='PATH="$BIN_DIR:/usr/bin:/bin"; cd "$REPO"; select_mux() { MUX=tmux; }; launch() { echo "team: $1."; }; start() { printf "\ny\n" | main --name x --orch claude "$@"; }'
  export BIN_DIR REPO
  with 'conf_set arch codex m; conf_set coding opencode good/model; conf_set logs agy m'
  run with "$go; start"
  [[ "$output" == *"team: arch coding impl logs git."* ]] || { echo "$output"; false; }
  # one is not installed, and one has lost its model
  rm "$BIN_DIR/agy"; with 'conf_set coding opencode gone/model'
  run with "$go; start"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"Engineer"*"left out: not available for opencode"*"good/model"*"Investigator"*"left out: agy is not installed"*"team: arch impl git."* ]] || { echo "$output"; false; }
  # but whoever is asked for by name has to be there
  run with "$go; start arch logs"
  [ "$status" -ne 0 ]
  [[ "$output" == *"agy is not installed"*"nothing launched"* && "$output" != *"team:"* && "$output" != *"left out"* ]] || { echo "$output"; false; }
  # and somebody has to be left
  rm "$BIN_DIR/codex" "$BIN_DIR/pi"
  run with "$go; start"
  [ "$status" -ne 0 ]; [[ "$output" == *"nothing launched"* && "$output" != *"launch this team"* ]] || { echo "$output"; false; }
}

@test "a role starts with its fallback if the first is not there" {
  with 'conf_set coding opencode gone/model; conf_fallback coding dsh "" x; conf_fallback coding pi high openai/large; conf_fallback coding pi "" openai/small'
  run with 'ask_ahead coding; probe coding <<< y; echo "got=$RESOLVED_H_coding $RESOLVED_coding"'
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"pi"*"openai/large"*"fallback"*"in place of opencode · gone/model"*"then pi · openai/small"*"got=pi openai/large"* ]] || { echo "$output"; false; }
  with 'conf_set coding opencode good/model'
  run with 'probe coding <<< y; echo "got=$RESOLVED_H_coding"'
  [[ "$output" == *"then dsh · x (not available now), pi · openai/large, pi · openai/small"*"got=opencode"* && "$output" != *"in place of"* ]] || { echo "$output"; false; }
  # a model that was asked for on the command line is not replaced by another
  run with 'OVR_coding=gone/model; probe coding <<< y'
  [ "$status" -eq 1 ]
}

@test "Codex leads if Claude is not logged in, unless Claude was asked for" {
  stub_cli claude 'case "$*" in "auth status") printf "{\n  \"loggedIn\": %s\n}\n" "$IN" ;; esac'
  stub_cli codex 'echo "Logged in using ChatGPT"'
  local go='PATH="$BIN_DIR:/usr/bin:/bin"; cd "$REPO"; select_mux() { MUX=tmux; }; launch() { echo "lead: $ORCH."; }'
  export BIN_DIR REPO IN=false
  run with "$go; printf '\n\ny\n' | main --name x impl"
  [[ "$output" == *"claude is not installed or not logged in, so codex leads"*"lead: codex."* ]] || { echo "$output"; false; }
  run with "$go; printf '\ny\n' | main --name x --orch claude impl"
  [[ "$output" == *"lead: claude."* ]] || { echo "$output"; false; }
  IN=true
  run with "$go; printf '\n\ny\n' | main --name x impl"
  [[ "$output" == *"lead: claude."* && "$output" != *"not logged in"* ]] || { echo "$output"; false; }
  # neither is ready, or it does not answer: as picked
  IN=false; stub_cli codex 'echo "Not logged in"'
  run with "$go; printf '\n\ny\n' | main --name x impl"
  [[ "$output" == *"lead: claude."* ]] || { echo "$output"; false; }
  stub_cli claude 'exec sleep 30'
  run with "$go; printf '\n\ny\n' | main --name x impl"
  [[ "$output" == *"lead: claude."* ]] || { echo "$output"; false; }
}

@test "before a launch each CLI is asked once, whatever the number of roles" {
  export TMPDIR="$HOME/tmp"; mkdir -p "$TMPDIR"
  run with 'OVH_coding=pi; OVH_impl=pi; OVH_git=pi; ask_ahead "coding impl git"; probe "coding impl git" <<< y'
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(grep -c "openai/small" <<< "$output")" = 3 ] || { echo "$output"; false; }
  [ "$(grep -c asked "$HOME/pi.log")" = 1 ]
  [ -z "$(ls -A "$TMPDIR")" ]                             # and the answers are not kept
  # without a launch around it, a question is asked anew
  run with 'list_models_for pi; list_models_for pi'
  [ "$(grep -c asked "$HOME/pi.log")" = 3 ]
}

@test "anything but yes at the last question cancels" {
  local a
  for a in "" n x; do
    run with "OVR_coding=good/model; probe coding <<< '$a'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"cancelled"* ]]
  done
}

# ---------------------------------------------------------------------------
# set, model
# ---------------------------------------------------------------------------

@test "set saves the harness and model that were picked" {
  # harnesses found: opencode, pi. Then pi's models: openai/small, openai/large.
  ( cd "$REPO" && printf '2\n2\n' | bash "$ARKESTRA" set coding 2>/dev/null )
  grep -qx 'coding pi openai/large' "$HOME/.config/arkestra/agents.conf"
}

@test "set takes a model the CLI does not list" {
  ( cd "$REPO" && printf '1\nmy/preview\n' | bash "$ARKESTRA" set coding 2>/dev/null )
  grep -qx 'coding opencode my/preview' "$HOME/.config/arkestra/agents.conf"
}

@test "set takes the CLI and the model without the picker" {
  local conf="$HOME/.config/arkestra/agents.conf"
  run ark set engineer pi openai/small </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"Engineer"*"pi"*"openai/small"* && "$output" != *"does not list"* ]] || { echo "$output"; false; }
  grep -qx 'coding pi openai/small' "$conf"
  ark set coding openai/large </dev/null 2>/dev/null; grep -qx 'coding pi openai/large' "$conf"      # the CLI stays
  ark set logs agy Gemini 3 "(High)" </dev/null 2>/dev/null; grep -qx 'logs agy Gemini 3 (High)' "$conf"
  printf '2\n' | ark set coding pi 2>/dev/null; grep -qx 'coding pi openai/small' "$conf"             # only the model is asked
  run ark set coding pi my/preview </dev/null
  [[ "$output" == *"does not list 'my/preview'"* ]] || { echo "$output"; false; }
  grep -qx 'coding pi my/preview' "$conf"
  run ark set coding pie openai/small </dev/null
  [ "$status" -ne 0 ]; [[ "$output" == *"'pie' is not one of the CLIs"*claude* ]] || { echo "$output"; false; }
  [ "$(grep -c '^coding' "$conf")" = 1 ]
}

@test "set all gives every role the same" {
  run bash "$ARKESTRA" set all good m1 --effort high
  [ "$status" -ne 0 ] || { echo "$output"; false; }                    # no such CLI
  stub_cli claude 'exit 0'
  run bash "$ARKESTRA" set all claude sonnet
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(grep -c '^[a-z]* claude sonnet$' "$HOME/.config/arkestra/agents.conf")" = 5 ]
  [ "$(grep -c 'saved to' <<< "$output")" = 1 ] || { echo "$output"; false; }
  run bash "$ARKESTRA" set all claude                                  # would ask five times
  [ "$status" -eq 1 ]; [[ "$output" == *"set all claude sonnet"* ]] || { echo "$output"; false; }
  run bash "$ARKESTRA" set all
  [ "$status" -eq 1 ]; [[ "$output" == *"set all claude sonnet"* ]] || { echo "$output"; false; }
}

@test "a part of a default can be changed, and all of it brought back" {
  local conf="$HOME/.config/arkestra/agents.conf"
  export ARKESTRA_DEFAULTS="$HOME/defaults.conf"
  printf 'arch claude opus\neffort arch xhigh\nfallback arch codex high m1\nfallback arch pi - x/y\ngit claude haiku\neffort git high\n' > "$ARKESTRA_DEFAULTS"
  # one more fallback, behind those that are there
  ark set arch --fallback opencode good/model </dev/null 2>/dev/null
  [ "$(cat "$conf")" = $'arch claude opus\neffort arch xhigh\nfallback arch codex high m1\nfallback arch pi - x/y\nfallback arch opencode - good/model' ] || { cat "$conf"; false; }
  # none at all; the default ones must not come back
  ark set arch default 2>/dev/null; [ ! -s "$conf" ]
  run bash "$ARKESTRA" set arch --fallback none
  [ "$status" -eq 0 ]; [[ "$output" == *"claude"*"opus"*"effort xhigh"* && "$output" != *"or"*"codex"* ]] || { echo "$output"; false; }
  [ "$(cat "$conf")" = $'arch claude opus\neffort arch xhigh' ] || { cat "$conf"; false; }
  # no effort of ours, but as the CLI is set up
  ark set git --effort default 2>/dev/null
  grep -qx 'git claude haiku' "$conf"; refute grep -q 'effort git' "$conf"
  # only the effort: everything else goes on following the defaults
  ark set all default 2>/dev/null; ark set arch --effort low 2>/dev/null
  [ "$(cat "$conf")" = 'effort arch low' ] || { cat "$conf"; false; }
  run bash "$ARKESTRA" set all default
  [ "$status" -eq 0 ]; [[ "$output" == *"Architect"*"opus"*"effort xhigh"*"codex"*"Git Operator"*"haiku"* ]] || { echo "$output"; false; }
  [ ! -s "$conf" ]
}

@test "settings that are a link stay one" {
  mkdir -p "$HOME/dotfiles" "$HOME/.config/arkestra"; echo '# mine' > "$HOME/dotfiles/agents.conf"
  ln -s "$HOME/dotfiles/agents.conf" "$HOME/.config/arkestra/agents.conf"
  run bash "$ARKESTRA" set impl --effort high
  [ "$status" -eq 0 ]
  [ -L "$HOME/.config/arkestra/agents.conf" ]
  [ "$(cat "$HOME/dotfiles/agents.conf")" = "# mine
effort impl high" ]
  [ "$(ls "$HOME/.config/arkestra")" = agents.conf ]
}

@test "tabs separate the settings as well as spaces" {
  mkdir -p "$HOME/.config/arkestra"; printf 'fallback\timpl\tcodex\t-\tm 2\nfallback  impl  pi  low  x/y\n' > "$HOME/.config/arkestra/agents.conf"
  run with 'chain_for impl claude m1 /none; conf_fallback impl codex high "m 2"; fallbacks_for impl'
  [ "$output" = "claude - m1
codex - m 2
pi low x/y
codex high m 2
pi  low  x/y" ] || { echo "$output"; false; }
}

@test "set refuses a role that does not exist" {
  run ark set designer </dev/null
  [ "$status" -ne 0 ]
  [[ "$output" == *"arch coding impl logs git"* ]]
}

@test "set --effort keeps to its role, and default takes it back" {
  local conf="$HOME/.config/arkestra/agents.conf"
  ( cd "$REPO" && printf '2\n2\n' | bash "$ARKESTRA" set coding 2>/dev/null )
  ark set coding --effort low 2>/dev/null; ark set impl --effort high 2>/dev/null
  [ "$(with 'effort_for coding; effort_for impl; effort_for arch; effort_for git')" = $'low\nhigh\nlow' ]     # git by itself
  [ "$(with 'conf_harness coding; conf_get coding')" = $'pi\nopenai/large' ]
  ark set coding --effort medium 2>/dev/null; ark set impl --effort default 2>/dev/null
  [ "$(grep -c ^effort "$conf")" = 1 ]
  [ "$(with 'effort_for coding; effort_for impl')" = medium ]
  ark set Engineer --effort high 2>/dev/null                # the full name does as well
  grep -q '^effort coding high$' "$HOME/.config/arkestra/agents.conf"
  run ark set coding --effort max
  [ "$status" -ne 0 ]
  [[ "$output" == *"low, medium, high or xhigh, or default"* ]] || { echo "$output"; false; }
  ark set coding --effort xhigh 2>/dev/null
  [ "$(with 'effort_for coding')" = xhigh ]
  ark set coding pi openai/small --effort low 2>/dev/null          # and all of it at once
  grep -qx 'coding pi openai/small' "$conf"; grep -qx 'effort coding low' "$conf"
}

@test "set --fallback adds another CLI behind the first, as often as wanted" {
  local conf="$HOME/.config/arkestra/agents.conf"
  ark set coding opencode good/model </dev/null 2>/dev/null
  ark set coding --fallback pi openai/large --effort high </dev/null 2>/dev/null
  run ark set engineer --fallback agy Gemini 3 "(High)" </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"opencode"*"good/model"*"or"*"pi"*"openai/large"*"effort high"*"or"*"agy"*"Gemini 3 (High)"* ]] || { echo "$output"; false; }
  ark set impl --fallback pi openai/small </dev/null 2>/dev/null
  [ "$(with 'fallbacks_for coding')" = $'pi high openai/large\nagy - Gemini 3 (High)' ] || { cat "$conf"; false; }
  # the same again only changes its effort, and the first stays what it was
  ark set coding --fallback pi openai/large --effort xhigh </dev/null 2>/dev/null
  ark set coding opencode other/model </dev/null 2>/dev/null
  [ "$(with 'fallbacks_for coding; conf_get coding')" = $'pi xhigh openai/large\nagy - Gemini 3 (High)\nother/model' ] || { cat "$conf"; false; }
  printf '2\n1\n' | ark set git --fallback 2>/dev/null               # from the lists
  [ "$(with 'fallbacks_for git')" = "pi - openai/small" ] || { cat "$conf"; false; }
  ark set coding --fallback none 2>/dev/null
  [ -z "$(with 'fallbacks_for coding')" ]
  [ "$(with 'fallbacks_for impl')" = "pi - openai/small" ]
  run ark set coding --fallbak pi x </dev/null
  [ "$status" -ne 0 ]
}

@test "a task goes to the first whose service has not just failed" {
  local conf="$HOME/.config/arkestra/agents.conf" d="$REPO/.agent-out"; mkdir -p "${conf%/*}" "$d"
  printf 'effort logs medium\nfallback logs pi high a b\nfallback logs dsh - c\n' > "$conf"
  [ "$(with "chain_for logs agy 'm 1' .agent-out")" = $'agy medium m 1\npi high a b\ndsh medium c' ]
  [ "$(with "chain_for logs agy 'm 1' .agent-out low")" = $'agy low m 1\npi low a b\ndsh low c' ]
  [ "$(with "chain_for logs pi 'a b' .agent-out")" = $'pi high a b\ndsh medium c' ]        # it was the second already
  [ "$(with "chain_for arch codex m .agent-out")" = "codex - m" ]
  printf '%s\tagy\tm 1\tlimit\n%s\tpi\ta b\tlimit\n' "$(( $(date +%s) - 60 ))" "$(( $(date +%s) - 1000 ))" > "$d/.down"
  [ "$(with "chain_for logs agy 'm 1' .agent-out")" = $'pi high a b\ndsh medium c\nagy medium m 1' ]
  # asked for by name, it gets a new chance
  team 'logs    pane=%1  harness=pi  model=x'
  ark model logs agy "m 1" 2>/dev/null
  [ "$(with "chain_for logs agy 'm 1' .agent-out" | head -n 1)" = "agy medium m 1" ]
}

@test "model changes one role: the model alone, or the harness with it" {
  team 'coding  pane=%1  harness=opencode  model=good/model' 'git     pane=%2  harness=pi  model=openai/small'
  ark model coding other/model 2>/dev/null
  grep -qx 'coding  pane=%1  harness=opencode  model=other/model' "$REPO/.agent-out/PANES.md"
  ark model coding pi openai/large 2>/dev/null
  grep -qx 'coding  pane=%1  harness=pi  model=openai/large' "$REPO/.agent-out/PANES.md"
  # the harness alone asks for one of ITS models
  ( cd "$REPO" && printf '1\n' | bash "$ARKESTRA" model coding opencode 2>/dev/null )
  grep -qx 'coding  pane=%1  harness=opencode  model=good/model' "$REPO/.agent-out/PANES.md"
  grep -qx 'git     pane=%2  harness=pi  model=openai/small' "$REPO/.agent-out/PANES.md"
}

@test "model asks for whatever was left out" {
  team 'coding  pane=%1  harness=opencode  model=good/model' 'git     pane=%2  harness=pi  model=openai/small'
  # role 2 (git), harness 2 (pi), model 3: after the current one, the others
  ( cd "$REPO" && printf '2\n2\n2\n' | bash "$ARKESTRA" model 2>/dev/null )
  grep -qx 'git     pane=%2  harness=pi  model=openai/large' "$REPO/.agent-out/PANES.md"
}

@test "model refuses a role that is not on the team" {
  team 'git     pane=%2  harness=pi  model=openai/small'
  run ark model coding x
  [ "$status" -ne 0 ]
  [[ "$output" == *"'coding' not on the running team"* ]]
}

# ---------------------------------------------------------------------------
# dispatch, wait
# ---------------------------------------------------------------------------

@test "every task asks for a summary; only git gets the commit rule" {
  run with 'compose_task impl "add a flag"'
  [[ "$output" == "add a flag"* ]]
  [[ "$output" == *"SUMMARY:"* ]]
  [[ "$output" != *"COMMIT RULE"* ]]
  run with 'compose_task git "commit all"'
  [[ "$output" == *"COMMIT RULE"*"SUMMARY:"* ]]
}

@test "readers are asked for all they found, writers are told the check" {
  run with 'CHECK="npm test"; compose_task arch "review it"'
  [[ "$output" == *"review it"*"handed on"*"npm test"*"SUMMARY:"*"NOT DONE"* ]] || { echo "$output"; false; }
  run with 'compose_task impl "build it"'
  [[ "$output" != *"handed on"* && "$output" != *"must succeed"* ]] || { echo "$output"; false; }
}

@test "dispatch takes its options before the task or after it, and no others" {
  team 'impl    pane=%1  harness=pi  model=m'
  local opts='tmux_dispatch() { echo "$1|$5|$CHECK|$EFFORT"; }'
  run with "$opts; cmd_dispatch --effort low impl 'fix it' --check 'npm test'"
  [ "$output" = "impl|fix it|npm test|low" ] || { echo "$output"; false; }
  run with "$opts; cmd_dispatch impl fix the --verbose flag"
  [ "$output" = "impl|fix the --verbose flag||" ] || { echo "$output"; false; }
  run ark dispatch --chekc x impl "task"
  [[ "$status" -ne 0 && "$output" == *"unknown option '--chekc'"* ]] || { echo "$output"; false; }
  run ark dispatch impl "task" --check
  [[ "$status" -ne 0 && "$output" == *"--check needs a command"* ]] || { echo "$output"; false; }
  run ark dispatch impl "task" --effort max
  [[ "$status" -ne 0 && "$output" == *"low, medium, high or xhigh"* ]] || { echo "$output"; false; }
  # a CLI without such a setting: said, not hidden
  team 'impl    pane=%1  harness=opencode  model=m'
  run with "$opts; cmd_dispatch --effort low impl 'fix it'"
  [[ "$output" == *"opencode cannot be told"* ]] || { echo "$output"; false; }
}

@test "status without a team is no error" {
  run ark status
  [ "$status" -eq 0 ]
  [[ "$output" == *"no team is running here"* ]] || { echo "$output"; false; }
  team 'impl    pane=%1  harness=pi  model=m'
  run ark status
  [ "$status" -eq 0 ]
  [[ "$output" == *"not running any more"*"Implementer"*"idle"* ]] || { echo "$output"; false; }
}

@test "dispatch without a task, or without a team, says so" {
  run ark dispatch impl
  [ "$status" -ne 0 ]
  [[ "$output" == *'<role> "<task>"'* ]]
  run ark dispatch impl "task"
  [ "$status" -ne 0 ]
  [[ "$output" == *"is the team running?"* ]]
}

@test "wait tells a prompt, a hang and a failure apart, and keeps the exit code" {
  team 'impl    pane=%1  harness=pi  model=m'
  local d="$REPO/.agent-out/impl.done"
  printf '124\nBLOCKED: waiting on a login/auth prompt after 90s\n' > "$d"
  run ark wait impl
  [ "$status" -eq 124 ]
  [[ "$output" == *"BLOCKED ON A PROMPT"*"login/auth"* ]]
  printf '124\nSTALL: pane unchanged for 90s\n' > "$d"
  run ark wait impl
  [ "$status" -eq 124 ]
  [[ "$output" == *"TIMED OUT/HUNG"* ]]
  printf '3\ntests are red\n' > "$d"
  run ark wait impl
  [ "$status" -eq 3 ]
  [[ "$output" == *"FAILED (exit 3)"*"tests are red"* ]]
}

@test "on failure Claude is told to stop, Codex to decide" {
  team 'impl    pane=%1  harness=pi  model=m'
  printf '1\nbroke\n' > "$REPO/.agent-out/impl.done"
  run ark wait impl
  [[ "$output" == *"HALT"* ]]
  ARKESTRA_ORCH=codex run ark wait impl
  [[ "$output" == *"Decide next step"* ]]
  [[ "$output" != *"HALT"* ]]
}

@test "wait before any dispatch says so instead of hanging" {
  team 'impl    pane=%1  harness=pi  model=m'
  local r
  for r in impl implementer; do
    run ark wait "$r"
    [ "$status" -ne 0 ]
    [[ "$output" == *"nothing has been dispatched to the Implementer yet"* ]] || { echo "$output"; false; }
  done
}

@test "wait refuses a role that is not on the team" {
  team 'impl    pane=%1  harness=pi  model=m'
  run ark wait logs
  [ "$status" -ne 0 ]
  [[ "$output" == *"'logs' not on the running team"* ]]
}

# ---------------------------------------------------------------------------
# stop, sessions
# ---------------------------------------------------------------------------

@test "stop and sessions with nothing running are not errors" {
  run ark stop
  [ "$status" -eq 0 ]
  [[ "$output" == *"no running teams"* ]] || false
  run ark sessions
  [ "$status" -eq 0 ]
}

@test "stop does not guess between --all and --current" {
  run ark stop --all --current
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot be combined"* ]]
}

@test "a lead cannot end its own team by trying to fix it" {
  local args
  for args in "stop" "stop --all --yes" "coding" ""; do
    # shellcheck disable=SC2086
    ARKESTRA_ORCH=claude run ark $args
    [ "$status" -ne 0 ] || { echo "allowed: $args"; false; }
    [[ "$output" == *"you lead a team"* ]] || { echo "$args: $output"; false; }
  done
  # its user may still ask it to
  ARKESTRA_ORCH=claude run ark stop --current
  [ "$status" -eq 0 ]
}

@test "the lead's hooks survive any folder name" {
  local dir="$FAKE_HOME/it's a \"test\" \\ \$HOME/.agent-out"
  mkdir -p "$dir"
  with "$(printf 'lead_settings %q' "$dir")"
  [ "$(jq -r '.hooks.Stop[0].hooks | length' "$dir/lead.json")" = 5 ]      # any role can join later
  lead_hook "${dir%/.agent-out}" SessionStart
  [ -f "$dir/.wakes" ]
  lead_hook "${dir%/.agent-out}" Stop logs
  [ ! -s "$dir/.lead-session" ]
  had_conversation "${dir%/.agent-out}" abc-1
  [ "$(with "json_field session_id < $(printf %q "$dir")/.lead-session")" = abc-1 ]
}

@test "a broken team is something a lead reports, and a person brings back" {
  team 'impl    pane=block:x  harness=pi  model=m'
  run ark dispatch impl "task"
  [[ "$output" == *"bring it back with: arkestra restore"* && "$output" != *"tell the user"* ]] || { echo "$output"; false; }
  ARKESTRA_ORCH=claude run ark dispatch impl "task"
  [[ "$output" == *"tell the user, who can"* ]] || { echo "$output"; false; }
}

@test "the panes keep their order, whoever joins or leaves" {
  # every team there can be, and every change of it
  with '
    flat() { tr "\n" " " | sed "s/ $//"; }
    want() { echo "lead $(order_roles "$@")" | sed "s/ $//"; }
    ok() { [ "$1" = "$2" ] || { echo "$3: got \"$1\", want \"$2\""; exit 1; }; }
    for a in "" arch; do for c in "" coding; do for i in "" impl; do for l in "" logs; do for g in "" git; do
      team=$(order_roles $a $c $i $l $g); [ -n "$team" ] || continue
      new=$(layout_new $team); ok "$(echo "$new" | flat)" "$(want $team)" "launch $team"
      for r in $PRIORITY; do
        case " $team " in
          *" $r "*) less=$(echo "$new" | layout_drop "$r")
                    ok "$(echo "$less" | flat)" "$(want $(echo " $team " | sed "s/ $r / /"))" "$team without $r"
                    ok "$(echo "$less" | layout_add "$r" | flat)" "$(want $team)" "$team without $r, and with it again" ;;
          *) ok "$(echo "$new" | layout_add "$r" | flat)" "$(want $team $r)" "$team and $r"
             # nobody else goes to another tab
             ok "$(echo "$new" | layout_add "$r" | layout_drop "$r")" "$new" "the others in $team, after $r" ;;
        esac
      done
    done; done; done; done; done'
}

@test "a new pane goes beside its neighbor, or into a tab between the two" {
  added() { with "printf '%s\n' $1 | layout_add $2 | tr '\n' '|'"; }
  [ "$(added '"lead arch" "coding impl" git' logs)" = "lead arch|coding impl|logs git|" ]
  [ "$(added '"lead arch" git' coding)" = "lead arch|coding git|" ]
  [ "$(added '"lead arch" "logs git"' impl)" = "lead arch|impl|logs git|" ]
  [ "$(added 'lead "coding impl"' arch)" = "lead arch|coding impl|" ]
  [ "$(added '"lead arch" "coding logs" git' impl)" = "lead arch|coding impl logs|git|" ]      # no other way
  [ "$(added '"lead impl"' git)" = "lead impl git|" ]          # two workers share a tab with the lead
  [ "$(added '"lead arch"' arch)" = "lead arch|" ]
}

@test "add, remove and restore say what they need" {
  run ark add impl
  [[ "$status" -ne 0 && "$output" == *"there is no team here"* ]] || { echo "$output"; false; }
  team 'impl    pane=%1  harness=pi  model=openai/small'
  run ark add
  [[ "$status" -ne 0 && "$output" == *"add <role>..."* ]] || { echo "$output"; false; }
  run ark add nobody
  [[ "$status" -ne 0 && "$output" == *"add <role>..."* ]] || { echo "$output"; false; }
  run ark remove orchestrator
  [[ "$status" -ne 0 && "$output" == *"arkestra restore"* ]] || { echo "$output"; false; }
  run ark add logs
  [[ "$status" -ne 0 && "$output" == *"not running"*"arkestra restore"* ]] || { echo "$output"; false; }
  run ark remove logs
  [[ "$status" -ne 0 && "$output" == *"the Investigator is not on this team"* ]] || { echo "$output"; false; }
  run ark remove Implementer
  [[ "$status" -ne 0 && "$output" == *"the only one left"*"arkestra stop"* ]] || { echo "$output"; false; }
  run ark restore impl
  [[ "$status" -ne 0 && "$output" == *"takes no names"* ]] || { echo "$output"; false; }
  grep -q '^impl' "$REPO/.agent-out/PANES.md"
}

@test "stop offers only teams, sessions also what else runs in tmux" {
  local both='tmux() { case "$*" in *@arkestra_root*) printf "team:/r\nmine:\n" ;; *) printf "team\nmine\n" ;; esac; }; REX_ENDPOINT=""'
  run with "$both; team_list"
  [ "$output" = team ]
  run with "$both; team_list all"
  [ "$output" = $'team\nmine' ]
}

@test "a Rex team and a tmux session of the same name are told apart" {
  local both='list_sessions() { echo proj-1; }; rex_label() { echo proj-1; }; rex_team_field() { echo /w; }
    tmux() { case "$1" in list-windows) echo w0 ;; *) echo 1 ;; esac; }
    teams=$(printf "session:abc\nproj-1")'
  run with "$both; printf '1\n' | team_pick stop \"\$teams\" 2>/dev/null"
  [ "$output" = "session:abc" ]
  run with "$both; printf '2\n' | team_pick stop \"\$teams\" 2>/dev/null"
  [ "$output" = "proj-1" ]
}

@test "what stopping would destroy is spelled out, and kept without a yes" {
  git -C "$REPO" worktree add -q -b agents/w "$REPO/.worktrees/agents-w" master
  echo wip > "$REPO/.worktrees/agents-w/wip.txt"
  run with "cleanup_team '$REPO' '$REPO/.worktrees/agents-w' 1 0 0 </dev/null"
  [[ "$output" == *"agents-w"*"1 uncommitted file(s)"*"unrecoverable"* ]]
  [[ "$output" == *"kept"* ]]
  [ -f "$REPO/.worktrees/agents-w/wip.txt" ]
}

# ---------------------------------------------------------------------------
# ending what runs below a process
# ---------------------------------------------------------------------------

@test "the list of a run holds what is below it, and never a stranger" {
  local out="$HOME/out" top other
  mkdir -p "$out"; source_arkestra
  # (…) & wait: a child of a child; the TERM that it ignores is followed by a KILL
  bash -c "bash -c 'trap \"\" TERM; while :; do sleep 0.2; done' & wait" 3>&- 4>&- & top=$!
  sleep 60 3>&- 4>&- & other=$!
  sleep 0.5
  proc_line "$top" > "$out/.procs-impl"
  note_procs impl "$out"
  [ "$(wc -l < "$out/.procs-impl")" -ge 2 ] || { cat "$out/.procs-impl"; false; }
  # a number that was given to another program since
  echo "$other Thu Jan 1 00:00:00 2020" >> "$out/.procs-impl"
  local all; all=$(procs "$out/.procs-impl" | cut -d ' ' -f 1)
  refute grep -qx "$other" <<< "$all"
  end_procs impl "$out"
  kill -0 "$other"; kill "$other"
  local p; for p in $all; do [ "$p" = "$top" ] || refute kill -0 "$p" 2>/dev/null; done
  [ ! -f "$out/.procs-impl" ]
}

# ---------------------------------------------------------------------------
# ping
# ---------------------------------------------------------------------------

@test "ping tells which roles can answer, and why the others cannot" {
  local conf="$HOME/.config/arkestra/agents.conf"; mkdir -p "${conf%/*}"
  stub_cli codex 'echo "codex $*" >> "$HOME/asked"; echo "{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"ok\"}}"; echo "$ENDS"'
  stub_cli opencode 'case "$*" in *--help*) echo "  --standalone" ;; run*) echo "opencode $*" >> "$HOME/asked"; echo "{\"type\":\"error\",\"error\":{\"message\":\"This API key has expired.\"}}"; exit 1 ;; esac'
  stub_cli dsh 'echo "no such provider" >&2; exit 2'
  stub_cli agy 'sleep 30'
  { echo "arch codex m1"; echo "coding opencode a/b"; echo "impl codex m1"; echo "logs agy m1"; echo "git dsh m1"; } > "$conf"
  ARKESTRA_PING=3 run bash "$ARKESTRA" ping
  [ "$status" -eq 1 ]
  [[ "$output" == *"✓ Architect "*"codex"*"answered in"*"✗ Engineer"*"This API key has expired."*"✓ Implementer "*"✗ Investigator "*"no answer within 3s"*"✗ Git Operator "*"no such provider"* ]] \
    || { echo "$output"; false; }
  [ "$(grep -c codex "$HOME/asked")" = 1 ]                     # two roles, one question
  grep -q -- '--standalone' "$HOME/asked"
  run bash "$ARKESTRA" ping arch
  [ "$status" -eq 0 ]
  echo "fallback arch dsh - m1" >> "$conf"                     # who would take over is asked as well
  run bash "$ARKESTRA" ping arch
  [ "$status" -eq 1 ]
  [[ "$output" == *"✓ Architect "*"codex"*"✗   or "*"dsh"*"no such provider"* ]] || { echo "$output"; false; }
  run bash "$ARKESTRA" ping nobody
  [ "$status" -ne 0 ]
  [ ! -e "$HOME/.grok/sandbox.toml" ]
}

@test "Ctrl-C during a ping leaves nothing behind" {
  local conf="$HOME/.config/arkestra/agents.conf"; mkdir -p "${conf%/*}"
  stub_cli codex 'echo $$ > "$HOME/worker"; exec sleep 60'
  { echo "arch codex m1"; echo "coding opencode a/b"; } > "$conf"
  ARKESTRA_VIEW=raw bash "$ARKESTRA" ping arch >/dev/null 2>&1 3>&- 4>&- & local p=$!
  within 10 test -s "$HOME/worker"; sleep 0.5
  kill -TERM "$p"                       # as Ctrl-C, which a background job of bats ignores
  local ec=0; wait "$p" || ec=$?
  [ "$ec" = 143 ]
  refute kill -0 "$(cat "$HOME/worker")" 2>/dev/null

  # and one that comes before the question was asked: it is not asked any more
  rm "$HOME/worker"
  stub_cli opencode 'case "$*" in *--help*) echo > "$HOME/preparing"; sleep 2 ;; *) echo > "$HOME/worker"; exec sleep 60 ;; esac'
  ARKESTRA_VIEW=raw bash "$ARKESTRA" ping coding >/dev/null 2>&1 3>&- 4>&- & p=$!
  within 10 test -f "$HOME/preparing"
  kill -TERM "$p"; wait "$p" || true
  [ ! -f "$HOME/worker" ]
}

# ---------------------------------------------------------------------------
# reading Rex's JSON (without jq)
# ---------------------------------------------------------------------------

@test "ids are read from Rex's answers, spread out or on one line" {
  local wide='{
  "session_id": "session:aa",
  "anchor_id": "block:zz",
  "block_ids": [
    "block:bb"
  ]
}' tight='{"session_id":"session:aa","anchor_id":"block:zz","block_ids":["block:bb"]}' j
  for j in "$wide" "$tight"; do
    export j
    run with 'printf "%s\n" "$j" | json_field session_id'
    [ "$output" = "session:aa" ]
    # the new block, not the one it was split from
    run with 'printf "%s\n" "$j" | rex_first_block'
    [ "$output" = "block:bb" ]
  done
}
