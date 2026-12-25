#!/usr/bin/env bats
#
# HARNESS REGISTRY CONTRACT
#
# lib/harness.sh keeps everything arkestra knows about one agent CLI in a single
# harness_spec block (models / default / valid / worker / install). These tests
# are the contract that block must satisfy: every harness in ALL_HARNESSES
# answers every facet, and no facet silently falls through to the unknown-harness
# branch.
#
# This is what stops a half-wired harness from reaching a user. Before the
# registry existed the same knowledge lived in five sibling `case` statements
# plus install.sh, and a harness added to four of the six was indistinguishable
# from one added to all six until it failed at dispatch time. (install.sh's CLI
# check was in fact missing grok.)
#
# Every facet is exercised against STUBBED CLIs on an isolated PATH/HOME, so the
# suite is hermetic: nothing has to be installed on the machine.

load helpers

setup() { arkestra_setup; }
teardown() { arkestra_teardown; }

# The facets every harness must answer.
FACETS="models default valid worker install"

# ---------------------------------------------------------------------------
# completeness: every harness answers every facet
# ---------------------------------------------------------------------------

@test "every harness is registered for every facet" {
  source_arkestra
  # A registered facet is one that does NOT fall through to the `*:<facet>`
  # unknown-harness branch. The worker/install branches are detectable by their
  # distinctive fallback output; models/default/valid are probed separately
  # below, since their fallbacks are legitimately empty for some CLIs.
  for h in $ALL_HARNESSES; do
    run harness_spec "$h" worker "'m'" "'t'"
    [ "$status" -eq 0 ] || { echo "harness_spec $h worker failed"; return 1; }
    # the unknown-harness fallback is exactly "<harness> -p <task>"
    [ "$output" != "$h -p 't'" ] || { echo "$h has NO worker facet (hit the unknown fallback)"; return 1; }

    run harness_spec "$h" install
    [ -n "$output" ] || { echo "$h has no install hint"; return 1; }
    [ "$output" != "(no install hint registered)" ] || { echo "$h has NO install facet"; return 1; }
  done
}

@test "every harness worker command carries the model and the task" {
  source_arkestra
  # A dispatch is useless if the worker command drops either one, and each CLI
  # spells the flags differently — so assert presence, not shape.
  for h in $ALL_HARNESSES; do
    run worker_cmd "$h" "MODEL-X" "TASK-Y"
    [ "$status" -eq 0 ]
    case "$output" in *MODEL-X*) : ;; *) echo "$h worker_cmd drops the model: $output"; return 1 ;; esac
    case "$output" in *TASK-Y*)  : ;; *) echo "$h worker_cmd drops the task: $output";  return 1 ;; esac
    # and it must invoke the harness itself, not some other binary
    case "$output" in "$h "*|"sandbox-exec -p '"*"' $h "*|ARKESTRA_*=*" $h "*|CLAUDE_CODE_*=*" $h "*) : ;; *) echo "$h worker_cmd does not invoke $h: $output"; return 1 ;; esac
  done
}

@test "every harness worker command quotes model and task" {
  source_arkestra
  # worker_cmd shquotes ONCE, centrally. If a registry block quoted its own
  # arguments too, an embedded quote would break the dispatched shell command.
  for h in $ALL_HARNESSES; do
    run worker_cmd "$h" "m" "don't break"
    [ "$status" -eq 0 ]
    case "$output" in *"'don'\\''t break'"*) : ;;
      *) echo "$h worker_cmd mis-quotes a task with a single quote: $output"; return 1 ;; esac
  done
}

@test "Codex as the Git Operator may write to git, also in a worktree, and use the network" {
  make_repo; source_arkestra
  ARKESTRA_PRIVATE=show
  git -C "$REPO" worktree add -q -b w "$REPO/.worktrees/w" master
  cd "$REPO"
  # only that role
  refute grep -q -e add-dir -e network <<< "$(worker_cmd codex m t)"
  COMMITS=1
  grep -qF -- "--add-dir '$REPO/.git' -c 'sandbox_workspace_write.network_access=true'" <<< "$(worker_cmd codex m t)"
  mkdir -p .worktrees/w/sub; cd .worktrees/w/sub
  grep -qF -- "--add-dir '$REPO/.git' --add-dir '$REPO/.git/worktrees/w' -c" <<< "$(harness_spec codex events m t)"
  refute grep -q add-dir <<< "$(worker_cmd claude m t)"
  cd /; rm -rf "$REPO"
}

@test "how hard to think reaches every CLI that can be told" {
  source_arkestra
  ARKESTRA_PRIVATE=show
  local h with without here; here=$(self_dir)      # that path may have the word in it
  for h in $ALL_HARNESSES; do
    without=$(worker_cmd "$h" m1 task); without=${without//"$here"/}
    with=$(EFFORT=low; worker_cmd "$h" m1 task); with=${with//"$here"/}
    if [ -n "$(harness_spec "$h" effort low)" ]; then
      [[ "$with" == *low* && "$without" != *low* ]] || { echo "$h: $with"; return 1; }
      [ -z "$(harness_spec "$h" events m t)" ] || [[ "$(EFFORT=low; harness_spec "$h" events m t)" == *low* ]] || { echo "$h events"; return 1; }
    else [ "$with" = "$without" ] || { echo "$h: $with"; return 1; }; fi
  done
  # a model whose name says it already is left alone; agy refuses both
  EFFORT=low
  refute grep -q thinking <<< "$(worker_cmd pi openai/x:high t)"
  refute grep -q effort <<< "$(worker_cmd agy 'Gemini X (High)' t)"
}

@test "agy is not asked for a model called 'agy default'" {
  source_arkestra
  ARKESTRA_PRIVATE=show
  # it stands for "whatever agy is set to"; agy knows no such model, and fails
  [ "$(worker_cmd agy "agy default" t)" = "agy --dangerously-skip-permissions -p 't'" ]
}

@test "an empty model is never valid for any harness" {
  source_arkestra
  # probe must block rather than dispatch an empty -m, which every CLI rejects.
  for h in $ALL_HARNESSES; do
    run valid_for "$h" ""
    [ "$status" -ne 0 ] || { echo "$h accepted an empty model"; return 1; }
  done
}

# ---------------------------------------------------------------------------
# isolation: a harness's facets read only that CLI
# ---------------------------------------------------------------------------

@test "list_models_for returns nothing when the CLI is absent" {
  source_arkestra
  # BIN_DIR is empty (no stubs written), so no agent CLI resolves — but /bin and
  # /usr/bin stay on PATH so the shell and its coreutils still work. Every list
  # must then come back empty rather than erroring or inventing ids: probe turns
  # an empty list into a blocked launch with a fix hint, the desired failure mode.
  # A missing CLI makes the facet's pipeline exit 127; only the OUTPUT matters
  # here, so capture it directly rather than via `run` (whose status assertions
  # and version-gated flags would both get in the way).
  for h in $ALL_HARNESSES; do
    local got
    got=$(env PATH="${BIN_DIR}:/bin:/usr/bin" HOME="$FAKE_HOME" bash -c \
      "source '$ARKESTRA'; list_models_for $h 2>/dev/null" || true)
    [ -z "$got" ] || { echo "$h invented models with no CLI present: $got"; return 1; }
  done
}

# ---------------------------------------------------------------------------
# registry <-> rest-of-arkestra wiring
# ---------------------------------------------------------------------------

@test "the defaults that everybody gets are complete, and usable" {
  unset ARKESTRA_DEFAULTS; source_arkestra
  grep -qE '^# As of 20[0-9]{2}-[01][0-9]-[0-3][0-9]$' "$DEFAULTS"
  # nothing but what the script reads
  refute grep -vnE '^(#.*|(arch|coding|impl|logs|git) [a-z]+ [^ ].*|effort [a-z]+ (low|medium|high|xhigh)|fallback [a-z]+ [a-z]+ (-|low|medium|high|xhigh) [^ ].*)?$' "$DEFAULTS"
  local h e m
  for role in $PRIORITY; do
    is_harness "$(conf_harness "$role")" && [ -n "$(conf_get "$role")" ] || { echo "$role: no CLI or no model"; return 1; }
    [ -n "$(effort_for "$role")" ] || case "$(conf_get "$role")" in *\)) ;; *) echo "$role: no effort"; return 1 ;; esac
    [ "$(settings | grep -c "^$role ")" = 1 ] && [ -n "$(fallbacks_for "$role")" ] || { echo "$role: twice, or no fallback"; return 1; }
    while read -r h e m; do is_harness "$h" || { echo "$role falls back to '$h'"; return 1; }; done <<< "$(fallbacks_for "$role")"
  done
}

@test "every role's default harness is a registered harness" {
  source_arkestra
  # A role defaulting to an unregistered harness would dispatch through the
  # best-effort unknown branch instead of a real headless command.
  for role in $PRIORITY; do
    h=$(default_harness "$role")
    run is_harness "$h"
    [ "$status" -eq 0 ] || { echo "role $role defaults to unregistered harness '$h'"; return 1; }
  done
}

@test "is_harness agrees with the registry list" {
  source_arkestra
  for h in $ALL_HARNESSES; do
    run is_harness "$h"
    [ "$status" -eq 0 ] || { echo "$h is in ALL_HARNESSES but is_harness rejects it"; return 1; }
  done
  run is_harness bash
  [ "$status" -ne 0 ]
}

@test "install.sh checks exactly the registered harnesses" {
  # install.sh sources the registry instead of keeping its own list, so the two
  # cannot drift. Assert the hint lookup works for each, which is what it calls.
  source_arkestra
  for h in $ALL_HARNESSES; do
    run install_hint_for "$h"
    [ -n "$output" ] || { echo "no install hint for $h"; return 1; }
  done
}

# ---------------------------------------------------------------------------
# unknown-harness fallback stays best-effort (not an error)
# ---------------------------------------------------------------------------

@test "an unregistered harness still yields a best-effort worker command" {
  source_arkestra
  # A user can type any callable CLI via `arkestra model <role> <cli> <model>`.
  # That must degrade to a plain headless attempt, not a hard failure.
  run worker_cmd mycli "m" "t"
  [ "$status" -eq 0 ]
  [ "$output" = "mycli -p 't'" ]
}

@test "an unregistered harness is valid only if it exists on PATH" {
  stub_cli mycli 'true'
  source_arkestra
  run valid_for mycli "anything"
  [ "$status" -eq 0 ]
  run valid_for ghostcli "anything"
  [ "$status" -ne 0 ]
}

# ---------------------------------------------------------------------------
# pane liveness (dispatch addressing)
# ---------------------------------------------------------------------------
#
# PANES.md is written once at launch, so it can name a pane that no longer
# exists. dispatch checks liveness BEFORE it removes the previous run's
# sentinels, so a dead pane fails cleanly instead of destroying the last result
# and then dying on a bare "can't find pane".
#
# tmux never recycles a pane id, so "resolves" == "is the pane we recorded".
# These tests stub tmux rather than starting a real server, keeping the suite
# hermetic and fast.

@test "pane_alive rejects an empty or unknown pane" {
  stub_cli tmux 'echo "%0"; echo "%1"'
  source_arkestra
  run pane_alive ""
  [ "$status" -ne 0 ]
  run pane_alive "%99"
  [ "$status" -ne 0 ]
}

@test "pane_alive accepts a listed pane" {
  stub_cli tmux 'echo "%0"; echo "%1"'
  source_arkestra
  run pane_alive "%1"
  [ "$status" -eq 0 ]
}

@test "pane_alive matches whole ids only" {
  # A substring match would make %1 "alive" because %11 exists, and the dispatch
  # would then send a worker's task to an unrelated pane.
  stub_cli tmux 'echo "%11"'
  source_arkestra
  run pane_alive "%1"
  [ "$status" -ne 0 ]
}

@test "pane_alive is false when tmux has no server" {
  # `tmux list-panes` exits nonzero and prints to stderr with no server running;
  # that must read as "not alive", never as an error that escapes the guard.
  stub_cli tmux 'echo "no server running" >&2; exit 1'
  source_arkestra
  run pane_alive "%0"
  [ "$status" -ne 0 ]
}

# ---------------------------------------------------------------------------
# blocked-vs-hung classification
# ---------------------------------------------------------------------------
#
# "No progress" has two causes that need different responses: a WEDGED worker
# (retry it) and one BLOCKED on a prompt no headless worker can answer (a human
# must approve something). pane_blocked_reason tells them apart by reading the
# BOTTOM of the pane, where an interactive prompt always is — matching the whole
# pane would turn narration that merely mentions a prompt into a false report.

@test "pane_blocked_reason names common interactive prompts" {
  source_arkestra
  # one stub per shape; the classifier reads `tmux capture-pane` output.
  check_reason() {
    stub_cli tmux "printf '%s\n' \"$1\""
    run pane_blocked_reason "%0"
    [ "$status" -eq 0 ] || { echo "no reason for: $1"; return 1; }
    [ -n "$output" ] || { echo "empty reason for: $1"; return 1; }
  }
  check_reason "Do you want to proceed?"
  check_reason "Do you trust the contents of this directory?"
  check_reason "Continue? [y/N]"
  check_reason "Press enter to continue"
  check_reason "Please login to continue"
  check_reason "Update available! Update now"
}

@test "pane_blocked_reason ignores ordinary work output" {
  stub_cli tmux 'printf "%s\n" "refactoring the parser module"'
  source_arkestra
  run pane_blocked_reason "%0"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

@test "work about logins and prompts is not taken for one" {
  source_arkestra
  local t
  for t in "edit src/auth/login.ts" "Checking how the API key is loaded" "running the authenticate() tests" \
           "the sign in page renders now" "added an api key: field to the form, tests next"; do
    run prompt_reason <<< "$t"
    [ "$status" -ne 0 ] || { echo "'$t' was called: $output"; return 1; }
  done
  # the header repeats the task, which is not what the worker is showing
  header() { run_banner_for impl pi m1 "$1" | sed "s/$(printf '\033')\[[0-9;]*m//g"; }   # as a pane is read
  run prompt_reason <<< "$(header 'make it ask: do you want to proceed? [y/N]')"
  [ "$status" -ne 0 ]
  run prompt_reason <<< "$(header 'task'; echo 'Not logged in. Run pi login.')"
  [ "$output" = "a login/auth prompt" ]
}

@test "pane_blocked_reason ignores a prompt scrolled above current work" {
  # The words appear, but ten lines of real work follow them, so the worker is
  # plainly not sitting on the prompt. Only the tail is examined.
  stub_cli tmux 'printf "%s\n" "Do you want to proceed?"; for i in 1 2 3 4 5 6 7 8 9 10; do echo "editing file-$i"; done'
  source_arkestra
  run pane_blocked_reason "%0"
  [ "$status" -ne 0 ]
}

@test "pane_blocked_reason is quiet when the pane cannot be read" {
  stub_cli tmux 'exit 1'
  source_arkestra
  run pane_blocked_reason "%0"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

# ---------------------------------------------------------------------------
# agents.conf round-trip
# ---------------------------------------------------------------------------
#
# The conf line is `<role> <harness> <model>`, and the MODEL IS THE REST OF THE
# LINE. Reading it as field 3 silently truncated any id containing a space —
# including agy's own default, the literal "agy default" — so a saved value
# reached the CLI as `--model agy`. PANES.md's reader always took the rest of
# the line; these tests pin the two to the same rule.

@test "a saved model survives a conf round-trip" {
  source_arkestra
  conf_set coding opencode "anthropic/claude-opus-4-8"
  [ "$(conf_harness coding)" = "opencode" ]
  [ "$(conf_get coding)" = "anthropic/claude-opus-4-8" ]
}

@test "a model id containing spaces is not truncated" {
  source_arkestra
  conf_set logs agy "agy default"
  [ "$(conf_harness logs)" = "agy" ]
  [ "$(conf_get logs)" = "agy default" ]
}

@test "a role that is not set has the default, and one that is set nothing of it" {
  source_arkestra
  DEFAULTS="$BATS_TEST_TMPDIR/defaults.conf"
  printf '# x\n\ncoding claude opus\neffort coding xhigh\nfallback coding codex high m 1\nfallback coding omp - m2\nimpl pi\n' > "$DEFAULTS"
  [ "$(harness_for coding) $(conf_get coding) $(effort_for coding)" = "claude opus xhigh" ]
  [ "$(fallbacks_for coding)" = $'codex high m 1\nomp - m2' ]
  [ "$(harness_for impl)" = pi ]; [ -z "$(conf_get impl)" ]      # as pi is set up
  # a part of it: the rest stays
  conf_effort coding low
  [ "$(harness_for coding) $(effort_for coding)" = "claude low" ]
  [ "$(fallbacks_for coding | wc -l | tr -d ' ')" = 2 ]
  # all of it: a fallback would send the task to a company that the user did not choose
  conf_effort coding default; conf_set coding opencode m1
  [ "$(harness_for coding) $(conf_get coding)" = "opencode m1" ]
  [ -z "$(effort_for coding)$(fallbacks_for coding)" ]
  # without the file, as next to a copy of the script alone
  DEFAULTS=/nonexistent; rm "$CONF"
  [ "$(harness_for git)" = claude ]; [ -z "$(conf_get git)$(fallbacks_for git)" ]
}

@test "setting one role leaves the others intact" {
  # Roles share prefixes (git/impl/coding), and conf_set rewrites the file by
  # filtering the old line out — a loose match would drop a sibling.
  source_arkestra
  conf_set git pi m1
  conf_set impl pi m2
  conf_set coding opencode m3
  conf_set git pi CHANGED
  [ "$(conf_get git)" = "CHANGED" ]
  [ "$(conf_get impl)" = "m2" ]
  [ "$(conf_get coding)" = "m3" ]
}

# ---------------------------------------------------------------------------
# how long a worker may be silent
# ---------------------------------------------------------------------------

@test "the silence limit fits what a CLI shows, and a setting beats it" {
  source_arkestra
  local out="$FAKE_HOME"
  limits impl "$out";                              [ "$L_STALL $L_LATE $L_SOON" = "600 600 90" ]
  echo codex > "$out/.view-impl"; limits impl "$out"; [ "$L_STALL $L_LATE $L_SOON" = "600 600 90" ]
  echo grok > "$out/.view-impl";  limits impl "$out"; [ "$L_STALL $L_LATE $L_SOON" = "90 45 90" ]
  ARKESTRA_STALL=20; limits impl "$out";           [ "$L_STALL $L_LATE $L_SOON" = "20 10 20" ]
  ARKESTRA_STALL=300; limits impl "$out";          [ "$L_STALL $L_LATE $L_SOON" = "300 150 90" ]
}

@test "a thinking worker is ended sooner than one that runs a command" {
  source_arkestra
  local out="$FAKE_HOME"
  echo grok > "$out/.view-impl"; echo '{"type":"thought","data":"hm"}' > "$out/impl.events.jsonl"
  limits impl "$out"
  run hang_verdict impl "$out" 89 0;  [ "$status" -ne 0 ]
  run hang_verdict impl "$out" 90 0;  [[ "$output" == "STALL: no sign of life"* ]]
  run hang_verdict impl "$out" 45 1;  [[ "$output" == TIMEOUT:* ]]
  echo '{"type":"tool_call","toolCallId":"a","kind":"execute","rawInput":{"command":"make test"}}' >> "$out/impl.events.jsonl"
  run hang_verdict impl "$out" 599 1; [ "$status" -ne 0 ]
  run hang_verdict impl "$out" 600 0; [[ "$output" == *"no result for 600s from: make test" ]] || false
  # it ended just after its silence was measured: that is no reason to end the worker
  local size; size=$(size_of "$out/impl.events.jsonl")
  run hang_verdict impl "$out" 600 0 "$size"; [ "$status" -eq 0 ]
  run hang_verdict impl "$out" 600 0 "$((size - 1))"; [ "$status" -ne 0 ]
}

@test "a role is known by its short and by its full name" {
  source_arkestra
  local r
  for r in $PRIORITY; do
    [ "$(role_name "$r")" != "$r" ] || { echo "no full name: $r"; false; }
    [ "$(role_id "$r")" = "$r" ]
    [ "$(role_id "$(role_name "$r")")" = "$r" ] || { echo "$r is not found by its full name"; false; }
    is_role "$r"
  done
  [ "$(role_id GIT-operator)" = git ]
  [ "$(role_id nobody)" = nobody ]
  for r in nobody "" "arch coding" "*" Architect; do if is_role "$r"; then echo "a role? $r"; false; fi; done
}

@test "every CLI has a name for the top of its pane" {
  source_arkestra
  local h
  for h in claude $ALL_HARNESSES; do [ "$(cli_name "$h")" != "$h" ] || { echo "$h"; false; }; done
  [ "$(pane_name arch codex)" = "Architect · Codex" ]
  [ "$(tab_name Orchestrator arch git)" = "Orchestrator + Architect + Git Operator" ]
}

@test "the folder on top of a pane is short, and says where it is" {
  source_arkestra
  mkdir -p "$FAKE_HOME/real"; ln -s real "$FAKE_HOME/link"
  local HOME="$FAKE_HOME/link" real; real=$(canonical_dir "$FAKE_HOME/real")
  [ "$(short_path "$HOME/projects/app")" = "~/projects/app" ]
  [ "$(short_path "$real/projects/app")" = "~/projects/app" ]      # git says where a link leads
  [ "$(short_path "$real")" = "~" ]
  [ "$(short_path "$HOME-other/app")" != "~-other/app" ]
  [ "$(short_path /srv/app)" = /srv/app ]
  [ "$(short_path $'/srv/a\tb\033c')" = /srv/abc ]
  [ "$(short_path "$real/projects/app/.worktrees/agents-12345678901")" = "…/app/.worktrees/agents-12345678901" ]
  local long; long=$(printf 'x%.0s' 1 2 3 4 5 6 7 8 9 10); long="$long$long$long$long$long$long$long$long$long$long"
  long=$(rex_title "$(pane_name lead agy)" "/srv/$long")
  [[ "$long" == "Arkestra Orchestrator · Antigravity · "*xxx ]] || { echo "$long"; false; }
  [ "${#long}" -le 128 ] || { echo "$long"; false; }                              # all that Rex takes
  HOME=/; [ "$(short_path /srv/app)" = /srv/app ]
  unset HOME; [ "$(short_path /srv/app)" = /srv/app ]
}

@test "the log adds up tokens and times, however narrow the pane was" {
  source_arkestra
  local out="$FAKE_HOME/out" n
  for n in 1 2; do
    mkdir -p "$out/log/$n"; echo "task $n" > "$out/log/$n/task"; echo "$((n * 14600))" > "$out/log/$n/tokens"
    printf '%s\n' impl codex m low 1000 12:00 > "$out/log/$n/who"; echo $((1000 + n * 60)) > "$out/log/$n/ended"
    printf '0\nfine\n' > "$out/log/$n/done"; printf '  DONE  8s\n  3 commands · 14k\n  tokens\n' > "$out/log/$n/out"
  done
  run runs "$out" total
  [[ "$output" == *"2 tasks: 2 done · 3m 0s of work · 44k tokens"* ]] || { echo "$output"; false; }
}

@test "a CLI with events has a translator, and the other way round" {
  source_arkestra
  local h t
  for h in $ALL_HARNESSES; do
    if grep -q "^def $h:" "$BATS_TEST_DIRNAME/../render.jq"; then t=yes; else t=no; fi
    if [ -n "$(harness_spec "$h" events m t)" ]; then
      [ "$t" = yes ] || { echo "no translator for $h"; return 1; }
      # same command, plus the switch: it must still carry the model and the task
      case "$(harness_spec "$h" events MODEL TASK)" in *"$h "*MODEL*TASK*|*"$h "*TASK*MODEL*|ARKESTRA_*MODEL*" $h "*TASK*) : ;; *) echo "$h"; return 1 ;; esac
      has_view "$h"
    else [ "$t" = no ] || { echo "$h has a translator but no events"; return 1; }; fi
  done
}

# ---------------------------------------------------------------------------
# how the CLIs report their steps
# ---------------------------------------------------------------------------

@test "opencode works in a server of its own, where it has that choice" {
  source_arkestra
  # its shared background service would go on after the worker was stopped
  stub_cli opencode 'echo "  --auto"; echo "  --standalone   Run with a private server"'
  [[ "$(harness_spec opencode worker m t)" == *"opencode run --standalone "* ]] || false
  [[ "$(harness_spec opencode events m t)" == *" --standalone "*"--format json"* ]] || false
  stub_cli opencode 'echo "  --auto"'
  [[ "$(harness_spec opencode worker m t)" != *standalone* ]] || false
}

@test "what pi repeats is not kept, and its exit code is" {
  source_arkestra
  stub_cli pi 'echo "{\"type\":\"message_update\",\"x\":1}"; echo "{\"type\":\"tool_execution_update\"}"; echo "{\"type\":\"agent_end\"}"; exit 3'
  run bash -c "$(harness_spec pi events m t)"
  [ "$status" -eq 3 ]
  [ "$output" = '{"type":"agent_end"}' ]
}

@test "every CLI but the lead's has a step view" {
  source_arkestra
  local h
  for h in $ALL_HARNESSES; do
    [ -n "$(harness_spec "$h" events m t)" ] || { echo "$h has none"; return 1; }
    [ -s "$BATS_TEST_DIRNAME/fixtures/$h.jsonl" ] || { echo "no recording of $h"; return 1; }
  done
}
