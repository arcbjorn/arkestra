# shellcheck shell=bash
# =====================================================================
# BASICS: names, texts, questions
# =====================================================================

PRIORITY="arch coding impl logs git"

# A role has a short name, for commands, settings and file names, and a full one, which is
# used wherever somebody reads it: on the panes and tabs, in results, tables and questions.
role_name() {
  case "$1" in
    arch) echo "Architect" ;; coding) echo "Engineer" ;; impl) echo "Implementer" ;;
    logs) echo "Investigator" ;; git) echo "Git Operator" ;; lead) echo "Arkestra Orchestrator" ;;
    *) printf '%s\n' "$1" ;;
  esac
}
# role_id <name> — the short name for either of the two, in upper or lower case. Anything else
# stays as it is, so that the caller can say what it does not know.
role_id() {
  case "$(printf '%s' "$1" | tr '[:upper:] _' '[:lower:]--')" in
    arch|architect) echo arch ;; coding|engineer) echo coding ;; impl|implementer) echo impl ;;
    logs|investigator) echo logs ;; git|git-operator) echo git ;; *) printf '%s\n' "$1" ;;
  esac
}
is_role() {
  case "$1" in ''|*[!a-z]*) return 1 ;; esac
  case " $PRIORITY " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

# ---- order a want-list by PRIORITY, drop unused, no gaps ----
order_roles() { local want=" $* " out=""; for p in $PRIORITY; do
  case "$want" in *" $p "*) out="$out $p";; esac; done; echo $out; }

cli_name() {
  case "$1" in
    claude) echo "Claude" ;; codex) echo "Codex" ;; opencode) echo "OpenCode" ;; pi) echo "Pi" ;;
    omp) echo "Oh My Pi" ;; agy) echo "Antigravity" ;; dsh) echo "DeepSeek" ;; grok) echo "Grok" ;; kimi) echo "Kimi" ;;
    *) printf '%s\n' "$1" ;;
  esac
}
# pane_name <role> <cli> — what stands on top of a pane;  tab_name <role>... — on its tab
pane_name() { printf '%s · %s' "$(role_name "$1")" "$(cli_name "$2")"; }
tab_name() {
  local r t=""
  for r in "$@"; do t="$t${t:+ + }$(role_name "$r")"; done
  printf '%s' "$t"
}

canonical_dir() { (cd "$1" 2>/dev/null && pwd -P) || return 1; }

# real_path <path> — without links. The system's sandbox knows files only by that name, and
# would let everything through for a rule about a link.
real_path() {
  local f="$1" to i=0
  while [ -L "$f" ] && [ "$i" -lt 20 ]; do
    i=$((i+1)); to=$(readlink "$f")
    case "$to" in /*) f="$to" ;; *) f="$(dirname "$f")/$to" ;; esac
  done
  if [ -d "$f" ]; then ( cd "$f" && pwd -P )
  elif [ -d "$(dirname "$f")" ]; then printf '%s/%s\n' "$(cd "$(dirname "$f")" && pwd -P)" "$(basename "$f")"
  else printf '%s\n' "$f"; fi
}

# short_path <folder> — as people write it: ~ for the home folder, only the end of a long one
short_path() {
  local p h rest
  p=$(printf '%s' "$1" | LC_ALL=C tr -d '\000-\037\177')
  for h in "${HOME:-}" "$(canonical_dir "${HOME:-/}")"; do
    case "$h" in ''|/) continue ;; esac
    case "$p" in "$h") p="~" ;; "$h"/*) p="~${p#"$h"}" ;; esac
  done
  if [ "${#p}" -gt 40 ]; then
    rest="$p"
    while [ "${#rest}" -gt 38 ]; do
      case "$rest" in */*) rest="${rest#*/}" ;; *) break ;; esac
    done
    p="…/$rest"
  fi
  printf '%s\n' "$p" | clip 60
}

# ---- shquote: wrap a string in single quotes, escaping any inner ' safely.
# Without this, a task/model containing a single quote breaks shell parsing
# (the worker sees stray flags -> "Unknown option: -"). Idiom: ' -> '\''
shquote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

count_of() { if [ "$1" = 1 ]; then printf '1 %s' "$2"; else printf '%s %ss' "$1" "$2"; fi; }
some_of() { awk 'NR<=4 {s = s (NR>1 ? ", " : "") $0} END {if (NR>4) s = s " and " NR-4 " more"; print s}' | clip 120; }

# in_lead — is it a team's lead that runs this command, and not a person? The lead's
# process gets ARKESTRA_ORCH; the shell that is left when it quits does not.
in_lead() { [ -n "${ARKESTRA_ORCH:-}" ]; }

# restart_hint — what to do about a team whose session is gone. Not a job for its lead.
restart_hint() {
  if in_lead; then printf 'tell the user, who can bring it back with: %s restore' "$INVOKE"
  else printf 'bring it back with: %s restore' "$INVOKE"; fi
}

# ---- UI primitives (clean minimal; gum where available, ANSI fallback) ----
# ARKESTRA_NO_GUM=1 forces the ANSI fallback (useful for testing / no-tty).
if [ "${ARKESTRA_NO_GUM:-0}" = 1 ]; then HAS_GUM=0
elif command -v gum >/dev/null 2>&1; then HAS_GUM=1; else HAS_GUM=0; fi

ui_title() {
  if [ -n "${2:-}" ]; then printf "\n${B}${BLUE}%s${NC} ${DIM}%s${NC}\n" "$1" "$2" >&2
  else printf "\n${B}${BLUE}%s${NC}\n" "$1" >&2; fi
}
ui_ok()    { printf "  ${GREEN}✓${NC} %s\n" "$1" >&2; }
ui_err()   { printf "  ${RED}✗${NC} %s\n" "$1" >&2; }

# ui_choose <header> <newline-separated-options>  -> echoes the chosen line.
# gum choose: arrow-key menu (green cursor/match). long lists are scrollable.
# fallback: numbered prompt. Either way you can also type a custom value.
ui_choose() {
  local header="$1" opts="$2"
  if [ "$HAS_GUM" = 1 ]; then
    local chosen
    chosen=$(printf '%s' "$opts" | gum choose --header="$header" --height=14 \
      --cursor="❯ " --cursor.foreground=2 --header.foreground=8 2>/dev/tty)
    printf '%s' "$chosen"
  else
    printf "${DIM}%s${NC}\n" "$header" >&2
    local i=1; printf '%s\n' "$opts" | while IFS= read -r o; do
      [ -n "$o" ] && printf "  ${CYAN}%2d${NC} %s\n" "$i" "$o" >&2; i=$((i+1)); done
    printf "  ${GRAY}number, or type any value:${NC} " >&2
    local pick; read -r pick || true
    if printf '%s' "$pick" | grep -qE '^[0-9]+$'; then
      printf '%s' "$opts" | sed -n "${pick}p"
    else printf '%s' "$pick"; fi
  fi
}

choice_value() {
  local v="$1"
  case "$v" in "● "*) v="${v#● }" ;; "○ "*) v="${v#○ }" ;; esac
  case "$v" in *"  ("*) v="${v%%  (*}" ;; esac
  printf '%s' "$v"
}

# can_ask — is there somebody who can answer? Not in a script, a hook or a lead's shell.
can_ask() { [ -t 0 ]; }

# ui_input <prompt> [default]  -> free-text entry (gum input or read).
# the prompt text doubles as the placeholder; [default] pre-fills (Enter keeps it).
ui_input() {
  if [ "$HAS_GUM" = 1 ]; then
    gum input --prompt="  $1 " --value="${2:-}" --placeholder="${1%:}…" 2>/dev/tty
  else
    printf "  %s [%s] " "$1" "${2:-}" >&2; local v; read -r v || true; printf '%s' "${v:-${2:-}}"
  fi
}
