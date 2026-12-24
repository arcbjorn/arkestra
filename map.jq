# map.jq — draw the parts of a goal, and what arkestra measured about each (experimental)
#
# Input: lines "<file>\t<line number>\t<text>" of the files in .agent-out (see map_facts).
# $mode  frame   one picture
#        check   what is wrong with the plan, a line each; nothing if it is fine
# $cols $rows  the pane      $color 1|0      $now  seconds      $shape  auto|right|down|list, as far as it fits
# $names  the roles: "arch=Architect;coding=Engineer;..."
#
# Two rules. Where a box stands depends on the plan and the pane only, never on what
# happens, so nothing jumps. And no state is anybody's word: each comes from a result.

# ---- text ----------------------------------------------------------------------
def paint($c; $s): if $color == 1 and $c != "" and $s != "" then "\u001b[\($c)m\($s)\u001b[0m" else $s end;
def times($s; $n): if $n > 0 then $s * $n else "" end;
def clean: gsub("\u001b\\[[0-9;?]*[ -/]*[@-~]"; "") | gsub("[\u0000-\u001f\u007f-\u009f]"; " ") | gsub(" +"; " ") | sub("^ "; "") | sub(" $"; "");
def cut($w): if $w < 1 then "" elif length > $w then .[:$w - 1] + "…" else . end;
def cut_left($w): if $w < 1 then "" elif length > $w then "…" + .[length - $w + 1:] else . end;
def pad($w): . + times(" "; $w - length);
def took: if . < 60 then "\(.)s" elif . < 3600 then "\(. / 60 | floor)m \(. % 60)s" else "\(. / 3600 | floor)h \(. % 3600 / 60 | floor)m" end;
def age: if . < 60 then "<1m" elif . < 3600 then "\(. / 60 | floor)m" elif . < 86400 then "\(. / 3600 | floor)h" else "\(. / 86400 | floor)d" end;
def num: (. // "0") | tonumber? // 0;
def among($l): . as $x | any($l[]; . == $x);
def role_name: . as $r | [$names | split(";")[] | split("=") | select(.[0] == $r) | .[1]][0] // $r;
def wrap($w): reduce split(" ")[] as $s ([]; if length > 0 and (.[-1] + " " + $s | length) <= $w then .[-1] += " " + $s else . + [$s] end);

# ---- what the files say ----------------------------------------------------------
#   goal: Log in with a magic link
#   api: login API | src/api/* | tokens mailer        id: name | files | the parts it needs
def words: gsub(","; " ") | split(" ") | map(select(. != ""));
def plan:
  reduce (.[]? | clean | select(. != "" and (startswith("#") | not))) as $l ({goal: "", parts: [], bad: []};
    ($l | capture("^(?<id>[A-Za-z0-9_-]+) *: *(?<rest>.*)$") // null) as $p
    | if $p == null then .bad += ["this is no part: \($l | cut(60))"]
      elif $p.id | ascii_downcase == "goal" then .goal = $p.rest
      elif any(.parts[]; .id == $p.id) then .bad += ["two parts are called \"\($p.id)\""]
      else ($p.rest / "|" | map(clean)) as $c
        | .parts += [{id: $p.id, name: (if ($c[0] // "") == "" then $p.id else $c[0] end),
                      globs: ($c[1] // "" | words), needs: ($c[2] // "" | words | map(select(. != $p.id)))}] end)
  | (.parts | map(.id)) as $ids
  | .bad += [.parts[] | .name as $n | .needs[] | select(among($ids) | not) | "\($n) needs \"\(.)\", which is no part"];

def changed_files:      # "2 files +41 -3: a.js +40 -3, b.js +1, and 3 more"
  if . == null or (test("^changed: [0-9]+ files?") | not) then {files: [], more: 0} else
    sub("^[^:]*: [^:]*: "; "") | split(", ")
    | {files: map(select(test("^and [0-9]+ more$") | not) | capture("^(?<f>.*?)( \\+(?<a>[0-9]+))?( -(?<d>[0-9]+))?$") | {f, a: (.a | num), d: (.d | num)}),
       more: (map(select(test("^and [0-9]+ more$")) | split(" ")[1] | tonumber) | add // 0)} end;

def all_files($line):      # the whole list, a line each: "<added> <removed> <file>"
  {files: map(capture("^(?<a>[0-9]+) (?<d>[0-9]+) (?<f>.*)$") | {f: (.f | clean), a: (.a | num), d: (.d | num)})}
  | .more = ([($line // "" | capture("^changed: (?<n>[0-9]+)") | .n | num) - (.files | length), 0] | max);

def runs:
  . as $f
  | [keys[] | select(startswith("log/") and endswith("/who")) | split("/")[1] | tonumber] | sort
  | map(. as $n | $f["log/\($n)/who"] as $who | $who[0] as $role
      | ($f[".log-\($role)"][0] == "\($n)") as $latest
      | ($f["log/\($n)/done"] // (if $latest then $f["\($role).done"] else null end)) as $d
      | ($d[1] // "" | clean) as $sum
      | ([$d[2:][]? | select(startswith("check: "))][0] // null) as $check
      | ([$d[2:][]? | select(startswith("changed: "))][0] // null) as $changed
      | ($f["log/\($n)/changed"] // (if $latest then $f[".changed-\($role)"] else null end)) as $list
      | {n: $n, role: $role, since: ($who[4] | num),
         part: ([$f["log/\($n)/task"][]? | capture("^ *PART:? +(?<p>[A-Za-z0-9_-]+)") | .p][0] // null),
         ended: (($f["log/\($n)/ended"] // (if $latest then $f[".ended-\($role)"] else null end))[0] // $who[4] | num),
         live: (if $d then null
                # the watchdog starts a moment after the run
                elif ($latest and ($f["alive-\($role)"] != null or $now - ($who[4] | num) < 10)) | not then "stopped"
                elif $f["\($role).blocked"] then "asks" elif $f[".checking-\($role)"] then "checks" else "works" end),
         doing: ($f["\($role).blocked"][0] // $f[".checking-\($role)"][0] // $f["now-\($role)"][0] // "" | clean),
         ok: ($d != null and $d[0] == "0" and ($sum | startswith("NOT DONE") | not)),
         sum: ($sum | sub("^NOT DONE[: -]*"; "")),
         word: (if ($check // "" | startswith("check: FAILED")) then "failed" elif $sum | startswith("NOT DONE") then "not done"
                elif $d[0] == "124" and ($sum | startswith("BLOCKED")) then "blocked" elif $d[0] == "124" then "hung" else "failed" end),
         cmd: (if $check == null then null else $check | sub("^check: (ok|FAILED), "; "") | sub(": exit [0-9]+(: .*)?$"; "") end),
         passed: ($check != null and ($check | startswith("check: ok"))),
         # of a role that writes, nobody knows it if nothing is said
         touched: (if $changed == null then $role | among(["coding", "impl"]) else $changed | startswith("changed: no files") | not end),
         why: (if $check != null and ($check | startswith("check: FAILED")) then ($check | capture(": exit (?<x>[0-9]+)(: (?<w>.*))?$") | .w // "exit \(.x)" | clean) else null end)}
        + (if $list != null and $changed != null then $list | all_files($changed) else $changed | changed_files end));

def glob: rtrimstr("/") | gsub("(?<c>[.+^${}()|\\[\\]\\\\])"; "\\\(.c)") | gsub("\\*+"; ".*") | gsub("\\?"; ".") | "^\(.)(/.*)?$";

# Whose is a file? The part's that names it; else the part's whose task changed it, if that
# part names no files at all; else nobody's: it is outside the plan.
def owners($parts; $run; $file):
  [$parts[] | select(any(.globs[]; glob as $g | $file | test($g))) | .id] as $claim
  | if $claim | index($run.part) then [$run.part] elif $claim != [] then $claim
    else [$parts[] | select(.id == $run.part and .globs == []) | .id] end;

# ---- how each part is doing --------------------------------------------------------
# A part counts as checked only if its own check passed at or after the last change to its
# files, no matter in whose task either happened.
def judge($runs; $changes):
  . as $parts
  | map(. as $p | [$runs[] | select(.part == $p.id)] as $own | $own[-1] as $last
      | [$changes[] | select(.owners | index($p.id))] as $mine
      | ([$own[].cmd | values] | .[-1]) as $cmd
      | ([$mine[].n] | max // 0) as $moved | ([$runs[] | select(.passed and .cmd == $cmd) | .n] | max // 0) as $good
      | ([$own[] | select(.live == null and (.ok | not))] | length) as $bad
      | ($runs | map({key: "\(.n)", value: .}) | from_entries) as $by
      | (if $last == null then {state: "waits", look: "todo"}
         elif $last.live then {state: {works: "works", checks: "checks", asks: "asks you", stopped: "stopped"}[$last.live],
                               look: {works: "live", checks: "live", asks: "warn", stopped: "bad"}[$last.live]}
         elif $last.ok | not then {state: $last.word, look: "bad", at: $last.ended}
         elif $cmd != null and $good < $moved then {state: "recheck", look: "warn", at: $by["\($moved)"].ended}
         elif $cmd == null and $moved > $last.n then {state: "changed", look: "warn", at: $by["\($moved)"].ended}
         elif $cmd == null and ($mine != [] or any($own[]; .touched)) then {state: "unchecked", look: "warn", at: $last.ended}
         else {state: "done", look: "good", at: (if $good > $last.n then $by["\($good)"].ended else $last.ended end)} end) as $s
      | $p + $s + {last: $last, tries: ($bad + 1), cmd: $cmd, by: $by["\($moved)"], ready: ($last != null and $last.live == null and $last.ok),
          files: ($mine | group_by(.f) | map({f: .[0].f, a: (map(.a) | add), d: (map(.d) | add)}) | sort_by(-(.a + .d))),
          more: ([$own[].more] | add // 0)})
  | (map({key: .id, value: .}) | from_entries) as $all
  | map(. as $p | [.needs[] | $all[.] | select(. != null and (.ready | not)) | .name] as $open
      | if .state == "waits" and $open == [] then .state = "ready" else . end
      | .note = (if .state == "waits" then "needs " + ($open | join(", ")) elif .state == "ready" then "can start"
          elif .state == "works" then ($p.last.role | role_name) + (if $p.last.doing == "" then "" else ": " + $p.last.doing end)
          elif .state == "checks" then "check: " + $p.last.doing
          elif .state == "asks you" then $p.last.doing elif .state == "stopped" then "ended without a result"
          elif .look == "bad" then ($p.last.why // $p.last.sum)
          elif .state == "recheck" or .state == "changed" then
            "changed by " + (if $p.by.part == null then ($p.by.role | role_name) elif $p.by.part == $p.id then "a later task" else $all[$p.by.part].name // $p.by.part end)
          elif .state == "unchecked" then "no check was run"
          elif .cmd then .cmd + " ok" else $p.last.sum end)
      | if .tries > 1 and .last.live == null and .look != "bad" then .note += " (try \(.tries))" elif .tries > 2 and .look == "bad" then .note = "\(.tries - 1) times: " + .note else . end);

# ---- where everything goes -----------------------------------------------------------
# Layers of boxes; between two layers a channel, where every source has a track of its own.
# "main" runs along the arrows and "cross" across them, so the same code draws both shapes.
def graph:
  . as $parts | ($parts | map(.id)) as $ids
  | {left: map({id, needs: ([.id] as $me | (.needs | unique) - $me | map(select(among($ids))))}), topo: [], lost: []}
  | until(.left == [];
      (.topo | map(.id)) as $have
      | (.left | map(select(.needs - $have == []))) as $free
      | if $free != [] then .topo += $free | .left -= $free
        else .left[0] as $x | .lost += [$x.id] | .left[0].needs = ($x.needs - ($x.needs - $have)) end)      # a circle: cut it here
  | .topo as $topo
  | (reduce $topo[] as $p ({}; . as $a | .[$p.id] = ($p.needs + [$p.needs[] | $a[.][]] | unique))) as $above
  | ($topo | map(. as $p | .needs |= map(. as $u | select(any($p.needs[]; . != $u and ($above[.] | index($u) != null)) | not)))) as $topo      # what follows from the rest needs no arrow
  | (reduce $topo[] as $p ({}; . as $l | .[$p.id] = ([$p.needs[] | $l[.] + 1] | max // 0))) as $early
  | (reduce ($topo | reverse[]) as $p ($early; . as $l
      | [$topo[] | select(.needs | index($p.id)) | $l[.id]] as $kids
      | if ($kids | length) > ($p.needs | length) or ($p.needs == [] and $kids != []) then .[$p.id] = ($kids | min) - 1 else . end)) as $layer
  | {lost, layer: $layer, depth: (([$layer[]] | max // -1) + 1),
     kids: (reduce $topo[] as $p ({}; reduce $p.needs[] as $u (.; .[$u] += [$p.id])))}
  | . as $g | ([$ids[] | {key: ., value: (. as $i | $ids | index($i))}] | from_entries) as $rank
  # a long arrow passes the layers in between through a slot of its own ("a@2")
  | .links = [$ids[] as $u | select($g.kids[$u]) | ($g.kids[$u] | map($layer[.]) | max) as $end
      | range($layer[$u]; $end) as $k
      | {k: $k, net: $u, from: (if $k == $layer[$u] then $u else "\($u)@\($k)" end),
         to: ([$g.kids[$u][] | select($layer[.] == $k + 1)] + (if $k + 1 < $end then ["\($u)@\($k + 1)"] else [] end))}]
  | .links as $links
  | ([range(.depth) as $k | [$ids[] | select($layer[.] == $k)] + [$links[] | .to[] | select(endswith("@\($k)"))] | sort_by($rank[split("@")[0]])]) as $start
  | def sweep($up): reduce (if $up then range($g.depth - 2; -1; -1) else range(1; $g.depth) end) as $k (.;
        (.[if $up then $k + 1 else $k - 1 end]) as $near
        | .[$k] |= (to_entries | sort_by([(.value as $i | [$links[] | if $up then select(.from == $i) | .to[] else select(.to | index($i)) | .from end | . as $o | $near | index($o)]
                                            | if . == [] then null else add / length end) // .key, .key]) | map(.value)));
    def crossings: . as $o | [$links | group_by(.k)[] | [.[] | .from as $a | .k as $k | .to[] | . as $b | [($o[$k] | index($a)), ($o[$k + 1] | index($b))]]
        | . as $e | range(length) as $i | range($i + 1; length) as $j | select(($e[$i][0] - $e[$j][0]) * ($e[$i][1] - $e[$j][1]) < 0)] | length;
    .order = ([$start, ($start | sweep(false)), ($start | sweep(false) | sweep(true)), ($start | sweep(false) | sweep(true) | sweep(false))] | min_by(crossings));

def orders: if length < 2 then [.] else . as $a | [range(length) as $i | ($a[:$i] + $a[$i + 1:]) | orders[] | [$a[$i]] + .] end;

# lay($size; $port; $gap; $limit) — cross positions, kept within $limit
def lay($size; $port; $gap; $limit):
  . as $g
  | def big: if contains("@") then 1 else $size end; def off: if contains("@") then 0 else $port end;
    def settle($items; $want):       # close to where they want to be, in order, without touching
      ($items | length) as $n
      | def forward: reduce range($n) as $i ([]; . as $p | . + [[$want.p[$i], (if $i > 0 then $p[$i - 1] + ($items[$i - 1] | big) + $gap else 0 end)] | max]);
        def back($p): reduce range($n - 1; -1; -1) as $i ($p; .[$i] = ([.[$i], (if $i < $n - 1 then .[$i + 1] - $gap else $limit end) - ($items[$i] | big)] | min));
        def push($p): reduce range($n) as $i ($p; .[$i] = ([.[$i], (if $i > 0 then .[$i - 1] + ($items[$i - 1] | big) + $gap else 0 end)] | max));
        back(forward) as $a | push(back($want.p)) as $b
      | [range($n) | {key: $items[.], value: (($a[.] + $b[.]) / 2 | floor)}] | from_entries;
    def pass($up): reduce (if $up then range($g.depth - 2; -1; -1) else range(1; $g.depth) end) as $k (.;
        . as $at | $g.order[$k] as $items
        | . + settle($items; {p: [$items[] | . as $i
            | [$g.links[] | if $up then select(.from == $i) | .to[] else select(.to | index($i)) | .from end | $at[.] + off] 
            | if . == [] then $at[$i] else (add / length | floor) - ($i | off) end]}));
    (reduce $g.order[] as $items ({}; . + (reduce $items[] as $i ({at: {}, c: 0}; .at[$i] = .c | .c += ($i | big) + $gap) | .at)))
  | pass(false) | pass(true) | pass(false)
  | ([.[]] | min // 0) as $m | map_values(. - $m) as $at
  | {at: $at, wide: ([$at | to_entries[] | .value + (.key | big)] | max // 0), port: ($at | with_entries(.key as $k | .value += ($k | off)))};

# tracks — for each channel its arrows, those with the same targets on one line, and the order
# of the lines that is easiest to read. Lines that only share some targets arrive next to each
# other: joined, they would look as if each went wherever the other does.
def tracks($port; $down):
  [range([.depth - 1, 0] | max) as $k
    | [.links[] | select(.k == $k) | {net, s: $port[.from], to: [.to[] | {c: $port[.], box: (contains("@") | not)}]}]
    | group_by(.to) | map({nets: map(.net), from: map({net, c: .s}), s: map(.s), to: .[0].to}) | sort_by(.s | add / length)
    | . as $all | [range(length) as $i | $all[$i] | .to |= map(. as $o | [range($all | length) | select($all[.].to | index([$o]) != null)] as $who
          | if ($who | length) < 2 then . elif $down then .c += (($who | index($i)) * 6 - 3 * (($who | length) - 1)) else .c += ([($who | index($i)), 1] | min) end)]
    | map(.t = [.to[].c] | .lo = (.s + .t | min) | .hi = (.s + .t | max)) as $lines
    | ($lines | map(select(.lo != .hi))) as $bent
    | def cost: . as $o | [range(length) as $i | range($i + 1; length) as $j | $o[$i] as $a | $o[$j] as $b
          | (if any($b.s[]; . as $c | ($a.t | index($c) != null) and ($b.t | index($c) == null)) then 1000 else 0 end)       # one would run into the other
            + (if ($b.t - $a.t | length) > 0 and ($b.t - $a.t | length) < ($b.t | length) then 50 else 0 end)                # one would seem to go where the other goes
            + ([$a.t[] | select($b.lo < . and . < $b.hi)] | length) + ([$b.s[] | select($a.lo < . and . < $a.hi)] | length)] | add // 0;
      (if ($bent | length) <= 5 then $bent | orders | min_by(cost) else $bent | sort_by(.lo) end) as $best
    | ($lines | map(select(.lo == .hi))) as $straight
    | {bent: $best, $straight, cost: (($best | cost)
        + (if any($straight[]; .lo as $c | any($best[]; (.t | length) > 1 and (.t | index($c) != null))) then 50 else 0 end))}];

def glyph($dash): {lr: (if $dash then "╌" else "─" end), ru: "└", lu: "┘", dr: "┌", dl: "┐",
  dru: "├", dlu: "┤", dlr: "┬", lru: "┴", dlru: "┼", u: "│", d: "│", l: "─", r: "─", du: (if $dash then "╎" else "│" end)}[.] // "·";

# wires — the arrows as single characters {x, y, s}. A cell belongs to a line ("net"), and
# "of" are the parts whose arrow it is. Directions: < > along the arrows, - + across.
def wires($down; $thick; $tracks; $begin; $done):
  . as $g
  | def cell($net; $of; $m; $c; $dirs): (if $down then {x: $c, y: $m, k: {"<": "u", ">": "d", "-": "l", "+": "r"}} else {x: $m, y: $c, k: {"<": "l", ">": "r", "-": "u", "+": "d"}} end)
      | .d = [.k[$dirs | split("")[]]] | del(.k) | .net = $net | .of = $of;
    def head($net; $of; $m; $t): if $t.box then cell($net; $of; $m; $t.c; "") + {arrow: true} else cell($net; $of; $m; $t.c; "<>") end;
    [ (range($tracks | length) as $k | $tracks[$k] as $ch | $begin[$k] as $b | ($b.end - 1) as $e
        | ($ch.straight[] | . as $n | (range($b.at; $e) | cell($n.nets[0]; $n.nets; .; $n.lo; "<>")), head($n.nets[0]; $n.nets; $e; $n.to[0])),
          (range($ch.bent | length) as $i | $ch.bent[$i] as $n | $n.nets[0] as $id | ($b.at + (if $down then $i else 2 + 2 * $i end)) as $t
            | ($n.from[] | . as $f | (range($b.at; $t) | cell($id; [$f.net]; .; $f.c; "<>")), cell($id; [$f.net]; $t; $f.c; "<")),
              (range($n.lo; $n.hi + 1) | cell($id; $n.nets; $t; .; (if . > $n.lo then "-" else "" end) + (if . < $n.hi then "+" else "" end))),
              ($n.to[] | . as $o | cell($id; $n.nets; $t; .c; ">"), (range($t + 1; $e) | cell($id; $n.nets; .; $o.c; "<>")), head($id; $n.nets; $e; $o)))),
      ($g.links[] | . as $l | select(.from | contains("@")) | range($begin[$l.k].at - $thick; $begin[$l.k].at) | cell($l.net; [$l.net]; .; $g.port[$l.from]; "<>")) ]
  | group_by([.y, .x])
  | map(. as $all | (if $down then "d" else "r" end) as $on
      | ($all | group_by(.net) | map({of: (map(.of[]) | unique), d: (map(.d[]) | unique), arrow: any(.[]; .arrow)})) as $nets
      | (if any($nets[]; .arrow) then {s: (if $down then "▼" else "▶" end), n: $nets}
         elif ($nets | length) == 1 or all($nets[]; .d | index($on) != null) then {d: ($nets | map(.d[]) | unique | join("")), n: $nets}
         else ($nets | map(select(.d | index($on) == null))[0]) as $over | {d: ($over.d | join("")), n: [$over]} end) as $r      # one passes over the other
      | all($r.n[].of[]; $done[.]) as $ok
      | {x: $all[0].x, y: $all[0].y, w: 1, s: paint(if $ok then "38;5;2" else "38;5;8" end; $r.s // ($r.d | glyph($ok | not)))});

def shape($down; $width; $height):
  . as $g | ($g.order | map(map(select(contains("@") | not)) | length)) as $n
  | (if $down then 2 else 1 end) as $gap
  | (if $down then
       [38, ($g.order | map((map(select(contains("@"))) | length) as $d | (length - $d) as $r | if $r == 0 then 99 else (($width - (length - 1) * $gap - $d) / $r | floor) end) | min)] | min
     else null end) as $w0
  | ($g + ($g | lay((if $down then $w0 else 4 end); (if $down then $w0 / 2 | floor else 1 end); $gap; (if $down then $width else 9999 end)))) as $g
  | ($g | tracks($g.port; $down)) as $tr
  | ($tr | map((.bent | length) as $b | if $down then [2, $b + 1] | max else 3 + 2 * $b end)) as $space
  | (if $down then $w0 else [38, (($width - ($space | add // 0)) / ([$g.depth, 1] | max) | floor)] | min end) as $w
  | (if $down then 4 else $w end) as $thick
  | (reduce $space[] as $s ({m: 0, b: []}; .b += [{at: (.m + $thick), end: (.m + $thick + $s)}] | .m += $thick + $s)) as $ends
  | (if $down then $ends.m + 4 else $g.wide end) as $high
  | {down: $down, w: $w, high: $high, fits: ($w >= (if $down then 20 else 24 end) and $high <= $height), cost: ([$tr[].cost] | max // 0),
     wires: ($g | wires($down; $thick; $tr; $ends.b; .done)),
     at: ([$g.order | to_entries[] | .key as $k | (if $k == 0 then 0 else $ends.b[$k - 1].end end) as $m | .value[] | select(contains("@") | not)
           | {key: ., value: (if $down then {x: $g.at[.], y: $m} else {x: $m, y: $g.at[.]} end)}] | from_entries),
     kids: $g.kids, port: (if $down then $w / 2 | floor else 1 end)};

# ---- drawing ----------------------------------------------------------------------------
def shade: {todo: "38;5;8", live: "38;5;6", good: "38;5;2", warn: "38;5;3", bad: "38;5;1"}[.];
def lines: {todo: ["┌", "╌", "┐", "╎", "└", "┘", "├", "┬"], live: ["┏", "━", "┓", "┃", "┗", "┛", "┠", "┯"]}[.] // ["┌", "─", "┐", "│", "└", "┘", "├", "┬"];
def since: if .last.live == "works" or .last.live == "checks" then " " + ([$now - .last.since, 0] | max | took) elif .at then " " + ([$now - .at, 0] | max | age) else "" end;
def first_line($w):
  if .files == [] then ((if .globs != [] then .globs | join(" ") else "no files" end) | cut($w)) as $t | {s: paint("38;5;8"; $t), n: ($t | length)}
  else .files[0] as $f | ((.files | length) - 1 + .more) as $more
    | ((if $f.a > 0 then " +\($f.a)" else "" end) + (if $f.d > 0 then " -\($f.d)" else "" end)) as $count
    | (if $more > 0 then " & \($more) more" else "" end) as $rest
    | ($f.f | cut_left($w - ($count + $rest | length))) as $name
    | {s: ($name + paint("38;5;3"; $count) + paint("38;5;8"; $rest)), n: ($name + $count + $rest | length)} end;
def box($w; $down; $port; $kids):       # four lines, always
  (.look | lines) as $b | (.look | shade) as $c | ($w - 4) as $in
  | since as $t | (if (.name + .state + $t | length) + 9 <= $w then .state + $t else .state end) as $word
  | (.name | cut($w - 9 - ($word | length))) as $name
  | first_line($in) as $l1 | (.note | cut($in)) as $l2
  | [ paint($c; $b[0] + $b[1] + " ") + paint(if .look == "todo" then "" else "1" end; $name) + paint($c; " " + times($b[1]; $w - 8 - ($name + $word | length)) + " ") + paint((if .look == "todo" then "" else "1;" end) + $c; $word) + paint($c; " " + $b[1] + $b[2]),
      paint($c; $b[3]) + " " + $l1.s + times(" "; $in - $l1.n) + " " + paint($c; if $kids and ($down | not) then $b[6] else $b[3] end),
      paint($c; $b[3]) + " " + paint(if .look == "bad" or .look == "warn" then $c elif .look == "live" then "" else "38;5;8" end; $l2) + times(" "; $in - ($l2 | length)) + " " + paint($c; $b[3]),
      paint($c; $b[4] + (if $kids and $down then times($b[1]; $port - 1) + $b[7] + times($b[1]; $w - 2 - $port) else times($b[1]; $w - 2) end) + $b[5]) ];

def picture($s):
  [ $s.wires[], (.[] | . as $p | $s.at[$p.id] as $a | box($s.w; $s.down; $s.port; $s.kids[$p.id] != null) | to_entries[] | {x: $a.x, y: ($a.y + .key), w: $s.w, s: .value}) ]
  | (group_by(.y) | map({key: "\(.[0].y)", value: (sort_by(.x) | reduce .[] as $c ({s: "", x: 0}; .s += times(" "; $c.x - .x) + $c.s | .x = $c.x + $c.w) | .s)}) | from_entries) as $rows
  | [range($s.high) | " " + ($rows["\(.)"] // "")];

def as_list($w):       # for a pane too small for boxes
  (map(.name | length) | [max // 0, ($w / 3 | floor)] | min) as $n
  | map((.look | shade) as $c | (.state + since) as $word
      | " " + paint($c; {todo: "·", live: "▶", good: "✓", warn: "!", bad: "✗"}[.look]) + " " + (.name | cut($n) | pad($n)) + "  " + paint($c; $word | pad(15))
        + paint("38;5;8"; .note | cut($w - $n - 22)));

# ---- the frame -----------------------------------------------------------------------------
def frame:
  (.PLAN | plan) as $plan | runs as $runs
  | [$runs[] | . as $r | .files[] | . + {n: $r.n, role: $r.role, part: $r.part, owners: owners($plan.parts; $r; .f)}] as $changes
  | ($plan.parts | judge($runs; $changes)) as $parts
  | ($cols - 2) as $width
  | ($parts | map({key: .id, value: .name}) | from_entries) as $part
  | ($parts | graph) as $g | $g.lost as $lost
  # what is worth a look, with the reason in full, as a box has no room for it
  | ([ ($parts[] | select(.look == "bad" and .state != "stopped") | ["38;5;1", .state, .name + ": " + .note]),
       ($parts[] | select(.state == "asks you") | ["38;5;3", "asks you", .name + ": " + .note + " (answer in the \(.last.role | role_name)'s pane)"]),
       ($parts[] | select(.state == "recheck") | ["38;5;3", "recheck", .name + ": " + .note + ", and \(.cmd) has not passed since"]),
       ($changes | map(select(.owners == []) | .who = (if .part then $part[.part] // .part else .role | role_name end)) | group_by(.who)[]
          | (group_by(.f) | map({f: .[0].f, a: (map(.a) | add), d: (map(.d) | add)})) as $l
          | ["38;5;3", "outside", ($l[:4] | map(.f + (if .a > 0 then " +\(.a)" else "" end) + (if .d > 0 then " -\(.d)" else "" end)) | join(", "))
             + (if ($l | length) > 4 then " and \(($l | length) - 4) more" else "" end) + ": in no part, changed by " + .[0].who]),
       ($runs | map(select(.part == null and .role != "git")) | if . == [] then empty else ["38;5;8", "no part", "\(length) task\(if length == 1 then "" else "s" end) without a PART line"] end),
       ($plan.bad[] | ["38;5;8", "plan", .]),
       ($lost[] | ["38;5;8", "plan", "it goes in a circle at \($part[.]); one arrow is left out"]),
       ($runs | map(select(.part != null and ($part[.part] == null)) | .part) | unique[] | ["38;5;8", "no part", "a task names \"\(.)\", which the plan does not have"]) ]
     | map(. as $l | ($l[2] | wrap($width - 11)) | to_entries | map(" " + paint($l[0]; if .key == 0 then $l[1] | pad(10) else " " * 10 end) + " " + (.value | cut($width - 11)))) | add // []) as $notes
  | ($notes | if length > 8 then .[:7] + [" … \(length - 7) more lines"] else . end) as $notes
  | ($parts | map(select(.look == "good")) | length) as $good
  | ([$runs[] | .since] | min) as $t0 | ([$runs[] | if .live then $now else .ended end] | max) as $t1
  | ("\($good) of \($parts | length) parts done" + (if $t0 then " · " + ([$t1 - $t0, 0] | max | took) else "" end)) as $right
  | ($plan.goal | cut($width - ($right | length) - 2)) as $goal
  | " " + paint("1"; $goal) + times(" "; $width - ($goal + $right | length)) + paint(if $good == ($parts | length) then "38;5;2" else "38;5;8" end; $right), "",
    (if $parts == [] then " The plan has no parts yet." else
      ($rows - 2 - ($notes | length) - (if $notes == [] then 0 else 1 end)) as $height
      | ($parts | map({key: .id, value: .ready}) | from_entries) as $done
      | ($g + {done: $done}) as $g
      # from a cost of 50 on an arrow could be misread; then rather no arrows at all
      | (if $shape == "list" then null else
           [$g | shape(false; $width; $height), shape(true; $width; $height)] | map(select(.fits and .cost < 50))
           | if $shape == "auto" then map(select(.w >= 30))[0] // max_by(.w)      # to the right if there is room, else down
             else map(select(.down == ($shape == "down")))[0] // .[0] end end) as $s
      | if $s == null then $parts | as_list($width)[] else $parts | picture($s)[] end end),
    (if $notes == [] then empty else "", $notes[] end);

# what a worker or a file name says must not be able to steer the terminal
reduce (inputs / "\t") as $l ({}; .[$l[0]] += [$l[2:] | join(" ") | if test("[\u0000-\u001f\u007f-\u009f]") then clean else . end])
| if $mode == "frame" then frame
  else (.PLAN | plan) as $plan
    | (if $plan.goal == "" then "there is no line \"goal: <the goal>\"" else empty end),
      (if $plan.parts == [] then "there are no parts" else empty end), $plan.bad[],
      ($plan.parts | graph.lost[] | "\(.) and what it needs form a circle") end
