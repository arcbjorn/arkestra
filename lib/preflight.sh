# shellcheck shell=bash
# =====================================================================
# PRE-FLIGHT PROBE: resolve + validate + show + confirm. Returns nonzero
# (and prints fixes) if any role is unavailable -> caller must not launch.
# On success TEAM has the roles, and resolved <role> says who does it.
# With ANY_TEAM=1 nobody has asked for these roles by name. Then one that is not available is
# left out, and only a team of nobody is refused.
# =====================================================================
ANY_TEAM=0 TEAM=""
# resolve_to <role> <cli> <model> — that is who does it;  resolved <role> — sets T_CLI and T_MODEL
# to that, as on_team does for a team that is there already
resolve_to() { eval "RESOLVED_H_$1=\"\$2\" RESOLVED_$1=\"\$3\""; }
resolved() { T_PANE=""; eval "T_CLI=\${RESOLVED_H_$1:-} T_MODEL=\${RESOLVED_$1:-}"; [ -n "$T_CLI" ]; }

probe() { preflight "$1" "nothing launched" || return $?; confirm_launch; }
preflight() {  # <roles> <what to say if it is refused>
  local roles="$1" blocked=0 why
  TEAM=""
  # shellcheck disable=SC2086
  [ -z "$ASKING" ] || wait $ASKING 2>/dev/null || true
  ui_title "pre-flight"
  printf "    ${GRAY}${B}%-12s  %-9s  %-26s  %s${NC}\n" ROLE HARNESS MODEL SOURCE >&2
  for r in $roles; do
    local harness model src
    harness=$(harness_for "$r")            # agents.conf > defaults.conf
    eval "model=\${OVR_$r:-}"
    if [ -n "$model" ]; then src="flag"
    elif model=$(conf_get "$r"); [ -n "$model" ]; then src="config"; own_role "$r" || src="default"
    else model=$(default_for "$harness"); src="cli"; fi
    # The first that is there gets the role; what comes after it is only shown.
    local first="$harness · $model" got="" more="" h own m
    if valid_for "$harness" "$model"; then got=1; fi
    while read -r h own m <&3; do
      [ -n "$h" ] && [ "$h $m" != "$harness $model" ] || continue
      if ! valid_for "$h" "$m"; then more="$more${more:+, }$h · $m (not available now)"
      elif [ -z "$got" ] && [ "$src" != flag ]; then got=2; harness="$h"; model="$m"; src="fallback"; more=""
      else more="$more${more:+, }$h · $m"; fi
    done 3<<EOF
$(fallbacks_for "$r")
EOF
    if [ -n "$got" ]; then
      printf "  ${GREEN}●${NC} ${B}%-12s${NC}  ${CYAN}%-9s${NC}  %-26s  ${DIM}%s${NC}\n" \
        "$(role_name "$r")" "$harness" "$model" "$src" >&2
      [ "$got" = 1 ] || printf "    ${YELLOW}↳ in place of %s, which is not available now${NC}\n" "$first" >&2
      [ -z "$more" ] || printf "    ${DIM}↳ then %s${NC}\n" "$more" >&2
      resolve_to "$r" "$harness" "$model"; TEAM="$TEAM${TEAM:+ }$r"
    else
      if ! command -v "$harness" >/dev/null 2>&1; then why="$harness is not installed: ${NC}$(install_hint_for "$harness")"
      else
        why=$(list_models_for "$harness" | head -3 | tr '\n' ' ')
        if [ -n "$why" ]; then why="not available for $harness. try:${NC} $why"
        else why="$harness offers no models. Is it logged in?${NC}"; fi
      fi
      if [ "$ANY_TEAM" = 1 ]; then
        printf "  ${YELLOW}○${NC} ${DIM}%-12s  %-9s  %-26s  %s${NC}\n    ${YELLOW}↳ left out: %b\n" \
          "$(role_name "$r")" "$harness" "${model:--}" "$src" "$why" >&2
      else
        printf "  ${RED}●${NC} ${B}%-12s${NC}  ${CYAN}%-9s${NC}  ${RED}%-26s${NC}  ${DIM}%s${NC}\n    ${YELLOW}↳ %b\n" \
          "$(role_name "$r")" "$harness" "$model" "$src" "$why" >&2
        blocked=1
      fi
    fi
  done
  [ -n "$TEAM" ] || blocked=1
  if [ "$blocked" -eq 1 ]; then
    printf "\n  ${RED}✗ blocked${NC} ${DIM}— fix the model(s) above, then rerun. %s.${NC}\n" "$2" >&2
    if [ -z "$TEAM" ] && [ "$ANY_TEAM" = 1 ]; then      # a newcomer with nothing but the lead's CLI
      local lead_model=sonnet; [ "$ORCH" != codex ] || lead_model=$(default_for codex)
      printf "    To give every role to %s: ${B}%s set all %s %s${NC}\n" "$ORCH" "$INVOKE" "$ORCH" "${lead_model:-<model>}" >&2
    fi
    return 1
  fi
  printf "\n" >&2
}
confirm_launch() {
  if [ "$HAS_GUM" = 1 ]; then
    gum confirm "Launch this team?" --affirmative="Launch" --negative="Cancel" \
      --selected.background="2" --selected.foreground="0" && return 0
    printf "  ${DIM}cancelled.${NC}\n" >&2; return 2
  fi
  printf "  ${B}launch this team?${NC} ${DIM}[y/N]${NC} " >&2
  local ans; read -r ans || true
  case "$ans" in y|Y|yes) return 0 ;; *) printf "  ${DIM}cancelled.${NC}\n" >&2; return 2 ;; esac
}
