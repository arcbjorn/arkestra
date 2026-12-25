#!/usr/bin/env bash
#
# Run the bats suite in parallel:  tests/run.sh [regex]
#
# The end-to-end tests spend nearly all their time WAITING (for a stall to be
# noticed, for a worker to finish), so one after another they take minutes while
# the machine idles. This runs every file at once, and splits the slow ones: a
# file that says "# shards: N" near its top runs as N parallel pieces. Every
# piece sets up its own server, so tests must not depend on their neighbors.
#
# regex   only files or tests whose name matches
# JOBS=N  how many pieces at a time (default: one per CPU, at least 4)
#
# No GNU parallel needed (`bats --jobs` wants it); xargs -P is everywhere.
# bash 3.2 safe.
set -eu

here="$(cd "$(dirname "$0")" && pwd)"

# --- one piece, called back by xargs: run it, print one line about it --------
if [ "${1:-}" = --piece ]; then
  piece="$2"; file=$(cat "$piece.file"); name=$(basename "$file" .bats); rc=0; t0=$(date +%s)
  if [ -f "$piece.filter" ]; then bats --timing --filter "$(cat "$piece.filter")" "$file" > "$piece.tap" 2>&1 || rc=$?
  else bats --timing "$file" > "$piece.tap" 2>&1 || rc=$?; fi
  if [ "$rc" = 0 ]; then mark="ok  "; else mark="FAIL"; fi
  printf '  %s %-12s %3s tests %4ss\n' "$mark" "$name" \
    "$(grep -cE '^(not )?ok ' "$piece.tap" || true)" "$(( $(date +%s) - t0 ))"
  exit 0      # failures are counted from the results, not from here
fi

command -v bats >/dev/null 2>&1 || {
  echo "bats not installed." >&2
  echo "  install: brew install bats-core | pacman -S bats" >&2
  exit 1
}

want="${1:-}"
jobs="${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"
[ "$jobs" -ge 4 ] || jobs=4
work=$(mktemp -d "${TMPDIR:-/tmp}/arktests.XXXXXX")
trap 'rm -rf "${work:?}"' EXIT
start=$(date +%s)

# macOS ships bash 3.2, and what that one cannot do is the most likely way to break arkestra
# there. CI has only Linux, so here everything runs with it, whatever else is installed.
if [ "$(uname -s)" = Darwin ]; then
  mkdir "$work/bash"; ln -s /bin/bash "$work/bash/bash"; export PATH="$work/bash:$PATH"
fi

# --- cut the suite into pieces -----------------------------------------------
test_names() { sed -n 's/^@test "\(.*\)" {$/\1/p' "$1"; }
as_regex() {   # test names on stdin -> one regex matching exactly those
  sed -e 's/[][(){}.*+?^$|\\]/\\&/g' | tr '\n' '|' | sed -e 's/^/^(/' -e 's/|$/)$/'
}

expected=0; n=0
for file in "$here"/*.bats; do
  names=$(test_names "$file"); all=1
  if [ -n "$want" ] && ! printf '%s\n' "$(basename "$file" .bats)" | grep -qE -- "$want"; then
    names=$(printf '%s\n' "$names" | grep -E -- "$want" || true); all=0
  fi
  [ -n "$names" ] || continue
  count=$(printf '%s\n' "$names" | grep -c .)
  expected=$((expected + count))
  shards=$(sed -n 's/^# shards: \([0-9][0-9]*\).*/\1/p' "$file" | head -1)
  shards="${shards:-1}"
  # the more pieces, the slower the file, and the slow ones should start first
  order=$(printf '%03d' $((999 - shards)))
  [ "$shards" -le "$count" ] || shards="$count"
  i=0
  while [ "$i" -lt "$shards" ]; do
    n=$((n+1)); piece="$work/$order-$(printf '%03d' "$n")"
    printf '%s' "$file" > "$piece.file"
    if [ "$shards" -gt 1 ] || [ "$all" = 0 ]; then
      printf '%s\n' "$names" | awk -v s="$shards" -v i="$i" 'NR % s == i' | as_regex > "$piece.filter"
    fi
    i=$((i+1))
  done
done
[ "$expected" -gt 0 ] || { echo "no test matches '$want'" >&2; exit 1; }

# --- run them ----------------------------------------------------------------
printf 'running %s tests in %s pieces, %s at a time\n' "$expected" "$n" "$jobs"
find "$work" -name '*.file' | sort | sed 's/\.file$//' | tr '\n' '\0' \
  | xargs -0 -n 1 -P "$jobs" bash "$here/run.sh" --piece

# --- report ------------------------------------------------------------------
cat "$work"/*.tap > "$work/all"
passed=$(grep -cE '^ok ' "$work/all" || true)
failed=$(grep -cE '^not ok ' "$work/all" || true)
skipped=$(grep -cE '^ok .*# skip' "$work/all" || true)

if [ "$failed" -gt 0 ] || [ $((passed + failed)) -ne "$expected" ]; then
  printf '\n'
  for tap in "$work"/*.tap; do
    # each failure with its output; a piece that broke before any test, entirely
    if grep -qE '^(not )?ok ' "$tap"; then awk '/^(ok|not ok|1\.\.) ?/{f=0} /^not ok/{f=1} f' "$tap"
    else cat "$tap"; fi
  done
fi
if [ "$skipped" -gt 0 ]; then
  printf '\nskipped:\n'
  sed -nE 's/^ok [0-9]+ .*# skip:? ?(.*)$/  \1/p' "$work/all" | sort | uniq -c | sed 's/^ *\([0-9]*\) */  \1x /'
fi
printf '\nslowest:\n'
sed -nE 's/^(not )?ok [0-9]+ (.*) in ([0-9]+)ms.*$/\3 \2/p' "$work/all" | sort -rn | head -3 \
  | awk '{ms=$1; sub(/^[0-9]+ /, ""); printf "  %5.1fs  %s\n", ms/1000, $0}'
printf '\n%s passed (%s skipped), %s failed, in %ss\n' "$passed" "$skipped" "$failed" "$(( $(date +%s) - start ))"

# A piece that crashed, or a filter that missed a test, must not look like success. Neither must
# a test that hangs while it is torn down: bats ends it without a word.
if [ $((passed + failed)) -ne "$expected" ]; then
  printf 'only %s of %s tests have a result. Without one:\n' "$((passed + failed))" "$expected"
  for tap in "$work"/*.tap; do
    piece="${tap%.tap}"; file=$(cat "$piece.file")
    test_names "$file" | { if [ -f "$piece.filter" ]; then grep -E -- "$(cat "$piece.filter")"; else cat; fi; } \
      | while IFS= read -r name; do
          sed -nE 's/^(not )?ok [0-9]+ //p' "$tap" | awk -v n="$name" 'index($0, n)==1 {f=1} END {exit !f}' \
            || printf '  %s: %s\n' "$(basename "$file" .bats)" "$name"
        done
  done
  exit 1
fi
[ "$failed" -eq 0 ]
