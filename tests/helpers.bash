#!/usr/bin/env bash
#
# Shared test helpers. Each test creates a throwaway BIN_DIR (fake CLIs) and a
# throwaway HOME (fake config files), so arkestra's functions run against
# controlled inputs instead of whatever is installed on the machine.

# No test may wait forever: if the run around it is killed, nobody else would ever end it.
export BATS_TEST_TIMEOUT="${BATS_TEST_TIMEOUT:-180}"

# arkestra_setup: prepare an isolated env, then source arkestra.sh.
# Sets: ARKESTRA, BIN_DIR (on PATH, first), FAKE_HOME (as $HOME).
arkestra_setup() {
  ARKESTRA="${BATS_TEST_DIRNAME}/../arkestra.sh"
  BIN_DIR="$(mktemp -d)"
  FAKE_HOME="$(mktemp -d)"
  export HOME="$FAKE_HOME"
  PATH="${BIN_DIR}:${PATH}"
  # Never let a test reach the developer's own Rex server: tests use tmux (or
  # stubs) unless they opt in, and the variables a Rex pane exports are dropped.
  export ARKESTRA_MUX=tmux
  unset REX_SERVER REX_SESSION REX_BLOCK REX_CLIENT REX_BIN_DIR ARKESTRA_BLOCK TMUX
  # The developer's settings must not decide whether a test passes either.
  unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_BIN_HOME ARKESTRA_INVOKE ARKESTRA_ORCH \
        ARKESTRA_STALL ARKESTRA_COMMAND ARKESTRA_TIMEOUT ARKESTRA_HARD_STRICT \
        ARKESTRA_VIEW ARKESTRA_PRIVATE CODEX_HOME GROK_HOME GROK_SANDBOX NO_COLOR
  export ARKESTRA_NO_GUM=1      # plain prompts, answered on stdin
  # Nor must it depend on which models are preferred today. registry.bats looks at the real ones.
  export ARKESTRA_DEFAULTS="$BATS_TEST_DIRNAME/fixtures/defaults.conf"
}

arkestra_teardown() {
  rm -rf "$BIN_DIR" "$FAKE_HOME"
}

# stub_cli <name> <body>: write an executable fake CLI onto PATH.
# The body is the full script after the shebang; it sees "$@".
# A fake codex has no sandbox to try (see codex_access), so the body is for workers.
stub_cli() {
  local name="$1" body="$2"
  {
    echo '#!/usr/bin/env bash'
    # shellcheck disable=SC2016
    [ "$name" != codex ] || echo '[ "$1" != sandbox ] || exit 2'
    printf '%s\n' "$body"
  } > "${BIN_DIR}/${name}"
  chmod +x "${BIN_DIR}/${name}"
}

# Events as `codex exec --json` sends them, for fake workers: they are put into the
# environment, so a stub just says  echo "$RUNS"; sleep 5; echo "$RAN"; echo "$SAYS"
export RUNS='{"type":"item.started","item":{"id":"c","type":"command_execution","command":"npm test","status":"in_progress"}}'
export RAN='{"type":"item.completed","item":{"id":"c","type":"command_execution","command":"npm test","aggregated_output":"","exit_code":0,"status":"completed"}}'
export SAYS='{"type":"item.completed","item":{"id":"m","type":"agent_message","text":"All good.\nSUMMARY: tests pass"}}'
export ENDS='{"type":"turn.completed","usage":{"input_tokens":1200,"output_tokens":34}}'

# need <command> — skip the test without it, or fail where it is supposed to be
# there (CI names those in ARKESTRA_TEST_REQUIRE). A silent skip in CI would hide
# exactly the wiring failures the end-to-end tests exist to catch.
need() {
  case " ${ARKESTRA_TEST_REQUIRE:-} " in
    *" $1 "*) echo "$1 is required here but was not found" >&2; return 1 ;;
    *) skip "$1 not installed" ;;
  esac
}

# make_repo: a throwaway git repo with one commit on master. Sets REPO, with
# symlinks resolved because git and the panes report the physical path.
make_repo() {
  REPO="$(cd "$(mktemp -d)" && pwd -P)"
  git -C "$REPO" init -q -b master .
  git -C "$REPO" config user.email t@example.com
  git -C "$REPO" config user.name tester
  echo base > "$REPO/f.txt"
  git -C "$REPO" add -A
  git -C "$REPO" commit -q -m "chore: init"
}

# let_go_of_bats — close every file handle inherited from bats; call it in a
# subshell. Dispatch leaves a background process behind, and bats waits for all
# that still holds one of its pipes: a leftover tmux watchdog kept a finished file
# "running" for another 90 seconds. Not just fd 3, which is the documented one:
# bash 3.2 passes on its own spare copies (10 and up) as well.
let_go_of_bats() {
  local fd
  for fd in 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do eval "exec $fd>&-"; done
}

# when_gone <command...> — for a test that is killed, so that its teardown never runs: wait in
# the background until its process is gone, then clean up.
when_gone() {
  ( let_go_of_bats; trap '' HUP INT TERM
    while kill -0 "$$" 2>/dev/null; do sleep 2; done; "$@" ) >/dev/null 2>&1 </dev/null &
}

# within <secs> <command...> — retry until it succeeds. Waiting for the thing
# itself is both faster and steadier than sleeping for a guess.
within() {
  local n=$(( $1 * 10 )); shift
  while ! "$@"; do n=$((n-1)); [ "$n" -gt 0 ] || return 1; sleep 0.1; done
}

# lead_hook <workspace> <event> [<role>] — run the hook that launch gave the Claude lead for
# that event, the way Claude Code does: through sh, with the lead's environment. Some have one
# hook for each role; without a name it is the Implementer's. HOOK_INPUT is what Claude Code
# tells it.
lead_hook() {
  ( let_go_of_bats; cd "$1" && export ARKESTRA_ORCH=claude
    printf '%s' "${HOOK_INPUT:-}" | exec sh -c "$(jq -r --arg e "$2" --arg r " ${3:-impl}" '.hooks[$e][0].hooks | (map(select(.command | endswith($r))) + .)[0].command' .agent-out/lead.json)" )
}

# had_conversation <workspace> <id> — Claude Code said that this is the lead's conversation,
# and it has kept it
had_conversation() {
  HOOK_INPUT="{\"session_id\":\"$2\",\"source\":\"startup\"}" lead_hook "$1" SessionStart
  mkdir -p "$HOME/.claude/projects/p"; echo '{}' > "$HOME/.claude/projects/p/$2.jsonl"
}

# refute <command...> — it must fail. A plain `! command` never fails a test unless it
# is the last line: the shell does not count a negated command as an error.
refute() { if "$@"; then echo "should have failed: $*"; return 1; fi; }

# source_arkestra: load the functions (main is guarded out when sourced).
source_arkestra() { source "$ARKESTRA"; }
