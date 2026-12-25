# shellcheck shell=bash
# =====================================================================
# SETTINGS: who does what, with which model, and how hard it thinks
# =====================================================================
# Persistent per-role model defaults (set once via `arkestra set <role>`).
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/arkestra"
CONF="$CONF_DIR/agents.conf"
DEFAULTS="${ARKESTRA_DEFAULTS:-$(self_dir)/defaults.conf}"      # (another file is for the tests)

# settings — the lines that count: the user's, and from defaults.conf those for what the user has
# not set. A role whose CLI the user has set takes nothing from there: a fallback sends the task to
# another company, and nobody should get one behind a choice of their own.
settings() {
  local own="$CONF" def="$DEFAULTS"
  [ -f "$own" ] || own=/dev/null
  [ -f "$def" ] || def=/dev/null
  awk '/^[[:space:]]*(#|$)/ { next }
    { part = ($1 == "effort" || $1 == "fallback"); r = part ? $2 : $1; k = part ? $1 : "cli" }
    own { has[r, k] = 1; print; next }
    !((r, "cli") in has) && !((r, k) in has)' own=1 "$own" own=0 "$def"
}
# conf line format: <role> <harness> <model>
# The MODEL IS THE REST OF THE LINE, not field 3: a model id can contain spaces
# (agy's own default resolves to the literal "agy default"), and taking $3 alone
# silently truncated it — the saved value then reached the CLI as `--model agy`.
# PANES.md's reader has always taken the rest of the line; these now agree.
# the role's model; empty if its line has none
conf_get() {
  settings | awk -v r="$1" '$1==r && !n++ && NF>2 { sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+/, ""); print }'
}
# its harness (field 2)
conf_harness() { settings | awk -v r="$1" '$1==r && !n++ {print $2}'; }
# own_role <role> — has the user set its CLI?
own_role() { [ -f "$CONF" ] && awk -v r="$1" '$1==r{f=1} END{exit !f}' "$CONF"; }
# effort_for <role> — how hard it thinks unless the task says otherwise: the line
# "effort <role> <level>". Empty: as the CLI is set up. Commits need no
# thinking, so git starts low.
effort_for() {
  local e; e=$(settings | awk -v r="$1" '$1=="effort" && $2==r && !n++ {print $3}')
  [ -n "$e" ] || [ "$1" != git ] || e=low
  if is_effort "$e"; then echo "$e"; fi
}
EFFORTS="low, medium, high or xhigh"
is_effort() { case "$1" in low|medium|high|xhigh) return 0 ;; *) return 1 ;; esac; }

# A role can have others that do its tasks when the CLI it uses cannot, because a login, a limit
# or the service itself fails: "fallback <role> <cli> <effort> <model>", in this order. "-" is
# no effort of its own, but the role's.
# fallbacks_for <role> — lines "<cli> <effort|-> <model>"
fallbacks_for() {
  settings | awk -v r="$1" '$1=="fallback" && $2==r && NF>4 {
    sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+/, ""); print }'
}
# chain_for <role> <cli> <model> <out> [<effort>] — who may do this task: the pane's own CLI, and
# what stands after it in the role's fallbacks. The same lines, each with the effort it gets:
# the task's, its own, or the role's. Whose service has failed within 15 minutes comes last.
chain_for() {
  {
    sed 's/^/!/' "$4/.down" 2>/dev/null || true
    fallbacks_for "$1" | awk -v c="$2" -v m="$3" -v all="${5:-}" -v role="$(effort_for "$1")" '
      function line(cli, e, model) { return cli " " (all ? all : e != "-" ? e : role ? role : "-") " " model }
      { cli = $1; e = $2; sub(/^[^ \t]+[ \t]+[^ \t]+[ \t]+/, "") }
      cli == c && $0 == m { own = e; n = 0; next }
      { rest[++n] = line(cli, e, $0) }
      END { print line(c, own ? own : "-", m); for (i = 1; i <= n; i++) print rest[i] }'
  } | awk -v now="$(date +%s)" '
      /^!/ { split(substr($0, 2), f, "\t"); if (now - f[1] < 900) down[f[2] " " f[3]]; next }
      { l = $0; k = $1; sub(/^[^ ]+ +[^ ]+ +/, ""); if ((k " " $0) in down) late[++n] = l; else print l }
      END { for (i = 1; i <= n; i++) print late[i] }'
}
# write/replace a role's harness+model in agents.conf
conf_set() {
  mkdir -p "$CONF_DIR"
  if [ ! -f "$CONF" ]; then
    cat > "$CONF" <<'EOF'
# Your own settings per role. A role that has no line here is as in arkestra's
# defaults.conf. One that has is all yours: no effort or fallback comes from there.
# Resolution: 1) --<role> flag (session) 2) this file 3) defaults.conf.
# Format: <role> <harness> <model>   (set via `arkestra set <role>`).
#         effort <role> <level>
#         fallback <role> <harness> <effort or -> <model>   (as many as you like)
# Roles: arch coding impl logs git
EOF
  fi
  conf_swap '$1 == r' "$1" "" "" "$1 $2 $3"
}
# conf_swap <which> <role> <cli> <model> <line> — put this line in the place of those, or at the
# end if there are none; without a line they only go
conf_swap() {
  mkdir -p "$CONF_DIR"; touch "$CONF"
  awk -v r="$2" -v c="$3" -v m="$4" -v new="$5" "
    { l = \$0; sub(/^[^ \t]+[ \t]+[^ \t]+[ \t]+[^ \t]+[ \t]+[^ \t]+[ \t]+/, \"\", l) }
    $1 { if (new != \"\") print new; new = \"\"; next } { print } END { if (new != \"\") print new }" "$CONF" > "$CONF.tmp"
  # a link, as into a folder of dotfiles, stays one
  if [ -L "$CONF" ]; then cat "$CONF.tmp" > "$CONF"; rm -f "$CONF.tmp"; else mv "$CONF.tmp" "$CONF"; fi
}
# conf_drop <role> — nothing of our own for it any more
conf_drop() { conf_swap '$1 == r || (($1 == "effort" || $1 == "fallback") && $2 == r)' "$1" "" "" ""; }
# conf_own <role> — the user changes a part of what comes from the defaults: write down all of it
conf_own() {
  ! own_role "$1" || return 0
  local now; now=$(settings | awk -v r="$1" '$1 == r || (($1 == "effort" || $1 == "fallback") && $2 == r)')
  conf_drop "$1"; [ -z "$now" ] || printf '%s\n' "$now" >> "$CONF"
}
conf_effort() { conf_swap '$1 == "effort" && $2 == r' "$1" "" "" "$([ "$2" = default ] || echo "effort $1 $2")"; }
# conf_fallback <role> [<cli> <effort> <model>] — one more, at the end; without it, none any more
conf_fallback() {
  if [ -z "${2:-}" ]; then conf_swap '$1 == "fallback" && $2 == r' "$1" "" "" ""; return; fi
  local e="${3:--}"; [ "$e" != default ] || e=-
  conf_swap '$1 == "fallback" && $2 == r && $3 == c && l == m' "$1" "$2" "$4" "fallback $1 $2 $e $4"
}

# ---- role -> its CLI in defaults.conf ----
default_harness() {
  local h; h=$(awk -v r="$1" '$1==r && !n++ {print $2}' "$DEFAULTS" 2>/dev/null || true)
  echo "${h:-claude}"      # a copy of the script alone has no such file
}

# ---- resolve a role's harness: agents.conf > defaults.conf (OVH_<role> is for the tests) ----
harness_for() {
  local role="$1" h
  eval "h=\${OVH_$role:-}"; [ -n "$h" ] && { echo "$h"; return; }
  h=$(conf_harness "$role"); [ -n "$h" ] && { echo "$h"; return; }
  default_harness "$role"
}

pick_harness_for_role() {
  local role="$1" current="${2:-}" def hopts="" h label
  def=$(default_harness "$role")
  for h in $ALL_HARNESSES; do
    command -v "$h" >/dev/null 2>&1 || continue
    label="$h"
    if [ -n "$current" ] && [ "$h" = "$current" ]; then
      label="$label  (current)"
    elif [ "$h" = "$def" ]; then
      label="$label  (default)"
    fi
    hopts="$hopts$label
"
  done
  [ -n "$hopts" ] || die "no supported agent CLI found on PATH ($ALL_HARNESSES)"

  h=$(ui_choose "harness (CLI) for the $(role_name "$role"):" "$hopts")
  h=$(choice_value "$h")
  [ -n "$h" ] || h="${current:-$def}"
  printf '%s' "$h"
}

pick_model_for_harness() {
  local harness="$1" current="${2:-}" models opts="" chosen
  models=$(list_models_for "$harness" || true)
  if [ -n "$models" ]; then
    if [ -n "$current" ]; then
      opts="● $current  (current)
"
      models=$(printf '%s\n' "$models" | awk -v cur="$current" '$0 != cur')
    fi
    opts="$opts$models
✎ type a custom model id…"
    chosen=$(ui_choose "model for $harness:" "$opts")
    chosen=$(choice_value "$chosen")
    case "$chosen" in "✎ type a custom"*) chosen=$(ui_input "custom model id:") ;; esac
  else
    chosen=$(ui_input "$harness lists no models — type any callable id:" "$current")
  fi
  [ -n "$chosen" ] || die "nothing picked"
  printf '%s' "$chosen"
}

# =====================================================================
# `arkestra set <role>` — pick HARNESS, then a model from it; save to conf.
# =====================================================================
cmd_set() {
  local role name
  if [ "${1:-}" = all ]; then      # the same for every role, in one line each
    shift
    case "$#:${1:-}" in 1:default) : ;; 0:*|1:[!-]*) die "set all needs a CLI and a model, like: $INVOKE set all claude sonnet" ;; esac
    ui_title "configure all roles"; echo >&2
    SET_ALL=first
    for role in $PRIORITY; do cmd_set "$role" "$@"; SET_ALL=next; done
    case "$1" in -*) name="the next task on" ;; *) name="the next launch on" ;; esac
    printf "  ${DIM}saved to %s; from %s${NC}\n" "$CONF" "$name" >&2
    SET_ALL=""; return 0
  fi
  role=$(role_id "${1:-}"); name=$(role_name "$role")
  is_role "$role" || die "set <role>: one of $PRIORITY, or all"
  shift
  # set <role> [--fallback] [<cli>] [<model>] [--effort <level>]
  local fallback="" effort="" first="" rest="" n=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --fallback) fallback=1 ;;
      --effort) shift; effort="${1:-}"
        is_effort "$effort" || [ "$effort" = default ] || die "set $role --effort is $EFFORTS, or default" ;;
      -*) die "set: unknown option '$1'" ;;
      *) n=$((n+1)); if [ "$n" = 1 ]; then first="$1"; else rest="$rest${rest:+ }$1"; fi ;;
    esac
    [ "$#" -eq 0 ] || shift
  done
  if [ "$first" = default ] && [ "$n" = 1 ] && [ -z "$fallback$effort" ]; then conf_drop "$role"
  elif [ -n "$fallback" ]; then
    conf_own "$role"
    if [ "$first" = none ]; then conf_fallback "$role"; else
      set_pick "$role" "" "" "$first" "$rest" "$n"
      conf_fallback "$role" "$SET_H" "$effort" "$SET_M"
    fi
  else
    if [ -z "$effort" ] || [ "$n" -gt 0 ]; then
      set_pick "$role" "$(conf_harness "$role")" "$(conf_get "$role")" "$first" "$rest" "$n"
      conf_set "$role" "$SET_H" "$SET_M"
    fi
    [ "$effort" != default ] || conf_own "$role"      # else the one from the defaults would count
    [ -z "$effort" ] || conf_effort "$role" "$effort"
  fi

  # what it is now: the first, and who comes after it
  local h m e
  h=$(harness_for "$role"); m=$(conf_get "$role"); e=$(effort_for "$role")
  [ -n "${SET_ALL:-}" ] || echo >&2
  printf "  ${GREEN}✓${NC} ${B}%s${NC} ${GRAY}→${NC} ${CYAN}%s${NC} ${GRAY}·${NC} %s%s\n" "$name" "$h" "${m:-its own model}" "${e:+ ${GRAY}· effort $e$NC}" >&2
  fallbacks_for "$role" | while read -r h e m; do
    printf "    ${GRAY}or${NC} ${CYAN}%s${NC} ${GRAY}·${NC} %s%s\n" "$h" "$m" "$([ "$e" = - ] || printf " ${GRAY}· effort %s$NC" "$e")" >&2
  done
  [ -z "${SET_ALL:-}" ] || return 0
  local from="the next task on"; if [ -z "$fallback" ] && { [ -z "$effort" ] || [ "$n" -gt 0 ]; }; then from="the next launch on"; fi
  printf "  ${DIM}saved to %s; from %s${NC}\n" "$CONF" "$from" >&2
}

# set_pick <role> <cli now> <model now> <first word> <the rest> <how many> — sets SET_H and SET_M:
# "<cli> <model>", or one of the two, or nothing. What was not said is chosen from a list.
set_pick() {
  local role="$1" now_h="$2" now_m="$3"
  SET_M=""
  if [ "$6" -gt 0 ] && ! is_harness "$4"; then
    [ "$6" = 1 ] || die "'$4' is not one of the CLIs: $ALL_HARNESSES"
    SET_H="${now_h:-$(default_harness "$role")}"; SET_M="$4"
  else
    [ -n "${SET_ALL:-}" ] || ui_title "configure role" "$(role_name "$role")"
    if [ "$6" -gt 0 ]; then SET_H="$4"; SET_M="$5"
    else SET_H=$(pick_harness_for_role "$role" "$now_h"); fi
  fi
  if [ -n "$SET_M" ]; then
    [ "${SET_ALL:-}" = next ] || valid_for "$SET_H" "$SET_M" || printf "  ${YELLOW}!${NC} ${DIM}%s does not list '%s', or is not installed — saved anyway${NC}\n" "$SET_H" "$SET_M" >&2
  elif [ -n "$now_h" ] && [ "$SET_H" = "$now_h" ]; then SET_M=$(pick_model_for_harness "$SET_H" "$now_m")
  else SET_M=$(pick_model_for_harness "$SET_H"); fi
}
