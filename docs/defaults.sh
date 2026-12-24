#!/usr/bin/env bash
# Writes the table of the defaults in the README from defaults.conf (make readme). With --check it
# changes nothing and fails if the table is out of date.
set -eu
cd "$(dirname "$0")/.."
unset ARKESTRA_DEFAULTS
# shellcheck source=/dev/null
source ./arkestra.sh
# shellcheck disable=SC2034  # settings reads it
CONF=/nonexistent      # nobody's own settings

one() { printf '`%s` %s%s' "$1" "$3" "$([ -z "${2#-}" ] || printf ', %s' "$2")"; }      # <cli> <effort> <model>
table() {
  local r h e m rest e1
  printf '**As of %s:**\n\n| role | does it | if that cannot work |\n|------|---------|---------------------|\n' \
    "$(sed -n 's/^# As of //p' defaults.conf)"
  for r in $PRIORITY; do
    # an effort that the model's name has already is not said twice
    m=$(conf_get "$r"); e1=""; case "$m" in *\(*\)) : ;; *) e1=$(effort_for "$r") ;; esac
    rest=$(fallbacks_for "$r" | while read -r h e m; do printf '%s; ' "$(one "$h" "$e" "$m")"; done)
    printf '| %s | %s | %s |\n' "$(role_name "$r")" "$(one "$(conf_harness "$r")" "$e1" "$(conf_get "$r")")" "${rest%; }"
  done
  echo
}
new=$(sed '/^<!-- defaults/q' README.md; table; sed -n '/^<!-- [/]defaults/,$p' README.md)
if [ "${1:-}" = --check ]; then
  [ "$new" = "$(cat README.md)" ] || { echo "the table of the defaults in the README is out of date: make readme" >&2; exit 1; }
else printf '%s\n' "$new" > README.md; fi
