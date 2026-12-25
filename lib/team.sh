# shellcheck shell=bash
# =====================================================================
# THE TEAM FILE: .agent-out/PANES.md
# =====================================================================
# A line for each role: its pane, its CLI, and its model, which may contain spaces.

# panes_update <role> <pane> <harness> <model> <file> — rewrite one role's line in
# PANES.md, keeping the layout dispatch parses. "-" leaves a field as it is.
# Locked: on Rex, readers dispatched in parallel each record a new pane id, and
# an unlocked read-modify-write would lose one of them.
panes_update() {
  local f="$5" i=0 tmp
  until mkdir "$f.lock" 2>/dev/null; do
    i=$((i+1)); [ "$i" -lt 50 ] || break    # 5s: the holder died, take over
    sleep 0.1
  done
  tmp=$(mktemp "$f.XXXXXX")
  awk -v r="$1" -v p="$2" -v h="$3" -v m="$4" '
    $1==r {
      cp=$2; sub(/^pane=/, "", cp); ch=$3; sub(/^harness=/, "", ch)
      cm=substr($0, index($0, "model=") + 6)
      if (p != "-") cp=p; if (h != "-") ch=h; if (m != "-") cm=m
      printf "%-7s pane=%s  harness=%s  model=%s\n", $1, cp, ch, cm; next
    } 1' "$f" > "$tmp" && mv "$tmp" "$f"
  rmdir "$f.lock" 2>/dev/null || true
}

# panes_put <role> <pane> <cli> <model> <file> — add a line, in the usual order; without a pane:
# take it out
panes_put() {
  local f="$5" i=0 tmp r
  until mkdir "$f.lock" 2>/dev/null; do i=$((i+1)); [ "$i" -lt 50 ] || break; sleep 0.1; done
  tmp=$(mktemp "$f.XXXXXX")
  for r in $PRIORITY; do
    if [ "$r" != "$1" ]; then awk -v r="$r" '$1==r' "$f"
    elif [ -n "$2" ]; then printf '%-7s pane=%s  harness=%s  model=%s\n' "$1" "$2" "$3" "$4"; fi
  done > "$tmp" && mv "$tmp" "$f"
  rmdir "$f.lock" 2>/dev/null || true
}

team_roles() { awk 'NF {print $1}' "$1/PANES.md" 2>/dev/null || true; }

team_out() {
  local repo; repo=$(git rev-parse --show-toplevel 2>/dev/null) || die "not in a git repo"
  [ -s "$repo/.agent-out/PANES.md" ] || die "there is no team here. Go to the folder that stands on top of its panes; all teams: $INVOKE sessions"
  printf '%s' "$repo/.agent-out"
}

live_role_options() {
  local panes="$1" r names=""
  for r in $PRIORITY; do names="$names$r=$(role_name "$r");"; done
  awk -v names="$names" '
    BEGIN { k = split(names, l, ";"); for (i = 1; i <= k; i++) { split(l[i], p, "="); full[p[1]] = p[2] } }
    NF {
      role=$1
      harness=""
      model=""
      for (i=2; i<=NF; i++) {
        if ($i ~ /^harness=/) {
          harness=substr($i, 9)
        } else if ($i ~ /^model=/) {
          model=substr($0, index($0, $i) + 6)
          break
        }
      }
      printf "%s  (%s · %s)\n", role in full ? full[role] : role, harness, model
    }
  ' "$panes"
}
