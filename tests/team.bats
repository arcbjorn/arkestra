#!/usr/bin/env bats
#
# THE TEAM FILE: one reader, one writer (lib/team.sh)
#
# Everything that has to know a role's pane, CLI or model asks on_team, and everything that
# changes them goes through team_write. So what these two do is worth a look of its own.

load helpers

setup() {
  arkestra_setup; source_arkestra
  OUT="$FAKE_HOME/out"; mkdir "$OUT"
}
teardown() { arkestra_teardown; }

# file — what is in it, with single spaces
file() { sed 's/  */ /g' "$OUT/PANES.md"; }
a_team() {
  team_new "$OUT"
  team_write "$OUT" coding block:1 omp "some/model"
  team_write "$OUT" git %7 agy "Gemini 9 (High)  x"
}

@test "a role's pane, CLI and model are found, also a model with spaces" {
  a_team
  on_team coding "$OUT"
  [ "$T_PANE|$T_CLI|$T_MODEL" = "block:1|omp|some/model" ]
  on_team git "$OUT"
  [ "$T_PANE|$T_CLI|$T_MODEL" = "%7|agy|Gemini 9 (High)  x" ]
}

@test "of a role that is not there nothing is left over from the one before" {
  a_team
  on_team git "$OUT"
  refute on_team impl "$OUT"
  [ -z "$T_PANE$T_CLI$T_MODEL" ]
  on_team git "$OUT"
  refute on_team git "$FAKE_HOME/nowhere"
  [ -z "$T_PANE$T_CLI$T_MODEL" ]
}

@test "a line without an end is read as well" {
  printf 'impl    pane=%%3  harness=pi  model=m' > "$OUT/PANES.md"
  on_team impl "$OUT"
  [ "$T_PANE $T_CLI $T_MODEL" = "%3 pi m" ]
}

@test "roles stand in their usual order, whenever they came" {
  a_team
  team_write "$OUT" arch %1 codex m
  team_write "$OUT" logs %2 pi m
  [ "$(team_roles "$OUT" | tr '\n' ' ')" = "arch coding logs git " ]
}

@test "a dash leaves a field as it is" {
  a_team
  team_write "$OUT" git %9 - -
  [ "$(file | tail -1)" = "git pane=%9 harness=agy model=Gemini 9 (High) x" ]
  team_write "$OUT" git - pi "new model"
  [ "$(file)" = "coding pane=block:1 harness=omp model=some/model
git pane=%9 harness=pi model=new model" ]
}

@test "a model may contain a dash" {
  a_team
  team_write "$OUT" git - - "a - b"
  on_team git "$OUT"
  [ "$T_MODEL" = "a - b" ]
}

@test "a role that has left does not come back with a late change" {
  a_team
  team_write "$OUT" git
  [ "$(team_roles "$OUT")" = coding ]
  team_write "$OUT" git %9 - -
  [ "$(team_roles "$OUT")" = coding ]
}

@test "a change does not touch what the caller has just read" {
  a_team
  on_team git "$OUT"
  team_write "$OUT" coding block:2 - -
  [ "$T_PANE" = %7 ]
}

@test "a lock that was left behind holds nobody up for good" {
  a_team
  mkdir "$OUT/PANES.md.lock"
  sleep() { :; }
  team_write "$OUT" git %9 - -
  on_team git "$OUT"
  [ "$T_PANE" = %9 ]
  [ ! -e "$OUT/PANES.md.lock" ]
  # and nothing else is left lying around
  [ "$(ls "$OUT")" = PANES.md ]
}

@test "the menu shows full names, CLIs and models" {
  a_team
  [ "$(team_menu "$OUT")" = "Engineer  (omp · some/model)
Git Operator  (agy · Gemini 9 (High)  x)" ]
}

@test "what the pre-flight found is kept for each role" {
  resolve_to git agy "Gemini 9 (High)"; resolve_to impl pi "it's \$HOME \"m\""
  resolved git
  [ "$T_CLI|$T_MODEL" = "agy|Gemini 9 (High)" ]
  resolved impl
  [ "$T_CLI|$T_MODEL" = "pi|it's \$HOME \"m\"" ]
  refute resolved arch
}
