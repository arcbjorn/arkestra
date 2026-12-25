# shellcheck shell=bash
# =====================================================================
# THE TEAM: who is on it, in which pane
# =====================================================================
# .agent-out/PANES.md has a line for each role, in the order of PRIORITY:
#
#   coding  pane=block:0a1b2c  harness=omp  model=some/model
#
# The model may contain spaces, so it is the rest of the line. Only this file knows how such
# a line looks: on_team reads it, team_write changes it.

# out_here — the .agent-out of the checkout we are in, whether there is one or not
out_here() {
  local top; top=$(git rev-parse --show-toplevel 2>/dev/null) || die "not in a git repo"
  printf '%s/.agent-out' "$top"
}
# has_team <out> — is there a team, running or not?
has_team() { [ -s "$1/PANES.md" ]; }
# team_out — out_here, for commands that cannot do without a team
team_out() {
  local out; out=$(out_here) || exit $?
  has_team "$out" || die "there is no team here. Go to the folder that stands on top of its panes; all teams: $INVOKE sessions"
  printf '%s' "$out"
}

# on_team <role> <out> — is it? Sets T_PANE, T_CLI and T_MODEL, which are empty if it is not.
T_PANE="" T_CLI="" T_MODEL=""
on_team() {
  local role pane cli model
  T_PANE="" T_CLI="" T_MODEL=""
  [ -f "$2/PANES.md" ] || return 1
  while read -r role pane cli model || [ -n "$role" ]; do
    [ "$role" = "$1" ] || continue
    T_PANE="${pane#pane=}" T_CLI="${cli#harness=}" T_MODEL="${model#model=}"
    return 0
  done < "$2/PANES.md"
  return 1
}
# team_roles <out> — all of them, a line each
team_roles() { awk 'NF {print $1}' "$1/PANES.md" 2>/dev/null || true; }
# team_menu <out> — the same with CLI and model, to choose from
team_menu() {
  local r
  for r in $(team_roles "$1"); do
    on_team "$r" "$1" && printf '%s  (%s · %s)\n' "$(role_name "$r")" "$T_CLI" "$T_MODEL"
  done
}

# team_new <out> — a team of nobody yet
team_new() { : > "$1/PANES.md"; }

# team_write <out> <role> [<pane> <cli> <model>] — its line, at its place. "-" leaves a field
# as it is, and a role that has left in the meantime stays away. With nothing but its name,
# the role leaves.
# Locked: on Rex, readers dispatched in parallel each record a new pane id, and an unlocked
# read-modify-write would lose one of them. A subshell, so that the caller keeps its T_PANE.
team_write() (
  f="$1/PANES.md" i=0
  until mkdir "$f.lock" 2>/dev/null; do
    i=$((i+1)); [ "$i" -lt 50 ] || break    # 5s: the holder died, take over
    sleep 0.1
  done
  tmp=$(mktemp "$f.XXXXXX")
  for r in $PRIORITY; do
    if on_team "$r" "$1"; then there=1; else there=""; fi
    if [ "$r" = "$2" ]; then
      [ -n "${3:-}" ] || continue
      if [ -z "$there" ] && { [ "$3" = - ] || [ "$4" = - ] || [ "$5" = - ]; }; then continue; fi
      [ "$3" = - ] || T_PANE="$3"
      [ "$4" = - ] || T_CLI="$4"
      [ "$5" = - ] || T_MODEL="$5"
    elif [ -z "$there" ]; then continue; fi
    printf '%-7s pane=%s  harness=%s  model=%s\n' "$r" "$T_PANE" "$T_CLI" "$T_MODEL"
  done > "$tmp" && mv "$tmp" "$f"
  rmdir "$f.lock" 2>/dev/null || true
)
