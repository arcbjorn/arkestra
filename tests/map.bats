#!/usr/bin/env bats
#
# THE MAP (experimental): what the runs in log/ say about each part of the plan, and how it
# is drawn (map.jq)
#
# The folders of the runs are made here by hand, in the form that dispatch and the results
# leave them; integration.bats has a real team. fixtures/map-*.txt are what the pictures
# should look like: after a deliberate change, `UPDATE=1 bats tests/map.bats` saves the new
# look there. arrows.jq follows the arrows in them, as nobody would check that by eye.
#
# shards: 4

load helpers

setup() {
  arkestra_setup; command -v jq >/dev/null 2>&1 || need jq
  make_repo; OUT="$REPO/.agent-out"; mkdir -p "$OUT/log"; echo "impl pane=%1  harness=pi  model=m" > "$OUT/PANES.md"
  T=1000
}
teardown() { unwatch; [ -z "${REPO:-}" ] || rm -rf "$REPO"; arkestra_teardown; }

ark() { ( cd "$REPO" && bash "$ARKESTRA" "$@" ); }
map() { ( cd "$REPO" && COLUMNS="${COLS:-110}" bash "$ARKESTRA" map "$@" ); }
plan() { printf 'goal: the goal\n' > "$OUT/PLAN"; printf '%s\n' "$@" >> "$OUT/PLAN"; }
# ran <n> <role> <part> <exit code> <summary> [<fact>...] — a run that has its result
ran() {
  local n="$1" d="$OUT/log/$1"; begun "$1" "$2" "$3" $((T + n * 60))
  shift 3; printf '%s\n' "$@" > "$d/done"; echo $((T + n * 60 + 45)) > "$d/ended"
}
begun() {      # <n> <role> <part> <when>
  mkdir -p "$OUT/log/$1"; printf '%s\n' "$2" codex m "" "$4" 12:00 > "$OUT/log/$1/who"
  printf 'GOAL do it\n' > "$OUT/log/$1/task"; [ -z "$3" ] || printf 'PART %s\n' "$3" >> "$OUT/log/$1/task"
}
# works <n> <role> <part> [<check>] — one that is under way, with something that passes for its watchdog
works() {
  begun "$1" "$2" "$3" $(( $(date +%s) - 64 )); echo "$1" > "$OUT/.log-$2"
  unwatch; [ -p "$FAKE_HOME/never" ] || mkfifo "$FAKE_HOME/never"
  ( let_go_of_bats; exec bash -c 'read -r _ < "$1"' wait "$FAKE_HOME/never" ) >/dev/null 2>&1 & WATCHER=$!
  echo "$WATCHER" > "$OUT/.sup-$2"
  [ -z "${4:-}" ] || echo "$4" > "$OUT/.checking-$2"
}
unwatch() { [ -z "${WATCHER:-}" ] || { kill "$WATCHER"; wait "$WATCHER"; } 2>/dev/null || true; WATCHER=""; }
has() { case "$output" in *"$1"*) return 0 ;; esac; echo "no \"$1\" in:"; echo "$output"; return 1; }
hasnt() { case "$output" in *"$1"*) echo "\"$1\" in:"; echo "$output"; return 1 ;; esac; }

A='a: alpha | src/a.js'; B='b: beta | src/b.js | a'

# ---------------------------------------------------------------------------
# how a part is doing
# ---------------------------------------------------------------------------

@test "a part waits for those it needs, and then can start" {
  plan "$A" "$B"
  run map; has "0 of 2 parts done"; has "ready"; has "can start"; has "waits"; has "needs alpha"
  ran 1 coding a 0 "made it" "changed: 1 file +3: src/a.js +3" "check: ok, npm test"
  run map; has "1 of 2 parts done"; has "src/a.js +3"; has "npm test ok"; has "can start"; hasnt "needs alpha"
}

@test "a part is done only if its check passed after the last change to its files" {
  plan "$A" "$B"
  ran 1 coding a 0 s "changed: 1 file +1: src/a.js +1" "check: ok, npm test a"
  ran 2 impl b 0 s "changed: 2 files +2: src/a.js +1, src/b.js +1" "check: ok, npm test b"
  run map; has "1 of 2 parts done"; has "recheck"; has "changed by beta, and npm test a has not passed since"
  # in whose task it passes again does not matter
  ran 3 impl b 0 s "changed: no files" "check: ok, npm test a"
  run map; has "2 of 2 parts done"; hasnt "recheck"
}

@test "without a check nothing is called done, unless nothing was changed" {
  plan "$A" 'r: review'
  ran 1 coding a 0 s "changed: 1 file +1: src/a.js +1" "ran: npm test ok"
  ran 2 arch r 0 "nothing wrong" "changed: no files"
  run map; has "1 of 2 parts done"; has "unchecked"; has "no check was run"; has "nothing wrong"
}

@test "each way to fail is told apart, with the reason in full" {
  plan 'a: alpha' 'b: beta' 'c: gamma' 'd: delta'
  ran 1 coding a 0 "NOT DONE: the key is missing" "changed: no files"
  ran 2 coding b 1 "all good" "changed: no files" "check: FAILED, npm test: exit 2: 3 tests failed"
  ran 3 coding c 124 "no output for 600s"
  ran 4 coding d 124 "BLOCKED: trust this folder?"
  run map; has "0 of 4 parts done"
  has "not done   alpha: the key is missing"; has "failed     beta: 3 tests failed"
  has "hung       gamma: no output for 600s"; has "blocked    delta: BLOCKED: trust this folder?"
}

@test "tries are counted" {
  plan "$A"
  ran 1 coding a 1 broke; ran 2 coding a 1 broke
  run map; has "2 times: broke"
  ran 3 coding a 0 s "changed: 1 file +1: src/a.js +1" "check: ok, npm test"
  run map; has "1 of 1 parts done"; has "npm test ok (try 3)"
}

@test "who works is shown, with the time, and who does not any more" {
  plan "$A" "$B"
  works 1 coding a
  run map; has "works 1m "; has "Engineer"
  echo "npm test" > "$OUT/.checking-coding"
  run map; has "checks 1m "; has "check: npm test"
  echo "Overwrite it?" > "$OUT/coding.blocked"
  run map; has "asks you"; has "Overwrite it? (answer in the Engineer's pane)"
  unwatch
  run map; has "stopped"; has "ended without a result"
}

@test "without a check, a task that changed something elsewhere has not done its part" {
  plan "$A" "$B"
  ran 1 coding a 0 s "changed: 1 file +1: package.json +1"
  run map; has "0 of 2 parts done"; has "unchecked"; has "outside    package.json +1"
  # nobody could say what it changed
  ran 1 coding a 0 s
  run map; has "0 of 2 parts done"; has "unchecked"
  # a reader changes nothing
  ran 1 arch a 0 "looks fine"
  run map; has "1 of 2 parts done"
}

@test "of a task that changed many files, all count, not only those in its result" {
  plan "$A" "$B"
  ran 1 coding a 0 s "changed: 1 file +1: src/a.js +1" "check: ok, t a"
  local few="x1 +1, x2 +1, x3 +1, x4 +1, x5 +1, x6 +1, x7 +1, x8 +1, and 2 more"
  ran 2 impl b 0 s "changed: 10 files +10: $few" "check: ok, t b"
  { for i in 1 2 3 4 5 6 7 8; do echo "1 0 x$i"; done; echo "1 0 src/a.js"; echo "3 2 src/b.js"; } > "$OUT/log/2/changed"
  run map; has "1 of 2 parts done"; has "recheck"; has "changed by beta"; has "src/b.js +3 -2"
  # the same before the run is in the log
  mv "$OUT/log/2/changed" "$OUT/.changed-impl"; mv "$OUT/log/2/done" "$OUT/impl.done"; echo 2 > "$OUT/.log-impl"
  run map; has "1 of 2 parts done"; has "changed by beta"
}

@test "a result counts before it is in the log" {
  plan "$A"
  works 1 coding a
  printf '0\nmade it\nchanged: 1 file +1: src/a.js +1\ncheck: ok, npm test\n' > "$OUT/coding.done"
  run map; has "1 of 1 parts done"
  # and that of another task is not taken for it
  works 2 coding a; echo 7 > "$OUT/.log-coding"
  run map; has "0 of 1 parts done"
}

@test "a result that arrives while the map is looking is not a worker that stopped" {
  plan "$A"; works 1 coding a; source_arkestra
  awk() { command awk "$@"; printf '0\nmade it\ncheck: ok, t\n' > "$OUT/coding.done"; }
  run eval 'map_facts "$OUT" | map_draw frame 100 40 0 auto'
  [ -f "$OUT/coding.done" ]; has "works 1m"; hasnt "stopped"
  run eval 'map_facts "$OUT" | map_draw frame 100 40 0 auto'
  has "1 of 1 parts done"
}

@test "files that belong to no part are named" {
  plan "$A" 'w: wild | lib/* docs'
  ran 1 coding a 0 s "changed: 5 files +9 -2: src/a.js +1, package.json +5 -2, lib/x/y.js +1, docs/z.md +1, lib.js +1" "check: ok, t"
  run map; has "outside    lib.js +1, package.json +5 -2: in no part, changed by alpha"; has "docs/z.md +1"
}

@test "tasks without a part, or with one that does not exist, are not lost silently" {
  plan "$A"
  ran 1 coding nope 0 s; ran 2 impl "" 0 s; ran 3 git "" 0 s "committed: 1 commit"
  run map; has '"nope", which the plan does not have'; has "1 task without a PART line"
}

@test "what files and workers are called cannot steer the terminal" {
  plan "$A" "$(printf 'x: \033[31mred\033]0;title\007')"
  ran 1 coding a 1 "$(printf 'x\033]0;t\007')" "$(printf 'changed: 1 file +1: \033[2Jevil.js +1')" "check: FAILED, t: exit 2"
  run map; has "evil.js"; hasnt "$(printf '\033')"; hasnt "$(printf '\007')"
}

@test "only what happened since the plan counts, and nothing of an earlier team" {
  plan "$A"; ran 1 coding a 0 "made it" "check: ok, t"; ran 2 coding a 0 "made it" "check: ok, t"
  run map; has "1 of 1 parts done"
  echo 2 > "$OUT/.log-before"; run map; has "0 of 1 parts done"
  echo 0 > "$OUT/.log-before"; echo 2 > "$OUT/.log-plan"; run map; has "0 of 1 parts done"
  ran 10 coding a 0 "made it" "check: ok, t"; run map; has "1 of 1 parts done"
}

@test "bytes that are no text do not get in the way" {
  plan "$A"; ran 1 coding a 0 "$(printf 'caf\351 \377')" "check: ok, t"; printf '\377\n' >> "$OUT/log/1/task"
  run map; has "1 of 1 parts done"
}

# ---------------------------------------------------------------------------
# the plan
# ---------------------------------------------------------------------------

@test "without a plan the map says how to get one" {
  run map; [ "$status" -eq 0 ]; has 'map --plan'; has "Tell the lead"
  rm -rf "$OUT"; run map; [ "$status" -eq 0 ]; has "Tell the lead"
}

@test "the lead is told the format, and its example is a plan" {
  run ark map --plan </dev/null; [ "$status" -eq 0 ]; has "PART <id>"; hasnt "The plan now"
  printf '%s\n' "$output" | sed -n "/<<'PLAN'/,/^PLAN/p" | sed '1d;$d' > "$FAKE_HOME/example"
  run ark map --plan < "$FAKE_HOME/example"; [ "$status" -eq 0 ]; has "a new plan"; has "tokens mailer api review"
  diff "$FAKE_HOME/example" "$OUT/PLAN"
  run ark map --plan </dev/null; has "The plan now"; has "review: security review"
}

@test "a plan with mistakes is not saved, and they are named" {
  plan "$A"; cp "$OUT/PLAN" "$FAKE_HOME/before"
  bad() { local want="$1"; shift; run ark map --plan < <(printf '%s\n' "$@"); [ "$status" -ne 0 ] && has "$want" && diff "$FAKE_HOME/before" "$OUT/PLAN"; }
  bad 'no line "goal: <the goal>"' "$A"
  bad "there are no parts" "goal: g"
  bad 'beta needs "zzz", which is no part' "goal: g" "$A" "b: beta | | a zzz"
  bad 'two parts are called "a"' "goal: g" "$A" "$A"
  bad "this is no part: and some words" "goal: g" "$A" "and some words"
  bad "form a circle" "goal: g" "a: alpha | | b" "b: beta | | a"
}

@test "a plan can grow without losing what was done; another goal starts from nothing" {
  ran 1 coding a 0 "for an earlier goal"
  run ark map --plan < <(printf '%s\n' "goal: g" "$A"); has "a new plan"
  run map; has "0 of 1 parts done"
  ran 2 coding a 0 "made it" "check: ok, t"
  run ark map --plan < <(printf '%s\n' "goal: g" "$A" "$B"); has "what was done still counts"
  run map; has "1 of 2 parts done"
  run ark map --plan < <(printf '%s\n' "goal: another" "$A"); has "a new plan"
  run map; has "0 of 1 parts done"
}

@test "a plan that was broken by hand is still drawn, and says what is wrong" {
  plan 'a: alpha | src/a.js | b' 'b: beta | src/b.js | a' 'c: gamma | | zzz c' '- a list?' ''
  run map; [ "$status" -eq 0 ]; has "circle"; has 'gamma needs "zzz"'; has "this is no part: - a list?"; has "0 of 3 parts done"
}

@test "map says what it does not understand" {
  run ark map nope; [ "$status" -ne 0 ]; has "map [--shape right|down|list]"
  run ark map --shape; [ "$status" -ne 0 ]; has "--shape is"
  run ark map --shape round; [ "$status" -ne 0 ]; has "--shape is"
  rm "$OUT/PANES.md"; run ark map --plan < <(echo "goal: g"); [ "$status" -ne 0 ]; has "no team"
}

@test "a task without a part is pointed out, once there is a plan" {
  plan "$A" "$B"; source_arkestra      # which has a B of its own
  mv "$OUT/PLAN" "$OUT/later"; run map_hint "GOAL x" "$OUT"; [ -z "$output" ]
  mv "$OUT/later" "$OUT/PLAN"
  run map_hint $'GOAL x\nPART b\nmore' "$OUT"; [ -z "$output" ]
  run map_hint $'GOAL x\nPART: a' "$OUT"; [ -z "$output" ]
  run map_hint "GOAL x, a PART of it" "$OUT"; has 'no line "PART <id>"'; has "(a b)"
  run map_hint $'GOAL x\nPART goal' "$OUT"; has "(a b)"
}

# ---------------------------------------------------------------------------
# the picture
# ---------------------------------------------------------------------------

# a goal half way: done, changed by a later task, failed, waiting, and a file outside
half_way() {
  printf '%s\n' 'goal: Log in with a magic link' 'tokens: token store | src/token.js' 'mailer: mailer | src/mail.js' \
    'api: login API | src/api/* | tokens mailer' 'page: login page | src/pages/* | api' 'review: security review | | api' > "$OUT/PLAN"
  ran 1 coding tokens 0 s "changed: 1 file +84: src/token.js +84" "check: ok, npm test token"
  ran 2 impl mailer 1 s "changed: 1 file +29 -1: src/mail.js +29 -1" "check: FAILED, npm test mail: exit 1: the address is not escaped"
  ran 3 impl mailer 0 s "changed: 1 file +1 -1: src/mail.js +1 -1" "check: ok, npm test mail"
  ran 4 coding api 0 s "changed: 3 files +44: src/api/login.js +40, src/token.js +1, package.json +3" "check: ok, npm test api"
  ran 5 impl page 1 s "changed: 1 file +58: src/pages/login.jsx +58" "check: FAILED, npm test page: exit 1: the page is empty"
}
picture() {      # <columns> <rows> <shape> [<color>], at a fixed time
  source_arkestra; date() { echo 1400; }
  map_facts "$OUT" | map_draw frame "$1" "$2" "${4:-0}" "$3"
}

@test "the pictures look as they should" {
  half_way
  local what f
  for what in "right 130 40" "down 80 40" "list 60 20"; do
    set -- $what; f="$BATS_TEST_DIRNAME/fixtures/map-$1.txt"
    [ -z "${UPDATE:-}" ] || picture "$2" "$3" auto > "$f"
    diff -u "$f" <(picture "$2" "$3" auto) || { echo "$1 looks different"; return 1; }
  done
}

@test "color changes no text, and a pipe gets none" {
  half_way
  local esc; esc=$(printf '\033')
  picture 130 40 auto 1 | grep -q "$esc"
  diff <(picture 130 40 auto 1 | sed "s/$esc\[[0-9;]*m//g") "$BATS_TEST_DIRNAME/fixtures/map-right.txt"
  run map; hasnt "$esc"
}

@test "nothing is larger than the pane, whatever its size" {
  half_way
  ran 6 impl page 1 "$(printf 'a_very_long_word%.0s' $(seq 1 12)) and $(printf 'many more %.0s' $(seq 1 40))"
  local w h shape
  for w in 40 60 80 131; do for h in 16 24 50; do for shape in auto down; do
    picture "$w" "$h" "$shape" > "$FAKE_HOME/frame"
    jq -R -e --argjson w "$w" 'select(length > $w)' "$FAKE_HOME/frame" && { echo "too wide at $w x $h"; return 1; }
    [ "$(grep -c '' "$FAKE_HOME/frame")" -le "$h" ] || { echo "too high at $w x $h"; cat "$FAKE_HOME/frame"; return 1; }
  done; done; done
  true
}

@test "boxes stay where they are, whatever happens in them" {
  half_way
  corners() { picture 130 60 auto | jq -rR '[match("[┌┏][─╌━] "; "g").offset] | select(. != []) | "\(input_line_number) \(.)"'; }
  corners > "$FAKE_HOME/later"; rm -r "$OUT/log"; mkdir "$OUT/log"; corners > "$FAKE_HOME/start"
  [ "$(grep -c '' "$FAKE_HOME/start")" = 3 ] || { cat "$FAKE_HOME/start"; return 1; }
  diff "$FAKE_HOME/start" "$FAKE_HOME/later"
}

# plans <seed> <how many> — made-up ones, always the same: "plan p0: p1:p0 p2:p0,p1"
plans() {
  awk -v x="$1" -v many="$2" 'function dice(n) { x = (x * 16807) % 2147483647; return x % n }
    BEGIN { for (i = 0; i < many; i++) { n = 2 + dice(8); line = "plan"
      for (k = 0; k < n; k++) { split("", has); line = line " p" k ":"; sep = ""
        for (j = dice(4); j > 0 && k > 0; j--) { u = dice(k); if (!(u in has)) { has[u] = 1; line = line sep "p" u; sep = "," } } }
      print line } }'
}
# follow <seed> <how many> <shape> <columns> — draw them, and count what following the arrows says
follow() {
  source_arkestra; local p l
  plans "$1" "$2" | while IFS= read -r p; do
    printf '%s\n' "$p"
    printf 'PLAN\t1\tgoal: g\n'"$(for l in ${p#plan }; do printf 'PLAN\\t2\\t%s: %s | f | %s\\n' "${l%%:*}" "${l%%:*}" "${l#*:}"; done)" | map_draw frame "$4" 200 0 "$3"
  done > "$FAKE_HOME/pictures"
  jq -nRr -f "$BATS_TEST_DIRNAME/arrows.jq" "$FAKE_HOME/pictures" > "$FAKE_HOME/said"
  [ "$(grep -c '' "$FAKE_HOME/said")" = "$2" ] || { echo "only $(grep -c '' "$FAKE_HOME/said") of $2 were drawn"; return 1; }
  if grep WRONG "$FAKE_HOME/said"; then return 1; fi
  # most plans can be drawn; the others are a list, which is right but not the idea
  [ "$(grep -c '^ok' "$FAKE_HOME/said")" -ge $(( $2 * 8 / 10 )) ] || { sort "$FAKE_HOME/said" | uniq -c; return 1; }
}

@test "every arrow leads from a part to one that needs it: to the right" {
  follow 7 50 right 200
}
@test "every arrow leads from a part to one that needs it: down" {
  follow 77 50 down 120
}
@test "every arrow leads from a part to one that needs it: what fits" {
  follow 777 50 auto 100
}

@test "a wrong arrow would be noticed" {
  half_way
  echo "plan tokens: mailer: api:tokens,mailer page:api review:api" > "$FAKE_HOME/said"
  # the names have to be the ids here
  sed -E 's/^([a-z]+): [^|]*/\1: \1 /' "$OUT/PLAN" > "$OUT/PLAN.new"; mv "$OUT/PLAN.new" "$OUT/PLAN"
  picture 130 40 right > "$FAKE_HOME/good"
  said() { cat "$FAKE_HOME/said" "$1" | jq -nRr -f "$BATS_TEST_DIRNAME/arrows.jq"; }
  [ "$(said "$FAKE_HOME/good")" = ok ]
  # one line less, and one arrow less
  sed 's/┘/ /' "$FAKE_HOME/good" > "$FAKE_HOME/bad1"; sed 's/▶/ /' "$FAKE_HOME/good" > "$FAKE_HOME/bad2"
  [[ "$(said "$FAKE_HOME/bad1")" == WRONG* ]] || { cat "$FAKE_HOME/bad1"; false; }
  [[ "$(said "$FAKE_HOME/bad2")" == WRONG* ]] || { cat "$FAKE_HOME/bad2"; false; }
}
