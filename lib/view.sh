# shellcheck shell=bash
# =====================================================================
# THE STEP VIEW: what a worker does, as lines a person can follow
# =====================================================================
# Left to themselves the CLIs print too much (every line of every command) or
# nothing at all until they are done. Those that can report their work as JSON
# events are run that way instead, and render.jq turns the events into one line per
# step. The same events say how the run ended and whether a command is running,
# which no longer has to be guessed from the text in the pane.
#
#   <role>.events.jsonl  the events as the CLI sent them    <role>.err  its stderr
#   .view-<role>         names the CLI; only there while the last run uses this view

# render <view|result|state|now> <cli> <workspace>   — events on stdin
render() {
  jq -nRj --arg mode "$1" --arg cli "$2" --arg ws "$3" --argjson cols 80 --argjson color 0 \
    --arg role "" --arg model "" --arg task "" --arg app "" -f "$(self_dir)/render.jq"
}

# has_view <cli> — can its work be shown as steps here? Tried, not assumed: jq may be
# missing or too old, and then the CLI simply shows its own output.
has_view() {
  [ "${ARKESTRA_VIEW:-steps}" != raw ] && [ -n "$(harness_spec "$1" events m t)" ] || return 1
  [ "$(echo '{}' | render result "$1" / 2>/dev/null | head -1)" = fail ]
}

# out_of_service — did the run fail because of the service, and not over the task? Then
# somebody else can have the task. It goes by what the CLI says itself, never by what the
# agent says. Uses $ec $sum $cut and what the run left in $out.
# shellcheck disable=SC2154  # run_tools and view_script set what it uses
out_of_service() {
  [ "$ec" != 0 ] && [ "$ec" -lt 128 ] && [ -z "${cut:-}" ] || return 1
  case "$ec" in 126|127) return 0 ;; esac                        # there is no such program
  # A refusal names the command, and that can have any of the words below in it.
  case "$sum" in "${cli:-} is not installed") return 0 ;;
    "NOT DONE"*|UNFINISHED:*|EMPTY:*|"exit code "*|"permission required"*) return 1 ;; esac
  printf '%s\n' "$sum" | grep -qiE \
"(usage|rate|session|weekly|daily|hourly|monthly|spend(ing)?|request) ?-?limit|hit your .*limit|limit (reached|exceeded)|too many requests|quota|exhausted|credit|billing|balance|payment|subscription|expired|revoked\
|overloaded|capacity|unavailable|internal (server )?error|server error|bad gateway|gateway time|(status|error|code|http)[^0-9]{0,12}(40[1239]|429|5[0-9][0-9])([^0-9]|\$)|^(40[123]|429|5[0-9][0-9])([^0-9]|\$)\
|log(ged)? ?(in|out)([^a-z]|\$)|sign(ed)? ?(in|out)([^a-z]|\$)|unauthori[sz]ed|unauthenticated|authenticat|api.?key|credential|access token|forbidden\
|connect(ion|ing)?([^a-z]|\$)|econn|enotfound|network|timed out|timeout|disconnected|fetch failed|could not resolve\
|model.*(not (found|exist|available|supported|recognized)|unknown|no longer)|(unknown|no such|no) models?([^a-z]|\$)|no.adapter"
}

# What a CLI wrote to stderr before it died, without its call stack and the code around it,
# and the one line of that which says why.
no_stack() { grep -v -e '^ *$' -e '^Reading additional input' -e '^See log: ' -e '^  *at ' -e '^ *[0-9][0-9]* | ' -e '^ *\^ *$' | tail -n 5; }
reason() { awk 'tolower($0) ~ /^ *(error|fatal): / { e = $0 } { l = $0 } END { print (e != "" ? e : l) }'; }

# view_script <role> <task> — the part of a pane's program that runs the worker and
# shows its steps, after what run_tools prints. Leaves the exit code in $ec and the summary
# in $sum. No worker can wait for an answer: its input is empty.
# CHAIN says who may do the task. If the service of one fails, the next takes over: at once,
# in the same pane, and still within the same run. The Git Operator hands over only what it
# has not begun, as nobody could tell how far a commit or push had got.
#   .down              whose service failed, and when      .switched-<role>  the same as facts
#   .who-<role>        who has the task now, if it is not the one the pane stands for
view_script() {
  local role="$1" task="$2" n=0 cli own model t EFFORT
  printf 'jq=%s\nprogram=%s\ntask=%s\n' \
    "$(shquote "$(command -v jq)")" "$(shquote "$(self_dir)/render.jq")" "$(shquote "$task")"
  t=$(compose_task "$role" "$task")
  while read -r cli own model <&3; do
    [ "$n" = 0 ] || has_view "$cli" || continue
    n=$((n+1)); EFFORT="${own#-}"
    [ "$n" != 2 ] || ! writes "$role" || [ "$role" = git ] || t="Another agent had this task before you. It was cut off, as its service failed, and may have changed files already: look at git status and git diff first, and go on from there.

$t"
    printf 'cli_%s=%s own_%s=%s model_%s=%s\nworker_%s() {\n%s\n}\n' "$n" "$cli" "$n" "$(shquote "$own")" "$n" "$(shquote "$model")" \
      "$n" "$(harness_spec "$cli" events "$(shquote "$model")" "$(shquote "$t")")"
  done 3<<EOF
$CHAIN
EOF
  printf 'count=%s\n' "$n"
  cat <<'EOF'
render() {
  "$jq" -nRj --unbuffered --arg mode "$1" --arg cli "$cli" --arg ws "$ws" --argjson cols "$cols" \
    --argjson color "$color" --arg role "$name" --arg model "$model" --arg task "$task" \
    --arg app "${app:-}" -f "$program"
}
plain() { sed "s/$(printf '\033')\[[0-9;?]*[a-zA-Z]//g" | tr -d '\000-\010\013-\037\177'; }

n=1
while :; do
eval "cli=\$cli_$n model=\$model_$n"
# Ctrl-C is for the worker: the view lives on to show how it ended. And if the view
# itself breaks, the worker must not notice.
beside "$out/$role.out.raw" & clock=$!
"worker_$n" </dev/null 2>"$out/$role.err" | (
  trap '' INT
  tee "$out/$role.events.jsonl" \
    | { render view || { echo "  (the view broke off; the worker goes on)"; cat >/dev/null; }; } \
    | tee -a "$out/$role.out.raw"
)
ec=${PIPESTATUS[0]}
kill "$clock" 2>/dev/null; wait "$clock" 2>/dev/null

result=$(render result < "$out/$role.events.jsonl" 2>/dev/null) || result=fail
sum=$(printf '%s\n' "$result" | sed -n 2p)
ran=$(printf '%s\n' "$result" | sed -n 3p)
printf '%s\n' "$result" | sed -n 4p > "$out/.tokens-$role"
printf '%s\n' "$result" | sed 1,4d > "$out/$role.answer.md"
case "$ec:$result" in
  0:ok*) : ;;
  0:*)   ec=1 ;;                                   # it says so itself, or never answered
  *:ok*) sum="exit code $ec after: $sum"; printf '  exit code %s\n' "$ec" | tee -a "$out/$role.out.raw" ;;
esac
if [ -z "$sum" ]; then                             # it died without a word: stderr has the reason
  why=$(plain < "$out/$role.err" | no_stack)
  [ -z "$why" ] || printf '%s\n' "$why" | sed 's/^/  /' | tee -a "$out/$role.out.raw"
  sum=$(printf '%s\n' "$why" | reason)
  [ -n "$sum" ] || sum="the worker stopped before it was finished"
fi
# what starts it (a sandbox, a pipe) says so in its own words, and with an exit code of its own
[ "$ec" = 0 ] || command -v "$cli" >/dev/null 2>&1 || sum="$cli is not installed"
printf '%s\n' "$sum" > "$out/.sum-$role"

out_of_service || break
why=$(printf '%s' "$sum" | tr '\n\t' '  ' | clip 160)
printf '%s\t%s\t%s\t%s\n' "$(date +%s)" "$cli" "$model" "$why" >> "$out/.down"
[ "$n" -lt "$count" ] || break
if [ "$role" = git ] && [ -n "$(render now < "$out/$role.events.jsonl" 2>/dev/null)" ]; then
  echo "switched: to nobody, as $cli had already begun; see what is committed before you go on" >> "$out/.switched-$role"; break
fi
from=$cli; n=$((n+1)); eval "cli=\$cli_$n model=\$model_$n own=\$own_$n"
echo "switched: to $cli · $model, as $from failed: $why" >> "$out/.switched-$role"
printf '\n  %s cannot go on. %s takes over.\n\n' "$from" "$cli" | tee -a "$out/$role.out.raw"
# what the first one left running must not go on beside the next
end_procs "$role" "$out" "$$"; proc_line "$$" > "$out/.procs-$role"
printf '%s\n%s\n%s\n' "$cli" "$model" "${own#-}" > "$out/.who-$role"
echo "$cli" > "$out/.view-$role"
[ -z "${app:-}" ] || { say idle "$title"; app=$cli; say working "$title"; }
done
EOF
}

# new_view <role> <out> [<cli>] — forget the last run's working files, and note whether
# the next one shows its steps. (The result, .done and .out, is the caller's to drop,
# once it is certain that there will be a next one.)
new_view() {
  local f
  for f in "$1".out.raw "$1".err "$1".events.jsonl "$1".answer.md "$1".check ".sum-$1" ".view-$1" ".facts-$1" ".checking-$1" ".tokens-$1" ".switched-$1" ".who-$1" ".changed-$1"
  do rm -f "${2:?}/$f"; done
  [ -z "${3:-}" ] || printf '%s\n' "$3" > "$2/.view-$1"
  [ -z "$SWITCHED" ] || { echo "switched: $SWITCHED" > "$2/.switched-$1"; first_of_chain > "$2/.who-$1"; }
}
# first_of_chain — its CLI, model and effort, a line each, as in .who-<role>
first_of_chain() {
  local cli own model
  read -r cli own model <<EOF
$CHAIN
EOF
  printf '%s\n%s\n%s\n' "$cli" "$model" "${own#-}"
}

# view_collect <role> <out> — the steps as plain text, without arkestra's header
view_collect() {
  local esc; esc=$(printf '\033')
  LC_ALL=C sed -e "s/$esc\[[0-9;?]*[a-zA-Z]//g" -e "s/$esc\][^$esc]*${esc}[\\]//g" "$2/$1.out.raw" 2>/dev/null \
    | sed '1,/^╰─$/d' > "$2/$1.out"
}
