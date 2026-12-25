# shellcheck shell=bash
# =====================================================================
# `arkestra map` — EXPERIMENTAL, and therefore not in the help: the parts of a goal as a
# diagram, and how each is doing. It only looks, like status. What it shows comes from the
# runs in log/, so nobody has to report anything. The lead adds two things, if the user asks
# it to: the plan (map --plan, kept in PLAN), and a line "PART <id>" in each task.
# map.jq draws; here are the facts for it, the plan, and the pane.
# =====================================================================
# map_facts <out> — each line of the files that count, as "<file> <line number> <text>".
# Fails if one of them went away meanwhile: then the next look will do.
map_facts() {
  local out="$1" list="" r n f before plan cli
  before=$(cat "$out/.log-before" 2>/dev/null || true); plan=$(cat "$out/.log-plan" 2>/dev/null || true)
  before="${before:-0}"; [ "${plan:-0}" -le "$before" ] || before="$plan"
  # who is at work comes first: a result that arrives meanwhile is then read below, while the
  # other way round its worker would be neither at work nor finished
  for r in $PRIORITY; do
    [ -f "$out/.log-$r" ] && [ ! -f "$out/$r.done" ] || continue
    supervisor_alive "$(cat "$out/.sup-$r" 2>/dev/null || true)" || continue
    printf 'alive-%s\t1\t1\n' "$r"
    cli=$(cat "$out/.view-$r" 2>/dev/null) || continue
    printf 'now-%s\t1\t%s\n' "$r" "$(tail -c 65536 "$out/$r.events.jsonl" 2>/dev/null \
      | render now "$cli" "${out%/.agent-out}" 2>/dev/null | head -n 1)"
  done
  for n in $(run_list "$out"); do
    [ "$n" -gt "$before" ] || continue
    for f in who task ended "done" changed; do [ ! -s "$out/log/$n/$f" ] || list="$list log/$n/$f"; done
  done
  for r in $PRIORITY; do
    for f in ".log-$r" "$r.done" ".ended-$r" ".changed-$r" ".checking-$r" "$r.blocked"; do [ ! -s "$out/$f" ] || list="$list $f"; done
  done
  # shellcheck disable=SC2086  # none of these names has a space
  ( cd "$out" && LC_ALL=C awk '{ print FILENAME "\t" FNR "\t" $0 }' PLAN $list ) 2>/dev/null
}
# map_draw <frame|check> <columns> <rows> <color> <shape> — facts on stdin
map_draw() {
  local r names=""
  for r in $PRIORITY; do names="$names$r=$(role_name "$r");"; done
  jq -nRr --arg mode "$1" --argjson cols "$2" --argjson rows "$3" --argjson color "$4" --arg shape "$5" \
    --argjson now "$(date +%s)" --arg names "$names" -f "$(self_dir)/map.jq"
}
map_parts() { sed -nE 's/^ *([A-Za-z0-9_-]+) *:.*/\1/p' "$1/PLAN" 2>/dev/null | grep -vix goal | tr '\n' ' '; }
map_missing() {
  cat <<EOF
 This goal has no map yet (experimental). Tell the lead:

   Run "$INVOKE map --plan" and follow it for this goal.

 It then writes down the parts of the goal, and names the part in each task.
EOF
}

# map_plan <out> — take the lead's plan from stdin. Without one, say what it looks like.
map_plan() {
  local out="$1" text="" bad goal old ids
  [ -t 0 ] || text=$(tr -d '\r')
  if [ -z "$text" ]; then
    cat <<EOF
Give the parts of the goal, 3 to 9 of them, each something that can be checked on its own:

$INVOKE map --plan <<'PLAN'
goal: Log in with a magic link
tokens: token store | src/token.js
mailer: mailer | src/mail.js test/mail.test.js
api: login API | src/api/* | tokens mailer
review: security review | | api
PLAN

A part is  <id>: <name> | <its files> | <ids of the parts it needs>.  Files and needs may be
left out; * stands for anything. Then put a line "PART <id>" into every task you dispatch,
and use --check, as a part whose check has not passed is not shown as done.
If the plan changes, give all of it again, with the same goal line and the same ids.
EOF
    [ ! -s "$out/PLAN" ] || { printf '\nThe plan now:\n\n'; cat "$out/PLAN"; }
    return 0
  fi
  bad=$(printf '%s\n' "$text" | LC_ALL=C awk '{ print "PLAN\t" FNR "\t" $0 }' | map_draw check 80 24 0 auto) || die "the plan could not be read"
  [ -z "$bad" ] || die "not saved: $(printf '%s' "$bad" | tr '\n' ';' | sed 's/;/; /g') (the format: $INVOKE map --plan)"
  goal_of() { sed -nE 's/^ *[Gg][Oo][Aa][Ll] *: *//p' | head -n 1; }
  goal=$(printf '%s\n' "$text" | goal_of); old=$(goal_of 2>/dev/null < "$out/PLAN" || true)
  # what was done for an earlier goal is no news about this one
  if [ "$goal" != "$old" ] || [ ! -f "$out/.log-plan" ]; then last_run "$out" > "$out/.log-plan"; old=""; fi
  printf '%s\n' "$text" > "$out/PLAN.tmp"; mv -f "$out/PLAN.tmp" "$out/PLAN"; ids=$(map_parts "$out")
  printf "${GREEN}✓${NC} %s. Put a line \"PART <id>\" into every task: %s\n" \
    "$(if [ -n "$old" ]; then echo "the plan is changed, what was done still counts"; else echo "a new plan"; fi)" "${ids% }"
  printf "  the user can watch it with: %s map\n" "$INVOKE"
}
# map_hint <task> <out> — once there is a plan, a task that names no part of it is lost to it
map_hint() {
  local ids id
  [ -s "$2/PLAN" ] || return 0
  ids=$(map_parts "$2")
  id=$(printf '%s\n' "$1" | sed -nE 's/^ *PART:? +([A-Za-z0-9_-]+).*/\1/p' | head -n 1)
  case " $ids" in *" ${id:-?} "*) return 0 ;; esac
  printf "  ${YELLOW}!${NC} the task has no line \"PART <id>\" with a part of the plan (%s), so the map cannot place it\n" "${ids% }" >&2
}

# map_live <out> <shape> — until q or Ctrl-C, on a screen of its own
map_live() {
  local out="$1" shape="$2" size facts="" seen="" beat frame key saved color=1
  [ -z "${NO_COLOR:-}" ] || color=0
  saved=$(stty -g 2>/dev/null || true)
  # shellcheck disable=SC2064  # what it is now
  trap "printf '\033[?25h\033[?1049l'; stty '$saved' 2>/dev/null || true" EXIT
  trap 'exit 0' INT TERM HUP
  stty -echo 2>/dev/null || true
  printf '\033[?1049h\033[?25l'
  while :; do
    size=$(stty size 2>/dev/null) || size=""
    case "$size" in ""|0*|*" 0") size="24 80" ;; esac
    if [ ! -s "$out/PLAN" ]; then facts=""; else facts=$(map_facts "$out") || facts="gone"; fi
    # the clock runs while somebody works; for the ages of the results once a minute will do
    case "$facts" in *alive-*) beat=$(date +%s) ;; *) beat=$(( $(date +%s) / 60 )) ;; esac
    if [ "$facts" != gone ] && [ "$size $beat $facts" != "$seen" ]; then
      seen="$size $beat $facts"
      if [ -z "$facts" ]; then frame=$(map_missing)
      else frame=$(printf '%s\n' "$facts" | map_draw frame "${size#* }" "${size% *}" "$color" "$shape" 2>&1) || true; fi
      # over the old picture and in one go, so that nothing flickers
      printf '\033[?2026h\033[H%s\033[J\033[?2026l' "$(printf '%s\n' "$frame" | head -n "${size% *}" | sed "s/\$/$(printf '\033')[K/")"
    fi
    key=""
    if [ -t 0 ]; then IFS= read -rsn1 -t 1 key || true; else sleep 1; fi
    case "$key" in q|Q) exit 0 ;; esac
  done
}

cmd_map() {
  local repo out shape=auto plan="" facts
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --plan) plan=1 ;;
      --shape) shift; shape="${1:-}"
               case "$shape" in right|down|list) : ;; *) die "--shape is right, down or list" ;; esac ;;
      *) die "map [--shape right|down|list], or for the lead: map --plan" ;;
    esac
    shift
  done
  repo=$(git rev-parse --show-toplevel 2>/dev/null) || die "not in a git repo"
  out="$repo/.agent-out"
  command -v jq >/dev/null 2>&1 || die "the map needs jq (https://jqlang.org)"
  if [ -n "$plan" ]; then
    [ -s "$out/PANES.md" ] || die "no team is running here, so there is nothing to plan for"
    map_plan "$out"
  elif [ -t 1 ]; then map_live "$out" "$shape"
  elif [ ! -s "$out/PLAN" ]; then map_missing
  else
    facts=$(map_facts "$out") || facts=$(map_facts "$out") || die "the team is just going away"
    printf '%s\n' "$facts" | map_draw frame "${COLUMNS:-100}" 999 0 "$shape"
  fi
}
