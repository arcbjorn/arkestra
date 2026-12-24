# render.jq — turn the event stream of an agent CLI into lines a person can follow.
#
#   cli --json ... | jq -nRj --unbuffered ARGS -f render.jq        (see render() in arkestra.sh)
#
# $mode  view    the pane: header, one line per step, a closing card
#        result  after the run: "ok" or "fail", a one-line summary (empty if unknown), the
#                checks it ran, and from line 4 on its answer in full
#        state   during the run: the command in progress, or nothing
#        now     during the run: the last thing it began to do
# $cli   whose events these are; each CLI has a translator below
# $ws    the workspace, cut off the front of paths
# $cols  width of the pane      $color  1 or 0      $role $model $task  for the header
# $app   in a Rex pane, the name of the program for its status; otherwise empty
#
# Two rules for the view. It only ever APPENDS: redrawing makes a terminal flicker
# and jump while somebody is reading. A step is shown when it STARTS, and its
# result is added to the same line, so a long command is visible while it runs. (An
# edit is over in no time and gets its line when it ends.)
#
# Tested with jq 1.7. arkestra tries it before relying on it, and otherwise shows the
# CLI's own output.

# ---- text ---------------------------------------------------------------------
def paint($code; $s): if $color == 1 then "\u001b[\($code)m\($s)\u001b[0m" else $s end;
def dim: paint("38;5;8"; .);
# what an agent prints must not be able to steer the terminal
def clean:
  tostring
  | gsub("\u001b\\[[0-9;?]*[ -/]*[@-~]"; "")
  | gsub("\u001b\\][^\u0007\u001b]*(\u0007|\u001b\\\\)?"; "")
  | gsub("\t"; "  ") | gsub("[\u0000-\u0009\u000b-\u001f\u007f]"; "");
def among($list): . as $x | $list | index($x) != null;
def flat: clean | gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "");
def cut($w): if length > $w then .[:([$w - 1, 1] | max)] + "…" else . end;
# a path that is too long loses its beginning: the file name is what counts
def cut($w; $verb): if ($verb | among(["read", "list", "edit", "write", "del"])) and length > $w then "…" + .[length - $w + 1:] else cut($w) end;
def rpad($w): . + (" " * ([$w - length, 0] | max) // "");
def lpad($w): (" " * ([$w - length, 0] | max) // "") + .;
def two: tostring | if length < 2 then "0" + . else . end;
def clock: floor | if . >= 3600 then "\(. / 3600 | floor):\(. % 3600 / 60 | floor | two):\(. % 60 | two)"
  else "\(. / 60 | floor):\(. % 60 | two)" end;
def dur: if . < 1 then "" elif . < 10 then "\(. * 10 | floor | . / 10)s" elif . < 60 then "\(floor)s"
  elif . < 3600 then "\(. / 60 | floor)m \(floor % 60 | two)s"
  else "\(. / 3600 | floor)h \(floor % 3600 / 60 | floor | two)m" end;
def amount: if . >= 1000000 then "\(. / 100000 | floor | . / 10)M" elif . >= 1000 then "\(. / 1000 | floor)k" else tostring end;
def count($n; $one): "\($n) \($one)\(if $n == 1 then "" else "s" end)";
def lines: split("\n") | map(select(test("\\S")));
def wrap($w):
  reduce (flat | split(" ")[]) as $word ([];
    if length > 0 and ((.[-1] | length) + 1 + ($word | length)) <= $w then .[-1] += " " + $word else . + [$word] end);

def path: tostring | if . == $ws then "." else ltrimstr($ws + "/") | ltrimstr("./") end;
# `/bin/zsh -lc 'npm test'` -> npm test, without the workspace's long path
def unwrapped:
  ((capture("^(/[^ ]*/)?(ba|z|da)?sh +-l?c +(?<b>[\\s\\S]*)$") | .b
    | [scan("\"(?:[^\"\\\\]|\\\\[\\s\\S])*\"|'[^']*'|[^'\"]+")]
    | map(if startswith("\"") then .[1:-1] | gsub("\\\\(?<c>[\"\\\\$`])"; .c)
          elif startswith("'") then .[1:-1] else . end)
    | join("")) // .)
  | ltrimstr("cd " + $ws + " && ") | split($ws + "/") | join("") | split($ws) | join(".");
def command: unwrapped | flat;
# the lines of a failed command's output that say why
def why:
  clean | lines
  # not source code that happens to contain the word "error"
  | map(select(test("^\\s*(import|export|const|let|var|function|def|class|return|if|//|#)\\b|=>|[;{]\\s*$") | not))
  | (map(select(test("error|fail|assert|cannot|not found|no such|denied|panic|unexpected|undefined|✖|✗"; "i"))) | .[:3]) as $hits
  | if ($hits | length) > 0 then $hits else .[-3:] end;
# lines added and removed, counted without caring where they moved
def tally: reduce split("\n")[] as $l ({}; .[$l + "\n"] += 1);
def changed($old; $new):
  ($old // "" | tally) as $o | ($new // "" | tally) as $n
  | def beyond($a; $b): [$a | to_entries[] | .value - ($b[.key] // 0) | select(. > 0)] | add // 0;
    {add: (beyond($n; $o) - (if ($old // "") == "" and ($new // "" | endswith("\n")) then 1 else 0 end)), del: beyond($o; $n)}
  | if ($old // "") == "" then .del = 0 else . end;

# ---- one translator per CLI ----------------------------------------------------
# Each turns one event of its CLI into any number of these:
#   {k: "say", text}                  a whole message        {k: "chunk", text}   a piece of one
#   {k: "start", id, verb, label}     a step begins; "all": the command, uncut; "did": what an
#                                     edit will have done, {file, add, del}; "ago": seconds since then
#   {k: "end", id, ok, word, why, file, add, del}            ... and ends; "doubt": it only looks failed
#   {k: "busy"} {k: "idle"}           something runs, but the CLI says what only afterwards
#   {k: "step", verb, label, word, ok, file}                 a step that is already over
#   {k: "note", text, bad}            worth a dim line; bad: the reason, if nothing follows
#   {k: "fatal", text}                the run failed
#   {k: "usage", tokens, cost}        so far, in total; "more": to be added
#   {k: "done"}                       the run finished; "after": it did, whatever went wrong before

def plan($done; $all; $next): {k: "step", verb: "plan", word: "", ok: true,
  at: "\([$done + 1, $all] | min)/\($all)", label: (if $done >= $all then "\($all)/\($all)  all done" else "\($done + 1)/\($all)  \($next // "" | flat)" end)};
# "nl -ba a | sed -n '1,9p'; cat b" -> "a:1-9, b", or null if it does more than read
def reads:
  [splits(" *(;|&&) *")] | map(select(. != ""))
  | map(capture("^(nl -ba|cat) (?<f>[^ |;&<>]+)( \\| sed -n '?(?<q>[0-9]+,[0-9]+)p'?)?$") // capture("^sed -n '?(?<q>[0-9]+,[0-9]+)p'? (?<f>[^ |;&<>]+)$") // null)
  | if length > 0 and all(. != null) then map(.f + (if .q then ":" + (.q | sub(","; "-")) else "" end)) | join(", ") else null end;
def shell: unwrapped as $all | ($all | flat) as $c | (try ($c | reads) catch null) as $r
  | if $r then {verb: "read", label: $r} else {verb: "run", label: $c, all: $all} end;

def codex:
  .item as $i
  | if .type == "item.started" then
      if $i.type == "command_execution" then {k: "start", id: $i.id} + ($i.command | shell)
      elif $i.type == "mcp_tool_call" then {k: "start", id: $i.id, verb: "tool", label: "\($i.server).\($i.tool)"}
      elif $i.type == "web_search" then {k: "start", id: $i.id, verb: "web", label: ($i.query // "" | flat)}
      else empty end
    elif .type == "item.completed" or .type == "item.updated" then
      if $i.type == "agent_message" and .type == "item.completed" then {k: "say", text: $i.text}
      elif $i.type == "command_execution" and .type == "item.completed" then
        {k: "end", id: $i.id, ok: ($i.exit_code == 0), why: $i.aggregated_output} + ($i.command | shell) + {
         word: (if $i.status == "declined" then "denied" elif $i.exit_code == 0 then "ok" else "exit \($i.exit_code // "?")" end)}
      elif $i.type == "file_change" and .type == "item.completed" then
        $i.changes[] | {k: "step", verb: ({add: "write", delete: "del"}[.kind] // "edit"), label: (.path | path), file: (.path | path),
                        ok: ($i.status != "failed"), word: (if $i.status == "failed" then "failed" else "" end)}
      elif ($i.type == "mcp_tool_call" or $i.type == "web_search") and .type == "item.completed" then
        {k: "end", id: $i.id, ok: ($i.status != "failed"), word: (if $i.status == "failed" then "failed" else "ok" end),
         why: ($i.error.message? // ""), verb: "tool", label: ($i.tool // $i.query // "")}
      elif $i.type == "todo_list" then
        $i.items | plan(map(select(.completed)) | length; length; map(select(.completed | not)) | .[0].text)
      elif $i.type == "error" then {k: "note", text: $i.message}
      else empty end
    elif .type == "error" then {k: "note", text: .message, bad: true}   # may be a retry; what follows decides
    elif .type == "turn.failed" then {k: "fatal", text: (.error.message // "the run failed")}
    elif .type == "turn.completed" then
      {k: "usage", tokens: ((.usage.input_tokens // 0) + (.usage.output_tokens // 0))}, {k: "done"}
    else empty end;

def grok:
  if .type == "text" then {k: "chunk", text: .data}
  elif .type == "tool_call" and .toolName == "todo_write" then empty      # "plan" says it better
  elif .type == "tool_call" and .toolName == "ask_user_question" then
    {k: "note", text: ("asked, but nobody can answer here: " + (.rawInput.questions[0].question? // ""))}
  elif .type == "tool_call" then
    (.rawInput // {}) as $in
    | ({execute: "run", read: "read", list: "list", search: "find", fetch: "web", edit: "edit", write: "write", delete: "del"}[.kind // ""] // "tool") as $verb
    | {k: "start", id: .toolCallId, verb: $verb, all: ($in.command // "" | unwrapped),
       label: (if $verb == "run" then $in.command // .title | command
               elif $verb == "find" then ($in.pattern // $in.query // .title | flat)
               elif $verb == "tool" or $verb == "web" then ($in.url // $in.query // .toolName // .title // "" | flat)
               else ($in.target_file // $in.file_path // $in.path // $in.target_directory // .title | path) end)}
  elif .type == "tool_call_update" and (.status == "completed" or .status == "failed") then
    (.rawOutput | if type == "object" then . else {} end) as $out
    | (.content // [] | map(select(.type == "diff")) | .[0]) as $diff
    | (.content // [] | map(.content.text? // empty) | join("\n")) as $text
    | (if .status == "completed" then ($out.exit_code // 0) else ($out.exit_code // 1) end) as $code
    | {k: "end", id: .toolCallId, ok: ($code == 0),
       why: (if ($out.output_for_prompt // "") != "" then $out.output_for_prompt | sub("^exit: -?[0-9]+\n"; "") else $text end),
       word: (if $out.timed_out == true then "timed out" elif $code == 0 then "ok" elif $out.exit_code then "exit \($code)" else "failed" end)}
      + (if $diff then {file: ($diff.path | path)} + changed($diff.oldText; $diff.newText) else {} end)
  elif .type == "plan" then
    .entries | plan(map(select(.status == "completed")) | length; length; map(select(.status != "completed")) | .[0].content)
  elif .type == "error" then {k: "fatal", text: .message}
  elif .type == "max_turns_reached" then {k: "fatal", text: "stopped at the limit of turns, before it was finished"}
  elif .type == "end" then
    {k: "usage", tokens: ((.usage.total_tokens // 0)), cost: .total_cost_usd},
    (if .stopReason == "cancelled" then empty                # stderr says what it would have asked
     elif .stopReason // "" | among(["max_tokens", "max_turn_requests", "refusal"])
     then {k: "fatal", text: "stopped before it was finished (\(.stopReason))"} else {k: "done"} end)
  else empty end;

def agy:
  .step_update as $u | ($u.tool_info // {}) as $i | ($i.parameters // {}) as $in | ($u.tool_name // "") as $name
  | if .event == "step_update" and $u.step_type == "agent_response" then select($u.text_delta) | {k: "chunk", text: $u.text_delta}
    elif .event == "step_update" and $u.step_type == "tool" then
      ({run_command: "run", read_file: "read", view_file: "read", list_dir: "list", grep_search: "find", find_by_name: "find",
        edit_file: "edit", multi_edit_file: "edit", sed_file: "edit", write_file: "write", delete_file: "del", search_web: "web", read_url_content: "web"}[$name] // "tool") as $verb
      | if $name == "update_steps" then
          select($u.state == "ACTIVE") | $in.steps | plan(map(select(.status == "done")) | length; length; map(select(.status != "done")) | .[0].title)
        elif $u.state == "ACTIVE" then
          {k: "start", id: "s\($u.step_index)", verb: $verb, all: ($in.CommandLine // "" | unwrapped),
           label: (if $verb == "run" then $in.CommandLine // "" | command
                   elif $verb | among(["read", "list", "edit", "write", "del"]) then $in.Path // $in.AbsolutePath // $in.DirectoryPath // $in.TargetFile // "" | path
                   else ([$in | .. | strings] | .[0] // "") as $what | (if $verb == "tool" then $name + " " else "" end) + ($what | flat) end)}
        elif $u.state == "DONE" or $u.state == "ERROR" then
          ($i.output // "" | clean) as $out | ($out | capture("^Command exited with code (?<n>-?[0-9]+)") | .n | tonumber) // (if $u.state == "DONE" then 0 else 1 end)
          | . as $code
          | {k: "end", id: "s\($u.step_index)", ok: ($code == 0), why: ($out | sub("^Command exited with code[^\n]*\n+(Command output:\n)?"; "")),
             word: (if $code == 0 then "ok" elif $u.state == "ERROR" then "failed" else "exit \($code)" end)}
            + (if $verb | among(["edit", "write", "del"]) then {file: ($in.Path // $in.TargetFile // "" | path)} else {} end)
        else empty end
    elif .event == "result" then
      {k: "usage", tokens: (.result.usage.total_tokens // 0)},
      (if .result.status == "SUCCESS" then {k: "done"} else {k: "fatal", text: (.result.error // "" | if . == "" then "the run failed" else lines[0] end)} end)
    else empty end;

# For the others, whose tools are much the same under similar names: $in is what the
# model passed to the tool.
def args: if type == "string" then (try fromjson catch {}) else . // {} end | if type == "object" then . else {} end;
def said: if type == "array" then map(select(.type? == "text") | .text) | join("") else . // "" end;
def verb: ascii_downcase | {bash: "run", shell: "run", read: "read", read_file: "read", ls: "list", list: "list",
  grep: "find", glob: "find", find: "find", edit: "edit", edit_file: "edit", multi_edit: "edit", multiedit: "edit", write: "write", write_file: "write",
  webfetch: "web", fetchurl: "web", web_fetch: "web", websearch: "web", web_search: "web",
  todowrite: "plan", todo_write: "plan", todolist: "plan", question: "ask", askuserquestion: "ask", ask: "ask"}[.] // "tool";
def begun($id; $name; $in):
  ($name | verb) as $verb | ($in.filePath // $in.file_path // $in.path // "" | tostring | path) as $file
  | if $verb == "plan" then
      $in.todos // [] | plan(map(select(.status == "completed" or .status == "done")) | length; length;
                             map(select(.status != "completed" and .status != "done")) | .[0] | .content // .title)
    elif $verb == "ask" then {k: "note", text: ("asked, but nobody can answer here: " + ([$in | .. | .question? // empty | strings] | .[0] // ""))}
    elif $verb == "run" then {k: "start", id: $id} + ($in.command // "" | shell)
    elif $verb == "edit" then
      ([$in.edits // [$in] | .[] | changed(.oldString // .old_string // .oldText // ""; .newString // .new_string // .newText // "")] | {add: (map(.add) | add), del: (map(.del) | add)}) as $n
      | {k: "start", id: $id, verb: $verb, label: $file, did: ({file: $file} + $n)}
    else {k: "start", id: $id, verb: $verb} + (if $verb == "write" then {did: {file: $file}} else {} end) + {
      label: (if $verb == "find" then $in.pattern // $in.query // $file | flat
              elif $verb == "web" then $in.url // $in.query // "" | flat
              elif $verb == "tool" then ($name + " " + ($in.description // ([$in | .. | strings] | .[0]) // "") | flat)
              else $file end)} end;
# "...Command exited with code 1" -> 1; null if there is no such last line
def code: capture("\n?[^\n]*(exited with|exit) code:? (?<n>-?[0-9]+)\\.?\\s*$") // null | if . then .n | tonumber else null end;
def ended($id; $ok; $code; $out):
  {k: "end", id: $id, ok: $ok, word: (if $ok then "ok" elif ($code // 0) != 0 then "exit \($code)" else "failed" end),
   why: ($out | sub("\n*[^\n]*(exited with|exit) code:? -?[0-9]+\\.?\\s*$"; ""))};

def opencode:
  .part as $p | ($p.state // {}) as $s
  | if .type == "text" then {k: "say", text: $p.text}
    elif .type == "step_start" then {k: "busy"}
    elif .type == "tool_use" then
      ($s.metadata | .exit? // .metadata.exit? // 0) as $code
      | (begun($p.partID // $p.id; $p.tool; $s.input | args) + {ago: (((($s.time.end? // 0) - ($s.time.start? // 0)) / 1000))}),
        ended($p.partID // $p.id; $s.status == "completed" and $code == 0; $code; $s.error // $s.output // "")
    elif .type == "step_finish" then
      {k: "idle"},
      {k: "usage", more: true, cost: $p.cost, tokens: ($p.tokens // {} | (.input // 0) + (.output // 0) + (.reasoning // 0) + (.cache.read // 0) + (.cache.write // 0))},
      (if $p.reason | among(["length", "content-filter", "error"]) then {k: "fatal", text: "stopped before it was finished (\($p.reason))"}
       elif $p.reason | among(["tool-calls", "unknown"]) then empty else {k: "done"} end)
    elif .type == "error" then {k: "fatal", text: (.error | .message? // .data.message? // .name? // "the run failed" | lines[0] // "the run failed")}
    else empty end;

def pi:
  def failed: .stopReason | among(["error", "aborted", "length"]);
  def reason: .errorMessage // "stopped before it was finished (\(.stopReason))";
  if .type == "message_end" and .message.role == "assistant" then .message
    | (.content | said | select(test("\\S")) | {k: "say", text: .}),
      {k: "usage", more: true, tokens: (.usage.totalTokens // 0), cost: .usage.cost.total?},
      (if failed then {k: "note", text: reason, bad: true} else empty end)        # may be tried again
  elif .type == "tool_execution_start" then begun(.toolCallId; .toolName; .args | args)
  elif .type == "tool_execution_end" then
    (.result.content | said) as $out | ended(.toolCallId; .isError | not; $out | code; $out)
  elif .type == "agent_end" and .willRetry != true then
    # the last one counts: when its context is full, pi ends with an error, makes room and goes on
    [.messages // [] | .[] | select(.role == "assistant")] | .[-1] // {} | if failed then {k: "fatal", text: reason} else {k: "done", after: "all"} end
  else empty end;

# oh my pi grew out of pi. Its events are pi's; what the tools take and give back is not.
def omp:
  (.result.details? // {}) as $d
  | if .type == "agent_end" and .isTerminal == false then empty          # it tries again, or something still runs
    elif .type == "tool_execution_start" and .toolName == "todo" then empty       # its result has the whole list
    elif .type == "tool_execution_start" and .toolName == "edit" then
      ([.args | args | .input // "" | scan("(?:^|\n)@@:open +([^\n]+)") | .[0] | path] | unique) as $files
      | {k: "start", id: .toolCallId, verb: "edit", label: ($files | join(", "))}
    elif .type == "tool_execution_end" and .toolName == "todo" then
      [$d.phases // [] | .[].tasks // [] | .[]]
      | plan(map(select(.status == "completed")) | length; length; map(select(.status != "completed")) | .[0].content)
    elif .type == "tool_execution_end" then
      (.result.content | said | sub("\n*\\[exit code -?[0-9]+\\]\\s*$"; "")) as $out | ($d.exitCode // 0) as $code
      | ended(.toolCallId; (.isError | not) and $code == 0; $code; $out)
        + (if .toolName == "edit" and $d.path then {file: ($d.path | path)} + changed($d.oldText; $d.newText) else {} end)
    else pi end;

def dsh:
  if .type == "text" then select(.text // "" | test("\\S")) | {k: "say", text: .text}
  elif .type == "tool_call" then begun(.callId; .tool; .input | args)
  elif .type == "tool_result" then
    (.result // "" | gsub("(?<a>^|\n)\\[stderr\\]\n"; .a)) as $out
    | ($out | capture("\\[exit code: (?<n>-?[0-9]+)\\]\\s*$") // null | if . then .n | tonumber else 0 end) as $code
    | ended(.callId; .status == "completed" and $code == 0; $code; $out | sub("\n*\\[exit code: -?[0-9]+\\]\\s*$"; "") | sub("^Error: "; ""))
  elif .phase == "step_end" then {k: "usage", more: true, tokens: (.usage.totalTokens // 0)}
  elif .type == "error" then {k: "fatal", text: (.message // "the run failed" | lines[0])}
  elif .type == "final" and .reason.kind? == "completed" then {k: "done"}
  elif .type == "final" then {k: "fatal", text: (.reason.error.message? // "stopped before it was finished" | lines[0])}
  else empty end;

def kimi:
  if .role == "assistant" then
    (.content | said | select(test("\\S")) | {k: "say", text: .}),
    (.tool_calls // [] | .[] | begun(.id; .function.name; .function.arguments | args))
  elif .role == "tool" then
    (.content | said) as $out | ($out | code) as $code
    | ended(.tool_call_id; ($code // 0) == 0; $code; $out)
      # it does not say whether a tool failed, unless a command did
      + {doubt: (($out | length) < 600 and ($out | test("does not exist|not found|^error|^failed|not allowed|denied"; "i")))}
  elif .type == "session.resume_hint" then {k: "done"}
  else empty end;

def claude:
  (.parent_tool_use_id? != null) as $helper                       # a sub-agent: its steps count, its words do not
  | if .type == "assistant" then
      .message.content[]?
      | if .type == "text" and ($helper | not) then select(.text | test("\\S")) | {k: "say", text: .text}
        elif .type == "tool_use" and (.name | among(["ToolSearch", "SubagentHandback", "TaskCreate", "TaskUpdate", "TaskList", "TaskGet"]) | not)
        then begun(.id; .name; .input | args)
        else empty end
    elif .type == "user" then
      .message.content[]? | select(.type? == "tool_result")
      | (.content | said) as $out | ($out | capture("^Exit code (?<n>[0-9]+)") // null | if . then .n | tonumber else null end) as $code
      | ended(.tool_use_id; .is_error != true; $code; $out | sub("^Exit code [0-9]+\n+"; ""))
        + (if .is_error == true and ($out | test("^Permission for this [a-z ]+ denied")) then {word: "denied"} else {} end)
    elif .type == "system" and .subtype == "api_retry" then
      {k: "note", text: "no answer from the model (\(.error // "unknown" | tostring | gsub("_"; " "))), trying again: \(.attempt // "?") of \(.max_retries // "?")"}
    elif .type == "result" then
      {k: "usage", tokens: (.usage // {} | (.input_tokens // 0) + (.output_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0))},
      (if .is_error == true or .subtype != "success" then
         {k: "fatal", text: ([.result // "", (.errors? // [] | .[]?), "stopped before it was finished (\(.subtype))"] | map(tostring | lines[0] // empty) | .[0])}
       elif .stop_reason // "" | among(["max_tokens", "refusal"]) then {k: "fatal", text: "stopped before it was finished (\(.stop_reason))"}
       else {k: "done"} end)
    else empty end;

def translate: if $cli == "codex" then codex elif $cli == "grok" then grok elif $cli == "agy" then agy
  elif $cli == "opencode" then opencode elif $cli == "pi" then pi elif $cli == "omp" then omp elif $cli == "dsh" then dsh elif $cli == "kimi" then kimi elif $cli == "claude" then claude else empty end;

# What it did since its last message. Work with no word after it is an unfinished run:
# "Now I will run the tests", the tests, the end. It must not pass for an answer. A
# plan or a tool is no such work: some tick off their list after the answer.
def worked($e): if $e.verb | among(["tool", "plan"]) then . else .after = ($e.verb + " " + ($e.label // "" | flat | cut(60))) end;

# ---- did it test its work? -------------------------------------------------------
# Commands that test, build or lint, by the look of them, with their last outcome and
# whether files were edited after it. Only for telling, never for judging a run.
def bare:                                             # no quoted text, no here-documents
  gsub("<<-?\\s*['\"]?(?<w>\\w+)['\"]?[\\s\\S]*?\n\\s*\\k<w>(?=\\s|$)"; "")
  | [scan("\"(?:[^\"\\\\]|\\\\[\\s\\S])*\"|'[^']*'|[^'\"]+|['\"]")]
  | map(if test("^['\"]") and test("[\\s;&|]") then "''" else . end) | join("") | gsub("\\s*[0-9]?>&?\\s*(/dev/null|[0-9])"; "");
# {name, sure} or null. Not sure if the exit code is not the check's own: "npm test | tail"
def check:
  if length > 3000 then null else bare as $all
  | ($all | [splits("\\s*(;|\n)\\s*")] | map(select(. != "")) | .[-1] // "") as $end
  | $all | [splits("\\s*(&&|[|]+|;|\n)\\s*")]
  | map(gsub("^((do|then|else|time|[({!])\\s+)+"; "")
      | select((test("^(\\w+=\\S* +)*(cat|sed|awk|rg|grep|ls|find|head|tail|git|nl|wc|echo|printf|cd|jq|cp|mv|rm|mkdir|touch|diff|which|command|type|test|\\[|less|tree|stat|sort|sleep|for|if|while|case|chmod|export|curl|open)( |$)|^(npm|pnpm|yarn|bun|pip3?|brew|cargo|go|apt|apt-get) +(i|install|add|ci|get|remove|uninstall)( |$)") | not)
        and test("(^|[^[:alnum:]_.-]|--)(tests?|spec|lint|check|build|tsc|typecheck|type-check|pytest|unittest|jest|vitest|mocha|rspec|phpunit|mypy|pyright|ruff|eslint|clippy|vet|shellcheck|bats|verify)([^[:alnum:]_.-]|$)|(^|[ /])tests?[./_-]|[._-](test|spec)[.]")) | flat)
  | if length == 0 then null
    else {name: (join(" && ") | cut(60)), sure: (all(. as $c | $end | contains($c)) and ($end | contains("|") | not))} end end;
def outdates: .label // "" | test("\\.(md|txt|rst)$") | not;      # an edit after which tests may fail
def tracked($e):
  if $e.k == "start" or $e.k == "step" then
    (if ($e.verb | among(["edit", "write", "del"])) and $e.id then .editing[$e.id] = ($e | outdates)      # if it succeeds
     elif ($e.verb | among(["edit", "write", "del"])) then if $e.ok != false and ($e | outdates) then .edits += 1 else . end
     elif ($e.all // "" | test("(^|[ ;&])(sed|perl) +-[a-z]*i|apply_patch")) then .edits += 1 else . end)
    | if $e.verb == "run" and $e.id then .shell[$e.id] = ($e.all // $e.label) else . end
  elif $e.k == "end" and .editing[$e.id] != null then .editing[$e.id] as $counts | .editing |= del(.[$e.id]) | if $counts and $e.ok and ($e.doubt | not) then .edits += 1 else . end
  elif $e.k == "end" and .shell[$e.id] then
    (.shell[$e.id] | try check catch null) as $c | .shell |= del(.[$e.id])
    | if $c and $e.word != "denied" then .checks[$c.name] = {how: (if $c.sure | not then ", result not known" elif $e.ok then " ok" else " FAILED" end), edits} else . end
  else . end;
def checks: .edits as $n
  | [.checks | to_entries[] | "\(.key)\(.value.how)" + (if .value.edits < $n then " (before the last edit)" else "" end)]
  | .[-3:] | join(", ");
def untested: {checks: {}, edits: 0, editing: {}, shell: {}};

# ---- the view ------------------------------------------------------------------
def narrow: $cols < 56;                               # no space for the clock
def gutter: if narrow then 8 else 14 end;             # "  0:07 run    "
def room: $cols - gutter - 15;                        # for a label, leaving space for its result
def put($s): .out += $s;
def close: if .open then put("\n") | .open = null else . end;
def lead($verb; $code): (if narrow then " " else .t | clock | lpad(6) | dim end) + " " + paint($code; $verb | rpad(5)) + (if narrow then " " else "  " end);
def shade($verb): {run: "38;5;6", edit: "38;5;3", write: "38;5;3", del: "38;5;3"}[$verb] // "38;5;8";
def body: split("\n") | map(select(test("^\\W*SUMMARY:") | not)) | join("\n") | sub("^\\s+"; "") | sub("\\s+$"; "");
def named: gsub("\\[(?<name>[^\\]]+)\\]\\(file://[^)]*\\)"; .name);     # [a.js](file:///long/path/a.js) -> a.js
def prose: named | gsub("\\*\\*|`"; "");

# The answer in full: text wrapped, list items hanging, code left exactly as it is.
def answer:
  reduce split("\n")[] as $l ({code: false, out: ""};
    if $l | test("^\\s*```") then .code |= not
    elif .code then .out += "    " + $l + "\n"
    elif $l | test("\\S") | not then .out += "\n"
    else ($l | capture("^(?<in>\\s*)(?<mark>([-*+]|[0-9]+[.)]) +)?(#+ +)?(?<text>.*)$")) as $p
      | (($p.in + ($p.mark // "")) | .[:12]) as $m
      | .out += ([$p.text | prose | wrap([$cols - 3 - ($m | length), 16] | max)] | .[0] | to_entries
          | map("  " + (if .key == 0 then $m else " " * ($m | length) // "" end) + .value + "\n") | join("")) end)
  | .out;

# A message is shown at once if it is short. A long one is held back: if more work
# follows, its beginning is enough; if it turns out to be the answer, all of it counts.
# Its first line is a heading: bold, with the time, so the story can be skimmed.
def aside: if narrow then 2 else 7 end;
def paragraph($all):
  [.text | split("\n")[] | select(test("\\S")) | prose | wrap($cols - aside - 1)] as $p
  | ([$p | to_entries[] | (.key == 0 and (.value | length) <= 3) as $bold | .value[] | if $bold then paint("1"; .) else . end]) as $l
  | if ($l | length) == 0 then .
    else close | put(if .said then "\n" else "" end) | .said = true
      | (if narrow then "  " else (.t | clock | lpad(6) | dim) + " " end) as $first
      | put(($l[:$all] | to_entries | map((if .key == 0 then $first else " " * aside end) + .value + "\n") | join(""))
            + (if ($l | length) > $all then " " * aside + ("… \(($l | length) - $all) more lines" | dim) + "\n" else "" end)) end;
def release: if .held then .text = (.held | body | clean) | .held = null | paragraph(4) else . end;
def message($text):
  release | .last = $text | .noted = null | .after = null | .text = ($text | body | clean)
  | if (.text | split("\n") | map(wrap($cols - 3) | length) | add // 0) <= 6 then paragraph(6) else .held = $text end;
def settle: if (.chunks | test("\\S")) then .chunks as $c | .chunks = "" | message($c) else . end;

# over in no time, so one line when it ends will do
def quick($v): $v | among(["edit", "write", "del", "plan"]);
def begin($e):
  settle | release | .noted = null | .said = true | worked($e)
  | if quick($e.verb) and $e.id != "now" then .running[$e.id] = {verb: $e.verb, label: ($e.label // "" | cut(room; $e.verb)), since: .t, did: $e.did} else
  ($e.label // "" | cut((if $e.verb == "read" then $cols - gutter - 1 else room end); $e.verb)) as $label
  | if ($e.verb | among(["read", "find", "list"])) and .open.verb? == $e.verb and (.open.names | index($label)) != null then .
    elif $e.verb == "read" and .open.verb? == "read" and .open.used + 2 + ($label | length) < $cols
    then put(", " + $label) | .open.used += 2 + ($label | length) | .open.names += [$label]
    else close | put(lead($e.verb; shade($e.verb)) + $label)
      | .open = {id: $e.id, verb: $e.verb, used: (gutter + ($label | length)), label: $label, names: [$label]} end
  | .running[$e.id] = {verb: $e.verb, label: $label, since: .t} end;

def finish($end):
  .running[$end.id] as $r
  | ($end | if .doubt and $r.verb != "run" then .ok = false | .word = "failed" elif .ok then . + ($r.did // {}) else . end) as $e
  | if .running[$e.id] == null and ($e.label // "") == "" then . else      # it never began here
  (.running[$e.id] // {verb: $e.verb, label: ($e.label // "" | cut(room)), since: .t}) as $r
  | .running |= del(.[$e.id])
  | (.t - $r.since | dur) as $took
  | (if $e.add then [if $e.add > 0 then "+\($e.add)" else empty end, if $e.del > 0 then "-\($e.del)" else empty end] | join(" ") else $e.word end) as $word
  | (if $took == "" or ($word + $took | length) > 12 then $word else "\($word) \($took)" end) as $result
  | (if $e.ok then (if $e.add then "38;5;3" else "38;5;2" end) else "38;5;1" end) as $shade
  | if $r.verb == "run" then .commands += 1 | (if $e.ok then . else .failed += 1 end) else . end
  | if $e.file then .files[$e.file] = true | .add += ($e.add // 0) | .del += ($e.del // 0) else . end
  | if $e.ok and ($r.verb | among(["read", "list", "find"])) then .
    elif .open.id? == $e.id then put((" " * ([room - ($r.label | length), 0] | max) // "") + " " + paint($shade; $result) + "\n") | .open = null
    else close | put(lead(if quick($r.verb) then $r.verb elif $e.ok then "done" else "FAIL" end; if quick($r.verb) and $e.ok then shade($r.verb) else $shade end) + ($r.label | rpad(room)) + " " + paint($shade; $result) + "\n") end
  | if $e.ok then . else put($e.why // "" | split($ws + "/") | join("") | why | map(" " * gutter + (flat | cut($cols - gutter - 1) | dim) + "\n") | join("")) end end;

def header:
  ($task | wrap([$cols - 4, 20] | max)) as $l
  | paint("38;5;8"; "╭─ ") + paint("1;38;5;2"; "▶ " + $role) + paint("38;5;8"; " · ") + paint("38;5;6"; $cli) + paint("38;5;8"; " · " + $model) + "\n"
    + ($l[:3] | to_entries | map(paint("38;5;8"; "│  ") + .value + (if .key == 2 and ($l | length) > 3 then " …" else "" end) + "\n") | join(""))
    + paint("38;5;8"; "╰─") + "\n";

def verdict:
  if .fatal then {ok: false, sum: .fatal}
  elif .done | not then {ok: false, sum: (.noted // "")}
  elif .last | test("\\S") | not then {ok: false, sum: "EMPTY: the worker ended without an answer"}
  else .after as $after | (.last | clean | lines) as $l
    | ($l | map(select(test("^\\W*SUMMARY:"))) | .[-1] // null) as $s
    | if $s then {ok: true, sum: ($s | sub("^\\W*SUMMARY:\\W{0,3}"; "")), said: true}
      elif $after then {ok: false, sum: "UNFINISHED: nothing was said after the last step (\($after)). Before it: \($l[-1])"}
      else {ok: true, sum: $l[-1], said: false} end end
  | .sum |= (named | flat | cut(300))
  | if .ok and (.sum | startswith("NOT DONE")) then .ok = false else . end;

def card:
  settle
  | if .held then .held as $h | .held = null | close | put((if .said then "\n" else "" end) + ($h | body | clean | answer)) else . end
  | close | verdict as $v | (.files | length) as $files
  | [ (if $files > 0 then count($files; "file") + (if .add + .del > 0 then (if .add > 0 then " +\(.add)" else "" end) + (if .del > 0 then " -\(.del)" else "" end) else "" end) else empty end),
      (if .commands > 0 then count(.commands; "command") + (if .failed > 0 then ", \(.failed) failed" else "" end) else empty end),
      (if .tokens > 0 then "\(.tokens | amount) tokens" else empty end),
      (if .cost then "$\(.cost * 1000 | floor | . / 1000)" else empty end) ] as $facts
  | (if $v.ok then "DONE" elif $v.sum | startswith("NOT DONE") then "NOT DONE" else "FAILED" end) as $word | (.t | if . < 1 then "0s" else dur end) as $took
  | ($facts | join(" · ")) as $line
  | (if ($word + $took + $line | length) + 8 <= $cols then "   " + ($line | dim) + "\n"
     else "\n" + ($line | wrap($cols - 3) | map("  " + dim + "\n") | join("")) end) as $tail
  | (checks | if . == "" then "" else ("ran " + .) as $l | $l | wrap($cols - 3) | map("  " + (if $l | test("FAILED") then paint("38;5;1"; .) else dim end) + "\n") | join("") end) as $checks
  | put("  " + ("─" * ([$cols - 4, 10] | max) | dim) + "\n"
      + "  " + paint(if $v.ok then "1;38;5;2" else "1;38;5;1" end; $word) + "  " + $took
      + (if $line == "" then "\n" else $tail end)
      + $checks
      + (if $v.ok and ($v.said | not) then "" else ($v.sum | sub("^NOT DONE\\W*"; "") | if . == "" then "The worker stopped before it was finished." else prose end | wrap($cols - 3) | map("  " + . + "\n") | join("")) end));

# In a Rex pane, what it is doing goes to the tab as well (OSC 7501), for those who look
# elsewhere: "coding 2/5: npm test"
def tell($e):
  if $app == "" or ($e.k != "start" and $e.k != "step") then . else
    (if $e.at then .at = " " + $e.at else . end)
    | "\($role)\(.at): \(if $e.verb == "plan" then $e.label | sub("^\\S+ +"; "") elif $e.verb == "run" then $e.label else $e.verb + " " + $e.label end | cut(72))" as $now
    | if $now == .told then . else .told = $now | put("\u001b]7501;state=working:app=\($app):msg=\($now | @base64)\u001b\\") end end;

def step($e):
  tracked($e) |
  if $e.k == "chunk" then .chunks += $e.text
  elif $e.k == "say" then settle | message($e.text)
  elif $e.k == "start" then .t as $t | .t = ([.t - ($e.ago // 0), 0] | max) | begin($e) | .t = $t
  elif $e.k == "end" then finish($e)
  elif $e.k == "step" then
    begin($e + {id: "now"}) | .running |= del(.now) | if $e.file then .files[$e.file] = true else . end
    | put((if ($e.word // "") != "" then (" " * ([room - ($e.label | cut(room) | length), 0] | max) // "") + " " + paint(if $e.ok then "38;5;2" else "38;5;1" end; $e.word) else "" end) + "\n") | .open = null
  elif $e.k == "note" then settle | close | put("  " + ($e.text | flat | cut($cols - 3) | dim) + "\n") | if $e.bad then .noted = ($e.text | flat) else . end
  elif $e.k == "fatal" then settle | .fatal = $e.text
  elif $e.k == "usage" and $e.more then .tokens += $e.tokens | if ($e.cost // 0) > 0 then .cost += $e.cost else . end
  elif $e.k == "usage" then settle | .tokens = $e.tokens | .cost = ($e.cost // null)
  elif $e.k == "done" then .done = true | if $e.after then .fatal = null else . end
  else . end
  | tell($e);

def fresh: {out: "", t: 0, drawn: 0, t0: now, open: null, running: {}, chunks: "", text: "", last: "", held: null, said: false, commands: 0, failed: 0,
  files: {}, add: 0, del: 0, tokens: 0, cost: null, noted: null, after: null, at: "", told: "", fatal: null, done: false} + untested;
# After a quiet while there may be a clock on the line (see beside() in arkestra.sh).
def shown: if .out == "" then . else (if $color == 1 and .t - .drawn > 8 then .out = "\u001b[K" + .out else . end) | .drawn = .t end;
# One odd event must not end the view, so whatever goes wrong in it is skipped.
def feed($raw):
  .out = "" | .t = now - .t0 | . as $before
  | try (reduce ($raw | fromjson | translate) as $e (.; step($e))) catch $before;

if $mode == "view" then
  header, (foreach (inputs, null) as $raw (fresh; if $raw == null then .out = "" | .t = now - .t0 | card else feed($raw) end | shown; .out | select(. != "")))
else
  # Both are asked about runs of any length, one of them again and again, so they skip
  # what the view needs: a model's thoughts are most of the lines and say nothing here.
  def events: inputs
    | select((startswith("{\"type\":\"thought\"") or startswith("{\"kind\":\"reasoning\"") or startswith("{\"kind\":\"text\"")) | not)
    | try (fromjson | translate) catch empty;
  if $mode == "state" then
    reduce (events | select(.k | among(["start", "end", "busy", "idle"]))) as $e ({};
      if $e.k == "busy" then .busy = "a step that \($cli) names only when it is over"
      elif $e.k == "idle" then del(.busy)
      elif $e.k == "end" then del(.[$e.id]) elif $e.verb | among(["run", "tool", "web"]) then .[$e.id] = $e.label else . end)
    | [.[]] | .[0] // empty | cut(200)
  elif $mode == "now" then
    reduce (events | select(.k == "start" or .k == "step")) as $e (""; $e.verb + " " + ($e.label // "")) | select(. != "") | cut(60) + "\n"
  else
    def heard: if .chunks | test("\\S") then .last = .chunks | .chunks = "" | .after = null else . end;
    reduce events as $e ({chunks: "", last: "", noted: null, after: null, fatal: null, done: false, tokens: 0} + untested;
      tracked($e) | if $e.k == "chunk" then .chunks += $e.text
      elif $e.k == "say" then heard | .last = $e.text | .noted = null | .after = null
      elif $e.k == "note" then if $e.bad then .noted = ($e.text | flat) else . end
      elif $e.k == "fatal" then .fatal = $e.text
      elif $e.k == "done" then .done = true | if $e.after then .fatal = null else . end
      elif $e.k == "start" or $e.k == "step" then heard | .noted = null | worked($e)
      elif $e.k == "usage" then .tokens = (if $e.more then .tokens else 0 end) + $e.tokens
      else . end)
    | heard | verdict as $v | (if $v.ok then "ok" else "fail" end) + "\n" + $v.sum + "\n" + checks + "\n" + (if .tokens > 0 then "\(.tokens)" else "" end) + "\n"
      + (.last | named | clean | sub("^\\s+"; "") | sub("\\s+$"; "") | if . == "" then "" else . + "\n" end)
  end
end
