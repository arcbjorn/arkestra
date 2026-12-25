# shellcheck shell=bash
# =====================================================================
# `arkestra ping` — does every role answer? The pre-flight knows which models a CLI
# lists, but not whether its login still works. So this asks each for a word, all at the
# same time, in an empty folder.
# =====================================================================
# ping_one <folder> <cli> <model> — leaves "ok" or "fail", the seconds, and the reason
ping_one() {
  local d="$1" text="Reply with the single word ok. Do not use any tools." cmd view="" p i=0 ec=0 t0 res="" why=""
  mkdir -p "$d/w"; git init -q "$d/w" >/dev/null 2>&1 || true
  if has_view "$2"; then view=1; cmd=$(harness_spec "$2" events "$(shquote "$3")" "$(shquote "$text")")
  else cmd=$(worker_cmd "$2" "$3" "$text"); fi
  t0=$(date +%s)
  [ ! -f "${d%/*}/stop" ] || return 0
  ( cd "$d/w" && exec bash -c "$cmd" ) > "$d/out" 2> "$d/err" </dev/null & p=$!
  proc_line "$p" > "$d/.procs-ping"
  while kill -0 "$p" 2>/dev/null; do
    i=$((i+1))
    if [ "$i" -gt $(( ${ARKESTRA_PING:-60} * 5 )) ] || [ -f "${d%/*}/stop" ]; then
      end_procs ping "$d"; wait "$p" 2>/dev/null || true
      printf 'fail\n%s\nno answer within %ss\n' "$(( $(date +%s) - t0 ))" "${ARKESTRA_PING:-60}" > "$d/result"; return 0
    fi
    sleep 0.2
  done
  wait "$p" 2>/dev/null || ec=$?
  if [ -n "$view" ]; then
    res=$(render result "$2" "$d/w" < "$d/out" 2>/dev/null | head -n 2) || true
    case "$res" in ok*) : ;; *) [ "$ec" != 0 ] || ec=1; why=$(printf '%s\n' "$res" | sed -n 2p) ;; esac
  elif [ "$ec" = 0 ] && ! grep -q '[^[:space:]]' "$d/out"; then ec=1; why="it ended without an answer"; fi
  if [ "$ec" != 0 ] && [ -z "$why" ]; then
    why=$(cat "$d/out" "$d/err" | sed "s/$(printf '\033')\[[0-9;?]*[a-zA-Z]//g" | grep -v '^{' | no_stack | reason) || true
  fi
  rm -f "$d/.procs-ping"
  printf '%s\n%s\n%s\n' "$([ "$ec" = 0 ] && echo ok || echo fail)" "$(( $(date +%s) - t0 ))" "${why:-exit code $ec}" > "$d/result"
}

ping_end() {  # <folder with one folder per question>
  local d; : > "$1/stop"
  for d in "$1"/*/; do [ ! -f "$d/.procs-ping" ] || end_procs ping "${d%/}" & done
  wait; rm -rf "$1"
}

# A CLI that is not installed is only named. That is no failure, as a launch takes the role's next
# one instead, unless somebody asks for a role and none of its CLIs is there.
cmd_ping() {
  local roles="" r harness model tmp key pids="" rc=0 sec why name last="" asked=" "
  for r in "$@"; do
    r=$(role_id "$r"); is_role "$r" || die "ping [<role>...] — roles: $PRIORITY"
    roles="$roles $r"
  done
  # Hiding private files can mean adding a profile to a CLI's settings, and there is
  # nothing to hide here: a question changes nobody's settings.
  export ARKESTRA_PRIVATE=show
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/arkestra.XXXXXX")
  # a script's background jobs do not get Ctrl-C, so end what still runs
  # shellcheck disable=SC2064
  trap "ping_end '${tmp:?}'" EXIT
  trap 'exit 130' INT; trap 'exit 143' TERM
  for r in ${roles:-$PRIORITY}; do
    harness=$(harness_for "$r"); model=$(conf_get "$r"); [ -n "$model" ] || model=$(default_for "$harness")
    chain_for "$r" "$harness" "$model" /nonexistent | sed "s/^/$r /"
  done > "$tmp/all"
  while read -r r harness EFFORT model <&3; do      # those with the same CLI and settings share an answer
    EFFORT="${EFFORT#-}"; key=$(printf '%s' "$harness $model $EFFORT" | tr -c 'a-zA-Z0-9' _)
    printf '%s\t%s\t%s\t%s\n' "$r" "$key" "$harness" "$model" >> "$tmp/list"
    command -v "$harness" >/dev/null 2>&1 || continue
    asked="$asked$r "
    [ ! -d "$tmp/$key" ] || continue
    mkdir "$tmp/$key"; ping_one "$tmp/$key" "$harness" "$model" 3<&- & pids="$pids $!"
  done 3< "$tmp/all"
  [ -n "$roles" ] || [ "$asked" != " " ] || die "none of the CLIs is installed; run: $INVOKE install"
  while IFS="$(printf '\t')" read -r r key harness model; do
    name=$(role_name "$r"); if [ "$r" = "$last" ]; then name="  or"; fi; last="$r"
    if ! command -v "$harness" >/dev/null 2>&1; then
      printf "  ${GRAY}–${NC} ${B}%-12s${NC}  ${GRAY}%s · %s  not installed${NC}\n" "$name" "$harness" "$model"; continue
    fi
    # shellcheck disable=SC2086
    while [ ! -s "$tmp/$key/result" ] && kill -0 $pids 2>/dev/null; do sleep 0.2; done
    [ -s "$tmp/$key/result" ] || printf 'fail\n0\nit could not be asked\n' > "$tmp/$key/result"
    sec=$(sed -n 2p "$tmp/$key/result"); why=$(sed -n 3p "$tmp/$key/result" | clip 200)
    if [ "$(head -n 1 "$tmp/$key/result")" = ok ]; then
      printf "  ${GREEN}✓${NC} ${B}%-12s${NC}  ${CYAN}%s${NC} ${GRAY}· %s${NC}  answered in %ss\n" "$name" "$harness" "$model" "$sec"
    else
      rc=1; printf "  ${RED}✗${NC} ${B}%-12s${NC}  ${CYAN}%s${NC} ${GRAY}· %s${NC}\n                  %s\n" "$name" "$harness" "$model" "$why"
    fi
  done < "$tmp/list"
  for r in $roles; do case "$asked" in *" $r "*) : ;; *) rc=1 ;; esac; done
  return "$rc"
}
