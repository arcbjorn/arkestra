# shellcheck shell=bash
# =====================================================================
# WHAT REALLY HAPPENED: files, commits, the check
# =====================================================================
# A worker's summary is its own word. What the script can find out itself is added to the
# result, a line each, for the lead and for whoever looks at the pane:
#
#   switched   who took over, if the service of the one before failed (see view_script)
#   changed    the files that are different now, with line counts. From two pictures of
#              the working tree, so edits made through the shell count as well
#   committed  the commits made since (git role)
#   check      how `dispatch --check "<command>"` went. If it fails, so has the run
#   ran        the tests and builds that the worker ran by itself, if its events tell
#
#   .facts-<role>     these lines          .tree-<role>/  the picture from before
#   .checking-<role>  the check, while it runs            <role>.check  what it printed
#
# From tree_add to wrap_up the functions are also copied into the pane's program.

# tree_add <role> <out> <seconds> — take a picture of all files, as git would commit them,
# and print its tree id. Index and objects are arkestra's own: the repository does not
# notice. It takes some hundredths of a second. With gigabytes of new files it takes
# longer than anybody wants to wait, and then there is none.
tree_add() {
  local t="$2/.tree-$1" n=0 p
  (
    export GIT_INDEX_FILE="$t/index" GIT_OBJECT_DIRECTORY="$t/objects" GIT_OPTIONAL_LOCKS=0
    GIT_ALTERNATE_OBJECT_DIRECTORIES=$(cat "$t/repo"); export GIT_ALTERNATE_OBJECT_DIRECTORIES
    cd "${2%/.agent-out}" || exit 1
    git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c core.looseCompression=0 \
      add -A --ignore-errors -- . ':(exclude).agent-out' ':(exclude).worktrees' >/dev/null 2>&1 </dev/null & p=$!
    while kill -0 "$p" 2>/dev/null; do
      n=$((n+1)); [ "$n" -le $(( $3 * 50 )) ] || { kill "$p"; exit 1; }
      sleep 0.02
    done
    git write-tree 2>/dev/null
  )
}

# tree_before <role> <out> — remember how things are before the run (for writers only)
tree_before() {
  local t="${2:?}/.tree-$1" ws="${2%/.agent-out}"
  rm -rf "$t"
  writes "$1" || return 0
  mkdir -p "$t/objects"
  git -C "$ws" rev-parse -q --verify HEAD > "$t/head" 2>/dev/null || true
  ( cd "$ws" && cd "$(git rev-parse --git-path objects)" && pwd ) > "$t/repo" 2>/dev/null || return 0
  cp "$(git -C "$ws" rev-parse --absolute-git-dir)/index" "$t/index" 2>/dev/null || true
  tree_add "$1" "$2" 5 > "$t/before" 2>/dev/null || rm -f "$t/before"
}

# tree_changes <role> <out> — "2 files +41 -3: a.js +40 -3, b.js +1", or "no files".
# Nothing, if nobody can say. All of them are in .changed-<role>, as "<added> <removed> <file>".
tree_changes() {
  local t="$2/.tree-$1" now
  rm -f "$2/.changed-$1"
  [ "$1" != git ] && [ -s "$t/before" ] && now=$(tree_add "$1" "$2" 20) && [ -n "$now" ] || return 0
  GIT_OBJECT_DIRECTORY="$t/objects" GIT_ALTERNATE_OBJECT_DIRECTORIES=$(cat "$t/repo") \
    git -C "${2%/.agent-out}" -c core.quotePath=false diff --no-ext-diff --no-renames --numstat "$(cat "$t/before")" "$now" 2>/dev/null \
    | list="$2/.changed-$1" awk -F '\t' '
        function c(a, d) { return (a > 0 ? " +" a : "") (d > 0 ? " -" d : "") }
        { n++; a += $1; d += $2; if (n <= 2000) print $1 + 0, $2 + 0, $3 > ENVIRON["list"]; if (n <= 8) l = l (n > 1 ? ", " : "") $3 c($1, $2) }
        END { if (!n) print "no files"
              else print n " file" (n > 1 ? "s" : "") c(a, d) ": " l (n > 8 ? ", and " n - 8 " more" : "") }'
}

# commits_since <role> <out> — how many the git role made
commits_since() {
  local h; h=$(cat "$2/.tree-$1/head" 2>/dev/null)
  [ "$1" = git ] && [ -n "$h" ] || return 0
  h=$(git -C "${2%/.agent-out}" rev-list --count "$h..HEAD" 2>/dev/null) || return 0
  if [ "$h" = 0 ]; then echo nothing; elif [ "$h" = 1 ]; then echo "1 commit"; else echo "$h commits"; fi
}

# facts <role> <out> — the lines that need no worker and no pane. The watchdog writes
# them if a run did not come to its own end: what did it leave behind?
facts() {
  local w; [ ! -s "$2/.switched-$1" ] || cat "$2/.switched-$1"
  w=$(tree_changes "$1" "$2"); [ -z "$w" ] || echo "changed: $w"
  w=$(commits_since "$1" "$2"); [ -z "$w" ] || echo "committed: $w"
}

took() { if [ "$1" -lt 60 ]; then echo "${1}s"; else echo "$(( $1 / 60 ))m $(( $1 % 60 ))s"; fi; }

# valid — drops bytes that are no UTF-8. clip <n> — the first n characters: cut counts bytes
# where no locale is set, and would leave half a character.
valid() { iconv -c -f UTF-8 -t UTF-8 2>/dev/null || true; }
clip() { cut -c "1-$1" | valid; }

# beside <file> — a clock next to a step that takes long, so that a pane at work does not
# look stuck. It is drawn in one place, where the result will be, whenever nothing has
# been added to <file> for a while. The view wipes it before it goes on.
# shellcheck disable=SC2154  # run_tools sets what it uses
beside() {
  local size="" last="" now since text
  [ "$color" = 1 ] && [ -t 1 ] || return 0
  since=$(date +%s)
  while sleep 2 >/dev/null 2>&1; do
    now=$(date +%s); text=$(took $((now - since)))
    size=$(wc -c < "$1" 2>/dev/null)      # right before it is drawn, or it might be too late
    if [ "$size" != "$last" ]; then last="$size"; since="$now"; continue; fi
    [ $((now - since)) -lt 10 ] \
      || printf '\0337\033[%sG\033[38;5;8m%s\033[0m\0338' "$((${cols:-80} - 13))" "$text"
  done
}

# wrap_up — how every run's program ends. Finds the facts and shows them, and runs the
# check. Uses $role $out $ws $check $ec $ran; a failed check makes $ec 1.
# shellcheck disable=SC2154  # run_tools sets what it uses
wrap_up() {
  local f="$out/.facts-$role" line t0 rc=0 why pid
  # after Ctrl-C, or if another signal ended the worker
  if [ -n "${cut:-}" ] || [ "$ec" -ge 128 ]; then end_procs "$role" "$out" "$$"; fi
  facts "$role" "$out" > "$f"
  if [ -n "${ran:-}" ]; then echo "ran: $ran" >> "$f"
  elif [ -z "$check" ] && [ -f "$out/.view-$role" ] && [ "$ec" = 0 ] && grep -q '^changed: [0-9]' "$f"; then
    echo "ran: no test, build or lint that arkestra could see" >> "$f"
  fi
  show() {  # <what> <text> <color>
    local w="$1" l
    printf '%s\n' "$2" | fold -s -w "$((cols - 13))" | while IFS= read -r l; do
      if [ "$color" = 1 ]; then printf '  \033[38;5;8m%-9s\033[0m \033[%sm%s\033[0m\n' "$w" "$3" "$l"
      else printf '  %-9s %s\n' "$w" "$l"; fi
      w=""
    done | keep
  }
  keep() { if [ -f "$out/.view-$role" ]; then tee -a "$out/$role.out.raw"; else cat; fi; }
  # where only the pane has the worker's output, rex_collect cuts it off here
  if [ ! -f "$out/.view-$role" ] && { [ -s "$f" ] || [ -n "$check" ]; }; then echo "  ── after the run"; fi
  while IFS= read -r line; do
    case "$line" in ran:*) continue ;; esac                      # the card has it already
    show "${line%%: *}" "${line#*: }" 0
  done < "$f"
  [ -n "$check" ] && [ "$ec" = 0 ] || return 0

  if [ -n "${app:-}" ]; then say working "$name: $check"; fi
  printf '%s\n' "$check" > "$out/.checking-$role"
  : > "$out/$role.check"
  t0=$(date +%s); pid=""
  if [ "$color" = 1 ]; then printf '  \033[38;5;8mcheck\033[0m     %s' "$(printf '%s' "$check" | tr '\n' ' ' | clip "$((cols - 30))")"
                            beside "$out/.checking-$role" & pid=$!; fi
  ( cd "$ws" && exec bash -c "$check" ) > "$out/$role.check" 2>&1 </dev/null || rc=$?
  [ -z "$pid" ] || { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; printf '\r\033[K'; }
  t0=$(took $(( $(date +%s) - t0 )))
  if [ "$rc" = 0 ]; then
    show check "$check: ok, $t0" "38;5;2"; echo "check: ok, $check" >> "$f"
  else
    ec=1
    show check "$check: exit $rc, $t0" "38;5;1"
    # what it printed, without the code and the call stack that some tools show around an error
    line=$(sed "s/$(printf '\033')\[[0-9;?]*[a-zA-Z]//g" "$out/$role.check" | tr -d '\000-\010\013-\037\177' \
      | grep -vE '^[[:space:]]*($|(at|throw|import|export|const|let|var|function|return|if|//|#)[ (]|[]^~{}();|]+[[:space:]]*$)')
    printf '%s\n' "$line" | tail -n 6 | clip "$((cols - 12))" | sed 's/^/            /' | keep
    why=$(printf '%s\n' "$line" | grep -iE 'error|fail|assert|not ok|cannot|not found|no such|panic|undefined' | head -n 1)
    [ -n "$why" ] || why=$(printf '%s\n' "$line" | tail -n 1)
    echo "check: FAILED, $check: exit $rc${why:+: $(printf '%s' "$why" | sed 's/^[[:space:]]*//' | clip 160)}" >> "$f"
  fi
  rm -f "$out/.checking-$role"
}

# run_tools <role> <out> <check> — the first part of a pane's program: its settings, and
# the functions above
run_tools() {
  printf 'role=%s name=%s out=%s\nws=%s\ncheck=%s\n' "$(shquote "$1")" "$(shquote "$(role_name "$1")")" "$(shquote "$2")" "$(shquote "${2%/.agent-out}")" "$(shquote "$3")"
  cat <<'EOF'
size=$(stty size 2>/dev/null) || size=80
cols=${size#* }
case "$cols" in ''|*[!0-9]*) cols=80 ;; esac
[ "$cols" -ge 40 ] || cols=40
[ "$cols" -le 100 ] || cols=100
if [ -n "${NO_COLOR:-}" ]; then color=0; else color=1; fi
EOF
  declare -f valid clip writes tree_add tree_changes commits_since facts took beside no_stack reason out_of_service wrap_up put_result procs proc_line note_procs end_procs
  # shellcheck disable=SC2016  # for the program, not for us
  echo 'proc_line "$$" > "$out/.procs-$role"'
}

EMPTY_RUN="EMPTY: the worker ended without an answer"
CLOSED_RUN="CLOSED: the pane was closed before the worker finished"

# put_result <role> <run> <out> <code> <summary> — write .done: the exit code, the summary,
# and the facts. A run that did not come to its end has none yet, so they are looked up
# now. Moved into place so `wait` never reads half.
put_result() {
  [ -f "$3/.facts-$1" ] || facts "$1" "$3" > "$3/.facts-$1" 2>/dev/null
  date +%s > "$3/.ended-$1"
  { printf '%s\n%s\n' "$4" "$5"; cat "$3/.facts-$1"; } > "$3/.done-$1.tmp" && mv -f "$3/.done-$1.tmp" "$3/$1.done"
  rm -rf "${3:?}/.tree-$1" "${3:?}/.checking-$1" "${3:?}/.procs-$1"
}

# late_result <mark> <role> <run> <out> <code> <summary> — the same for a watchdog, whose run
# may no longer be the role's: only if <mark> still names it, and there is no result yet.
# Asked again after looking up the facts, which can take a second.
late_result() {
  local mark="$1" facts; shift
  is_current() { [ "$(cat "$mark" 2>/dev/null)" = "$2" ] && [ ! -f "$3/$1.done" ]; }
  is_current "$@" || return 1
  if [ ! -f "$3/.facts-$1" ]; then
    facts=$(facts "$1" "$3" 2>/dev/null) || true
    is_current "$@" || return 1
    { [ -z "$facts" ] || printf '%s\n' "$facts"; } > "$3/.facts-$1"
  fi
  put_result "$@"
}
