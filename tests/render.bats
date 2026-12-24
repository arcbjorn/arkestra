#!/usr/bin/env bats
#
# THE STEP VIEW: events of an agent CLI -> lines a person can follow (render.jq)
#
# fixtures/<cli>.jsonl are real runs of the CLIs, shortened, without IDs and local paths
# (opencode, pi, dsh and Kimi with a scripted model behind them, so that all do the
# same job, with a failing command, read and edit in it); fixtures/<cli>.txt is what they
# should look like. After a deliberate change of the view, `UPDATE=1 bats tests/render.bats`
# saves the new look there: read the diff.

load helpers

FIX="${BATS_TEST_DIRNAME}/fixtures"
setup() { arkestra_setup; source_arkestra; command -v jq >/dev/null 2>&1 || need jq; }
teardown() { arkestra_teardown; }

# view <cli> [cols] [color] — the pane, with the clock set to zero
view() {
  jq -nRj --arg mode view --arg cli "$1" --arg ws /ws --argjson cols "${2:-80}" --argjson color "${3:-0}" \
    --arg role coding --arg model m1 --arg app "" --arg task "Do the steps in order." -f "$BATS_TEST_DIRNAME/../render.jq" \
    | sed -E 's/^  [0-9]:[0-9]{2} /  0:00 /; s/^(  DONE  )[^ ]+/\10s/'
}
result() { render result "$1" /ws | head -2; }      # how it ended, and the summary
ran() { render result "$1" /ws | sed -n 3p; }        # the checks it ran by itself
answer() { render result "$1" /ws | sed 1,4d; }      # its last message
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
        --arg role r --arg model m --arg app "" --arg task t -f "$BATS_TEST_DIRNAME/../render.jq" > "$f" 3>&- &
  local view=$!
  within 2 grep -q "npm test" "$f"
  ! grep -q " ok" "$f"
  wait "$view"                                      # by itself it would wait for the clock of bats too
  grep -Eq "npm test +ok [23]" "$f"
}

@test "the answer is the whole last message, and only that" {
  run answer codex < <(said "I will look first."; echo "$RUNS"; echo "$RAN"; said $'Two findings:\n\n1. a.js:3 is `wrong`\n2. b.js too\n\nSUMMARY: two findings'; echo "$ENDS")
  [ "$output" = $'Two findings:\n\n1. a.js:3 is `wrong`\n2. b.js too\n\nSUMMARY: two findings' ] || { echo "$output"; false; }
  run answer grok < <(echo '{"type":"text","data":"I will look."}'; echo '{"type":"tool_call","toolCallId":"r","kind":"read","rawInput":{"target_file":"/ws/a"}}'
    echo '{"type":"text","data":"All "}'; echo '{"type":"text","data":"fine."}'; echo '{"type":"end","stopReason":"end_turn"}')
  [ "$output" = "All fine." ] || { echo "$output"; false; }
}

# shell <command> <exit code> — a command as Codex reports it
shell() {
  jq -nc --arg c "$1" --argjson x "$2" '{id: "a", type: "command_execution", command: $c, exit_code: $x, aggregated_output: ""}
    | {type: "item.started", item: .}, {type: "item.completed", item: .}'
}

@test "tests and builds are told from other commands, with their result" {
  local cmd code want got
  while IFS='|' read -r cmd code want; do
    got=$(shell "${cmd//%/|}" "$code" | ran codex)
    [ "$got" = "$want" ] || { echo "$cmd: got '$got', not '$want'"; return 1; }
  done <<'EOF'
npm test|0|npm test ok
/bin/zsh -lc 'npm test'|1|npm test FAILED
make check >/dev/null 2>&1|1|make check FAILED
go vet ./... && go test ./...|0|go vet ./... && go test ./... ok
npm test % tail -5|0|npm test, result not known
npm test; git status|0|npm test, result not known
npm test %% true|0|npm test, result not known
cat tests/run.sh|0|
rg "npm test" README.md|0|
git commit -m "test: add a spec"|0|
echo "running the test"|0|
npm install jest|0|
npm ci|0|
EOF
}

@test "a check from before the last edit is not passed off as proof" {
  local edit='{"type":"item.completed","item":{"id":"f","type":"file_change","status":"completed","changes":[{"path":"/ws/a.js","kind":"update"}]}}'
  [ "$( (echo "$edit"; echo "$RUNS"; echo "$RAN") | ran codex)" = "npm test ok" ]
  [ "$( (echo "$RUNS"; echo "$RAN"; echo "$edit") | ran codex)" = "npm test ok (before the last edit)" ]
  [ "$( (echo "$RUNS"; echo "$RAN"; shell "sed -i '' s/a/b/ a.js" 0) | ran codex)" = "npm test ok (before the last edit)" ]
  # notes and an edit that failed change nothing
  [ "$( (echo "$RUNS"; echo "$RAN"; echo "${edit//a.js/a.md}") | ran codex)" = "npm test ok" ]
  local call='{"role":"assistant","tool_calls":[{"id":"%s","function":{"name":"%s","arguments":"%s"}}]}\n'
  [ "$( (printf "$call" a Bash '{\"command\":\"npm test\"}'; echo '{"role":"tool","tool_call_id":"a","content":"fine"}'
         printf "$call" b Edit '{\"path\":\"a.js\"}'; echo '{"role":"tool","tool_call_id":"b","content":"old_string not found in a.js"}') | ran kimi)" = "npm test ok" ]
  # the last outcome counts
  [ "$( (shell "npm test" 1; echo "$edit"; shell "npm test" 0) | ran codex)" = "npm test ok" ]
}

@test "the tokens are told as a number, added up where a CLI tells them step by step" {
  local cli n
  for cli in codex grok opencode pi claude dsh; do
    n=$(render result "$cli" /ws < "$FIX/$cli.jsonl" | sed -n 4p)
    [ "$n" -gt 1000 ] || { echo "$cli: $n"; false; }
  done
  [ "$n" = 16120 ] || { echo "$n"; false; }                 # dsh: 13 steps with 1240 each
  [ -z "$(render result kimi /ws < "$FIX/kimi.jsonl" | sed -n 4p)" ]      # it does not say
}

@test "the end of an attempt is not the end of oh my pi's run" {
  local said='{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"SUMMARY: ok"}],"stopReason":"stop"}}'
  local end='{"type":"agent_end","isTerminal":LAST,"messages":[{"role":"assistant","content":[],"stopReason":"stop"}]}'
  run result omp <<< "$said"$'\n'"${end/LAST/false}"
  [ "$output" = fail ] || { echo "$output"; false; }
  run result omp <<< "$said"$'\n'"${end/LAST/false}"$'\n'"${end/LAST/true}"
  [ "$output" = $'ok\nok' ] || { echo "$output"; false; }
}

@test "every CLI's reason for a failure is found" {
  local cli event want
  while IFS='|' read -r cli event want; do
    run result "$cli" <<< "$event"
    [ "$output" = $'fail\n'"$want" ] || { echo "$cli: $output"; return 1; }
  done <<'EOF'
opencode|{"type":"error","error":{"type":"provider.auth","message":"This API key has expired. Create a new one.","status":401}}|This API key has expired. Create a new one.
opencode|{"type":"step_finish","part":{"reason":"length","tokens":{"input":1,"output":1}}}|stopped before it was finished (length)
pi|{"type":"agent_end","willRetry":false,"messages":[{"role":"assistant","content":[],"stopReason":"error","errorMessage":"No API key for provider: openai"}]}|No API key for provider: openai
dsh|{"type":"final","reason":{"kind":"error","error":{"code":"MISSING_CREDENTIAL","message":"no API key\nmore"}},"text":""}|no API key
dsh|{"type":"final","reason":{"kind":"aborted"},"text":""}|stopped before it was finished
dsh|{"type":"error","message":"unknown option"}|unknown option
omp|{"type":"agent_end","isTerminal":true,"messages":[{"role":"assistant","content":[],"stopReason":"error","errorMessage":"429 5-hour usage limit reached."}]}|429 5-hour usage limit reached.
claude|{"type":"result","subtype":"success","is_error":true,"result":"Not logged in · Please run /login"}|Not logged in · Please run /login
claude|{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["it broke\nhere"]}|it broke
claude|{"type":"result","subtype":"error_max_turns","is_error":true}|stopped before it was finished (error_max_turns)
claude|{"type":"result","subtype":"success","is_error":false,"stop_reason":"max_tokens","result":"half a"}|stopped before it was finished (max_tokens)
EOF
  # pi tries again after some errors, and then its answer counts
  run result pi < <(echo '{"type":"message_end","message":{"role":"assistant","content":[],"stopReason":"error","errorMessage":"busy"}}'
    echo '{"type":"agent_end","willRetry":true,"messages":[{"role":"assistant","stopReason":"error"}]}'
    echo '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"SUMMARY: fine"}],"stopReason":"stop"}}'
    echo '{"type":"agent_end","willRetry":false,"messages":[{"role":"assistant","stopReason":"stop"}]}')
  [ "$output" = $'ok\nfine' ] || { echo "$output"; false; }
  # its context was full: that ends with an error first, and then it goes on in a shorter one
  run result pi < <(echo '{"type":"agent_end","willRetry":false,"messages":[{"role":"assistant","stopReason":"error","errorMessage":"prompt is too long"}]}'
    echo '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"SUMMARY: fine"}],"stopReason":"stop"}}'
    echo '{"type":"agent_end","willRetry":false,"messages":[{"role":"assistant","stopReason":"stop"}]}')
  [ "$output" = $'ok\nfine' ] || { echo "$output"; false; }
}

@test "what a helper of Claude does is shown, what it says is not" {
  local call='{"type":"assistant","parent_tool_use_id":%s,"message":{"content":[{"type":"tool_use","id":"%s","name":"%s","input":%s}]}}\n'
  local back='{"type":"user","parent_tool_use_id":%s,"message":{"content":[{"type":"tool_result","tool_use_id":"%s","is_error":%s,"content":"%s"}]}}\n'
  run view claude < <(
    printf "$call" null a Agent '{"description":"Look at the tests","prompt":"..."}'
    echo '{"type":"user","parent_tool_use_id":"a","message":{"content":[{"type":"text","text":"the long task"}]}}'
    printf "$call" '"a"' b Bash '{"command":"npm test"}'; printf "$back" '"a"' b true 'Exit code 3\nError: no'
    echo '{"type":"assistant","parent_tool_use_id":"a","message":{"content":[{"type":"text","text":"words of the helper"}]}}'
    printf "$call" '"a"' c SubagentHandback '{"message":"its report"}'; printf "$back" '"a"' c false delivered
    printf "$back" null a false 'delivered to you'
    echo '{"type":"system","subtype":"api_retry","attempt":1,"max_retries":10,"error":"rate_limit"}'
    echo '{"type":"assistant","parent_tool_use_id":null,"message":{"content":[{"type":"text","text":"SUMMARY: it fails"}]}}'
    echo '{"type":"result","subtype":"success","is_error":false,"result":"SUMMARY: it fails"}')
  [[ "$output" == *"tool   Agent Look at the tests"*"run    npm test "*"exit 3"*"Error: no"*"done   Agent Look at the tests "*"ok"*"(rate limit), trying again: 1 of 10"*"it fails"* ]] || { echo "$output"; false; }
  [[ "$output" != *"words of"* && "$output" != *"long task"* && "$output" != *Handback* && "$output" != *"its report"* ]] || { echo "$output"; false; }
}

@test "a check that was refused did not run" {
  run ran claude < <(echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"a","name":"Bash","input":{"command":"npm test"}}]}}'
    echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"a","is_error":true,"content":"Permission for this tool use was denied. It requires approval"}]}}')
  [ -z "$output" ] || { echo "$output"; false; }
  local declined='{"type":"item.completed","item":{"id":"c","type":"command_execution","command":"npm test","aggregated_output":"","exit_code":-1,"status":"declined"}}'
  [ -z "$( (echo "$RUNS"; echo "$declined") | ran codex)" ]
}

@test "a step that opencode has not named yet counts as work" {
  local begins='{"type":"step_start","part":{"type":"step-start"}}' ends='{"type":"step_finish","part":{"reason":"tool-calls","tokens":{}}}'
  [[ "$(echo "$begins" | state opencode)" == *opencode* ]] || false
  [ -z "$( (echo "$begins"; echo "$ends") | state opencode)" ]
}

@test "the plan is shown, not the tool that keeps it" {
  run view grok < <(echo '{"type":"tool_call","toolCallId":"p","kind":"plan","toolName":"todo_write","rawInput":{}}'
    echo '{"type":"plan","entries":[{"content":"Look around","status":"completed"},{"content":"Fix it","status":"in_progress"},{"content":"Test it","status":"pending"}]}'
    echo '{"type":"tool_call_update","toolCallId":"p","status":"completed"}')
  [[ "$output" == *"plan   2/3  Fix it"* ]] || { echo "$output"; false; }
  [[ "$output" != *todo_write* && "$output" != *" done "* ]] || { echo "$output"; false; }
}

@test "an edit is one line, and a file is named once in a row" {
  run view grok < <(
    for i in 1 2 3; do echo "{\"type\":\"tool_call\",\"toolCallId\":\"r$i\",\"kind\":\"read\",\"rawInput\":{\"target_file\":\"/ws/a.js\"}}"; done
    echo '{"type":"tool_call","toolCallId":"e","kind":"edit","rawInput":{"file_path":"/ws/a.js"}}'
    echo '{"type":"tool_call","toolCallId":"x","kind":"execute","rawInput":{"command":"ls"}}'
    echo '{"type":"tool_call_update","toolCallId":"e","status":"completed","content":[{"type":"diff","path":"/ws/a.js","oldText":"a\n","newText":"a\nb\n"}]}')
  [ "$(grep -c 'read ' <<< "$output")" = 1 ] || { echo "$output"; false; }
  [[ "$output" != *"a.js, a.js"* ]] || { echo "$output"; false; }
  [ "$(grep -c 'edit ' <<< "$output")" = 1 ] || { echo "$output"; false; }
  [[ "$output" == *"edit   a.js"*"+1"* ]] || { echo "$output"; false; }
}

@test "a Rex tab is told the current step, other panes are not" {
  local esc events; esc=$(printf '\033')
  events=$(echo '{"type":"item.completed","item":{"id":"t","type":"todo_list","items":[{"text":"a","completed":true},{"text":"b","completed":false}]}}'; echo "$RUNS")
  refute grep -q 7501 <(view codex 80 1 <<< "$events")
  jq -nRj --arg mode view --arg cli codex --arg ws /ws --argjson cols 80 --argjson color 0 --arg role impl --arg model m \
    --arg app codex --arg task t -f "$BATS_TEST_DIRNAME/../render.jq" <<< "$events" > "$FAKE_HOME/seen"
  grep -qF "${esc}]7501;state=working:app=codex:msg=$(printf 'impl 2/2: npm test' | base64)${esc}" "$FAKE_HOME/seen"
}

@test "agy says itself that a run failed, or a step" {
  run result agy <<< '{"event":"result","result":{"status":"ERROR","response":"","error":"model x is not recognized\nAvailable models:"}}'
  [ "$output" = $'fail\nmodel x is not recognized' ] || { echo "$output"; false; }
  run view agy < <(echo '{"event":"step_update","step_update":{"step_index":3,"state":"ACTIVE","step_type":"tool","tool_name":"read_file","tool_info":{"parameters":{"Path":"/ws/none.js"}}}}'
    echo '{"event":"step_update","step_update":{"step_index":3,"state":"ERROR","step_type":"tool","tool_name":"read_file","tool_info":{"parameters":{"Path":"/ws/none.js"}}}}')
  [[ "$output" == *"read   none.js"*"failed"* ]] || { echo "$output"; false; }
}
