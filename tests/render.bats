#!/usr/bin/env bats
#
# THE STEP VIEW: events of an agent CLI -> lines a person can follow (render.jq)
#
# fixtures/<cli>.jsonl are real runs of the CLIs, shortened, without IDs and local
# paths; fixtures/<cli>.txt is what they should look like. After a deliberate change
# of the view, `UPDATE=1 bats tests/render.bats` saves the new look there: read the diff.

load helpers

FIX="${BATS_TEST_DIRNAME}/fixtures"
setup() { arkestra_setup; source_arkestra; command -v jq >/dev/null 2>&1 || need jq; }
teardown() { arkestra_teardown; }

# view <cli> [cols] [color] — the pane, with the clock set to zero
view() {
  jq -nRj --arg mode view --arg cli "$1" --arg ws /ws --argjson cols "${2:-80}" --argjson color "${3:-0}" \
    --arg role coding --arg model m1 --arg task "Do the steps in order." -f "$BATS_TEST_DIRNAME/../render.jq" \
    | sed -E 's/^  [0-9]:[0-9]{2} /  0:00 /; s/^(  DONE  )[^ ]+/\10s/'
}
result() { render result "$1" /ws; }
state() { render state "$1" /ws; }
said() { printf '{"type":"item.completed","item":{"id":"m","type":"agent_message","text":%s}}\n' "$(printf '%s' "$1" | jq -Rs .)"; }

@test "real runs of every CLI look as they should" {
  local f cli
  for f in "$FIX"/*.jsonl; do
    cli=$(basename "$f" .jsonl)
    [ -z "${UPDATE:-}" ] || view "$cli" < "$f" > "$FIX/$cli.txt"
    diff -u "$FIX/$cli.txt" <(view "$cli" < "$f") || { echo "$cli looks different"; return 1; }
  done
}

@test "nothing is wider than the pane, down to 40 columns" {
  local f cli w
  for f in "$FIX"/*.jsonl; do
    cli=$(basename "$f" .jsonl)
    for w in 40 56 100; do
      # code in an answer is left alone, so leave that out (it is indented by 4)
      view "$cli" "$w" < "$f" | grep -v '^    ' | jq -R -e --argjson w "$w" 'select(length > $w)' \
        && { echo "$cli is too wide at $w"; return 1; }
    done
  done
  true
}

@test "color changes no text, and off means off" {
  local esc; esc=$(printf '\033')
  ! view grok < "$FIX/grok.jsonl" | grep -q "$esc"
  view grok 80 1 < "$FIX/grok.jsonl" | grep -q "$esc"
  diff <(view grok 80 1 < "$FIX/grok.jsonl" | sed "s/$esc\[[0-9;]*m//g" | sed -E 's/^  [0-9]:[0-9]{2} /  0:00 /; s/^(  DONE  )[^ ]+/\10s/') "$FIX/grok.txt"
}

@test "the result is the last summary, or else the last line" {
  run result codex < <(said "SUMMARY: too early"; said $'Done.\n**SUMMARY:** fixed `a.js`'; echo "$ENDS")
  [ "$output" = $'ok\nfixed `a.js`' ] || { echo "$output"; return 1; }
  run result codex < <(said $'First.\nLast words.'; echo "$ENDS")
  [ "$output" = $'ok\nLast words.' ]
}

@test "a run that failed, stopped or said nothing is a failure" {
  run result codex < <(said "Working on it"; echo '{"type":"turn.failed","error":{"message":"usage limit reached"}}')
  [ "$output" = $'fail\nusage limit reached' ]
  run result grok <<< '{"type":"error","message":"unknown model"}'
  [ "$output" = $'fail\nunknown model' ]
  run result codex <<< "$ENDS"
  [[ "$output" == $'fail\nEMPTY:'* ]]
  run result codex <<< "$(said "Working on it")"        # the stream broke off
  [ "$output" = fail ]
  run result codex < /dev/null
  [ "$output" = fail ]
}

@test "a run that ends after a step, without a word, is unfinished" {
  # "I will run the tests now", the tests, the end: that used to count as the answer
  run result codex < <(said "I will run the tests now."; echo "$RUNS"; echo "$RAN"; echo "$ENDS")
  [[ "$output" == $'fail\nUNFINISHED:'*"npm test"*"I will run the tests now." ]] || { echo "$output"; false; }
  run view codex < <(said "I will run the tests now."; echo "$RUNS"; echo "$RAN"; echo "$ENDS")
  [[ "$output" == *"FAILED"*"UNFINISHED"* ]] || { echo "$output"; false; }
  # the summary was there already, or an answer follows, or it only ticked off its list
  run result codex < <(said "SUMMARY: all fixed"; echo "$RUNS"; echo "$RAN"; echo "$ENDS")
  [ "$output" = $'ok\nall fixed' ]
  run result codex < <(said "I will run the tests now."; echo "$RUNS"; echo "$RAN"; said "They pass."; echo "$ENDS")
  [ "$output" = $'ok\nThey pass.' ]
  run result codex < <(said "They pass."; echo '{"type":"item.completed","item":{"id":"t","type":"todo_list","items":[{"text":"a","completed":true}]}}'; echo "$ENDS")
  [ "$output" = $'ok\nThey pass.' ]
}

@test "Grok stopping at a limit is a failure, whatever it said before" {
  local text='{"type":"text","data":"Now the second half."}'
  run result grok < <(echo "$text"; echo '{"type":"max_turns_reached"}'; echo '{"type":"end","stopReason":"end_turn"}')
  [[ "$output" == $'fail\nstopped at the limit of turns'* ]] || { echo "$output"; false; }
  run result grok < <(echo "$text"; echo '{"type":"end","stopReason":"max_tokens"}')
  [[ "$output" == $'fail\n'*"max_tokens"* ]] || { echo "$output"; false; }
  run result grok < <(echo "$text"; echo '{"type":"end","stopReason":"end_turn"}')
  [ "$output" = $'ok\nNow the second half.' ]
}

@test "a warning along the way does not fail the run" {
  run result codex < <(echo '{"type":"error","message":"Reconnecting... 1/5"}'; said "SUMMARY: fine"; echo "$ENDS")
  [ "$output" = $'ok\nfine' ]
}

@test "a reason is one only if nothing followed it" {
  # a harmless warning is no reason at all, and an error that was got over neither
  run result codex <<< '{"type":"item.completed","item":{"type":"error","message":"no metadata for model"}}'
  [ "$output" = fail ]
  run result codex < <(echo '{"type":"error","message":"Reconnecting... 1/5"}'; echo "$RUNS")
  [ "$output" = fail ]
  run result codex < <(echo "$RUNS"; echo '{"type":"error","message":"stream disconnected"}')
  [ "$output" = $'fail\nstream disconnected' ]
}

@test "a long path keeps its file name" {
  local p; p="/far/away/$(printf 'deep/%.0s' $(seq 1 20))name.js"
  run view grok < <(echo "{\"type\":\"tool_call\",\"toolCallId\":\"r\",\"kind\":\"read\",\"rawInput\":{\"target_file\":\"$p\"}}")
  [[ "$output" == *"read   …"*"/name.js"* ]] || { echo "$output"; return 1; }
}

@test "the command in progress is known until it ends" {
  [ "$(state codex <<< "$RUNS")" = "npm test" ]
  [ -z "$(state codex <<< "$RUNS"$'\n'"$RAN")" ]
  # reading a file is not a command that may take long
  [ -z "$(state grok <<< '{"type":"tool_call","toolCallId":"r","kind":"read","rawInput":{"target_file":"/ws/a"}}')" ]
}

@test "broken lines and unknown events are skipped" {
  run result codex < <(echo 'npm warn something'; echo '{"type":'; echo '[]'; echo 7; echo null
    echo '{"type":"item.completed"}'; echo '{"type":"item.completed","item":{"type":"brand_new"}}'
    said "SUMMARY: still here"; echo "$ENDS")
  [ "$output" = $'ok\nstill here' ] || { echo "$output"; return 1; }
}

@test "what a worker prints cannot steer the terminal" {
  local esc; esc=$(printf '\033')
  run view codex < <(said "$(printf 'red \033[31mtext\033[0m \033]0;title\007 \033[2J end\rx')"; echo "$ENDS")
  [[ "$output" != *"$esc"* ]]
  [[ "$output" == *"red text"* ]]
  [[ "$output" != *"title"* ]]
}

@test "a failed command shows why, not the code it printed" {
  local e='{"type":"item.completed","item":{"id":"c","type":"command_execution","command":"/bin/zsh -lc '"'cat a.js && npm test'"'","aggregated_output":"import assert from x;\nfunction fail() {\n12 passed\nError: expected 2, got 3\n","exit_code":1,"status":"failed"}}'
  run view codex <<< "$e"
  [[ "$output" == *"cat a.js && npm test"*"exit 1"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"Error: expected 2, got 3"* ]]
  [[ "$output" != *"import assert"* ]]
}

@test "a step is visible while it runs, before its result" {
  # the view must not hold lines back: read it while the events are still coming
  local f="$FAKE_HOME/seen"
  ( echo "$RUNS"; sleep 3; echo "$RAN" ) \
    | jq -nRj --unbuffered --arg mode view --arg cli codex --arg ws /ws --argjson cols 80 --argjson color 0 \
        --arg role r --arg model m --arg task t -f "$BATS_TEST_DIRNAME/../render.jq" > "$f" 3>&- &
  within 2 grep -q "npm test" "$f"
  ! grep -q " ok" "$f"
  wait
  grep -Eq "npm test +ok [23]" "$f"
}
