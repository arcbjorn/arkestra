# shellcheck shell=bash
# =====================================================================
# `arkestra status` — a line per role: what it does now, or how it ended. Only looks:
# nothing is changed or started.
# =====================================================================
# role_state <line of PANES.md> <out> [<bytes>] — sets S_ROLE, S_NAME, S_CLI, S_COLOR, S_STATE, S_MORE.
# With <bytes> only the end of a long report is read, which is enough for the step.
role_state() {
  local line="$1" out="$2" since cli model
  S_ROLE="${line%% *}"; S_NAME=$(role_name "$S_ROLE"); S_MORE=""
  S_CLI=$(printf '%s' "$line" | sed -E 's/.*harness=([^ ]+).*/\1/'); model=$(printf '%s' "$line" | sed -E 's/.*model=(.+)$/\1/')
  if [ -s "$out/.who-$S_ROLE" ]; then S_CLI="$(sed -n 1p "$out/.who-$S_ROLE") · $(sed -n 2p "$out/.who-$S_ROLE"), for $S_CLI"
  else S_CLI="$S_CLI · $model"; fi
  if [ ! -f "$out/.current-$S_ROLE" ] && [ ! -f "$out/.block-$S_ROLE" ]; then S_COLOR="$GRAY"; S_STATE="idle"
  elif [ -f "$out/$S_ROLE.done" ]; then
    read_result "$S_ROLE" "$out"; S_MORE="$R_SUM"
    if [ "$R_CODE" = 0 ]; then S_COLOR="$GREEN"; S_STATE="done"; else S_COLOR="$RED"; S_STATE="$R_WORD"; fi
  elif [ -f "$out/$S_ROLE.blocked" ]; then
    S_COLOR="$YELLOW"; S_STATE="asks you"; S_MORE="$(cat "$out/$S_ROLE.blocked" 2>/dev/null) (answer in its pane)"
  else
    since=$(cat "$out/.since-$S_ROLE" 2>/dev/null || date +%s)
    S_COLOR="$CYAN"; S_STATE="works, $(took $(( $(date +%s) - since )))"
    if ! supervisor_alive "$(cat "$out/.sup-$S_ROLE" 2>/dev/null || true)"; then
      S_COLOR="$YELLOW"; S_STATE="unknown"; S_MORE="nothing watches this run any more; $INVOKE wait $S_ROLE looks after it"
    elif [ -f "$out/.checking-$S_ROLE" ]; then S_MORE="check: $(cat "$out/.checking-$S_ROLE" 2>/dev/null || true)"
    elif cli=$(cat "$out/.view-$S_ROLE" 2>/dev/null); then
      S_MORE=$(tail -c "${3:-99999999}" "$out/$S_ROLE.events.jsonl" 2>/dev/null | render now "$cli" "${out%/.agent-out}" 2>/dev/null || true)
    fi
  fi
}

cmd_status() {
  local repo out line runs="" back=""
  repo=$(git rev-parse --show-toplevel 2>/dev/null) || die "not in a git repo"
  out="$repo/.agent-out"
  [ -s "$out/PANES.md" ] || { printf "  no team is running here. All teams: %s sessions\n" "$INVOKE"; return 0; }
  if team_load "$out"; then runs=1
  else printf "  ${YELLOW}the team is not running any more. This is what it left:${NC}\n"; back=1; fi
  case "${runs:+$(lead_state "$out")}" in ""|up) : ;;
    *) back=1; printf "  ${B}%-12s${NC}  ${YELLOW}%-14s${NC}\n" Orchestrator "$(lead_state "$out")" ;; esac
  while IFS= read -r line; do
    [ -n "${line%% *}" ] || continue
    role_state "$line" "$out"
    if [ -n "$runs" ] && ! is_open "$S_ROLE" "$out"; then
      back=1
      case "$S_STATE" in
        idle|works*|unknown|"asks you") S_STATE=closed; S_COLOR="$YELLOW"; S_MORE="" ;;
        *) S_MORE="$S_MORE${S_MORE:+ · }its pane is closed" ;;
      esac
    fi
    printf "  ${B}%-12s${NC}  ${S_COLOR}%-14s${NC}  ${GRAY}%s${NC}\n" "$S_NAME" "$S_STATE" "$S_CLI"
    [ -z "$S_MORE" ] || printf "                %s\n" "$S_MORE"
  done < "$out/PANES.md"
  [ -z "$back" ] || in_lead || printf "  ${GRAY}to bring back what is closed: %s restore${NC}\n" "$INVOKE"
}

# `arkestra line` — the same for the bottom of the Claude lead's pane, where Claude Code
# shows it every few seconds (see lead_settings): a line for each worker at work, and one for
# the others. Nothing as long as no one had a task.
cmd_line() {
  local out line rest="" began="" sep=""
  out="$(git rev-parse --show-toplevel 2>/dev/null)/.agent-out"; [ -s "$out/PANES.md" ] || return 0
  while IFS= read -r line; do
    [ -n "${line%% *}" ] || continue
    role_state "$line" "$out" 65536
    [ "$S_STATE" = idle ] || began=1
    case "$S_STATE" in
      works*) printf "${CYAN}▶${NC} ${B}%s${NC} ${GRAY}%s${NC}  %s\n" "$S_NAME" "${S_STATE#works, }" "$S_MORE" ;;
      "asks you"|unknown) printf "${YELLOW}! ${B}%s${NC} ${YELLOW}%s${NC}  %s\n" "$S_NAME" "$S_STATE" "$S_MORE" ;;
      *) rest="$rest$sep$S_COLOR$S_NAME $S_STATE$NC"; sep=" ${GRAY}·${NC} " ;;
    esac
  done < "$out/PANES.md"
  if [ -n "$began" ] && [ -n "$rest" ]; then printf "$(printf '%s' "$rest" | sed 's/%/%%/g')\n"; fi
}

# =====================================================================
# `arkestra log` — every task of the team and what came of it. A role's files are
# overwritten by its next task, so each run also has a folder of its own, log/<number>.
# =====================================================================
run_list() {
  local d
  for d in "$1"/log/*/; do d="${d%/}"; d="${d##*/}"; case "$d" in *[!0-9]*) : ;; *) echo "$d" ;; esac; done | sort -n
}
last_run() { local n; n=$(run_list "$1" | tail -n 1); echo "${n:-0}"; }

# new_run <role> <out> <cli> <model> <task> — a folder for the run that has just begun
new_run() {
  local n; mkdir -p "$2/log" || return 0; n=$(last_run "$2")
  while n=$((n+1)); ! mkdir "$2/log/$n" 2>/dev/null; do [ "$n" -lt 99999 ] || return 0; done
  printf '%s\n' "$1" "$3" "$4" "${EFFORT:-}" "$(cat "$2/.since-$1")" "$(date +%H:%M)" > "$2/log/$n/who"
  printf '%s\n' "$5" > "$2/log/$n/task"
  echo "$n" > "$2/.log-$1"
}
# keep_run <role> <out> — copy the result of the role's last run there, if it has one
keep_run() {
  local n f
  n=$(cat "$2/.log-$1" 2>/dev/null) && [ -d "$2/log/$n" ] && [ -f "$2/$1.done" ] || return 0
  for f in "done" out answer.md check; do [ ! -f "$2/$1.$f" ] || cp "$2/$1.$f" "$2/log/$n/$f" || true; done
  for f in ended tokens changed; do cp "$2/.$f-$1" "$2/log/$n/$f" 2>/dev/null || true; done
  if [ -s "$2/.who-$1" ]; then      # who really did it
    f=$(sed -n 1p "$2/log/$n/who"; cat "$2/.who-$1"; sed 1,4d "$2/log/$n/who"); printf '%s\n' "$f" > "$2/log/$n/who"
  fi
}
# runs <out> <total only?> — the list, or its last line. One awk for all of it, as a long
# day has a hundred runs.
runs() {
  local r n before live=" " files="" names=""
  before=$(cat "$1/.log-before" 2>/dev/null || echo 0)
  for r in $PRIORITY; do
    names="$names$r=$(role_name "$r");"
    keep_run "$r" "$1"
    [ -f "$1/$r.done" ] || ! supervisor_alive "$(cat "$1/.sup-$r" 2>/dev/null || true)" || live="$live$(cat "$1/.log-$r" 2>/dev/null) "
  done
  for n in $(run_list "$1"); do
    [ "$n" -gt "$before" ] || continue
    for r in who task ended "done" tokens; do [ ! -s "$1/log/$n/$r" ] || files="$files $n/$r"; done
  done
  [ -n "$files" ] || return 0
  # shellcheck disable=SC2086
  # LC_ALL=C: macOS's awk gives up on a byte that is not UTF-8, and any output can have one
  ( cd "$1/log" && LC_ALL=C awk -v now="$(date +%s)" -v live="$live" -v total="${2:-}" -v before="$before" -v names="$names" \
      -v green="$(printf "$GREEN")" -v red="$(printf "$RED")" -v cyan="$(printf "$CYAN")" \
      -v gray="$(printf "$GRAY")" -v bold="$(printf "$B")" -v nc="$(printf "$NC")" '
    function short(t, n,   w, k, i, u) {      # by words, as some awks count bytes
      if (length(t) <= n) return t
      k = split(t, w, " "); u = w[1]
      for (i = 2; i <= k && length(u) + length(w[i]) < n; i++) u = u " " w[i]
      return u " …"
    }
    function role(id,   i, k, l, p) {
      k = split(names, l, ";"); for (i = 1; i <= k; i++) { split(l[i], p, "="); if (p[1] == id) return p[2] }
      return id
    }
    function took(s) { return s < 60 ? s "s" : s < 3600 ? int(s / 60) "m " s % 60 "s" : int(s / 3600) "h " int(s % 3600 / 60) "m" }
    function amount(t) { return t < 1000 ? t : t < 1000000 ? int(t / 1000 + 0.5) "k" : int(t / 100000 + 0.5) / 10 "M" }
    FNR == 1 { split(FILENAME, f, "/"); n = f[1]; what = f[2]; if (what == "who") order[++runs] = n }
    what == "who" { who[n, FNR] = $0 }
    what == "task" && task[n] == "" { sub(/^[ \t]*(GOAL|Goal)[: \t]*/, ""); sub(/^[ \t]+/, ""); task[n] = $0 }
    what == "ended" { ended[n] = $0 }
    what == "done" { if (FNR == 1) code[n] = $0; else if (FNR == 2) sum[n] = $0
                     else if (/^changed: [0-9]/) { sub(/^changed: /, ""); sub(/:.*/, ""); changed[n] = $0 }
                     else if (/^committed: /) changed[n] = $0
                     else if (/^check: FAILED/) checked[n] = 1 }
    what == "tokens" { used += $0 }
    END {
      for (i = 1; i <= runs; i++) {
        n = order[i]; s = sum[n]; c = code[n]; end = ended[n]; word = ""
        if (c == "") { end = now
          if (index(live, " " n " ")) { mark = cyan "▶"; working++ } else { mark = gray "–"; s = "given up"; end = who[n, 5]; lost++ } }
        else if (c == 0 && s !~ /^NOT DONE/) { mark = green "✓"; good++ }
        else { mark = red "✗"; bad++; if (checked[n]) word = "CHECK FAILED: " }
        if (end == "") end = who[n, 5]
        time = end - who[n, 5]; if (time < 0) time = 0
        all += time
        if (total) continue
        printf "  %s%3d%s  %s  %s%-12s%s  %-7s  %s%s %s\n", gray, n, nc, who[n, 6], bold, role(who[n, 1]), nc, took(time), mark, nc, short(task[n], 78)
        s = short(word s, 100); if (changed[n] != "") s = s (s == "" ? "" : " · ") changed[n]
        if (s != "") printf "%39s%s%s%s\n", "", gray, s, nc
      }
      line = (total ? "" : "\n") "  " runs (runs == 1 ? " task: " : " tasks: ") good + 0 " done"
      if (bad) line = line ", " bad " failed"
      if (lost) line = line ", " lost " given up"
      if (working) line = line ", " working " at work"
      line = line " · " took(all) " of work"; if (used) line = line " · " amount(used) " tokens"
      print line
    }' $files )
}
cmd_log() {
  local repo out d n f
  repo=$(git rev-parse --show-toplevel 2>/dev/null) || die "not in a git repo"
  out="$repo/.agent-out"; n="${1:-}"
  if [ -z "$n" ]; then
    d=$(runs "$out") || true
    if [ -n "$d" ]; then printf '%s\n' "$d"; printf "  ${GRAY}one of them in full: %s log <number>${NC}\n" "$INVOKE"
    else printf "  no task was given to a team here yet.\n"; fi
    return 0
  fi
  case "$n" in *[!0-9]*) die "log [<number>]" ;; esac
  d="$out/log/$n"; [ -f "$d/who" ] || die "there is no task $n here; the list: $INVOKE log"
  for f in $PRIORITY; do keep_run "$f" "$out"; done
  printf "  ${B}%s${NC} ${GRAY}· %s · %s · %s${NC}\n\n" "$(role_name "$(sed -n 1p "$d/who")")" "$(sed -n 2p "$d/who")" "$(sed -n 3p "$d/who")" "$(sed -n 6p "$d/who")"
  sed 's/^/  │ /' "$d/task"; echo
  if [ -f "$d/out" ]; then cat "$d/out"; fi
  if [ -f "$d/done" ]; then
    printf "\n  ${B}result${NC}  exit code %s\n" "$(head -n 1 "$d/done")"; sed -e 1d -e 's/^/  /' "$d/done"
  else printf "  ${GRAY}no result yet${NC}\n"; fi
}
