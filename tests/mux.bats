#!/usr/bin/env bats
#
# Which multiplexer does a launch use? Rex when its server is usable, tmux
# otherwise. Everything here is stubbed: no server of either kind is contacted.

load helpers

setup() {
  arkestra_setup
  export ARKESTRA_MUX=auto
  CALLS="$FAKE_HOME/rex-calls"
  # keep a real rex or tmux on the machine out of these tests
  PATH="$BIN_DIR:/usr/bin:/bin"
}
teardown() { arkestra_teardown; }

# stub_rex <api revision> [endpoint] — a rex whose server answers.
stub_rex() {
  stub_cli rex "echo \"\$*\" >> '$CALLS'
case \"\$*\" in
  version) printf 'rex 1.0\napi: revision 31 (supports 0 to 31)\n' ;;
  *whoami*) printf '{\n  \"endpoint\": \"${2:-unix:///tmp/x/server.sock}\",\n  \"server\": {\n    \"api_revision\": $1\n  }\n}\n' ;;
esac"
}
# stub_rex_down — rex is installed but no server is running.
stub_rex_down() {
  stub_cli rex "echo \"\$*\" >> '$CALLS'
case \"\$*\" in version) echo 'api: revision 31 (supports 0 to 31)' ;; *) exit 4 ;; esac"
}
chosen() { run bash -c "source '$ARKESTRA'; select_mux; echo \"mux=\$MUX endpoint=\$REX_ENDPOINT\""; }

@test "Rex is chosen when its server answers, even with tmux installed" {
  stub_rex 31; stub_cli tmux 'exit 0'
  chosen
  [ "$status" -eq 0 ]
  [ "$output" = "mux=rex endpoint=unix:///tmp/x/server.sock" ]
}

@test "without Rex, tmux is used and nothing is said about it" {
  stub_cli tmux 'exit 0'
  chosen
  [ "$output" = "mux=tmux endpoint=" ]
}

@test "Rex without a running server falls back to tmux and says why" {
  stub_rex_down; stub_cli tmux 'exit 0'
  chosen
  [ "$status" -eq 0 ]
  [[ "$output" == *"using tmux: no Rex server is running"* ]]
  [[ "$output" == *"mux=tmux"* ]]
}

@test "looking for Rex never starts a server while tmux can do the job" {
  stub_rex_down; stub_cli tmux 'exit 0'
  chosen
  grep -q 'autostart=false' "$CALLS"
  run grep 'autostart=true' "$CALLS"
  [ "$status" -ne 0 ]
}

@test "an unrelated program called rex is not mistaken for Rex" {
  stub_cli rex 'echo "(R)?ex 1.14.3"'; stub_cli tmux 'exit 0'
  chosen
  [ "$output" = "mux=tmux endpoint=" ]
}

@test "a Rex server that is too old falls back to tmux" {
  stub_rex 17; stub_cli tmux 'exit 0'
  chosen
  [[ "$output" == *"too old (API 17, need 18)"* ]]
  [[ "$output" == *"mux=tmux"* ]]
}

@test "a Rex server on another machine is not used: the repo is not there" {
  stub_rex 31 "ssh://studio"; stub_cli tmux 'exit 0'
  chosen
  [[ "$output" == *"not on this machine"* ]]
  [[ "$output" == *"mux=tmux"* ]]
}

@test "ARKESTRA_MUX=tmux never asks Rex anything" {
  stub_rex 31; stub_cli tmux 'exit 0'
  ARKESTRA_MUX=tmux chosen
  [ "$output" = "mux=tmux endpoint=" ]
  [ ! -f "$CALLS" ]
}

@test "ARKESTRA_MUX=rex fails rather than silently using tmux" {
  stub_rex_down; stub_cli tmux 'exit 0'
  ARKESTRA_MUX=rex chosen
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot use Rex"* ]]
}

@test "with neither installed the error names both" {
  command -v tmux >/dev/null 2>&1 && skip "tmux is in /usr/bin here"
  chosen
  [ "$status" -ne 0 ]
  [[ "$output" == *"Rex"*"tmux"* ]]
}

@test "an unknown multiplexer is rejected before anything is asked" {
  local repo="$FAKE_HOME/repo"; git init -q "$repo"
  run bash -c "cd '$repo' && bash '$ARKESTRA' --mux screen impl </dev/null"
  [ "$status" -ne 0 ]
  [[ "$output" == *"must be rex, tmux or auto (got 'screen')"* ]]
}

@test "the installer requires tmux only when Rex cannot be used" {
  command -v tmux >/dev/null 2>&1 && skip "tmux is in /usr/bin here"
  local sh="$BATS_TEST_DIRNAME/../install.sh"
  run env -u XDG_CONFIG_HOME -u XDG_BIN_HOME bash "$sh" </dev/null
  [[ "$output" == *"missing system deps:"*"tmux"* ]]
  stub_rex 31
  run env -u XDG_CONFIG_HOME -u XDG_BIN_HOME bash "$sh" </dev/null
  [[ "$output" == *"teams launch in Rex"*"all system deps present"* ]]
}

@test "parallel pane updates do not lose each other" {
  local f="$FAKE_HOME/PANES.md" r pids=""
  for r in arch coding impl logs git; do
    printf '%-7s pane=block:old  harness=pi  model=some model\n' "$r"
  done > "$f"
  source_arkestra
  for r in arch coding impl logs git; do
    team_write "$FAKE_HOME" "$r" "block:new-$r" - - & pids="$pids $!"
  done
  wait $pids
  for r in arch coding impl logs git; do
    grep -qE "^$r +pane=block:new-$r  harness=pi  model=some model$" "$f"
  done
  [ "$(grep -c . "$f")" -eq 5 ]
  [ ! -e "$f.lock" ]
}
