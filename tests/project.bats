#!/usr/bin/env bats
#
# THE PROJECT ITSELF: portable shell, docs that match the code, the commit rule
#
# Mistakes no behavior test on ONE machine can see: a pattern that only macOS
# understands, a command the README never mentions, an exit code the lead's brief
# does not explain.

load helpers

ROOT="${BATS_TEST_DIRNAME}/.."
setup() { arkestra_setup; }
teardown() { arkestra_teardown; }

# the scripts' code, without comment lines
code() { grep -vhE '^[[:space:]]*#' "$ROOT/arkestra.sh" "$ROOT"/lib/*.sh "$ROOT/install.sh" "$ROOT/tests/run.sh"; }
# the lines of these functions
body() { local f; for f in "$@"; do sed -n "/^$f() {/,/^}/p" "$ROOT/arkestra.sh" "$ROOT"/lib/*.sh; done; }
# subcommands main() answers to, one per line
commands() {
  sed -n '/^main() {/,/esac/p' "$ROOT/arkestra.sh" | sed -nE 's/^    ([a-z|]+)\) .*/\1/p' | tr '|' '\n' | grep -vx 'ls'
}

# ---------------------------------------------------------------------------
# portable shell: macOS (bash 3.2, BSD tools) and Linux (bash 5, GNU tools)
# ---------------------------------------------------------------------------

@test "no grep or sed pattern relies on one platform's escapes" {
  # BSD grep reads \t as a tab, GNU grep as the letter t. That difference once made
  # `stop` delete uncommitted work on Linux: the check for it never matched.
  # (printf turns \t into a real tab everywhere, so that one is fine.)
  run bash -c "$(declare -f code); ROOT='$ROOT'
    code | sed \"s/printf '[^']*'//g\" | grep -nE '(grep|sed) [^|]*\\\\[tswdSWDb]'"
  [ -z "$output" ] || { echo "$output"; return 1; }
}

@test "nothing needs a newer bash or a GNU-only tool" {
  # Each of these is fine on Linux and broken on a stock Mac, or the reverse.
  local bad
  for bad in 'declare -A' 'local -A' 'mapfile' 'readarray' '&>>' 'sed -i' 'readlink -f' \
             'grep -P' 'date -d' 'stat -c' 'stat -f'; do
    run bash -c "$(declare -f code); ROOT='$ROOT'; code | grep -nF -- '$bad'"
    [ -z "$output" ] || { echo "$bad: $output"; return 1; }
  done
  run bash -c "$(declare -f code); ROOT='$ROOT'; code | grep -nE '\\\$\{[a-zA-Z_]+(,,|\^\^)\}|(^|[;&|({] *)timeout '"
  [ -z "$output" ] || { echo "$output"; return 1; }
}

@test "a variable next to a non-ASCII character is in braces" {
  # bash 3.2 takes the first byte of the character as part of the name:
  # "$label·x" is an unbound variable there, "${label}·x" is not.
  run bash -c "$(declare -f code); ROOT='$ROOT'; code | LC_ALL=C grep -nE '\\\$[a-zA-Z_][a-zA-Z_0-9]*'\$'[\\x80-\\xff]'"
  [ -z "$output" ] || { echo "$output"; return 1; }
}

# ---------------------------------------------------------------------------
# the parts in lib/
# ---------------------------------------------------------------------------

@test "every part is loaded, and says in one line what it is for" {
  local f
  for f in "$ROOT"/lib/*.sh; do
    grep -qF ". \"\$LIB/$(basename "$f")\"" "$ROOT/arkestra.sh" || { echo "never loaded: $f"; return 1; }
    grep -qF "\`$(basename "$f" .sh)\`" "$ROOT/docs/INTERNALS.md" || { echo "not in INTERNALS.md: $f"; return 1; }
  done
}

@test "a function has one definition" {
  # with many files the second one would win, silently
  run bash -c "cat '$ROOT/arkestra.sh' '$ROOT'/lib/*.sh | sed '/<<.EOF.\$/,/^EOF\$/d' | grep -oE '^[a-z_][a-z0-9_]*\(\)' | sort | uniq -d"
  [ -z "$output" ] || { echo "$output"; return 1; }
}

@test "loading it says nothing and leaves nothing behind" {
  run bash -c "cd '$FAKE_HOME' && source '$ARKESTRA' && ls -A"
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "$output"; return 1; }
}

# ---------------------------------------------------------------------------
# docs that match the code
# ---------------------------------------------------------------------------

# wake and line are for Claude Code, which runs them for the lead
EXPERIMENTAL="map"
@test "every command is in the help and in the README" {
  local c help; help=$(bash "$ARKESTRA" --help)
  [ "$(commands | grep -c .)" -ge 8 ]
  for c in $(commands | grep -vE "^(help|wake|line|$EXPERIMENTAL)$"); do
    printf '%s\n' "$help" | grep -qE "arkestra $c( |$)" || { echo "not in the help: $c"; return 1; }
    grep -qE "arkestra $c( |$|\`)" "$ROOT/README.md" || { echo "not in the README: $c"; return 1; }
  done
}

@test "an experimental command is in the README, marked as one, and nowhere else" {
  local c o part
  for c in $EXPERIMENTAL; do
    commands | grep -qx "$c"
    refute grep -qE "(arkestra|@) $c( |$)" <(bash "$ARKESTRA" --help)
    # a lead would take what its brief names for a part of the job
    refute grep -qE "\{\{INVOKE\}\} $c( |$|\`)" "$ROOT/ORCHESTRATOR.md" "$ROOT/ORCHESTRATOR-CODEX.md"
    # one section and the page it leads to have it all: the mark, the command, its options
    part=$(awk '/^## /{f = /[(]experimental[)]/} f' "$ROOT/README.md")
    head -1 "$ROOT/docs/MAP.md" | grep -qF '(experimental)'
    part="$part
$(cat "$ROOT/docs/MAP.md")"
    printf '%s\n' "$part" | grep -qE "arkestra $c( |$|\`)" || { echo "no experimental section for: $c"; return 1; }
    for o in $(body "cmd_$c" | grep -oE '^ +--[a-z-]+[)]' | tr -d ' )'); do
      printf '%s\n' "$part" | grep -qF -- "$o" || { echo "not in the README: $o"; return 1; }
    done
    refute grep -nE "arkestra $c( |$|\`)" <(awk '/^## /{f = /[(]experimental[)]/} !f' "$ROOT/README.md")
  done
}

@test "every option is in the help and in the README" {
  local o help; help=$(bash "$ARKESTRA" --help)
  for o in $(body main cmd_stop cmd_dispatch cmd_wait cmd_set \
               | grep -oE '^ +--[a-z-]+[)|]|^    --[a-z-]+\)|(;;|case "\$1" in|=) --[a-z-]+( |\))' | grep -oE -- '--[a-z-]+' | sort -u); do
    case "$o" in --help|--arch|--coding|--impl|--logs|--git) continue ;; esac    # --<role>
    printf '%s\n' "$help" | grep -qF -- "$o" || { echo "not in the help: $o"; return 1; }
    grep -qF -- "$o" "$ROOT/README.md" || { echo "not in the README: $o"; return 1; }
  done
}

@test "every setting is in the README" {
  local v
  for v in $(code | grep -oE '\$\{ARKESTRA_[A-Z_]+' | tr -d '${' | sort -u); do
    case "$v" in ARKESTRA_ORCH|ARKESTRA_BLOCK|ARKESTRA_DEFAULTS) continue ;; esac     # set by arkestra itself, or by the tests
    grep -q "$v" "$ROOT/README.md" || { echo "not in the README: $v"; return 1; }
  done
}

@test "every agent CLI is in the README" {
  source_arkestra
  local h
  for h in $ALL_HARNESSES; do
    grep -qE "^\| \`$h\`" "$ROOT/README.md" || { echo "not in the README: $h"; return 1; }
  done
}

@test "the defaults are in one place, and the README shows them with their date" {
  bash "$ROOT/docs/defaults.sh" --check
  # anywhere else they would be out of date after the next change
  local part='/^<!-- defaults/{f = 1} /^<!-- .defaults/{f = 0}' names='gpt-[0-9]|(opus|sonnet|haiku|fable)[- ][0-9]|grok-[0-9]|kimi-k[0-9]|deepseek-v[0-9]|mimo-v[0-9]|[Gg]emini'
  awk "$part f" "$ROOT/README.md" | grep -qE '^[*][*]As of 20[0-9]{2}-[01][0-9]-[0-3][0-9]:[*][*]'
  awk "$part f" "$ROOT/README.md" | grep -qE "$names"
  # (the picture of a real run may keep its name)
  run bash -c "{ awk '$part !f' '$ROOT/README.md' | grep -v '^╭─'; bash '$ARKESTRA' --help; } | grep -nE '$names'"
  [ -z "$output" ] || { echo "$output"; return 1; }
}

@test "the help names the CLI that a role has by itself" {
  local r help; help=$(bash "$ARKESTRA" --help)
  for r in $PRIORITY; do
    printf '%s\n' "$help" | grep -qE "^  $r +$(role_name "$r") +$(default_harness "$r") " || { echo "$r"; return 1; }
  done
}

@test "nothing personal is in the files: no home folder, no address, no key" {
  # what a recorded run or a pasted screen easily brings along
  run bash -c "cd '$ROOT' && git ls-files -z --cached --others --exclude-standard 2>/dev/null | xargs -0 grep -nIE \
    '/(Users|home)/[a-z]|[A-Za-z0-9._-]+@[A-Za-z0-9-]+[.](com|org|net|dev|io)|(sk|ghp|gho|xai)[-_][A-Za-z0-9_-]{20,}|BEGIN [A-Z ]*PRIVATE KEY' -- 2>/dev/null \
    | grep -vE '@example[.]com|user-attachments|/Users/you'"
  [ -z "$output" ] || { echo "$output" | cut -c1-200; return 1; }
}

@test "links in the docs lead somewhere" {
  local f l to anchors
  for f in README.md docs/INTERNALS.md docs/CLIS.md docs/MAP.md docs/PRIVACY.md; do
    for l in $(grep -oE '\]\([^)]+\)' "$ROOT/$f" | sed -e 's/^](//' -e 's/)$//'); do
      case "$l" in http*) continue ;; '#'*) to="$ROOT/$f" ;; *) to="$(dirname "$ROOT/$f")/${l%%#*}" ;; esac
      [ -e "$to" ] || { echo "$f: no such file: $l"; return 1; }
      case "$l" in *'#'*) : ;; *) continue ;; esac
      # a heading's link: lowercase, punctuation dropped, spaces as dashes
      anchors=$(sed -nE 's/^#+ //p' "$to" | tr '[:upper:]' '[:lower:]' | sed -e 's/[^a-z0-9 -]//g' -e 's/ /-/g')
      printf '%s\n' "$anchors" | grep -qx -- "${l#*#}" || { echo "$f: no such section: $l"; return 1; }
    done
  done
}

@test "both briefs explain every result that wait can return" {
  local f code
  for f in ORCHESTRATOR.md ORCHESTRATOR-CODEX.md; do
    for code in 0 75 124; do
      grep -qE "^- exit $code +->" "$ROOT/$f" || { echo "$f does not explain exit $code"; return 1; }
    done
    # what the script adds to a result, and what else a failure can be called
    for code in changed committed check ran "NOT DONE" "CHECK FAILED" answer.md; do
      grep -qF -- "$code" "$ROOT/$f" || { echo "$f does not explain '$code'"; return 1; }
    done
    # the only placeholder launch fills in
    run bash -c "grep -oE '\{\{[^}]*\}\}' '$ROOT/$f' | sort -u"
    [ "$output" = "{{INVOKE}}" ]
  done
}

# ---------------------------------------------------------------------------
# the commit rule (.githooks/commit-msg)
# ---------------------------------------------------------------------------

accepts() { printf '%s\n' "$1" > "$FAKE_HOME/msg"; bash "$ROOT/.githooks/commit-msg" "$FAKE_HOME/msg" >/dev/null 2>&1; }

@test "the commit hook lets good messages through" {
  local m
  for m in "feat(rex): show worker state" "fix: handle empty input" "ref(cli)!: drop the old flag" \
           "docs(readme): ark, arkestra" "Merge branch 'x'" "fixup! feat(rex): show worker state"; do
    accepts "$m" || { echo "refused: $m"; return 1; }
  done
  # exactly 50 characters
  accepts "feat(rex): $(printf 'x%.0s' $(seq 1 39))"
}

@test "the commit hook stops bad ones" {
  local m
  for m in "" "update files" "feature(rex): add it" "feat(rex): Add it" "feat(rex): add it." \
           "feat(rex):add it" "feat(rex): $(printf 'x%.0s' $(seq 1 40))" "feat(rex): add it

with a body"; do
    if accepts "$m"; then echo "let through: $m"; return 1; fi
  done
}
