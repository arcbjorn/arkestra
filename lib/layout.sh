# shellcheck shell=bash
# =====================================================================
# WHERE A PANE BELONGS
# =====================================================================
# The panes have a fixed order: the lead first, then the roles as in PRIORITY. .layout says
# which of them share a tab, a line for each tab ("lead arch"). The first one in a tab has the
# left half, all others stand below each other in the right one. A pane that was closed keeps
# its place there. A new one gets the place that no open pane has to move for.

# layout_new <roles...> — the tabs of a new team
layout_new() {
  if [ "$#" -le 2 ]; then echo "lead${*:+ $*}"; return 0; fi
  echo "lead $1"; shift
  while [ "$#" -gt 0 ]; do echo "$1${2:+ $2}"; shift; [ "$#" -eq 0 ] || shift; done
}

# layout_add <role> — the layout on stdin, with this role in it: beside its neighbor if there
# is room, or else in a tab of its own between the two. Neighbors that share a tab get it
# between them, as there is no other way to keep the order.
layout_add() {
  awk -v r="$1" -v order="lead $PRIORITY" '
    BEGIN { n = split(order, o, " "); for (i = 1; i <= n; i++) at[o[i]] = i }
    { tab[NR] = $0; size[NR] = NF; all += NF
      for (i = 1; i <= NF; i++) {
        if ($i == r) there = 1
        if (at[$i] < at[r] && at[$i] > before) { before = at[$i]; left = NR }
        if (at[$i] > at[r] && (!after || at[$i] < after)) { after = at[$i]; right = NR }
      } }
    END {
      if (left == right || (NR == 1 && all <= 2)) into = left ? left : 1
      else if (left && size[left] < 2) into = left
      else if (right && size[right] < 2) into = right
      if (!there && !left && !into) print r
      for (t = 1; t <= NR; t++) {
        if (there || t != into) print tab[t]
        else {
          line = ""; k = split(tab[t], w, " "); put = 0
          for (i = 1; i <= k; i++) {
            if (!put && at[w[i]] > at[r]) { line = line " " r; put = 1 }
            line = line " " w[i]
          }
          if (!put) line = line " " r
          print substr(line, 2)
        }
        if (!there && !into && t == left) print r
      }
    }'
}
# layout_drop <role> — the layout on stdin, without it
layout_drop() {
  awk -v r="$1" '{ line = ""; for (i = 1; i <= NF; i++) if ($i != r) line = line " " $i; if (line != "") print substr(line, 2) }'
}
# layout_of <out> — of a team from before there was a .layout: as they were launched
layout_of() {
  # shellcheck disable=SC2046
  cat "$1/.layout" 2>/dev/null || layout_new $(team_roles "$1")
}
layout_show() {  # the tabs on stdin, for people
  local line all=""
  while read -r line; do
    # shellcheck disable=SC2086
    all="$all${all:+  |  }$(tab_name $line | sed 's/^Arkestra //')"
  done
  printf "    ${DIM}%s${NC}\n" "$all" >&2
}

# place_for <role> <out> <layout> — where does its pane go? Sets PLACE and ANCHOR:
#   left | right | above | below   beside this pane
#   after | before                 in a tab of its own, next to this one
# and COLUMN: the panes below the anchor, if the new one gets the whole left half.
PLACE="" ANCHOR="" COLUMN=""
place_for() {
  local role="$1" out="$2" line r tab mates="" prev="" next="" first="" over="" under="" left="" column="" passed=""
  PLACE="" ANCHOR="" COLUMN=""
  while read -r line; do
    case " $line " in *" $role "*) mates="$line"; continue ;; esac
    for r in $line; do
      tab=$(tab_of "$r" "$out"); [ -n "$tab" ] || continue
      if [ -z "$mates" ]; then prev="$tab"; elif [ -z "$next" ]; then next="$tab"; fi
    done
  done <<EOT
$3
EOT
  for r in $mates; do
    [ -n "$first" ] || first="$r"
    if [ "$r" = "$role" ]; then passed=1; continue; fi
    is_open "$r" "$out" || continue
    if [ "$r" = "$first" ]; then left=$(pane_id "$r" "$out"); continue; fi
    column="$column $(pane_id "$r" "$out")"
    if [ -z "$passed" ]; then over=$(pane_id "$r" "$out"); elif [ -z "$under" ]; then under=$(pane_id "$r" "$out"); fi
  done
  if [ "$role" = "$first" ] && [ -n "$column" ]; then
    # shellcheck disable=SC2086
    { set -- $column; PLACE=left; ANCHOR="$1"; shift; COLUMN="$*"; }
  elif [ -n "$over" ]; then PLACE=below; ANCHOR="$over"
  elif [ -n "$under" ]; then PLACE=above; ANCHOR="$under"
  elif [ -n "$left" ]; then PLACE=right; ANCHOR="$left"
  elif [ -n "$prev" ]; then PLACE=after; ANCHOR="$prev"
  elif [ -n "$next" ]; then PLACE=before; ANCHOR="$next"; fi
}
