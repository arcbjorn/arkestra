# arrows.jq — follow the arrows in pictures of map.jq from box to box, the way an eye does,
# and tell where they say something else than the plan.
#
#   jq -nRr -f arrows.jq        input: "plan b:a c:a,b", the picture, "plan …", the next one, …
#
# Prints "ok", "list" (no boxes were drawn) or "WRONG …" for each picture.
def ways: {"─": "lr", "╌": "lr", "━": "lr", "│": "ud", "╎": "ud", "└": "ur", "┘": "ul", "┌": "dr", "┐": "dl",
           "├": "udr", "┤": "udl", "┬": "lrd", "┴": "lru", "┼": "lrud"}[.] // "" | split("");
def back: {l: "r", r: "l", u: "d", d: "u"}[.];
def step($d): [.[0] + ({l: -1, r: 1}[$d] // 0), .[1] + ({u: -1, d: 1}[$d] // 0)];
def holds($x): any(.[]; . == $x);

# {name, x, y, end} of each box: its top left corner is followed by a dash and a space
def boxes: . as $g
  | [range(length) as $y | $g[$y] as $row | range($row | length) as $x
     | select(($row[$x] == "┌" or $row[$x] == "┏") and ($row[$x + 1] // "" | . == "─" or . == "╌" or . == "━") and $row[$x + 2] == " ")
     | {$x, $y, name: ($row[$x + 3:] | join("") | split(" ")[0]),
        end: ([range($x; $row | length) | select($row[.] == "┐" or $row[.] == "┓")][0])}];

def followed: . as $g | boxes as $boxes | any($g[][]; . == "▼") as $down
  | def at($p): if $p[0] < 0 or $p[1] < 0 then " " else $g[$p[1]][$p[0]] // " " end;
    [$boxes[] | . as $b
     | {seen: {}, hits: [], todo:
         (if $down then [range($b.x; $b.end + 1) | [., $b.y + 3] | select(at(.) | . == "┬" or . == "┯") | {p: ., d: "d"}]
          else [range($b.y; $b.y + 4) | [$b.end, .] | select(at(.) | . == "├" or . == "┠") | {p: ., d: "r"}] end)}
     | until(.todo == [];
         .todo[0] as $t | .todo |= .[1:] | "\($t.p) \($t.d)" as $key
         | if .seen[$key] then . else .seen[$key] = true
           | ($t.p | step($t.d)) as $p | at($p) as $c
           | if $c == "▶" or $c == "▼" then ($p | step(if $c == "▶" then "r" else "d" end)) as $q
               | .hits += [[$boxes[] | select(($q[0] == .x and $q[1] >= .y and $q[1] < .y + 4) or ($q[1] == .y and $q[0] >= .x and $q[0] <= .end)) | .name][0] // "nothing"]
             elif $c | ways == [] then .hits += ["nowhere"]
             elif $c | ways | holds($t.d | back) | not then .todo += [{$p, d: $t.d}]      # another line, crossed
             # nobody follows an arrow backwards
             else .todo += [$c | ways[] | select(. != ($t.d | back) and . != (if $down then "u" else "l" end)) | {$p, d: .}] end end)
     | .hits | unique[] | "\($b.name)>\(.)"] | sort;

# the arrows that there should be: all needs but those that follow from the others
def expected: (map({key: .id, value: .needs}) | from_entries) as $needs
  | def above: . as $i | $needs[$i][] | ., above;
    [.[] | . as $p | .needs[] | . as $u | select(any($p.needs[]; . != $u and ([above] | holds($u))) | not) | "\($u)>\($p.id)"] | sort;

reduce inputs as $l ([]; if $l | startswith("plan ") then . + [{plan: ($l[5:] / " " | map(select(. != "") / ":" | {id: .[0], needs: (.[1] / "," | map(select(. != "")))})), rows: []}]
                         else .[-1].rows += [$l / ""] end)
| .[] | (.plan | expected) as $want | (.plan | map(.id) | sort) as $ids
  | (.rows | boxes | map(.name) | sort) as $drawn
  | if $drawn == [] then "list" elif $drawn != $ids then "WRONG: boxes \($drawn - $ids + ($ids - $drawn))"
    else (.rows | followed) as $is | if $is == $want then "ok" else "WRONG: too many \($is - $want), missing \($want - $is)" end end
