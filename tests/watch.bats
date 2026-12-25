#!/usr/bin/env bats
#
# THE WATCHDOG'S JUDGMENT: does it work, hang, or wait for a human? (lib/watch.sh)
#
# Both multiplexers tell watch_judge what they see, and it decides. So the cases can be tested
# here with a clock of our own: an hour of silence takes no time. That the two halves tell it the
# right things, and do what it says, is for the whole runs in integration.bats and rex.bats.

load helpers

setup() {
  arkestra_setup; source_arkestra
  OUT="$FAKE_HOME/.agent-out"; mkdir "$OUT"
  SCREEN="working"
  begin
}
teardown() { arkestra_teardown; }

# begin [<cli>] — a run starts at second 0, with a CLI that reports events or, without one, with
# one that only fills its pane
begin() {
  rm -f "$OUT"/.view-impl "$OUT"/.who-impl "$OUT"/.checking-impl
  SHOWN=""
  [ -z "${1:-}" ] || { echo "$1" > "$OUT/.view-impl"; : > "$OUT/impl.events.jsonl"; }
  watch_begin impl "$OUT" 0
}
screen() { printf '%s\n' "$SCREEN"; }
# at <second> <what it looks like> [<what the program asks>] — the watchdog looks. With events
# another look means that there are more of them.
at() {
  local looks="$2"
  if [ -f "$OUT/.view-impl" ]; then
    [ "$2" = "$SHOWN" ] || echo '{"type":"thought","data":"hm"}' >> "$OUT/impl.events.jsonl"
    SHOWN="$2"; looks=$(size_of "$OUT/impl.events.jsonl")
  fi
  watch_judge "$1" "$looks" "${3:-}" screen
}
goes_on() { [ -z "$W_END" ] && [ -z "$W_ASKS" ] || { echo "should go on, but: end '$W_END' asks '$W_ASKS'"; return 1; }; }
ends() { case "$W_END" in "$1"*) [ -z "$W_ASKS" ] ;; *) echo "should end with $1, but: '$W_END' asks '$W_ASKS'"; return 1 ;; esac; }
asks() { [ "$W_ASKS" = "$1" ] && [ -z "$W_END" ] || { echo "should ask '$1', but: '$W_ASKS' end '$W_END'"; return 1; }; }

# ---------------------------------------------------------------------------
# silence
# ---------------------------------------------------------------------------

@test "a worker that shows something new is never ended, however long it takes" {
  local t
  for t in 100 500 1000 1500 90000; do at "$t" "picture $t"; goes_on; done
}

@test "silence ends it at the limit, not a second before" {
  at 0 a;   goes_on
  at 599 a; goes_on
  at 600 a; ends "STALL: no sign of life for 600s"
}

@test "each sign of life starts the silence again" {
  at 0 a; at 599 b; goes_on
  at 1198 b; goes_on
  at 1199 b; ends "STALL: no sign of life for 600s"
}

@test "a CLI that thinks aloud has less time, and past the cap half of that" {
  begin grok
  at 0 0; at 89 0; goes_on
  at 90 0; ends "STALL: no sign of life for 90s"
  # the cap is 300 seconds
  begin grok
  at 0 0; at 280 5; at 299 5; goes_on
  at 324 5; goes_on
  at 325 5; ends "TIMEOUT: exceeded 300s cap and quiet 45s"
}

@test "a command that runs has a limit of its own" {
  begin grok
  at 0 a
  echo '{"type":"tool_call","toolCallId":"a","kind":"execute","rawInput":{"command":"make test"}}' >> "$OUT/impl.events.jsonl"
  at 1 a; at 600 a; goes_on
  at 601 a; ends "STALL: no result for 600s from: make test"
}

@test "events that came while it was looking count" {
  begin grok
  local size
  at 0 a; size=$(size_of "$OUT/impl.events.jsonl")
  echo '{"type":"thought","data":"well"}' >> "$OUT/impl.events.jsonl"
  watch_judge 90 "$size" "" screen; goes_on
  at 92 a; goes_on
  at 182 a; ends "STALL: no sign of life for 90s"
}

@test "a check after the run is a sign of life, and has the limit of a command" {
  begin grok
  at 0 a; at 80 a
  echo "make test" > "$OUT/.checking-impl"
  at 85 a; goes_on
  at 684 a; goes_on
  at 685 a; ends "STALL: no result for 600s from: make test"
}

@test "the strict cap ends it at work and at a prompt" {
  ARKESTRA_HARD_STRICT=1
  begin; at 299 a; goes_on
  at 300 b; ends "TIMEOUT: exceeded the 300s cap"
  begin; at 299 a "a question"; asks "a question"
  at 300 b "a question"
  [ "$W_END" = "TIMEOUT: exceeded the 300s cap" ]
}

@test "the settings for silence and cap are used" {
  ARKESTRA_STALL=20 ARKESTRA_TIMEOUT=50
  begin; at 0 a; at 19 a; goes_on
  at 20 a; ends "STALL: no sign of life for 20s"
  begin; at 0 a; at 45 b; at 54 b; goes_on
  at 55 b; ends "TIMEOUT: exceeded 50s cap and quiet 10s"
}

# ---------------------------------------------------------------------------
# waiting for a human
# ---------------------------------------------------------------------------

@test "silent at a prompt, it asks, and then has all the time in the world" {
  SCREEN="Do you want to proceed?"
  at 0 a; at 89 a; goes_on
  at 90 a; asks "a permission prompt"
  [ "$W_QUIET" = 90 ]
  at 90000 a; asks "a permission prompt"
}

@test "once the prompt is answered the silence begins anew" {
  SCREEN="Do you want to proceed?"
  at 0 a; at 90 a; asks "a permission prompt"
  SCREEN="working"
  at 5000 b; goes_on
  at 5599 b; goes_on
  at 5600 b; ends "STALL: no sign of life for 600s"
}

@test "a prompt is seen before a run is ended, also where the limits are short" {
  # past the cap half the limit is enough, and nobody has looked at the screen by then
  ARKESTRA_STALL=60 ARKESTRA_TIMEOUT=10
  begin; SCREEN="Continue? [y/N]"
  at 0 a; at 29 a; goes_on
  at 30 a; asks "a yes/no prompt"
}

@test "with events nobody reads the screen, which shows only our own steps" {
  begin codex
  SCREEN="Do you want to proceed?"
  at 0 5; at 599 5; goes_on
  at 600 5; ends STALL
}

@test "a screen that cannot be read is no prompt" {
  screen() { return 1; }
  at 0 a; at 90 a; goes_on
  at 600 a; ends STALL
}

@test "what the program itself says counts at once, and its time stands still" {
  begin codex
  at 1 5 "login: which account?"; asks "login: which account?"
  at 90000 5 "login: which account?"; asks "login: which account?"
  at 90002 5; goes_on
  at 90601 5; goes_on
  at 90602 5; ends "STALL: no sign of life for 600s"
}

@test "the program's word replaces what was read from the screen" {
  SCREEN="Continue? [y/N]"
  at 0 a; at 90 a; asks "a yes/no prompt"
  at 92 a "permission: run make"; asks "permission: run make"
  SCREEN="working"
  at 94 a; goes_on
}

# ---------------------------------------------------------------------------
# another CLI takes the task over
# ---------------------------------------------------------------------------

@test "whoever takes over gets the whole time, and the limits of its own CLI" {
  begin grok
  at 0 5; at 80 5; goes_on
  refute watch_new_cli 80
  printf 'codex\nm\n\n' > "$OUT/.who-impl"; echo codex > "$OUT/.view-impl"
  watch_new_cli 80
  [ "$W_CLI" = codex ]
  at 80 5; goes_on
  at 679 5; goes_on
  at 680 5; ends "STALL: no sign of life for 600s"
  # it is new only once
  refute watch_new_cli 681
}

@test "the strict cap is for the whole run, whoever does it" {
  ARKESTRA_HARD_STRICT=1
  begin grok; at 0 5
  printf 'codex\nm\n\n' > "$OUT/.who-impl"
  watch_new_cli 200
  at 299 6; goes_on
  at 300 7; ends "TIMEOUT: exceeded the 300s cap"
}

@test "nothing is left of the run before" {
  SCREEN="Continue? [y/N]"
  at 0 a; at 90 a; asks "a yes/no prompt"
  begin
  goes_on
  at 90 a; goes_on
}

# ---------------------------------------------------------------------------
# is it a prompt?
# ---------------------------------------------------------------------------
#
# A WEDGED worker (retry it) and one at a prompt (go and answer it) look the same from afar.
# prompt_reason reads the END of the text, where a prompt always is.

@test "common prompts have a name" {
  is() { run prompt_reason <<< "$1"; [ "$output" = "$2" ] || { echo "$1: $output"; return 1; }; }
  is "Do you want to proceed?" "a permission prompt"
  is "Do you trust the contents of this directory?" "a trust-this-directory prompt"
  is "Continue? [y/N]" "a yes/no prompt"
  is "Press enter to continue" "a confirmation prompt"
  is "Please login to continue" "a login/auth prompt"
  is "Update available! Update now" "an update prompt"
}

@test "ordinary work and an empty screen are none" {
  refute prompt_reason <<< "refactoring the parser module"
  refute prompt_reason <<< ""
  # the words are there, but work goes on below them
  refute prompt_reason <<< "Do you want to proceed?
$(seq -f 'editing file-%g' 10)"
}

@test "work about logins and prompts is not taken for one" {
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

# ---------------------------------------------------------------------------
# the parts it is made of
# ---------------------------------------------------------------------------

@test "the silence limit fits what a CLI shows, and a setting beats it" {
  local out="$FAKE_HOME"
  limits impl "$out";                              [ "$L_STALL $L_LATE $L_SOON" = "600 600 90" ]
  echo codex > "$out/.view-impl"; limits impl "$out"; [ "$L_STALL $L_LATE $L_SOON" = "600 600 90" ]
  echo grok > "$out/.view-impl";  limits impl "$out"; [ "$L_STALL $L_LATE $L_SOON" = "90 45 90" ]
  ARKESTRA_STALL=20; limits impl "$out";           [ "$L_STALL $L_LATE $L_SOON" = "20 10 20" ]
  ARKESTRA_STALL=300; limits impl "$out";          [ "$L_STALL $L_LATE $L_SOON" = "300 150 90" ]
}

@test "a thinking worker is ended sooner than one that runs a command" {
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
