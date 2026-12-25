# shellcheck shell=bash
# =====================================================================
# REX BACKEND
# =====================================================================
# Same contract as tmux (PANES.md, .agent-out/<role>.done and .out), reached
# differently. On tmux a dispatch TYPES a command into a shell and infers the
# outcome. On Rex the worker IS the pane's process, so:
#   - the exit code is the program's own, reported by the server
#   - .out is the pane's text: no script(1), no typescript, no de-ANSI pass
#   - closing the pane kills the worker and its children, however stuck they are
#     (only a process that moved to a session of its own, setsid, outlives it)
#   - a worker waiting on a prompt stays alive and a human can answer it
# The price: Rex cannot restart a program in an existing pane, so each dispatch
# opens a new pane in the old one's place and records the new id in PANES.md.
#
# Scratch files, all in .agent-out:
#   REX              session, server and rex binary of the team
#   .run-<role>.sh   the program the worker pane runs
#   .block-<role>    pane of the current run; a supervisor whose pane is no
#                    longer named here has been superseded and writes nothing
#   .sup-<role>      pid of that run's supervisor
#   <role>.blocked   present while the worker waits for a human; holds the reason

REX_MIN_API=18        # oldest server API revision this was tested against
REX_STATE="${XDG_STATE_HOME:-$HOME/.local/state}/arkestra/rex"   # one file per team
REX_BIN=""; REX_ENDPOINT=""; REX_SES=""; REX_WHY=""; REX_OWN=""

# rex_find_bin — path of Superlogical's rex. Unrelated programs share the name
# (a Perl deploy tool, an old GNU one), so ask it for its API revision.
rex_find_bin() {
  local c
  for c in "$(command -v rex 2>/dev/null || true)" "${REX_BIN_DIR:+$REX_BIN_DIR/rex}"; do
    [ -n "$c" ] && [ -x "$c" ] || continue
    "$c" version 2>/dev/null | grep -q '^api: revision' && { printf '%s' "$c"; return 0; }
  done
  return 1
}

# rex_cli <args...> — rex, pinned to the server the team lives on. Naming the
# server matters: a pane on a non-default server is not told which one it is on.
rex_cli() {
  if [ -n "$REX_ENDPOINT" ]; then "$REX_BIN" --autostart=false -S "$REX_ENDPOINT" "$@"
  else "$REX_BIN" --autostart=false "$@"; fi
}

# json_field <key> — first value of a scalar key, from JSON on stdin (no jq).
json_field() {
  tr ',{}' '\n\n\n' | sed -n "s/^[[:space:]]*\"$1\":[[:space:]]*\"\{0,1\}\([^\"]*\)\"\{0,1\}[[:space:]]*\$/\1/p" | head -1
}
# rex_first_block — the block a create call made, from its JSON on stdin.
rex_first_block() { tr -d '\n' | sed -n 's/.*"block_ids": *\[ *"\(block:[^"]*\)".*/\1/p'; }

# rex_detect [autostart] — is there a usable Rex server? Sets REX_BIN and
# REX_ENDPOINT, or REX_WHY. By default it never STARTS a server: looking for Rex
# must not be the thing that launches it.
rex_detect() {
  local who api
  REX_WHY=""; REX_ENDPOINT=""
  REX_BIN=$(rex_find_bin) || { REX_WHY="the rex command is not on PATH"; return 1; }
  who=$("$REX_BIN" --autostart="${1:-false}" --timeout 5s whoami --json 2>/dev/null) \
    || { REX_WHY="no Rex server is running"; return 1; }
  REX_ENDPOINT=$(printf '%s\n' "$who" | json_field endpoint)
  api=$(printf '%s\n' "$who" | json_field api_revision)
  # the panes have to run where the repo is
  case "$REX_ENDPOINT" in unix://*) : ;;
    *) REX_WHY="the Rex server at ${REX_ENDPOINT:-?} is not on this machine"; return 1 ;; esac
  case "$api" in ""|*[!0-9]*) api=0 ;; esac
  [ "$api" -ge "$REX_MIN_API" ] \
    || { REX_WHY="the Rex server is too old (API $api, need $REX_MIN_API)"; return 1; }
}

rex_look() {
  if [ "${ARKESTRA_MUX:-auto}" = tmux ] && [ -z "${ARKESTRA_BLOCK:-}" ]; then REX_ENDPOINT=""
  else rex_detect || REX_ENDPOINT=""; fi
}

# rex_title <name> <folder> — a Rex pane has one text on top, 128 characters at most, and no
# right side to put the folder on
rex_title() { printf '%s · %s' "$1" "$(short_path "$2")"; }

# rex_sessions — "session:<id> TAB <label>" for every session on the server.
rex_sessions() {
  rex_cli 'do' -e 'for _, s in ipairs(rex.call("session.list").sessions) do print(s.session_id .. "\t" .. s.label) end' 2>/dev/null
}
rex_blocks() {  # session -> one block id per line
  rex_cli 'do' -s "$1" -e 'for _, b in ipairs(rex.session.list_blocks{}.blocks) do print(b.block_id) end' 2>/dev/null
}

# rex_load_team <out> — point rex_cli at the server and session of the team
# whose .agent-out this is. The binary is recorded because an orchestrator may
# run commands with a trimmed PATH and no REX_* variables (Codex does).
rex_load_team() {
  local f="$1/REX" b
  [ -f "$f" ] || die "$f is missing — $(restart_hint)"
  REX_SES=$(sed -n 's/^session=//p' "$f")
  REX_ENDPOINT=$(sed -n 's/^server=//p' "$f")
  b=$(sed -n 's/^bin=//p' "$f")
  if [ -x "$b" ]; then REX_BIN="$b"
  else REX_BIN=$(rex_find_bin) || die "the rex command is not on PATH"; fi
}

# rex_open <name> <workspace> <place> <anchor> [flags] -- <cmd...> — open a pane with that
# name and the folder on top, and echo its id. place: left | right | above | below the anchor,
# a pane; after | before the anchor, a tab; or tab:<label>, a new tab at the end.
rex_open() {
  local name ws="$2" place="$3" anchor="$4" made id; name=$(rex_title "$1" "$2"); shift 4
  case "$place" in
    tab:*|after|before)
           made=$(rex_cli window new -s "$REX_SES" "${place#tab:}" --focus=false -c "$ws" --json "$@") || return 1
           id=$(printf '%s\n' "$made" | rex_first_block)
           case "$place" in tab:*) : ;; *)
             rex_cli window move -s "$REX_SES" "$(printf '%s\n' "$made" | json_field window_id)" "--$place" "$anchor" >/dev/null 2>&1 || true ;; esac
           rex_cli block rename -s "$REX_SES" "$id" "$name" >/dev/null 2>&1 || true ;;
    *)     made=$(rex_cli split -s "$REX_SES" -b "$anchor" --split="$place" --label "$name" \
                    --focus=false -c "$ws" --json "$@") || return 1
           id=$(printf '%s\n' "$made" | rex_first_block) ;;
  esac
  [ -n "$id" ] && printf '%s' "$id"
}

# rex_open_idle <role> <cli> <out> <place> <anchor> — a pane showing the role's banner
# above a plain shell, same as an idle tmux worker.
rex_open_idle() {
  rex_open "$(pane_name "$1" "$2")" "${3%/.agent-out}" "$4" "$5" -- \
    sh -c "cat $(shquote "$3/.banner-$1") 2>/dev/null; exec $(shquote "${SHELL:-/bin/sh}")"
}

# launch_rex <roles> <repo> <workspace> — one Rex session per team.
launch_rex() {
  local roles="$1" repo="$2" ws="$3" out="$3/.agent-out"
  local r made orch pane label model harness
  for r in $roles; do
    eval "model=\${RESOLVED_$r}"; eval "harness=\${RESOLVED_H_$r}"
    banner_for "$r" "$harness" "$model" > "$out/.banner-$r"
  done

  set -- $roles
  if [ "$#" -eq 2 ]; then label=$(tab_name Orchestrator "$@"); else label=$(tab_name Orchestrator "$1"); fi
  made=$(rex_cli new "$SESSION" --window "$label" -c "$ws" --interactive --json -- bash "$out/.orch.sh") \
    || die "Rex could not create the session"
  REX_SES=$(printf '%s\n' "$made" | json_field session_id)
  orch=$(printf '%s\n' "$made" | rex_first_block)
  [ -n "$REX_SES" ] && [ -n "$orch" ] || die "Rex returned no session or pane id"
  # without a name of its own, Rex would show the one of the CLI
  rex_cli block rename -s "$REX_SES" "$orch" "$(rex_title "$(pane_name lead "$ORCH")" "$ws")" >/dev/null 2>&1 || true
  printf 'session=%s\nserver=%s\nbin=%s\n' "$REX_SES" "$REX_ENDPOINT" "$REX_BIN" > "$out/REX"
  lead_note "$out" pane "$orch"
  # Rex sessions carry no metadata of ours, so remember what this one is for.
  # `stop` only ever touches sessions that have a file here.
  mkdir -p "$REX_STATE"
  printf 'root=%s\nworkspace=%s\n' "$repo" "$ws" > "$REX_STATE/${REX_SES#session:}"

  rex_place() {  # role  place  anchor -> sets pane, records it in PANES.md
    eval "model=\${RESOLVED_$1}"; eval "harness=\${RESOLVED_H_$1}"
    pane=$(rex_open_idle "$1" "$harness" "$out" "$2" "$3") || {
      rex_cli kill "$REX_SES" >/dev/null 2>&1 || true
      rm -f "${REX_STATE:?}/${REX_SES#session:}"
      die "Rex could not open a pane for the $(role_name "$1") — nothing launched"
    }
    printf '%-7s pane=%s  harness=%s  model=%s\n' "$1" "$pane" "$harness" "$model" >> "$out/PANES.md"
  }
  rex_place "$1" right "$orch"
  if [ "$#" -eq 2 ]; then rex_place "$2" below "$pane"
  else
    shift
    while [ "$#" -gt 0 ]; do
      rex_place "$1" "tab:$(tab_name "$1" ${2:+"$2"})" ""
      shift
      if [ "$#" -gt 0 ]; then rex_place "$1" right "$pane"; shift; fi
    done
  fi
}

# rex_probe <pane> — one snapshot of a pane, in one round trip. Sets:
#   P_STATE  ok | gone (pane or session closed) | down (server did not answer)
#   P_EXIT   exit code; empty while the program runs (negative = killed by signal)
#   P_FG     name of the foreground program
#   P_ASK    what the program itself says it is blocked on (OSC 7501); else empty
#   P_SIG    checksum of the text, changes on any redraw — the progress signal
#   P_TEXT   the end of the pane's text
# Asking for the CURRENT state, not waiting for an event, is deliberate: a worker
# can exit before anyone subscribes, and that event is never sent again.
REX_PROBE='
local T, id = "com.superlogical.terminal", rex.args.block
local function call(m, a)
  a = a or {}
  a.block_id = id
  return rex.block.call(T, m, a)
end
local p, err = call("process")
if p == nil then
  if tostring(err):find("not_found", 1, true) then rex.stop(3) end
  rex.stop(4)
end
local code, fg, ask, text = "", "", "", ""
if p.last_exit then code = tostring(p.last_exit.exit_code) end
if p.foreground then fg = p.foreground.name end
local st = call("program_status")
if st and st.records then
  for _, r in ipairs(st.records) do
    if r.state == "blocked" then
      ask = r.kind or "input"
      if r.msg then ask = ask .. ": " .. r.msg end
    end
  end
end
local s = call("format", { trim = true, unwrap = true })
if s and s.content then text = s.content end
print(code) print(fg) print(ask) print(#text) print(text:sub(-20000))'
rex_probe() {
  local raw rc=0
  P_STATE=ok; P_EXIT=""; P_FG=""; P_ASK=""; P_SIG=""; P_TEXT=""
  raw=$(rex_cli 'do' -s "$REX_SES" -e "$REX_PROBE" "block=$1" 2>/dev/null) || rc=$?
  case "$rc" in 0) : ;; 3) P_STATE=gone; return 0 ;; *) P_STATE=down; return 0 ;; esac
  P_EXIT=$(printf '%s\n' "$raw" | sed -n 1p)
  P_FG=$(printf '%s\n' "$raw" | sed -n 2p)
  P_ASK=$(printf '%s\n' "$raw" | sed -n 3p)
  P_SIG=$(printf '%s\n' "$raw" | tail -n +4 | cksum)
  P_TEXT=$(printf '%s\n' "$raw" | tail -n +5)
}

is_shell_name() {
  case "$1" in ""|sh|bash|zsh|fish|dash|ksh|nu|login) return 0 ;; *) return 1 ;; esac
}

# rex_dispatch <role> <pane> <harness> <model> <task> <out>
rex_dispatch() {
  local role="$1" old="$2" harness="$3" model="$4" task="$5" out="$6"
  local ws="${6%/.agent-out}" new cmd title view="" name; name=$(role_name "$role")
  rex_load_team "$out"

  # Look before touching anything: a dispatch that cannot run must leave the last
  # result alone, and must not kill something the user is doing in that pane.
  rex_probe "$old"
  case "$P_STATE" in
    down) die "the Rex server is not answering — nothing dispatched" ;;
    gone) team_load "$out" || die "the team's Rex session is gone — nothing dispatched; $(restart_hint)"
          place_for "$role" "$out" "$(layout_of "$out")"
          old="" ;;                       # only the pane was closed: open a new one there
  esac
  if [ -n "$old" ] && [ -z "$P_EXIT" ]; then
    if [ "$(cat "$out/.block-$role" 2>/dev/null)" = "$old" ]; then
      # A blocked worker may be replaced: dispatching again is how the lead gives up on it.
      [ -f "$out/$role.blocked" ] || die "the $name is still working — nothing dispatched; run: $INVOKE wait $role"
    elif ! is_shell_name "$P_FG"; then
      die "the $name pane is running '$P_FG' — nothing dispatched; quit it first"
    fi
  fi

  keep_run "$role" "$out"
  tree_before "$role" "$out"
  if has_view "$harness"; then view=1; cmd=$(view_script "$role" "$task")
  else cmd=$(worker_cmd "$harness" "$model" "$(compose_task "$role" "$task")")
       cmd="cat \"\$header\"
$cmd
ec=\$?"; fi
  run_banner_for "$role" "$harness" "$model" "$task" > "$out/.runhdr-$role"
  title="$name: $(printf '%s' "$task" | tr '\n\r\t' '   ' | clip 72)"
  # The pane's program. Its own status reports (OSC 7501) put the worker's state
  # on the Rex tab: working while it runs, error if it failed. Success goes back
  # to idle, not "done" — the orchestrator reads the result, so a finished worker
  # is not something the human has to look at.
  {
    printf '#!/usr/bin/env bash\nexport PATH=%s\n' "$(shquote "$PATH")"
    printf 'app=%s\ntitle=%s\nheader=%s\n' \
      "$(shquote "$harness")" "$(shquote "$title")" "$(shquote "$out/.runhdr-$role")"
    cat <<'EOF'
say() { printf '\033]7501;state=%s:app=%s:msg=%s\033\\' "$1" "$app" "$(printf '%s' "$2" | base64 | tr -d '\n')"; }
trap cut=1 INT    # Ctrl-C reaches the worker; its exit is still reported
say working "$title"
EOF
    run_tools "$role" "$out" "$CHECK"
    printf '%s\n' "$cmd"
    cat <<'EOF'
wrap_up
if [ "$ec" = 0 ]; then say idle "$title"; else say error "$title"; fi
exit "$ec"
EOF
  } > "$out/.run-$role.tmp"
  mv -f "$out/.run-$role.tmp" "$out/.run-$role.sh"   # new inode: bash reads a running script as it goes

  # The new run writes these itself, at once, so the old ones go before it starts.
  if [ -n "$view" ]; then new_view "$role" "$out" "$harness"; else new_view "$role" "$out"; fi

  # The lead gives up on a worker that asks. Its watchdog stands down first, or it would take
  # this for the end of the run, and clear away what now belongs to the new one.
  [ -n "$P_EXIT" ] || { rm -f "${out:?}/.block-$role"; end_procs "$role" "$out"; }

  # --interactive reads ~/.zshrc and friends, where API keys often live; a tmux
  # worker gets them from the interactive shell it is typed into.
  if [ -n "$old" ]; then
    new=$(rex_open "$(pane_name "$role" "$harness")" "$ws" below "$old" --keep-open --interactive -- bash "$out/.run-$role.sh")
  else
    new=$(open_pane "$role" "$out" "$(pane_name "$role" "$harness")" "exec bash $(shquote "$out/.run-$role.sh")" "--keep-open --interactive")
  fi || die "Rex could not open a pane for the $name — nothing dispatched"

  # From here the old run is history. Name the new pane first, so the old run's
  # supervisor sees it was replaced and does not report its pane as closed.
  printf '%s\n' "$new" > "$out/.block-$role"
  rm -f "${out:?}/$role.done" "${out:?}/$role.out" "${out:?}/$role.blocked" "${out:?}/.waker-$role"
  dispatched "$role" "$out" "$harness" "$model" "$task"
  panes_update "$role" "$new" - - "$out/PANES.md"
  if [ -n "$old" ]; then rex_cli block close -s "$REX_SES" "$old" >/dev/null 2>&1 || true
  else name_tab "$role" "$out"; fi
  rex_start_supervisor "$role" "$new" "$out"

  say_dispatched "$role" Rex "$out"
}

rex_start_supervisor() {  # role  pane  out
  ( set +e; trap '' HUP; rex_supervise "$1" "$2" "$3" ) >/dev/null 2>&1 </dev/null &
  echo "$!" > "$3/.sup-$1"
}

# rex_collect <role> <pane> <out> — save the pane's text as <role>.out, from
# arkestra's own header on (shell startup noise comes before it).
rex_collect() {
  if [ -f "$3/.view-$1" ]; then view_collect "$1" "$3"; return 0; fi
  local o="$3/$1.out" t="$3/.out-$1.tmp"
  rex_cli capture -s "$REX_SES" -b "$2" --trim --unwrap > "$t" 2>/dev/null || return 1
  if grep -q '^╭─ ▶ ' "$t"; then sed '1,/^╰─$/d' "$t"; else cat "$t"; fi | sed '/^  ── after the run$/,$d' > "$o"
  rm -f "${3:?}/.out-$1.tmp"
}

# rex_result <role> <pane> <out> <code> <summary>
rex_result() {
  late_result "$3/.block-$1" "$@" || return 0
  rm -f "${3:?}/$1.blocked"
}

# rex_reclaim <role> <pane> <out> — keep the output, then swap the stuck worker
# for an idle pane. Closing a pane also ends programs that ignore signals, so
# there is nothing to escalate to.
rex_reclaim() {
  local idle cli
  rex_collect "$1" "$2" "$3"
  note_procs "$1" "$3"
  cli=$(sed -n "s/^$1 .*harness=\([^ ]*\).*/\1/p" "$3/PANES.md")
  idle=$(rex_open_idle "$1" "$cli" "$3" below "$2") && panes_update "$1" "$idle" - - "$3/PANES.md"
  rex_cli block close -s "$REX_SES" "$2" >/dev/null 2>&1 || true
  end_procs "$1" "$3"
}

# rex_supervise <role> <pane> <out> — follow one run to its result. Same limits
# as the tmux watchdog (ARKESTRA_STALL, ARKESTRA_TIMEOUT, ARKESTRA_HARD_STRICT;
# see cmd_dispatch), with one difference: a worker waiting on a prompt is not
# killed. It is marked <role>.blocked, `wait` tells the lead, and once a human
# answers in the pane the run simply goes on.
rex_supervise() {
  local role="$1" pane="$2" out="$3"
  local d="$out/$role.done" b="$out/$role.blocked"
  local hard="${ARKESTRA_TIMEOUT:-300}" view="$out/.view-$role" ev="$out/$role.events.jsonl"
  local now quiet late code sum verdict reason asked="" last_sig="" sig seen who=""
  limits "$role" "$out"
  now=$(date +%s)
  local deadline=$(( now + hard )) last_change="$now" last_ok="$now"

  while [ ! -f "$d" ] && [ "$(cat "$out/.block-$role" 2>/dev/null)" = "$pane" ]; do
    rex_probe "$pane"; now=$(date +%s)
    if [ "$P_STATE" = gone ]; then
      end_procs "$role" "$out"
      rex_result "$role" "$pane" "$out" 1 "CLOSED: the pane was closed before the worker finished"; break
    elif [ "$P_STATE" = down ]; then      # a restart or a hiccup: give it a moment
      if [ $(( now - last_ok )) -ge "$L_SOON" ]; then
        end_procs "$role" "$out"
        rex_result "$role" "$pane" "$out" 1 "LOST: the Rex server stopped answering"; break
      fi
      sleep 2; continue
    fi
    last_ok="$now"
    note_procs "$role" "$out"
    if [ -s "$out/.who-$role" ] && [ "$(head -n 1 "$out/.who-$role")" != "$who" ]; then      # another took over
      who=$(head -n 1 "$out/.who-$role"); limits "$role" "$out"
      last_sig=""; [ "${ARKESTRA_HARD_STRICT:-0}" = 1 ] || deadline=$(( now + hard ))      # its time begins now
      rex_cli block rename -s "$REX_SES" "$pane" "$(rex_title "$(pane_name "$role" "$who")" "${out%/.agent-out}")" >/dev/null 2>&1 || true
    fi

    if [ -n "$P_EXIT" ]; then
      rex_collect "$role" "$pane" "$out"
      code="$P_EXIT"; case "$code" in -*) code=1; end_procs "$role" "$out" ;; esac      # killed from outside
      # the LAST summary line: a CLI that echoes its prompt shows our request first
      if [ -f "$view" ]; then sum=$(cat "$out/.sum-$role" 2>/dev/null)
      else sum=$(sed -n 's/^[[:space:]]*SUMMARY: *//p' "$out/$role.out" 2>/dev/null | tail -n 1); fi
      [ -n "$sum" ] || sum=$(grep -v '^[[:space:]]*$' "$out/$role.out" 2>/dev/null | tail -n 1)
      if [ "$code" = 0 ] && [ -z "$sum" ]; then code=1; sum="$EMPTY_RUN"; fi
      rex_result "$role" "$pane" "$out" "$code" "$sum"; break
    fi

    # With events, only they are progress: the pane has a clock that runs by itself.
    if [ -f "$view" ]; then sig=$(size_of "$ev"); seen="$sig"; else sig="$P_SIG"; seen=""; fi
    if [ -f "$out/.checking-$role" ]; then sig="$sig|check"; fi
    if [ "$sig" != "$last_sig" ]; then
      last_sig="$sig"; last_change="$now"
      if [ "$asked" = screen ]; then asked=""; rm -f "${out:?}/$role.blocked"; fi
    fi
    # The program's own word beats reading the screen, in both directions.
    if [ -n "$P_ASK" ]; then
      asked=program; last_change="$now"; printf '%s\n' "$P_ASK" > "$b"
    elif [ "$asked" = program ]; then
      asked=""; last_change="$now"; rm -f "${out:?}/$role.blocked"
    fi

    # a marker we did not write is a leftover of a run this one replaced
    if [ -z "$asked" ] && [ -f "$b" ]; then rm -f "${out:?}/$role.blocked"; fi

    quiet=$(( now - last_change )); verdict=""; late=0
    [ "$now" -lt "$deadline" ] || late=1
    if [ "$late" = 1 ] && [ "${ARKESTRA_HARD_STRICT:-0}" = 1 ]; then
      verdict="TIMEOUT: exceeded the ${hard}s cap"      # strict means strict, prompt or not
    elif [ -z "$asked" ]; then                          # a human takes as long as they take
      verdict=$(hang_verdict "$role" "$out" "$quiet" "$late" "$seen") || verdict=""
      if [ ! -f "$view" ] && { [ -n "$verdict" ] || [ "$quiet" -ge "$L_SOON" ]; } \
         && reason=$(printf '%s\n' "$P_TEXT" | prompt_reason); then
        asked=screen; printf '%s\n' "$reason" > "$b"; verdict=""
      fi
    fi
    if [ -n "$verdict" ]; then
      # reclaim BEFORE the result: the lead may dispatch the moment it reads it
      rex_reclaim "$role" "$pane" "$out"
      rex_result "$role" "$pane" "$out" 124 "$verdict"; break
    fi
    # returns the moment the worker exits; otherwise this is the tick
    rex_cli wait -s "$REX_SES" "$pane" --for 2s >/dev/null 2>&1 || sleep 1
  done
}

# rex_wait <role> <out> — block until .done exists. Returns 75 instead if the
# worker is waiting for a human: the lead has to say so, not sit on it.
rex_wait() {
  local role="$1" out="$2" pane pid why i tick=0 name; name=$(role_name "$1")
  local d="$out/$role.done" b="$out/$role.blocked"
  [ -f "$out/.block-$role" ] || die "nothing has been dispatched to the $name yet"
  rex_load_team "$out"
  while [ ! -f "$d" ]; do
    pane=$(cat "$out/.block-$role" 2>/dev/null) || die "the team was stopped, or the $name got another task, while waiting for it"
    # Nothing else would ever write .done, or notice an answered prompt, if the
    # supervisor died (a reboot, a killed process group). Make sure there is one
    # before believing what the last one left behind, then look every 5s or so.
    if [ $(( tick % 25 )) -eq 0 ]; then
      pid=$(cat "$out/.sup-$role" 2>/dev/null || true)
      if ! supervisor_alive "$pid"; then
        [ -f "$d" ] || { rm -f "${out:?}/$role.blocked"; rex_start_supervisor "$role" "$pane" "$out"; }
      fi
    fi
    tick=$(( tick + 1 ))
    if [ -f "$b" ]; then
      # outlast a supervisor tick (2s), so a prompt answered a moment ago is not reported
      i=0
      while [ "$i" -lt 15 ] && [ -f "$b" ] && [ ! -f "$d" ]; do sleep 0.2; i=$((i+1)); done
      if [ -f "$b" ] && [ ! -f "$d" ]; then
        why=$(cat "$b" 2>/dev/null || true)
        printf "${YELLOW}? %s IS WAITING FOR A HUMAN${NC}  %s\n" "$name" "$why" >&2
        if wakes_lead "$out"; then
          printf '%s\n' "$why" > "$out/.wake-$role"       # the hook goes on from here
          printf "  ${YELLOW}↳ It is alive, not failed. Tell the user to answer it in the %s pane, and end your turn: its result will come to you by itself.${NC}\n" "$name" >&2
        else
          printf "  ${YELLOW}↳ It is alive, not failed. Tell the user to answer it in the %s pane, then run: %s wait %s${NC}\n" "$name" "$INVOKE" "$role" >&2
        fi
        return 75
      fi
      continue
    fi
    sleep 0.2
  done
}

# rex_refresh_banner <role> <out> <cli> — show a changed CLI and model on an idle pane. One
# still showing a worker's output is left alone; the next run gets a pane of its own.
rex_refresh_banner() {
  local pane
  rex_load_team "$2"
  pane=$(awk -v r="$1" '$1==r{sub(/^pane=/, "", $2); print $2; exit}' "$2/PANES.md")
  [ "$(cat "$2/.block-$1" 2>/dev/null)" != "$pane" ] || return 0
  rex_probe "$pane"
  if [ "$P_STATE" = ok ] && [ -z "$P_EXIT" ] && is_shell_name "$P_FG"; then
    rex_cli block rename -s "$REX_SES" "$pane" "$(rex_title "$(pane_name "$1" "$3")" "${2%/.agent-out}")" >/dev/null 2>&1 || true
    rex_cli send -s "$REX_SES" -b "$pane" "clear; cat $(shquote "$2/.banner-$1")" >/dev/null 2>&1 \
      && rex_cli send-key -s "$REX_SES" -b "$pane" enter >/dev/null 2>&1 || true
  fi
}

# --- Rex teams, for sessions/stop ------------------------------------
# Only sessions arkestra launched are ever listed or stopped. A Rex server holds
# the user's whole working day, so "every session" is not ours to offer.
rex_teams() {
  local id label
  rex_sessions | while IFS="$(printf '\t')" read -r id label; do
    if [ -f "$REX_STATE/${id#session:}" ]; then printf '%s\n' "$id"; fi
  done
}
rex_team_field() { sed -n "s/^$2=//p" "$REX_STATE/${1#session:}" 2>/dev/null || true; }   # id  root|workspace
rex_label() { rex_sessions | awk -F'\t' -v i="$1" '$1==i{print $2; exit}'; }

# rex_owns_out <id> <workspace> — is that .agent-out still this team's? A newer
# team launched in the same workspace takes it over.
rex_owns_out() { [ -n "$2" ] && [ "$(sed -n 's/^session=//p' "$2/.agent-out/REX" 2>/dev/null)" = "$1" ]; }

# rex_team_id <label> — the one team with that label; fails on none or several.
rex_team_id() {
  local id hit=""
  [ -n "$REX_ENDPOINT" ] || return 1
  for id in $(rex_teams); do
    [ "$(rex_label "$id")" = "$1" ] || continue
    [ -z "$hit" ] || return 1
    hit="$id"
  done
  [ -n "$hit" ] && printf '%s' "$hit"
}

# rex_show <id> <label> — bring a team up in the Rex app. Rex has no terminal
# client to attach, so this asks the app, which allows it only with Remote
# Control on; otherwise say where to click.
rex_show() {
  local apps
  apps=$(rex_cli 'do' -e 'for _, c in ipairs(rex.call("client.list").clients) do
    if c.info and c.info.kind == "app" then print(c.client_id) end end' 2>/dev/null || true)
  if [ "$(printf '%s\n' "$apps" | grep -c .)" = 1 ] \
     && rex_cli -C "$apps" 'do' session.select "session_id=$1" >/dev/null 2>&1; then
    printf "  ${GREEN}✓${NC} showing ${B}%s${NC} in Rex\n" "$2" >&2
  else
    printf "  ${GRAY}·${NC} open ${B}%s${NC} from the session list in Rex\n" "$2" >&2
    printf "    ${DIM}(to let arkestra switch to it, turn on Remote Control in Rex's settings)${NC}\n" >&2
  fi
}

# rex_stop_team <id> — kill the session. If we are running INSIDE it, that would
# kill us before the cleanup, so close the other panes now and set REX_OWN; the
# caller kills the session last.
rex_stop_team() {
  local id="$1" ws blocks b label own="${REX_BLOCK:-${ARKESTRA_BLOCK:-}}"
  label=$(rex_label "$id"); ws=$(rex_team_field "$id" workspace)
  # with no current run named, supervisors stand down instead of reporting a closed pane
  if rex_owns_out "$id" "$ws"; then rm -f "${ws:?}/.agent-out/.block-"*; fi
  blocks=$(rex_blocks "$id" || true)
  if [ -n "$own" ] && printf '%s\n' "$blocks" | grep -qxF -- "$own"; then
    for b in $blocks; do
      [ "$b" = "$own" ] || rex_cli block close -s "$id" "$b" >/dev/null 2>&1 || true
    done
    REX_OWN="$id"
  else
    rex_cli kill "$id" >/dev/null 2>&1 || { ui_err "could not stop $label"; return 1; }
  fi
  printf "  ${GREEN}✓${NC} stopped ${B}%s${NC}\n" "$label" >&2
}
