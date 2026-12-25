#!/usr/bin/env bash
#
# arkestra.sh - launch a team of CLI coding agents in Rex (or tmux), orchestrated
# by Claude (or Codex), coordinated via file sentinels. Invoked as `arkestra` / `ark`.
#
# Design (all pieces proven standalone before assembly):
#   - orchestrator = Claude (default) or Codex, always left half of window 0;
#     each gets a composed brief + roster (chosen at launch / --orch)
#   - workers run HEADLESS (narration + diffs stream to pane, process exits,
#     .agent-out/<role>.done gets the exit code). Zoom any pane to watch it.
#   - TWO MULTIPLEXERS: Rex is used whenever its server is reachable, tmux
#     otherwise (see select_mux). The role's pane id says which one a team runs
#     on (block:... = Rex, %N = tmux), so every later command follows the team.
#   - all workers share ONE workspace (picked at launch); the orchestrator
#     sequences writers (two editors on one tree collide); readers run parallel
#   - PRE-FLIGHT PROBE: resolve model (override or CLI's own config default),
#     validate against that CLI's real model list, BLOCK-with-fix on mismatch,
#     then show table + confirm before launching anything.
#
# Layout: orch always pane 0 left half.
#   <=2 workers -> single window (orch left, workers stacked right, main-vertical)
#   >2 workers  -> orch+worker1 in w0; remaining workers 2-per-window
#
# Roles: arch coding impl logs git, always in this order, unused skipped, no gaps.
# role_table says what each is for, defaults.conf who does it unless the user has set it.
#
# bash 3.2 safe: no associative arrays, no \s in sed, no `timeout`.
set -eu

SESSION="arkestra"   # resolved per-launch to a unique <repo>-<name> (see resolve_session)
SESSION_PREFIX="arkestra"   # set per-run to the current repo's name (see set_prefix)
ORCH="claude"        # orchestrator CLI for pane 0; claude (default) or codex (see pick_orchestrator)
# INVOKE — the command users (and the orchestrator) type to drive arkestra:
# normally the invoked name (arkestra / ark). A wrapper that re-exposes arkestra
# under a different command can override it by exporting ARKESTRA_INVOKE. All help
# text, runtime hints, and the orchestrator brief render with this so
# self-references (e.g. `<INVOKE> dispatch ...`) match how this install is driven.
INVOKE="${ARKESTRA_INVOKE:-$(basename "$0" .sh)}"
# The full terminal palette (colour1..8 + attrs). MAGENTA/WHITE are currently
# unreferenced but kept so the set stays complete and a new call site can pick a
# colour without re-deriving the escape — hence the SC2034 waiver.
# shellcheck disable=SC2034
{
RED='\033[38;5;1m'; GREEN='\033[38;5;2m'; YELLOW='\033[38;5;3m'
BLUE='\033[38;5;4m'; MAGENTA='\033[38;5;5m'; CYAN='\033[38;5;6m'
WHITE='\033[38;5;7m'; GRAY='\033[38;5;8m'; B='\033[1m'; DIM='\033[2m'; NC='\033[0m'
# A lead reads all this through a pipe, where the codes only cost it tokens.
if [ -n "${NO_COLOR:-}" ] || { [ ! -t 1 ] && [ ! -t 2 ] && [ "${1:-}" != line ]; }; then
  RED="" GREEN="" YELLOW="" BLUE="" MAGENTA="" CYAN="" WHITE="" GRAY="" B="" DIM="" NC=""
fi
}
die() { printf "${RED}✗${NC} %s\n" "$*" >&2; exit 1; }

# self_dir — the folder this script really lives in. install.sh puts LINKS to it
# into ~/.local/bin, and next to a link there is no brief and no installer.
self_dir() {
  local f="${BASH_SOURCE[0]}" to
  while [ -L "$f" ]; do
    to=$(readlink "$f")
    case "$to" in /*) f="$to" ;; *) f="$(dirname "$f")/$to" ;; esac
  done
  (cd "$(dirname "$f")" && pwd)
}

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
# rex_title <name> <folder> — a Rex pane has one text on top, 128 characters at most, and no
# right side to put the folder on
rex_title() { printf '%s · %s' "$1" "$(short_path "$2")"; }
# tmux_title <pane> <name> — a line on top of a tmux pane: its name, and the team's folder on
# the right, as much of it as there is room for: the path, its last part, or nothing (tmux
# would cut it anywhere). tmux before 3.2 cannot tell and shows the name; before 3.0, no line.
tmux_title() {
  # 9 = the spaces around both texts, and a piece of the line at either end and between them
  local fits='#{e|>=|:#{pane_width},#{e|+|:9,#{e|+|:#{w:@arkestra_name},#{%s:@arkestra_path}}}}' path last
  # shellcheck disable=SC2059  # it is a format
  { path=$(printf "$fits" w); last=$(printf "$fits" "w;b"); }
  tmux set -p -t "$1" @arkestra_name "$2" 2>/dev/null \
    && tmux setw -t "$1" pane-border-format " #[bold]#{@arkestra_name}#[nobold] #[align=right]#[fg=colour8]#{?$path, #{@arkestra_path} ,#{?$last, #{b:@arkestra_path} ,}}" 2>/dev/null \
    && tmux setw -t "$1" pane-border-status top 2>/dev/null || true
}

# in_lead — is it a team's lead that runs this command, and not a person? The lead's
# process gets ARKESTRA_ORCH; the shell that is left when it quits does not.
in_lead() { [ -n "${ARKESTRA_ORCH:-}" ]; }
EFFORT=""      # how hard the worker should think, for this dispatch (see effort_for)
CHAIN=""       # who may do the task, for this dispatch (see chain_for)
SWITCHED=""    # why the first of them is not the one the pane stands for
CHECK=""       # a command that must succeed after the run, for this dispatch
WAITS=""       # `dispatch --wait`: the result is waited for right away
DISPATCHED=0   # ... and this is its exit code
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

# set_prefix — scope session names to the current repo. tmux session names allow
# no '.'/':', so sanitize the basename; fall back to "arkestra" outside a repo.
set_prefix() {
  local repo; repo=$(git rev-parse --show-toplevel 2>/dev/null) || return 0
  local b; b=$(basename "${repo%/.worktrees/*}" | tr '.:' '__')      # also from a team's own worktree
  [ -n "$b" ] && SESSION_PREFIX="$b"
}

# ---- session inventory and prompt detection ----
list_sessions() { tmux list-sessions -F '#{session_name}' 2>/dev/null || true ; }

# pane_alive <pane_id> — does this tmux pane still exist?
# tmux never recycles a pane id (%1 is retired when its pane dies; the next pane
# gets %2), so an id that still resolves is the SAME pane arkestra recorded —
# there is no risk of addressing a different worker by a reused id. A pane the
# watchdog respawned keeps its id and stays valid, which is what we want: same
# slot, fresh shell. Anything else means the pane is gone for good.
pane_alive() {
  [ -n "${1:-}" ] || return 1
  tmux list-panes -a -F '#{pane_id}' 2>/dev/null | grep -qx -- "$1"
}

# shell_in_front <pid> — is this shell at its prompt, with nothing running in front?
shell_in_front() {
  # shellcheck disable=SC2046
  set -- $(ps -o pgid= -o tpgid= -p "$1" 2>/dev/null)
  [ "$#" -eq 2 ] && [ "$1" = "$2" ]
}

# pane_blocked_reason <pane_id> — if a stalled pane is sitting on an interactive
# prompt, echo a short description of it; otherwise echo nothing.
#
# WHY: "no progress" has two very different causes, and the orchestrator needs
# them apart. A WEDGED worker (deadlock, stuck network call) is arkestra's
# problem — retry it, swap the model. A BLOCKED worker is waiting for a human
# who is never coming, because dispatch runs headless. Workers get auto-approve
# flags, but those do not cover every prompt a CLI can raise: trust-this-folder
# dialogs, login/OAuth re-prompts, and update nags all still block. Reporting
# both as a bare "hung" hides a fix the user could apply in seconds.
#
# We only look at the BOTTOM of the pane: an interactive prompt is always the
# last thing drawn, whereas the same words scrolled past in narration ("I'll ask
# whether to proceed…") are just text. Matching the whole pane would turn a
# worker that merely *discussed* a prompt into a false blocked report.
pane_blocked_reason() { tmux capture-pane -p -t "$1" 2>/dev/null | prompt_reason; }

# prompt_reason — the classifier itself: terminal text on stdin, reason on stdout.
# Shared by both multiplexers; only how the text is read differs. It must match how
# a CLI ASKS, not a word that work is full of: "login" alone took a worker editing
# login.ts for one that wants a password. Our own header is skipped, because it
# repeats the task, and the task may well be about a prompt.
prompt_reason() {
  local tail
  tail=$(awk '/^╰─ *$/{n=0; next} {l[n++]=$0} END{for(i=0;i<n;i++) print l[i]}' \
           | grep -v '^[[:space:]]*$' | tail -6) || return 1
  [ -n "$tail" ] || return 1
  # Lowercase once so the patterns stay readable (bash 3.2: use tr, not ${x,,}).
  local low; low=$(printf '%s' "$tail" | tr '[:upper:]' '[:lower:]')
  case "$low" in
    *"do you trust"*|*"trust the contents"*) echo "a trust-this-directory prompt" ;;
    *"do you want to proceed"*|*"do you want to allow"*) echo "a permission prompt" ;;
    *"[y/n]"*|*"(y/n)"*|*"yes/no"*) echo "a yes/no prompt" ;;
    *"press enter"*|*"enter to confirm"*|*"esc to cancel"*) echo "a confirmation prompt" ;;
    *"please log in"*|*"please login"*|*"please sign in"*|*"please authenticate"*|\
    *"log in to continue"*|*"login to continue"*|*"sign in to continue"*|*"sign in with"*|*"log in with"*|\
    *"not logged in"*|*"login required"*|*"authentication required"*|\
    *"enter your api key"*|*"paste your api key"*|*"enter api key"*|*"api key:") echo "a login/auth prompt" ;;
    *"update available"*|*"update now"*) echo "an update prompt" ;;
    *) return 1 ;;
  esac
}
canonical_dir() { (cd "$1" 2>/dev/null && pwd -P) || return 1; }

# auto_name -> lowest free <repo>-<N>
auto_name() { local i=1; while session_exists "${SESSION_PREFIX}-$i"; do i=$((i+1)); done; echo "$i"; }

# session_exists <name> — is the name taken on the multiplexer we launch on?
session_exists() {
  if [ "$MUX" = rex ]; then rex_sessions | cut -f2- | grep -qxF -- "$1"
  else tmux has-session -t "=$1" 2>/dev/null; fi
}

# resolve_session [name] -> echoes a UNIQUE session name. Given a name, uses
# <repo>-<name> (must be free). Otherwise prompts (default = next free number).
resolve_session() {
  local want="$1"
  if [ -z "$want" ]; then
    local def; def=$(auto_name)
    want=$(ui_input "team name:" "$def")        # Enter keeps the auto number
    [ -n "$want" ] || want="$def"
  fi
  local n="${SESSION_PREFIX}-${want}"
  session_exists "$n" && die "a team named '$n' is already running (stop it first, or pick another name)"
  echo "$n"
}

# pick_orchestrator [forced] -> echoes the orchestrator CLI for pane 0. claude is
# the default; codex is the alternative. A non-empty [forced] (from --orch) skips
# the prompt. The chosen CLI must exist on PATH (workers don't need the orch CLI).
pick_orchestrator() {
  local forced="${1:-}"
  if [ -n "$forced" ]; then
    case "$forced" in claude|codex) echo "$forced"; return ;;
      *) die "--orch must be claude or codex (got '$forced')" ;; esac
  fi
  local pick
  pick=$(ui_choose "who orchestrates? (Enter = claude)" "$(printf '● claude  (default)\n○ codex')")
  case "$pick" in *codex*) echo codex ;; *) echo claude ;; esac
}

# lead_ready <claude|codex> — is it there, and logged in as far as it can tell? That takes it a
# tenth of a second. If it says nothing within two, it counts as ready.
lead_ready() {
  local f pid i=0 said
  command -v "$1" >/dev/null 2>&1 || return 1
  f=$(mktemp "${TMPDIR:-/tmp}/arkestra.XXXXXX") || return 0
  if [ "$1" = claude ]; then claude auth status > "$f" 2>/dev/null </dev/null & pid=$!
  else codex login status > "$f" 2>&1 </dev/null & pid=$!; fi
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 40 ]; do i=$((i+1)); sleep 0.05; done
  kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
  said=$(tr -d ' ' < "$f"); rm -f "$f"
  case "$said" in *'"loggedIn":false'*|[Nn]otloggedin*) return 1 ;; esac
}

role_table() {
  local r what
  for r in $PRIORITY; do
    case "$r" in arch) what="architecture / second opinion" ;; coding) what="complex coding" ;;
      impl) what="direct implementation" ;; logs) what="deep log / investigation" ;; git) what="git operations (small/fast)" ;; esac
    printf '  %-7s %-13s %-9s %s\n' "$r" "$(role_name "$r")" "$(default_harness "$r")" "$what"
  done
}

usage() {
  # @ is the invocation placeholder; replaced with $INVOKE (arkestra / ark) so the
  # help matches how this install is actually driven.
  sed "s|@|$INVOKE|g" <<'EOF'
@ - launch an orchestrated CLI agents team in Rex (or tmux)

  @ [roles...] [--<role> model] ...

ROLES (any subset, always in this order; with the CLI each has by default):
EOF
  role_table
  sed "s|@|$INVOKE|g" <<'EOF'
Panes and results show the full name. Commands take both (git-operator).

OVERRIDE a role's model for this session:
  @ coding arch --coding <model> --arch <model>

SET a persistent per-role default (picker lists the CLI's real models):
  @ set coding        # then pick from the list; saved to agents.conf
  @ set coding claude sonnet   # the same without the list
  @ set all claude sonnet      # every role: enough to start with one CLI
  @ set coding default         # back to arkestra's defaults; also: set all default
  @ set coding --effort low    # low, medium, high, xhigh; default = as the CLI is set up
  @ set coding --fallback codex <model> --effort high
                               # gets the task if a login, a limit or the service of the
                               # first fails; call it again for more; "none" removes all

Model resolution per role: --flag  >  agents.conf  >  arkestra's defaults.conf.
Bare `@` starts all five, without those whose CLI cannot be used, and confirms.
The orchestrator runs as pane 0; you attach to watch. At launch you pick who
orchestrates (claude default, or codex). Each gets a tailored brief + roster
through that CLI's native instruction layer.

  --orch <claude|codex>  set the orchestrator without the prompt (default claude;
                         codex runs -a never -s danger-full-access).
  --start    go to the team right after launch.
  --worktree             work in a new worktree, .worktrees/<team>, on a branch of its own,
                         without the question where the team should work. Files that git
                         ignores are copied into it if .worktreeinclude names them.
  --mux <rex|tmux>       choose the multiplexer for this launch. By default Rex is
                         used when its server is running on this machine, tmux
                         otherwise. ARKESTRA_MUX=rex|tmux sets it for good, and
                         limits sessions/stop to that one. dispatch, wait and
                         model always follow the running team.

Run MULTIPLE teams at once (each is its own session, named <repo>-<team>).
You're prompted for a team name at launch (Enter keeps the auto number); or pass
--name to skip it:
  @ --name api coding impl     # session <repo>-api
  @ arch logs                   # prompts; default <repo>-1, -2…

OTHER COMMANDS:
  @ sessions [name]           list running teams and go to one (picks if
                                         several). Also lists other tmux sessions,
                                         but never your other Rex sessions.
  @ attach [name]             alias for sessions
  @ model [<role>] [[<harness>] <model>]
                                         swap a LIVE worker's model (the next task
                                         uses it; the orchestrator keeps its context).
                                         Asks for what you leave out.
  @ add <role>...             put a role on the team while it works, or open its pane
                                         again. CLI and model as at launch.
  @ remove <role>...          take a role off the team; not while it has a task
  @ restore                   open again what was closed, each pane in its place, and the
                                         orchestrator with its conversation. Also brings
                                         back the whole team, e.g. after a restart.
  @ merge                     bring the commits of a team that has a worktree into the
                                         branch it was made from. The team goes on.
  @ status                    what every worker does now, or how it ended
  @ log [<number>]            every task so far and what came of it; one in full
  @ ping [<role>...]          ask every role for one word, and its fallbacks: do login
                                         and model work?
  @ dispatch <role> "<task>"  (the orchestrator delegates a task)
      --wait                    block until the result is there, and print it
      --check "<command>"       run this afterwards; if it fails, so has the task
      --effort low|medium|high|xhigh   how hard the model should think
  @ wait [--any] [<role>...]  (block until these roles have a result, or
                                         all that work; --any: until the first one.
                                         Prints what came of it, a reader's answer
                                         in full. A Claude orchestrator gets it by
                                         itself, and need not wait.
                                         exit 75, Rex only: the worker is asking
                                         something; answer in its pane, wait again.)
  @ stop [--all] [--current] [--keep-out] [--yes]
                                         stop a team (picks which if several; --all
                                         stops every one). Sessions that arkestra did
                                         not launch are never touched.
                                         --current stops this repo's only matching team.
                                         removes a team's own worktree and branch. If
                                         something in there is saved nowhere else, it ASKS
                                         first: merge, keep or delete (and keeps it if
                                         unattended). --yes deletes it without asking.
                                         Also for what teams left that no longer run.
  @ install                   check/install deps (macOS + Arch/Linux)
  @ uninstall                 remove the links, the settings and what arkestra keeps
                                         about Rex teams and Grok; no CLI
  @ version                   the commit this arkestra is at
EOF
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

# ---- shquote: wrap a string in single quotes, escaping any inner ' safely.
# Without this, a task/model containing a single quote breaks shell parsing
# (the worker sees stray flags -> "Unknown option: -"). Idiom: ' -> '\''
shquote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

# ---- questions to the CLIs. "Which models do you have" takes one or two seconds each
# time, and several roles ask the same. So within a launch each is asked only once, and
# ahead: while the person still answers the questions about the team (ask_ahead).
ANSWERS="" ASKING=""
ask_cli() {
  local f t
  [ -n "$ANSWERS" ] || { "$@" 2>/dev/null; return; }
  f="$ANSWERS/$(printf '%s' "$*" | tr -c 'a-zA-Z0-9' _)"
  if [ ! -f "$f" ]; then t=$(mktemp "$f.XXXXXX"); "$@" > "$t" 2>/dev/null || true; mv -f "$t" "$f"; fi
  cat "$f"
}
ask_ahead() {  # <roles>
  local r h seen=" "
  ANSWERS=$(mktemp -d "${TMPDIR:-/tmp}/arkestra.XXXXXX") || { ANSWERS=""; return 0; }
  trap 'rm -rf "${ANSWERS:-/nonexistent}"' EXIT
  for r in $1; do
    for h in $(harness_for "$r") $(fallbacks_for "$r" | cut -d ' ' -f 1); do
      case "$seen" in *" $h "*) continue ;; esac
      seen="$seen$h "
      ( default_for "$h"; valid_for "$h" x ) >/dev/null 2>&1 </dev/null &
      ASKING="$ASKING $!"
    done
  done
}

# =====================================================================
# HARNESS REGISTRY
# =====================================================================
# ONE block per agent CLI holds EVERYTHING arkestra knows about it. Before this,
# the same knowledge was smeared across five sibling `case` statements
# (default_for / valid_for / list_models_for / worker_cmd) plus install.sh's
# hints, so adding a harness meant editing six places and a miss was silent.
#
# Each harness answers a fixed set of FACETS via harness_spec <harness> <facet>:
#
#   models   one callable model id per line, sourced from the CLI itself.
#            Empty output = the CLI has no usable model (e.g. kimi logged out),
#            which `valid` treats as unavailable so probe blocks with a fix.
#   default  that CLI's own configured active model (the fallback when the user
#            set neither a --flag nor an agents.conf entry).
#   valid    is $2 callable for this CLI? Return 0/1. Runs with $2 = model.
#   worker   the HEADLESS command that runs ONE task and exits, echoed as a
#            string. Runs with $2 = pre-shquoted model, $3 = pre-shquoted task.
#            Must be non-interactive AND auto-approve permissions: no human
#            watches a worker pane mid-dispatch, so a prompt = a hang.
#   install  a one-line "how do I get this CLI" hint, shown by `arkestra install`.
#
# More are optional. The first and the last are for CLIs that report what they do as JSON events:
#
#   events   the worker command again, with that report switched on. The pane then
#            shows steps (see "the step view" below). Needs a translator of the same
#            name in render.jq.
#   effort   the flag that sets how hard the model thinks. Runs with $2 = low, medium,
#            high or xhigh. Empty if the CLI has no such flag.
#   thinks   "aloud" if the events also stream the model's thinking. Only then does a
#            short silence mean that something is wrong.
#
# To ADD a harness: append one block here and add its id to ALL_HARNESSES below.
# `tests/registry.bats` fails if any harness is missing any facet, so a
# half-wired CLI cannot reach a user.
#
# bash 3.2: no associative arrays, so the dispatch key is a "$harness:$facet"
# case. Facets that need multi-line logic call a helper defined below.

# The harnesses arkestra can run a WORKER on. codex and claude can lead the team as well.
ALL_HARNESSES="codex opencode pi omp agy dsh grok kimi claude"

harness_spec() {
  local h="$1" facet="$2" m="${3:-}" t="${4:-}"
  case "$h:$facet" in

  # ---- codex -------------------------------------------------------------
  codex:models)  # codex ships no model list; pi knows the openai-codex ids.
                 ask_cli pi --list-models | awk '/openai-codex/{print $2}' ;;
  codex:default) grep -iE '^[[:space:]]*model[[:space:]]*=' "$HOME/.codex/config.toml" 2>/dev/null \
                   | head -1 | sed -E 's/.*"([^"]+)".*/\1/' ;;
  codex:valid)   codex --help >/dev/null 2>&1 ;;              # trust config/-m
  codex:worker)  echo "codex exec $(codex_access)$(codex_commits)$(codex_never)$(effort_flag codex) -m $m $t" ;;
  codex:events)  echo "codex exec --json $(codex_access)$(codex_commits)$(codex_never)$(effort_flag codex) -m $m $t" ;;
  codex:effort)  if codex exec --help 2>/dev/null </dev/null | grep -q -e '--effort '; then echo "--effort $m"      # since 0.180
                 else echo "-c 'model_reasoning_effort=\"$m\"'"; fi ;;
  codex:install) echo "npm i -g @openai/codex  (the lead, or any role)" ;;

  # ---- opencode ----------------------------------------------------------
  opencode:models)  ask_cli opencode models ;;
  opencode:default) opencode_default ;;
  opencode:valid)   ask_cli opencode models | grep -qx "$m" ;;
  opencode:worker)  echo "$(fence .local/share/opencode "$m" "$t")opencode run$(opencode_flags) -m $m $t" ;;
  opencode:events)  echo "$(fence .local/share/opencode "$m" "$t")opencode run$(opencode_flags) --format json -m $m $t" ;;
  opencode:install) echo "https://opencode.ai  (any role)" ;;

  # ---- pi ----------------------------------------------------------------
  pi:models)  ask_cli pi --list-models | sed -n '2,$p' | awk '{print $1"/"$2}' ;;
  pi:default) pi_default ;;
  # provider/model or model, with or without a thinking level (:high). Exactly: pi
  # takes gpt-5 for some gpt-5-mini, and then the wrong model works on the task.
  pi:valid)   ask_cli pi --list-models | awk -v m="$m" '
                BEGIN { t=m; sub(/:(off|minimal|low|medium|high|xhigh|max)$/, "", t) }
                NR > 1 && ($2==m || $2==t || $1"/"$2==m || $1"/"$2==t) { f=1 } END { exit !f }' ;;
  pi:worker)  echo "$(fence .pi "$m" "$t")pi --approve --model $m$(effort_flag pi "$m") -p $t" ;;
  # for every piece of an answer or of output pi repeats all that came before it
  pi:events)  echo "( set -o pipefail; $(fence .pi "$m" "$t")pi --approve --mode json --model $m$(effort_flag pi "$m") -p $t \
    | grep --line-buffered -vE '^.\"type\":\"(message_update|tool_execution_update)\"' )" ;;
  pi:effort)  echo "--thinking $m" ;;
  pi:install) echo "npm i -g @earendil-works/pi-coding-agent  (any role)" ;;

  # ---- omp: oh my pi -----------------------------------------------------
  # It grew out of pi, but has logins, settings and models of its own. omp.yml is what
  # arkestra changes about it for a run.
  omp:models)  ask_cli omp models --json | grep -oE '"selector":"[^"]+"' | cut -d '"' -f 4 ;;
  omp:default) awk '/^[^ #]/{f = /^modelRoles:/} f && $1=="default:"{gsub(/["\047]/, "", $2); print $2; exit}' \
                 "$HOME/.omp/agent/config.yml" 2>/dev/null || true ;;
  omp:valid)   harness_spec omp models | awk -v m="$m" '
                 BEGIN { t=m; sub(/:(off|minimal|low|medium|high|xhigh|max)$/, "", t) } $0==m || $0==t { f=1 } END { exit !f }' ;;
  omp:worker)  omp_run "$m" "$t" ;;
  # like pi, it repeats all that came before for every piece
  omp:events)  echo "( set -o pipefail; $(omp_run "$m" "$t" " --mode json") \
    | grep --line-buffered -vE '^.\"type\":\"(message_update|tool_execution_update)\"' )" ;;
  omp:effort)  echo "--thinking $m" ;;
  omp:install) echo "curl -fsSL https://omp.sh/install | sh  (any role; oh my pi)" ;;

  # ---- agy ---------------------------------------------------------------
  agy:models)  ask_cli agy models | sed "s/^[^$(printf '\t')]*$(printf '\t') *//" ;;      # newer ones: id, tab, name
  agy:default) agy_default ;;
  agy:valid)   command -v agy >/dev/null 2>&1 ;;              # agy takes any label
  agy:worker)  echo "$(fence .gemini "$m" "$t")agy --dangerously-skip-permissions$(agy_model "$m") -p $t" ;;
  agy:events)  echo "$(fence .gemini "$m" "$t")agy --dangerously-skip-permissions$(agy_model "$m") --output-format stream-json -p $t" ;;
  agy:effort)  echo "--effort $m" ;;
  agy:install) echo "curl -fsSL https://antigravity.google/cli/install.sh | bash  (any role)" ;;

  # ---- dsh: DeepSeek Harness ---------------------------------------------
  # Its command line has no list of models. The first two it ships with, the third is the same
  # with a key for OpenCode Go; any other id, or provider/model, can be typed. dsh.yml passes on
  # the model and how hard it thinks. It knows no "medium", and thinks "high" by itself.
  dsh:models)  ! command -v dsh >/dev/null 2>&1 || printf 'deepseek-flash\ndeepseek-v4-pro\nopencode-go/deepseek-v4.1-flash\n' ;;
  dsh:default) ask_cli dsh headless --dump-config | awk '
                 /^- id: /{f = /agent-default-model$/} f && $1=="provider:"{p=$2} f && $1=="model:"{m=$2}
                 END{ if (m) print (p=="deepseek-official" ? "" : p "/") m }' ;;
  dsh:valid)   command -v dsh >/dev/null 2>&1 ;;              # it takes any label
  # its own sandbox would close the caches that npm or go build in, so it gets ours
  dsh:worker)  dsh_run "$m" "$t" ;;
  dsh:events)  dsh_run "$m" "$t" " --json" ;;
  dsh:effort)  case "$m" in medium) echo high ;; xhigh) echo max ;; *) echo "$m" ;; esac ;;
  dsh:install) echo "npm i -g @deepseek-ai/dsh  (any role; then DEEPSEEK_API_KEY=... in ~/.dsh/.env)" ;;

  # ---- reasonix: gone ----------------------------------------------------
  # no longer maintained since 2026-11-12; for those who still have it in agents.conf
  reasonix:models) echo "dsh, DeepSeek's own CLI, as reasonix is no longer maintained" ;;
  reasonix:valid)  return 1 ;;

  # ---- grok --------------------------------------------------------------
  # `grok models` bullet lines: "  * <id> (default)" / "  - <id>". Works
  # unauthenticated, so it is safe to probe before login.
  grok:models)  ask_cli grok models \
                  | sed -E -n 's/^[[:space:]]*[*-][[:space:]]+([^ ]+).*/\1/p' ;;
  grok:default) ask_cli grok models \
                  | sed -E -n 's/^Default model:[[:space:]]*(.+)$/\1/p' | head -1 ;;
  grok:valid)   harness_spec grok models | grep -qx "$m" ;;
  # -p is single-turn headless. With "auto" Grok itself judges what is safe to run; what it
  # would ask about is not run, and ends the work. The reason is on stderr.
  grok:worker)  echo "grok -p $t -m $m --permission-mode auto$(effort_flag grok)$(grok_access)" ;;
  grok:events)  echo "grok -p $t -m $m --permission-mode auto$(effort_flag grok)$(grok_access) --output-format streaming-json" ;;
  grok:effort)  echo "--reasoning-effort $m" ;;
  grok:thinks)  echo aloud ;;
  grok:install) echo "curl -fsSL https://x.ai/cli/unified/install.sh | bash  (any role; xAI's own Grok Build)" ;;

  # ---- kimi --------------------------------------------------------------
  # kimi REFUSES any model absent from config.toml's [models.*], even a real
  # alias (k3 / kimi-for-coding), so the configured list is the only truth.
  # `provider list --json` -> {"providers":{…},"models":{"<alias>":{…}}}; the
  # ALIASES are the keys of "models" (pretty-printed one per line at indent 4).
  # Logged out it prints "models":{} -> empty list -> probe blocks with /login.
  kimi:models)  ask_cli kimi provider list --json \
                  | sed -n '/"models"[[:space:]]*:/,/^  }/p' \
                  | sed -E -n 's/^    "([^"]+)"[[:space:]]*:.*/\1/p' ;;
  kimi:default) grep -iE '^[[:space:]]*default_model[[:space:]]*=' "$HOME/.kimi-code/config.toml" 2>/dev/null \
                  | head -1 | sed -E 's/.*"([^"]+)".*/\1/' ;;
  kimi:valid)   harness_spec kimi models | grep -qx "$m" ;;
  # -p runs one prompt and approves every action by itself; it refuses to run with -y.
  kimi:worker)  echo "$(fence .kimi-code "$m" "$t")kimi -p $t -m $m" ;;
  kimi:events)  echo "$(fence .kimi-code "$m" "$t")kimi --output-format stream-json -p $t -m $m" ;;
  kimi:install) echo "curl -fsSL https://code.kimi.com/kimi-code/install.sh | bash  (any role; then /login)" ;;

  # ---- claude ------------------------------------------------------------
  # Its command line has no list of models. These names always stand for the newest one
  # of a kind; a full id can be typed.
  claude:models)  ! command -v claude >/dev/null 2>&1 || printf 'opus\nsonnet\nhaiku\nfable\n' ;;
  claude:default) claude_default ;;
  claude:valid)   command -v claude >/dev/null 2>&1 ;;        # it takes any label
  claude:worker)  claude_run "$m" "$t" ;;
  claude:events)  claude_run "$m" "$t" " --output-format stream-json --verbose" ;;
  claude:effort)  echo "--effort $m" ;;
  claude:install) echo "curl -fsSL https://claude.ai/install.sh | bash  (the lead, or any role)" ;;

  # ---- unknown harness ---------------------------------------------------
  # Not in ALL_HARNESSES: best-effort so a user-typed CLI still does something
  # sane rather than failing cryptically.
  *:models)  : ;;
  *:default) : ;;
  *:valid)   command -v "$h" >/dev/null 2>&1 ;;
  *:worker)  echo "$h -p $t" ;;
  *:events|*:effort|*:thinks) : ;;
  *:install) echo "(no install hint registered)" ;;
  esac
}

# ---- facet accessors: the names the rest of arkestra calls. Each is a thin
# wrapper so call sites read intentionally and the registry stays the one
# place that knows per-CLI specifics.

# that CLI's own configured active model (empty if it has none)
default_for() { harness_spec "$1" default; }

# effort_flag <cli> [<model>] — for the worker command, with a space in front. A model
# whose name says how hard it thinks ("x:high", "X (High)") is left alone: agy refuses both.
effort_flag() {
  local f
  case "${2:-}" in *:off\'|*:minimal\'|*:low\'|*:medium\'|*:high\'|*:xhigh\'|*:max\'|*\(*\)\') return 0 ;; esac
  [ -z "$EFFORT" ] || { f=$(harness_spec "$1" effort "$EFFORT"); [ -z "$f" ] || printf ' %s' "$f"; }
}

# one callable model id per line, straight from the CLI; nothing invented
list_models_for() { harness_spec "$1" models; }

# is $2 callable for harness $1? An empty model is never valid.
valid_for() { [ -n "${2:-}" ] || return 1; harness_spec "$1" valid "$2"; }

# the headless one-task command for a dispatch (model/task are quoted here, once)
worker_cmd() {
  local harness="$1" model="$2" task="$3" m t
  m=$(shquote "$model"); t=$(shquote "$task")
  harness_spec "$harness" worker "$m" "$t"
}

# "how do I install this CLI" hint (used by install.sh)
install_hint_for() { harness_spec "$1" install; }

# ---- what a worker may not read ---------------------------------------
# A worker runs unsupervised and sends what it reads to its model. One was seen
# searching the transcripts of other agents, so keys, logins, histories and
# transcripts are off limits. Not the agents' whole folders: Grok takes instructions
# and skills from ~/.claude, Codex its own from ~/.codex.
# Codex and Grok have a sandbox that can do it, the others get one (fence).
# ARKESTRA_PRIVATE=show turns it off.
PRIVATE=".ssh .gnupg .aws .azure .kube .config/gcloud .netrc .git-credentials .password-store
  .zsh_history .bash_history .local/share/fish/fish_history
  .claude/projects .claude/file-history .claude/paste-cache .claude/uploads .claude/history.jsonl .claude/.credentials.json
  .codex/sessions .codex/archived_sessions .codex/history.jsonl .codex/auth.json
  .grok/sessions .grok/auth.json .gemini/oauth_creds.json .gemini/tmp
  .gemini/antigravity-cli/conversations .gemini/antigravity-cli/conversation_summaries.db
  .gemini/antigravity-cli/brain .gemini/antigravity-cli/history.jsonl .local/share/opencode
  .pi/agent/sessions .pi/agent/auth.json .omp/.env .omp/agent/.env .omp/agent/sessions .omp/agent/agent.db .reasonix/.env .reasonix/projects
  .dsh/.credentials.yaml .dsh/.env .dsh/sessions .dsh/storages
  .kimi-code/sessions .kimi-code/credentials .kimi-code/oauth .kimi-code/user-history"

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

# fence <folder> <model> <task> — what goes in front of a CLI that has no sandbox for this, so that it
# and all it starts cannot open private files. <folder> is the CLI's own, which it needs.
# macOS only: Linux would take bubblewrap, which was not tested.
fence() {
  local f part at rest home rules="" free top
  [ "${ARKESTRA_PRIVATE:-hide}" != show ] && [ -x /usr/bin/sandbox-exec ] || return 0
  home=$(real_path "$HOME")
  case "$home" in *[\"\\]*) return 0 ;; esac
  for f in $PRIVATE; do
    case "$f" in "$1"/*|"$1") continue ;; esac
    case "$2:$f" in *bedrock*:.aws|*vertex*:.config/gcloud) continue ;; esac      # such a model logs in there
    # a link anywhere on the way? Looking costs nothing, resolving each path would
    at="$HOME"; rest="$f/"; part=""
    while [ -n "$rest" ]; do
      at="$at/${rest%%/*}"; rest="${rest#*/}"
      if [ -L "$at" ]; then part=$(real_path "$HOME/$f"); break; fi
    done
    rules="$rules (subpath \"${part:-$home/$f}\")"
  done
  # ps has special rights, with which nothing starts in a sandbox; it opens no files. Swift
  # and Xcode bring a sandbox of their own, and one does not start inside another. The task
  # counts too: it may be to start such a project.
  free="(literal \"/bin/ps\")"; top=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
  case "$3$(git -C "$top" ls-files -co --exclude-standard -- '*Package.swift' '*.pbxproj' 2>/dev/null | head -n 1)" in
    *[Ss]wift*|*[Xx]code*|*.pbxproj*) free="$free (literal \"/usr/bin/sandbox-exec\")" ;;
  esac
  rules="(version 1)(allow default)(deny file-read* file-write*$rules)(allow process-exec (with no-sandbox) $free)"
  printf 'sandbox-exec -p %s ' "$(shquote "$rules")"
}

# codex_access — the flags for a Codex worker: write in the workspace, not outside, and
# do not read the above. Permission profiles are new in Codex, so this one is tried
# first (no model is called), with a file it has to hide. If it does not, or the user
# has set up access in Codex's settings, it is the plain sandbox.
codex_access() {
  local plain="-s workspace-write" conf="${CODEX_HOME:-$HOME/.codex}/config.toml"
  local f deny="" flags probe try i=0
  if [ "${ARKESTRA_PRIVATE:-hide}" = show ] \
     || grep -qE '^[[:space:]]*(\[?sandbox_workspace_write|\[?permissions|default_permissions)' "$conf" 2>/dev/null
  then echo "$plain"; return 0; fi
  case "$HOME" in *[\"\\]*) echo "$plain"; return 0 ;; esac      # would need escaping
  probe=$(mktemp "${TMPDIR:-/tmp}/arkestra.XXXXXX") || { echo "$plain"; return 0; }
  echo open > "$probe"
  for f in $PRIVATE; do deny="$deny\"$HOME/$f\"=\"deny\","; done
  deny="${deny%,}"
  flags="-c 'default_permissions=\"arkestra\"' -c 'permissions.arkestra.extends=\":workspace\"' -c"
  try=$(shquote "permissions.arkestra.filesystem={$deny,\"$probe\"=\"deny\"}")
  # shellcheck disable=SC2016  # $0 is for the sh in the sandbox
  try="codex sandbox $flags $try sh -c $(shquote 'cat "$0" 2>/dev/null || echo hidden') $(shquote "$probe")"
  eval "exec $try" > "$probe.out" 2>/dev/null </dev/null &
  while kill -0 "$!" 2>/dev/null && [ "$i" -lt 50 ]; do i=$((i+1)); sleep 0.1; done     # 0.03s, if it works
  kill "$!" 2>/dev/null || true
  if [ "$(cat "$probe.out")" = hidden ]
  then printf '%s %s\n' "$flags" "$(shquote "permissions.arkestra.filesystem={$deny}")"
  else echo "$plain"; fi
  rm -f "$probe" "$probe.out"
}

# codex_commits — for the Git Operator. Codex keeps .git closed even where it may write, and the
# network too, so it could neither commit nor push. A worktree has a folder of its own in
# there, which is closed separately.
codex_commits() {
  [ -n "${COMMITS:-}" ] || return 0
  local own all
  own=$(git rev-parse --absolute-git-dir 2>/dev/null) && all=$(cd "$(git rev-parse --git-common-dir)" && pwd -P) || return 0
  printf ' --add-dir %s' "$(shquote "$all")"
  [ "$own" = "$all" ] || printf ' --add-dir %s' "$(shquote "$own")"
  printf " -c 'sandbox_workspace_write.network_access=true'"
}

# codex_never — nobody can answer, so it should not ask, but do without. Until 0.170 that was
# what "codex exec" did by itself. What the user has set up about approvals stays.
codex_never() {
  grep -qE '^[[:space:]]*approval' "${CODEX_HOME:-$HOME/.codex}/config.toml" 2>/dev/null || printf " -c 'approval_policy=\"never\"'"
}

# grok_profile_drop — take our profile out of Grok's settings again (uninstall)
grok_profile_drop() {
  local f="${GROK_HOME:-$HOME/.grok}/sandbox.toml" rest
  grep -q '^# arkestra: keeps' "$f" 2>/dev/null || return 1
  rest=$(sed '/^# arkestra: keeps/,/^# arkestra: end/d' "$f")
  if [ -n "$rest" ]; then printf '%s\n' "$rest" > "$f"; else rm -f "$f"; fi
}

# grok_access — the same for Grok, which takes a profile only from its own settings
# folder, so ours is kept there. It changes nothing else about what Grok may do: its
# stricter profiles also block the caches that npm or go build in.
# macOS only: on Linux it needs bubblewrap and is untested. A sandbox the user has
# chosen for Grok stays.
grok_access() {
  local dir="${GROK_HOME:-$HOME/.grok}" f have want
  [ "${ARKESTRA_PRIVATE:-hide}" != show ] && [ -z "${GROK_SANDBOX:-}" ] \
    && [ "$(uname -s)" = Darwin ] && [ -d "$dir" ] || return 0
  if awk '/^[[:space:]]*\[/{s=/^[[:space:]]*\[sandbox\]/} s && /^[[:space:]]*profile[[:space:]]*=/{f=1} END{exit !f}' "$dir/config.toml" 2>/dev/null
  then return 0; fi
  grok --help 2>/dev/null | grep -q -- '--sandbox' || return 0
  want=$(
    printf '# arkestra: keeps its Grok workers out of private files. Written by arkestra; do not edit.\n'
    printf '[profiles.arkestra]\nextends = "devbox"\ndeny = ['
    for f in $PRIVATE; do [ "${f#.grok/}" != "$f" ] || printf '"~/%s", ' "$f"; done
    printf ']\n# arkestra: end'
  )
  f="$dir/sandbox.toml"
  have=$(sed -n '/^# arkestra: keeps/,/^# arkestra: end/p' "$f" 2>/dev/null || true)
  if [ "$have" != "$want" ]; then
    [ -n "$have" ] || printf "  ${GRAY}note: adding the profile 'arkestra' to %s, so that Grok workers cannot read private files${NC}\n" "$f" >&2
    grok_profile_drop || true
    { [ ! -s "$f" ] || echo; printf '%s\n' "$want"; } >> "$f" 2>/dev/null || return 0
  fi
  printf ' --sandbox arkestra'
}

# ---- multi-line default-model helpers (facets above delegate here) ----

# opencode's ACTIVE model = recent[0] in its state file (what the TUI launches
# with), NOT opencode.jsonc's "model" (a stale profile). Fall back to jsonc.
opencode_default() {
  local mj="${XDG_STATE_HOME:-$HOME/.local/state}/opencode/model.json"
  if [ -f "$mj" ]; then
    sed -E 's/.*"recent":\[\{"providerID":"([^"]+)","modelID":"([^"]+)".*/\1\/\2/' "$mj" 2>/dev/null | head -1
  else
    grep -iE '"model"[[:space:]]*:' "$HOME/.config/opencode/opencode.jsonc" 2>/dev/null \
      | head -1 | sed -E 's/.*"model"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/'
  fi
}

# opencode_flags — since version 2 the work is done by a background service that all opencode
# windows share. It goes on after the worker is gone, so ours gets a server of its own.
# Version 2 also has a new name for "do not ask".
opencode_flags() {
  local help; help=$(opencode run --help 2>/dev/null </dev/null || true)
  case "$help" in *--standalone*) printf ' --standalone' ;; esac
  case "$help" in *"--auto "*) printf ' --auto' ;; *) printf ' --dangerously-skip-permissions' ;; esac
}

omp_run() {  # <model> <task> [<more options>]
  printf '%somp -p%s --no-session --no-title --auto-approve --config %s --model %s%s -- %s\n' \
    "$(fence .omp "$1" "$2")" "${3:-}" "$(shquote "$(self_dir)/omp.yml")" "$1" "$(effort_flag omp "$1")" "$2"
}

dsh_run() {  # <model> <task> [<more options>]
  local go=""
  # dsh knows OpenCode Go, but not that it should use it. What the user has set up goes first.
  case "$1" in "'opencode-go/"*) grep -qs 'opencode-go' "${DSH_HOME:-$HOME/.dsh}/profiles/headless/cordis.patch.yml" || go="ARKESTRA_DSH_GO=1 " ;; esac
  printf '%sARKESTRA_DSH_MODEL=%s ARKESTRA_DSH_EFFORT=%s %sdsh headless --patch %s --permission-mode danger-full-access%s -- %s\n' \
    "$go" "$1" "$(effort_flag dsh "$1" | tr -d ' ')" "$(fence .dsh "$1" "$2")" "$(shquote "$(self_dir)/dsh.yml")" "${3:-}" "$2"
}

# claude_run <model> <task> [<more options>] — with "auto" a second model judges what is safe
# to run. What it would ask about is refused, and Claude is told that nobody can answer.
#   - No MCP servers: they include the mail, calendar and files that somebody connected to
#     their Claude account.
#   - Nothing in the background: the run would end before it does. arkestra has limits of
#     its own, so a command may take longer than Claude's two minutes.
#   - No saved session, so that old ones can stay closed to it (see PRIVATE).
claude_run() {
  local none="" box f
  case "$(claude --help 2>/dev/null </dev/null || true)" in *--permission-prompts*) none=" --permission-prompts none" ;; esac
  # Claude's own sandbox does not start inside another, and then no command would run at all
  box=$(fence .claude/.credentials.json "$1" "$2")
  for f in "$HOME/.claude/settings.json" .claude/settings.json .claude/settings.local.json; do
    if [ -f "$f" ] && tr -d ' \t\r\n' < "$f" | grep -q '"sandbox":{.*"enabled":true'; then box=""; fi
  done
  printf 'CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1 BASH_DEFAULT_TIMEOUT_MS=600000 %sclaude -p --model %s --permission-mode auto%s%s --strict-mcp-config --no-session-persistence%s -- %s\n' \
    "$box" "$1" "$none" "$(effort_flag claude)" "${3:-}" "$2"
}
# "default" is a name that Claude knows: what the account is set to
claude_default() {
  local m; m=$(sed -E -n 's/^[[:space:]]*"model"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' "$HOME/.claude/settings.json" 2>/dev/null | head -1)
  echo "${m:-default}"
}

# agy stores no user default, but logs the selected model label on each run.
# Read the newest cli log; fall back to "agy default".
# "agy default" stands for whatever agy is set to. It is no name that agy knows.
agy_model() { [ "$1" = "'agy default'" ] || printf ' --model %s' "$1"; effort_flag agy "$1"; }
agy_default() {
  local log; log=$(ls -t "$HOME/.gemini/antigravity-cli/log/"cli-*.log 2>/dev/null | head -1)
  if [ -n "$log" ]; then
    local m; m=$(grep -oE 'selected model override to backend: label="[^"]+"' "$log" 2>/dev/null \
      | tail -1 | sed -E 's/.*label="([^"]+)".*/\1/')
    [ -n "$m" ] && { echo "$m"; return; }
  fi
  echo "agy default"
}

# pi's configured default provider/model from ~/.pi/agent/settings.json
pi_default() {
  local s="$HOME/.pi/agent/settings.json"
  [ -f "$s" ] || { ask_cli pi --list-models | sed -n '2p' | awk '{print $1"/"$2}'; return; }
  local prov mdl
  prov=$(sed -E -n 's/.*"defaultProvider"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' "$s" | head -1)
  mdl=$(sed -E -n 's/.*"defaultModel"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' "$s" | head -1)
  [ -n "$mdl" ] || { ask_cli pi --list-models | sed -n '2p' | awk '{print $1"/"$2}'; return; }
  if [ -n "$prov" ]; then echo "$prov/$mdl"; else echo "$mdl"; fi
}

# ---- banner_for: a compact, fancy idle banner for a worker pane (no echoed cmd).
# Printed by spawn() via a cleared line so only the banner shows, not the command.
banner_for() {
  local role="$1" harness="$2" model="$3"
  printf '\033[38;5;8m┌─ \033[38;5;4m%s\033[38;5;8m · \033[38;5;6m%s\033[38;5;8m · %s\n│  \033[38;5;3midle\033[38;5;8m · orchestrator dispatches here\n└─\033[0m\n' \
    "$(role_name "$role")" "$harness" "$model"
}

# ---- run_banner: a styled header printed in the pane right before a dispatched
# task runs, so a human scanning panes instantly sees WHO is reasoning about WHAT.
# This is arkestra's own chrome (we own/style it); the worker's native output
# follows below it, in the CLI's own colors (preserved via the PTY wrapper). The
# task is truncated to one tidy line.
run_banner_for() {
  local role="$1" harness="$2" model="$3" task="$4"
  local t; t=$(printf '%s' "$task" | tr '\n' ' ' | clip 72)
  printf '\033[38;5;8m╭─ \033[1;38;5;2m▶ %s\033[0;38;5;8m · \033[38;5;6m%s\033[38;5;8m · %s\n│  \033[38;5;7m%s\033[38;5;8m\n╰─\033[0m\n' \
    "$(role_name "$role")" "$harness" "$model" "$t"
}

# ---- pty_wrap: emit a command that runs $1 (a shell command STRING) under a
# pseudo-TTY via script(1), teeing the raw typescript to $2. The PTY makes each
# CLI think it's interactive, so it keeps its native COLORS/formatting in the pane
# instead of falling back to the de-colored "piped" mode. script's flags differ by
# OS (BSD vs util-linux), so we branch. Exit code of the inner command propagates.
#   $1 = command string   $2 = raw-typescript file path (already shquoted by caller)
pty_wrap() {
  local cmd="$1" rawfile="$2"
  case "$(uname -s)" in
    Darwin|*BSD) echo "script -q $rawfile bash -c $(shquote "$cmd")" ;;   # BSD: file then command
    *)           echo "script -q -e -c $(shquote "$cmd") $rawfile" ;;     # util-linux: -e returns child code, -c command, file last
  esac
}

# =====================================================================
# THE STEP VIEW: what a worker does, as lines a person can follow
# =====================================================================
# Left to themselves the CLIs print too much (every line of every command) or
# nothing at all until they are done. Those that can report their work as JSON
# events are run that way instead, and render.jq turns the events into one line per
# step. The same events say how the run ended and whether a command is running,
# which no longer has to be guessed from the text in the pane.
#
#   <role>.events.jsonl  the events as the CLI sent them    <role>.err  its stderr
#   .view-<role>         names the CLI; only there while the last run uses this view

# render <view|result|state|now> <cli> <workspace>   — events on stdin
render() {
  jq -nRj --arg mode "$1" --arg cli "$2" --arg ws "$3" --argjson cols 80 --argjson color 0 \
    --arg role "" --arg model "" --arg task "" --arg app "" -f "$(self_dir)/render.jq"
}

# has_view <cli> — can its work be shown as steps here? Tried, not assumed: jq may be
# missing or too old, and then the CLI simply shows its own output.
has_view() {
  [ "${ARKESTRA_VIEW:-steps}" != raw ] && [ -n "$(harness_spec "$1" events m t)" ] || return 1
  [ "$(echo '{}' | render result "$1" / 2>/dev/null | head -1)" = fail ]
}

# out_of_service — did the run fail because of the service, and not over the task? Then
# somebody else can have the task. It goes by what the CLI says itself, never by what the
# agent says. Uses $ec $sum $cut and what the run left in $out.
# shellcheck disable=SC2154  # run_tools and view_script set what it uses
out_of_service() {
  [ "$ec" != 0 ] && [ "$ec" -lt 128 ] && [ -z "${cut:-}" ] || return 1
  case "$ec" in 126|127) return 0 ;; esac                        # there is no such program
  # A refusal names the command, and that can have any of the words below in it.
  case "$sum" in "${cli:-} is not installed") return 0 ;;
    "NOT DONE"*|UNFINISHED:*|EMPTY:*|"exit code "*|"permission required"*) return 1 ;; esac
  printf '%s\n' "$sum" | grep -qiE \
"(usage|rate|session|weekly|daily|hourly|monthly|spend(ing)?|request) ?-?limit|hit your .*limit|limit (reached|exceeded)|too many requests|quota|exhausted|credit|billing|balance|payment|subscription|expired|revoked\
|overloaded|capacity|unavailable|internal (server )?error|server error|bad gateway|gateway time|(status|error|code|http)[^0-9]{0,12}(40[1239]|429|5[0-9][0-9])([^0-9]|\$)|^(40[123]|429|5[0-9][0-9])([^0-9]|\$)\
|log(ged)? ?(in|out)([^a-z]|\$)|sign(ed)? ?(in|out)([^a-z]|\$)|unauthori[sz]ed|unauthenticated|authenticat|api.?key|credential|access token|forbidden\
|connect(ion|ing)?([^a-z]|\$)|econn|enotfound|network|timed out|timeout|disconnected|fetch failed|could not resolve\
|model.*(not (found|exist|available|supported|recognized)|unknown|no longer)|(unknown|no such|no) models?([^a-z]|\$)|no.adapter"
}

# What a CLI wrote to stderr before it died, without its call stack and the code around it,
# and the one line of that which says why.
no_stack() { grep -v -e '^ *$' -e '^Reading additional input' -e '^See log: ' -e '^  *at ' -e '^ *[0-9][0-9]* | ' -e '^ *\^ *$' | tail -n 5; }
reason() { awk 'tolower($0) ~ /^ *(error|fatal): / { e = $0 } { l = $0 } END { print (e != "" ? e : l) }'; }

# view_script <role> <task> — the part of a pane's program that runs the worker and
# shows its steps, after what run_tools prints. Leaves the exit code in $ec and the summary
# in $sum. No worker can wait for an answer: its input is empty.
# CHAIN says who may do the task. If the service of one fails, the next takes over: at once,
# in the same pane, and still within the same run. The Git Operator hands over only what it
# has not begun, as nobody could tell how far a commit or push had got.
#   .down              whose service failed, and when      .switched-<role>  the same as facts
#   .who-<role>        who has the task now, if it is not the one the pane stands for
view_script() {
  local role="$1" task="$2" n=0 cli own model t EFFORT
  printf 'jq=%s\nprogram=%s\ntask=%s\n' \
    "$(shquote "$(command -v jq)")" "$(shquote "$(self_dir)/render.jq")" "$(shquote "$task")"
  t=$(compose_task "$role" "$task")
  while read -r cli own model <&3; do
    [ "$n" = 0 ] || has_view "$cli" || continue
    n=$((n+1)); EFFORT="${own#-}"
    [ "$n" != 2 ] || ! writes "$role" || [ "$role" = git ] || t="Another agent had this task before you. It was cut off, as its service failed, and may have changed files already: look at git status and git diff first, and go on from there.

$t"
    printf 'cli_%s=%s own_%s=%s model_%s=%s\nworker_%s() {\n%s\n}\n' "$n" "$cli" "$n" "$(shquote "$own")" "$n" "$(shquote "$model")" \
      "$n" "$(harness_spec "$cli" events "$(shquote "$model")" "$(shquote "$t")")"
  done 3<<EOF
$CHAIN
EOF
  printf 'count=%s\n' "$n"
  cat <<'EOF'
render() {
  "$jq" -nRj --unbuffered --arg mode "$1" --arg cli "$cli" --arg ws "$ws" --argjson cols "$cols" \
    --argjson color "$color" --arg role "$name" --arg model "$model" --arg task "$task" \
    --arg app "${app:-}" -f "$program"
}
plain() { sed "s/$(printf '\033')\[[0-9;?]*[a-zA-Z]//g" | tr -d '\000-\010\013-\037\177'; }

n=1
while :; do
eval "cli=\$cli_$n model=\$model_$n"
# Ctrl-C is for the worker: the view lives on to show how it ended. And if the view
# itself breaks, the worker must not notice.
beside "$out/$role.out.raw" & clock=$!
"worker_$n" </dev/null 2>"$out/$role.err" | (
  trap '' INT
  tee "$out/$role.events.jsonl" \
    | { render view || { echo "  (the view broke off; the worker goes on)"; cat >/dev/null; }; } \
    | tee -a "$out/$role.out.raw"
)
ec=${PIPESTATUS[0]}
kill "$clock" 2>/dev/null; wait "$clock" 2>/dev/null

result=$(render result < "$out/$role.events.jsonl" 2>/dev/null) || result=fail
sum=$(printf '%s\n' "$result" | sed -n 2p)
ran=$(printf '%s\n' "$result" | sed -n 3p)
printf '%s\n' "$result" | sed -n 4p > "$out/.tokens-$role"
printf '%s\n' "$result" | sed 1,4d > "$out/$role.answer.md"
case "$ec:$result" in
  0:ok*) : ;;
  0:*)   ec=1 ;;                                   # it says so itself, or never answered
  *:ok*) sum="exit code $ec after: $sum"; printf '  exit code %s\n' "$ec" | tee -a "$out/$role.out.raw" ;;
esac
if [ -z "$sum" ]; then                             # it died without a word: stderr has the reason
  why=$(plain < "$out/$role.err" | no_stack)
  [ -z "$why" ] || printf '%s\n' "$why" | sed 's/^/  /' | tee -a "$out/$role.out.raw"
  sum=$(printf '%s\n' "$why" | reason)
  [ -n "$sum" ] || sum="the worker stopped before it was finished"
fi
# what starts it (a sandbox, a pipe) says so in its own words, and with an exit code of its own
[ "$ec" = 0 ] || command -v "$cli" >/dev/null 2>&1 || sum="$cli is not installed"
printf '%s\n' "$sum" > "$out/.sum-$role"

out_of_service || break
why=$(printf '%s' "$sum" | tr '\n\t' '  ' | clip 160)
printf '%s\t%s\t%s\t%s\n' "$(date +%s)" "$cli" "$model" "$why" >> "$out/.down"
[ "$n" -lt "$count" ] || break
if [ "$role" = git ] && [ -n "$(render now < "$out/$role.events.jsonl" 2>/dev/null)" ]; then
  echo "switched: to nobody, as $cli had already begun; see what is committed before you go on" >> "$out/.switched-$role"; break
fi
from=$cli; n=$((n+1)); eval "cli=\$cli_$n model=\$model_$n own=\$own_$n"
echo "switched: to $cli · $model, as $from failed: $why" >> "$out/.switched-$role"
printf '\n  %s cannot go on. %s takes over.\n\n' "$from" "$cli" | tee -a "$out/$role.out.raw"
# what the first one left running must not go on beside the next
end_procs "$role" "$out" "$$"; proc_line "$$" > "$out/.procs-$role"
printf '%s\n%s\n%s\n' "$cli" "$model" "${own#-}" > "$out/.who-$role"
echo "$cli" > "$out/.view-$role"
[ -z "${app:-}" ] || { say idle "$title"; app=$cli; say working "$title"; }
done
EOF
}

# new_view <role> <out> [<cli>] — forget the last run's working files, and note whether
# the next one shows its steps. (The result, .done and .out, is the caller's to drop,
# once it is certain that there will be a next one.)
new_view() {
  local f
  for f in "$1".out.raw "$1".err "$1".events.jsonl "$1".answer.md "$1".check ".sum-$1" ".view-$1" ".facts-$1" ".checking-$1" ".tokens-$1" ".switched-$1" ".who-$1" ".changed-$1"
  do rm -f "${2:?}/$f"; done
  [ -z "${3:-}" ] || printf '%s\n' "$3" > "$2/.view-$1"
  [ -z "$SWITCHED" ] || { echo "switched: $SWITCHED" > "$2/.switched-$1"; first_of_chain > "$2/.who-$1"; }
}
# first_of_chain — its CLI, model and effort, a line each, as in .who-<role>
first_of_chain() {
  local cli own model
  read -r cli own model <<EOF
$CHAIN
EOF
  printf '%s\n%s\n%s\n' "$cli" "$model" "${own#-}"
}

# view_collect <role> <out> — the steps as plain text, without arkestra's header
view_collect() {
  local esc; esc=$(printf '\033')
  LC_ALL=C sed -e "s/$esc\[[0-9;?]*[a-zA-Z]//g" -e "s/$esc\][^$esc]*${esc}[\\]//g" "$2/$1.out.raw" 2>/dev/null \
    | sed '1,/^╰─$/d' > "$2/$1.out"
}

# =====================================================================
# WHAT REALLY HAPPENED: files, commits, the check
# =====================================================================
# A worker's summary is its own word. What the script can find out itself is added to the
# result, a line each, for the lead and for whoever looks at the pane:
#
#   switched   who took over, if the service of the one before failed (see view_script)
#   changed    the files that are different now, with line counts. From two pictures of
#              the working tree, so edits made through the shell count as well
#   committed  the commits made since (git role)
#   check      how `dispatch --check "<command>"` went. If it fails, so has the run
#   ran        the tests and builds that the worker ran by itself, if its events tell
#
#   .facts-<role>     these lines          .tree-<role>/  the picture from before
#   .checking-<role>  the check, while it runs            <role>.check  what it printed
#
# From tree_add to wrap_up the functions are also copied into the pane's program.

# tree_add <role> <out> <seconds> — take a picture of all files, as git would commit them,
# and print its tree id. Index and objects are arkestra's own: the repository does not
# notice. It takes some hundredths of a second. With gigabytes of new files it takes
# longer than anybody wants to wait, and then there is none.
tree_add() {
  local t="$2/.tree-$1" n=0 p
  (
    export GIT_INDEX_FILE="$t/index" GIT_OBJECT_DIRECTORY="$t/objects" GIT_OPTIONAL_LOCKS=0
    GIT_ALTERNATE_OBJECT_DIRECTORIES=$(cat "$t/repo"); export GIT_ALTERNATE_OBJECT_DIRECTORIES
    cd "${2%/.agent-out}" || exit 1
    git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c core.looseCompression=0 \
      add -A --ignore-errors -- . ':(exclude).agent-out' ':(exclude).worktrees' >/dev/null 2>&1 </dev/null & p=$!
    while kill -0 "$p" 2>/dev/null; do
      n=$((n+1)); [ "$n" -le $(( $3 * 50 )) ] || { kill "$p"; exit 1; }
      sleep 0.02
    done
    git write-tree 2>/dev/null
  )
}

# tree_before <role> <out> — remember how things are before the run (for writers only)
tree_before() {
  local t="${2:?}/.tree-$1" ws="${2%/.agent-out}"
  rm -rf "$t"
  writes "$1" || return 0
  mkdir -p "$t/objects"
  git -C "$ws" rev-parse -q --verify HEAD > "$t/head" 2>/dev/null || true
  ( cd "$ws" && cd "$(git rev-parse --git-path objects)" && pwd ) > "$t/repo" 2>/dev/null || return 0
  cp "$(git -C "$ws" rev-parse --absolute-git-dir)/index" "$t/index" 2>/dev/null || true
  tree_add "$1" "$2" 5 > "$t/before" 2>/dev/null || rm -f "$t/before"
}

# tree_changes <role> <out> — "2 files +41 -3: a.js +40 -3, b.js +1", or "no files".
# Nothing, if nobody can say. All of them are in .changed-<role>, as "<added> <removed> <file>".
tree_changes() {
  local t="$2/.tree-$1" now
  rm -f "$2/.changed-$1"
  [ "$1" != git ] && [ -s "$t/before" ] && now=$(tree_add "$1" "$2" 20) && [ -n "$now" ] || return 0
  GIT_OBJECT_DIRECTORY="$t/objects" GIT_ALTERNATE_OBJECT_DIRECTORIES=$(cat "$t/repo") \
    git -C "${2%/.agent-out}" -c core.quotePath=false diff --no-ext-diff --no-renames --numstat "$(cat "$t/before")" "$now" 2>/dev/null \
    | list="$2/.changed-$1" awk -F '\t' '
        function c(a, d) { return (a > 0 ? " +" a : "") (d > 0 ? " -" d : "") }
        { n++; a += $1; d += $2; if (n <= 2000) print $1 + 0, $2 + 0, $3 > ENVIRON["list"]; if (n <= 8) l = l (n > 1 ? ", " : "") $3 c($1, $2) }
        END { if (!n) print "no files"
              else print n " file" (n > 1 ? "s" : "") c(a, d) ": " l (n > 8 ? ", and " n - 8 " more" : "") }'
}

# commits_since <role> <out> — how many the git role made
commits_since() {
  local h; h=$(cat "$2/.tree-$1/head" 2>/dev/null)
  [ "$1" = git ] && [ -n "$h" ] || return 0
  h=$(git -C "${2%/.agent-out}" rev-list --count "$h..HEAD" 2>/dev/null) || return 0
  if [ "$h" = 0 ]; then echo nothing; elif [ "$h" = 1 ]; then echo "1 commit"; else echo "$h commits"; fi
}

# facts <role> <out> — the lines that need no worker and no pane. The watchdog writes
# them if a run did not come to its own end: what did it leave behind?
facts() {
  local w; [ ! -s "$2/.switched-$1" ] || cat "$2/.switched-$1"
  w=$(tree_changes "$1" "$2"); [ -z "$w" ] || echo "changed: $w"
  w=$(commits_since "$1" "$2"); [ -z "$w" ] || echo "committed: $w"
}

took() { if [ "$1" -lt 60 ]; then echo "${1}s"; else echo "$(( $1 / 60 ))m $(( $1 % 60 ))s"; fi; }

# valid — drops bytes that are no UTF-8. clip <n> — the first n characters: cut counts bytes
# where no locale is set, and would leave half a character.
valid() { iconv -c -f UTF-8 -t UTF-8 2>/dev/null || true; }
clip() { cut -c "1-$1" | valid; }

# beside <file> — a clock next to a step that takes long, so that a pane at work does not
# look stuck. It is drawn in one place, where the result will be, whenever nothing has
# been added to <file> for a while. The view wipes it before it goes on.
# shellcheck disable=SC2154  # run_tools sets what it uses
beside() {
  local size="" last="" now since text
  [ "$color" = 1 ] && [ -t 1 ] || return 0
  since=$(date +%s)
  while sleep 2 >/dev/null 2>&1; do
    now=$(date +%s); text=$(took $((now - since)))
    size=$(wc -c < "$1" 2>/dev/null)      # right before it is drawn, or it might be too late
    if [ "$size" != "$last" ]; then last="$size"; since="$now"; continue; fi
    [ $((now - since)) -lt 10 ] \
      || printf '\0337\033[%sG\033[38;5;8m%s\033[0m\0338' "$((${cols:-80} - 13))" "$text"
  done
}

# wrap_up — how every run's program ends. Finds the facts and shows them, and runs the
# check. Uses $role $out $ws $check $ec $ran; a failed check makes $ec 1.
# shellcheck disable=SC2154  # run_tools sets what it uses
wrap_up() {
  local f="$out/.facts-$role" line t0 rc=0 why pid
  # after Ctrl-C, or if another signal ended the worker
  if [ -n "${cut:-}" ] || [ "$ec" -ge 128 ]; then end_procs "$role" "$out" "$$"; fi
  facts "$role" "$out" > "$f"
  if [ -n "${ran:-}" ]; then echo "ran: $ran" >> "$f"
  elif [ -z "$check" ] && [ -f "$out/.view-$role" ] && [ "$ec" = 0 ] && grep -q '^changed: [0-9]' "$f"; then
    echo "ran: no test, build or lint that arkestra could see" >> "$f"
  fi
  show() {  # <what> <text> <color>
    local w="$1" l
    printf '%s\n' "$2" | fold -s -w "$((cols - 13))" | while IFS= read -r l; do
      if [ "$color" = 1 ]; then printf '  \033[38;5;8m%-9s\033[0m \033[%sm%s\033[0m\n' "$w" "$3" "$l"
      else printf '  %-9s %s\n' "$w" "$l"; fi
      w=""
    done | keep
  }
  keep() { if [ -f "$out/.view-$role" ]; then tee -a "$out/$role.out.raw"; else cat; fi; }
  # where only the pane has the worker's output, rex_collect cuts it off here
  if [ ! -f "$out/.view-$role" ] && { [ -s "$f" ] || [ -n "$check" ]; }; then echo "  ── after the run"; fi
  while IFS= read -r line; do
    case "$line" in ran:*) continue ;; esac                      # the card has it already
    show "${line%%: *}" "${line#*: }" 0
  done < "$f"
  [ -n "$check" ] && [ "$ec" = 0 ] || return 0

  if [ -n "${app:-}" ]; then say working "$name: $check"; fi
  printf '%s\n' "$check" > "$out/.checking-$role"
  : > "$out/$role.check"
  t0=$(date +%s); pid=""
  if [ "$color" = 1 ]; then printf '  \033[38;5;8mcheck\033[0m     %s' "$(printf '%s' "$check" | tr '\n' ' ' | clip "$((cols - 30))")"
                            beside "$out/.checking-$role" & pid=$!; fi
  ( cd "$ws" && exec bash -c "$check" ) > "$out/$role.check" 2>&1 </dev/null || rc=$?
  [ -z "$pid" ] || { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; printf '\r\033[K'; }
  t0=$(took $(( $(date +%s) - t0 )))
  if [ "$rc" = 0 ]; then
    show check "$check: ok, $t0" "38;5;2"; echo "check: ok, $check" >> "$f"
  else
    ec=1
    show check "$check: exit $rc, $t0" "38;5;1"
    # what it printed, without the code and the call stack that some tools show around an error
    line=$(sed "s/$(printf '\033')\[[0-9;?]*[a-zA-Z]//g" "$out/$role.check" | tr -d '\000-\010\013-\037\177' \
      | grep -vE '^[[:space:]]*($|(at|throw|import|export|const|let|var|function|return|if|//|#)[ (]|[]^~{}();|]+[[:space:]]*$)')
    printf '%s\n' "$line" | tail -n 6 | clip "$((cols - 12))" | sed 's/^/            /' | keep
    why=$(printf '%s\n' "$line" | grep -iE 'error|fail|assert|not ok|cannot|not found|no such|panic|undefined' | head -n 1)
    [ -n "$why" ] || why=$(printf '%s\n' "$line" | tail -n 1)
    echo "check: FAILED, $check: exit $rc${why:+: $(printf '%s' "$why" | sed 's/^[[:space:]]*//' | clip 160)}" >> "$f"
  fi
  rm -f "$out/.checking-$role"
}

# run_tools <role> <out> <check> — the first part of a pane's program: its settings, and
# the functions above
run_tools() {
  printf 'role=%s name=%s out=%s\nws=%s\ncheck=%s\n' "$(shquote "$1")" "$(shquote "$(role_name "$1")")" "$(shquote "$2")" "$(shquote "${2%/.agent-out}")" "$(shquote "$3")"
  cat <<'EOF'
size=$(stty size 2>/dev/null) || size=80
cols=${size#* }
case "$cols" in ''|*[!0-9]*) cols=80 ;; esac
[ "$cols" -ge 40 ] || cols=40
[ "$cols" -le 100 ] || cols=100
if [ -n "${NO_COLOR:-}" ]; then color=0; else color=1; fi
EOF
  declare -f valid clip writes tree_add tree_changes commits_since facts took beside no_stack reason out_of_service wrap_up put_result procs proc_line note_procs end_procs
  # shellcheck disable=SC2016  # for the program, not for us
  echo 'proc_line "$$" > "$out/.procs-$role"'
}

# ---- telling a hang from work, for both multiplexers ------------------
# limits <role> <out> — how long this run may be silent, in seconds:
#   L_STALL  then it counts as hung      L_LATE  enough once it is past the cap
#   L_SOON   time to look whether it sits at a prompt
# Most CLIs show nothing while the model thinks, some nothing until they are done, so
# for them silence is normal and only a long one means anything.
limits() {
  local cli; cli=$(cat "$2/.view-$1" 2>/dev/null || true)
  if [ -n "${ARKESTRA_STALL:-}" ]; then L_STALL="$ARKESTRA_STALL"; L_LATE=$(( L_STALL / 2 ))
  elif [ -n "$cli" ] && [ -n "$(harness_spec "$cli" thinks)" ]; then L_STALL=90; L_LATE=45
  else L_STALL=600; L_LATE=600; fi
  [ "$L_LATE" -ge 1 ] || L_LATE=1
  L_SOON=90; [ "$L_STALL" -ge 90 ] || L_SOON="$L_STALL"
}

# =====================================================================
# ENDING A RUN FOR GOOD
# =====================================================================
# A worker that was cut off must not go on: the lead may send the next one right away.
# Closing its pane, or Ctrl-C there, is not enough. Many CLIs run their commands in a
# process group of their own, which the terminal's signals do not reach. So while a run
# works, its watchdog keeps a list of all that runs below the pane's program, in
# .procs-<role>, and whatever is left of it then is ended. A run that ends by itself keeps
# its background jobs.

# procs <list> [<pid>] — what of that list still runs, and everything below it, as lines
# "pid start-time". By the time we know them from strangers that got the same number
# later. Leaves out <pid> and what is only below that: the one who asks.
procs() {
  TZ=UTC0 LC_ALL=C ps -ax -o pid= -o ppid= -o stat= -o lstart= 2>/dev/null | awk -v me="${2:-0}" '
    NR == FNR { p = $1; $1 = ""; seed[p] = $0; next }
    $3 !~ /^Z/ { p = $1; up[p] = $2; $1 = $2 = $3 = ""; sub(/^  /, ""); born[p] = $0 }
    END { for (p in seed) if (p != me && (p in up) && born[p] == seed[p]) live[p]
          do { more = 0
               for (p in up) if (p != me && !(p in live) && (up[p] in live)) { live[p]; more = 1 }
          } while (more)
          for (p in live) print p born[p] }' "$1" - 2>/dev/null
}
# proc_line <pid> — how a process is written on such a list. A run's program begins with it.
proc_line() { TZ=UTC0 LC_ALL=C ps -o pid= -o lstart= -p "$1" 2>/dev/null | awk '{ $1 = $1; print }'; }
# note_procs <role> <out> — bring the list up to date
note_procs() {
  local f="$2/.procs-$1" now
  now=$(procs "$f") || return 0
  [ -n "$now" ] && printf '%s\n' "$now" > "$f.tmp" || return 0
  # not if the run ended in the meantime, and took its list away
  if [ -f "$f" ]; then mv -f "$f.tmp" "$f"; else rm -f "$f.tmp"; fi
}
# end_procs <role> <out> [<pid>] — end what is left: ask first, and two seconds later insist
end_procs() {
  local f="$2/.procs-$1" sig i left=""
  [ -s "$f" ] || return 0
  [ -n "${3:-}" ] || note_procs "$1" "$2"
  for sig in TERM KILL; do
    i=0
    while [ "$i" -lt 20 ]; do
      left=$(procs "$f" "${3:-}" | cut -d ' ' -f 1); [ -n "$left" ] || break 2
      # shellcheck disable=SC2086
      [ "$i" -gt 0 ] || kill "-$sig" $left 2>/dev/null || true
      i=$((i+1)); sleep 0.1
    done
  done
  rm -f "$f"
}
# end_team_procs <out> — the same for all roles of a team that is stopped. Its watchdogs
# stand down first: without a current run there is nothing to report.
end_team_procs() {
  local role p=""
  rm -f "${1:?}"/.block-* "${1:?}"/.current-*
  # what has a result has ended by itself, and may leave a server running
  for role in $PRIORITY; do [ -f "$1/$role.done" ] || { end_procs "$role" "$1" & p="$p $!"; }; done
  # shellcheck disable=SC2086
  [ -z "$p" ] || wait $p || true
}

# in_flight <role> <out> — the command that is running right now, if the worker says so,
# or the check after it
in_flight() {
  if [ -f "$2/.checking-$1" ]; then cat "$2/.checking-$1" 2>/dev/null || true; return 0; fi
  local cli; cli=$(cat "$2/.view-$1" 2>/dev/null) || return 0
  render state "$cli" "${2%/.agent-out}" < "$2/$1.events.jsonl" 2>/dev/null || true
}

# hang_verdict <role> <out> <seconds silent> <1 if past the cap> — why this run should be
# ended, or status 1 to leave it alone. A running command is work, however quiet it
# is: a test suite says nothing for minutes. It has a limit of its own.
hang_verdict() {
  local quiet="$3" doing limit="$L_STALL" late="$L_LATE"
  [ "$quiet" -ge "$L_STALL" ] || { [ "$4" = 1 ] && [ "$quiet" -ge "$L_LATE" ]; } || return 1
  doing=$(in_flight "$1" "$2")
  # Look again: if a long command ended after its silence was measured, nothing is running
  # now, and by the short limit a healthy worker would seem to hang.
  if [ -f "$2/$1.done" ] || { [ -n "${5:-}" ] && [ "$(size_of "$2/$1.events.jsonl")" != "$5" ]; }; then return 1; fi
  if [ -n "$doing" ]; then
    limit="${ARKESTRA_COMMAND:-600}"; [ "$limit" -ge "$L_STALL" ] || limit="$L_STALL"
    late="$limit"
  fi
  if [ "$quiet" -ge "$limit" ]; then
    if [ -n "$doing" ]; then echo "STALL: no result for ${quiet}s from: $doing"
    else echo "STALL: no sign of life for ${quiet}s (worker hung)"; fi
  elif [ "$4" = 1 ] && [ "$quiet" -ge "$late" ]; then
    echo "TIMEOUT: exceeded ${ARKESTRA_TIMEOUT:-300}s cap and quiet ${quiet}s (worker wedged)"
  else return 1; fi
}
size_of() { wc -c < "$1" 2>/dev/null | tr -d ' ' || true; }
EMPTY_RUN="EMPTY: the worker ended without an answer"

# ---- order a want-list by PRIORITY, drop unused, no gaps ----
order_roles() { local want=" $* " out=""; for p in $PRIORITY; do
  case "$want" in *" $p "*) out="$out $p";; esac; done; echo $out; }

# =====================================================================
# PRE-FLIGHT PROBE: resolve + validate + show + confirm. Returns nonzero
# (and prints fixes) if any role is unavailable -> caller must not launch.
# Populates RESOLVED_<role>=model on success, and TEAM with the roles.
# With ANY_TEAM=1 nobody has asked for these roles by name. Then one that is not available is
# left out, and only a team of nobody is refused.
# =====================================================================
ANY_TEAM=0 TEAM=""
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
      eval "RESOLVED_$r=\"\$model\""; eval "RESOLVED_H_$r=\"\$harness\""; TEAM="$TEAM${TEAM:+ }$r"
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

# team_in <workspace> — the name of the team that is running there now, if there is one
team_in() {
  local ws="$1" name=""
  if [ -f "$ws/.agent-out/REX" ]; then
    # in a subshell: this may be another Rex server than the one chosen for the launch
    name=$( { rex_load_team "$ws/.agent-out" && rex_label "$REX_SES"; } 2>/dev/null ) || name=""
  fi
  [ -n "$name" ] || name=$(tmux list-sessions -F '#{session_name}:#{@arkestra_workspace}' 2>/dev/null \
    | awk -v w="$ws" '{i=index($0, ":")} substr($0, i+1)==w {print substr($0, 1, i-1); exit}' || true)
  printf '%s' "$name"
}

# =====================================================================
# WORKSPACE: where the team works
# =====================================================================
# All workers of a team share ONE folder: the current checkout, on this or on another branch,
# or a worktree of the team's own. That one is .worktrees/<team> in the main checkout, on the
# branch agents/<team>. What git keeps about a worktree is deleted along with it, so our note
# about it is kept there too, in the file "arkestra":
#   branch   agents/<team>
#   base     the branch it was made from; empty if there was none (a detached HEAD)
#   start    the commit it was made from

# main_checkout <repo> — the checkout that all worktrees of a repository belong to. A team's
# worktree has to be there: inside another worktree it would be deleted along with that one.
# Git lists it first, but for a submodule that is a folder in .git, and a bare one has none.
main_checkout() {
  local first; first=$(git -C "$1" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
  if [ -n "$first" ] && [ "$(git -C "$first" rev-parse --show-toplevel 2>/dev/null || true)" = "$first" ]
  then printf '%s\n' "$first"; else printf '%s\n' "$1"; fi
}

# tree_top <folder> — the folder if git knows it as a checkout of its own. A worktree whose .git
# file is gone looks like a plain folder of the main checkout, and git would answer for that.
tree_top() { [ "$(git -C "$1" rev-parse --show-toplevel 2>/dev/null || true)" = "$(canonical_dir "$1")" ]; }
tree_note() { printf '%s/arkestra' "$(git -C "$1" rev-parse --absolute-git-dir 2>/dev/null)"; }
tree_field() {  # workspace  branch|base|start
  if tree_top "$1"; then sed -n "s/^$2=//p" "$(tree_note "$1")" 2>/dev/null || true; fi
}

# own_tree <folder> — is it a worktree that arkestra made? (agents-<number>: before there were notes)
own_tree() {
  case "$1" in */.worktrees/*) : ;; *) return 1 ;; esac
  [ -d "$1" ] || return 1
  case "${1##*/}" in agents-*) return 0 ;; esac
  ! tree_top "$1" || [ -f "$(tree_note "$1")" ]
}
tree_branch() {
  local b; b=$(tree_field "$1" branch)
  printf '%s\n' "${b:-agents/${1##*/agents-}}"
}

# own_trees <repo> — all of them, one per line
own_trees() {
  local root d last=""
  for root in "$(main_checkout "$1")" "$1"; do
    [ "$root" != "$last" ] || continue
    last="$root"
    for d in "$root"/.worktrees/*; do
      if [ -e "$d/.git" ] && own_tree "$d"; then printf '%s\n' "$d"; fi
    done
  done
}

# open_branches <repo> — each branch that is open in a checkout, a tab, and that folder. Git lets
# a branch be open only once.   branch_home <repo> <branch> — that folder for one of them
open_branches() {
  git -C "$1" worktree list --porcelain 2>/dev/null \
    | awk '/^worktree /{p=substr($0,10)} sub(/^branch refs\/heads\//, "") {print $0 "\t" p}'
}
branch_home() { open_branches "$1" | awk -F '\t' -v b="$2" '$1==b && !n++ {print $2}'; }

changes_in() { git -C "$1" status --porcelain --untracked-files=normal 2>/dev/null | grep -c . || true; }

# pick_workspace <repo> — ask where the team should work. Echoes what was chosen, for
# make_workspace: "here", "new", "branch <name>", or a folder. Nothing is made or switched
# yet, as the launch can still be cancelled.
pick_workspace() {
  local repo="$1" cur label opts b home homes busy pick n d
  cur=$(git -C "$repo" symbolic-ref -q --short HEAD 2>/dev/null || true)
  label="${cur:-detached $(git -C "$repo" rev-parse --short HEAD 2>/dev/null || echo HEAD)}"
  ui_title "workspace" "all workers share one tree"
  d=$(left_trees "$repo")
  [ -z "$d" ] || printf "  ${YELLOW}!${NC} left by teams that no longer run: ${B}%s${NC}\n    ${DIM}to go on with one: %s restore, in that folder · to finish it: %s stop${NC}\n" \
    "$(printf '%s\n' "$d" | sed 's|.*/|.worktrees/|' | some_of)" "$INVOKE" "$INVOKE" >&2

  opts=$(printf '● %s  (current)\n' "$label")
  homes=" $(open_branches "$repo" | cut -f 1 | tr '\n' ' ')"      # once, as there may be hundreds of branches
  for b in $(git -C "$repo" for-each-ref --format='%(refname:short)' refs/heads 2>/dev/null); do
    [ "$b" != "$cur" ] || continue
    home=""
    case "$homes" in *" $b "*) home=$(branch_home "$repo" "$b") ;; esac
    if [ -n "$home" ] && [ -d "$home" ]; then
      # one of a team's own is not offered, nor one where a team is at work
      if own_tree "$home" || [ -n "$(team_in "$home")" ]; then continue; fi
      opts="$opts
○ $b  (open in $(short_path "$home"))"
    else opts="$opts
○ $b"; fi
  done
  n=$(changes_in "$repo")
  b="+ new worktree off $label"
  [ "$n" = 0 ] || b="$b  (without what is not committed here: $(count_of "$n" file))"
  opts=$(printf '%s\n%s' "$opts" "$b")

  # Two teams in one checkout would share .agent-out, so the first lead's tasks would go
  # to the second team's workers, and picking a branch would switch it under a team at work.
  busy=$(team_in "$repo")
  if [ -n "$busy" ]; then
    printf "  ${YELLOW}!${NC} team ${B}%s${NC} works in this checkout, so this one needs a tree of its own\n    ${DIM}(if something of it was closed: %s restore)${NC}\n" "$busy" "$INVOKE" >&2
    opts="$b"
  elif [ -s "$repo/.agent-out/PANES.md" ]; then
    printf "  ${YELLOW}!${NC} the last team here has left its files. To go on with it instead: ${B}%s restore${NC}\n" "$INVOKE" >&2
  fi
  pick=$(ui_choose "where should the team work?" "$opts")
  [ -n "$pick" ] || [ -z "$busy" ] || die "no worktree picked — nothing launched ($INVOKE stop ends '$busy')"
  case "$pick" in
    ""|*"(current)") echo here ;;                             # default = current
    "+ new worktree"*) echo new ;;
    *) b="${pick#○ }"; b="${b%% *}"                           # from the list, or typed
       git -C "$repo" show-ref -q --verify "refs/heads/$b" || die "there is no branch '$b' — nothing launched"
       home=$(branch_home "$repo" "$b")
       if [ -d "$home" ] && [ "$home" != "$repo" ]; then printf '%s\n' "$home"
       elif [ "$b" = "$cur" ]; then echo here; else printf 'branch %s\n' "$b"; fi ;;
  esac
}

# make_workspace <choice> <repo> <team> — now do it. Sets WORK, the folder where the team works,
# and WORK_ROOT, the checkout that it belongs to.
WORK="" WORK_ROOT="" FRESH=""
make_workspace() {
  WORK="$2" WORK_ROOT="$2"
  case "$1" in
    here) : ;;
    new)  WORK=$(new_tree "$2" "$3") || exit $?
          WORK_ROOT=$(main_checkout "$2"); FRESH="$WORK" ;;
    branch\ *)
      # a worktree whose folder is gone does not count as the place where it is open
      git -C "$2" checkout -q --ignore-other-worktrees "${1#branch }" >&2 || die "checkout '${1#branch }' failed"
      ui_ok "checked out ${1#branch }" ;;
    *)    WORK="$1" WORK_ROOT="$1"; ui_ok "the team works in $(short_path "$1")" ;;
  esac
}
# drop_fresh — the launch did not get to its end: then a worktree made for it goes again
drop_fresh() {
  [ -n "$FRESH" ] && [ -z "$(team_in "$FRESH")" ] || return 0
  cleanup_team "$WORK_ROOT" "$FRESH" 1 0 0 </dev/null >/dev/null 2>&1 || true
}

# new_tree <repo> <team> — make a worktree for the team, off what is checked out in <repo>, and
# echo its folder. A team without a name of its own has a number: that one becomes team-<number>.
new_tree() {
  local repo="$1" root base start name slug n=1 ws
  root=$(main_checkout "$repo"); ignore_scratch "$root"
  base=$(git -C "$repo" symbolic-ref -q --short HEAD 2>/dev/null || true)
  start=$(git -C "$repo" rev-parse -q --verify HEAD 2>/dev/null) || die "a worktree starts from a commit, and there is none yet — nothing launched"
  slug=$(printf '%s' "$2" | LC_ALL=C tr -c 'A-Za-z0-9._\n-' '-' | sed -E 's/[.][.]+/./g; s/--+/-/g; s/^[.-]+//; s/([.]lock|[.-])+$//')
  case "$slug" in *[!0-9]*) : ;; *) slug="team${slug:+-$slug}" ;; esac
  name="$slug"
  while [ -e "$root/.worktrees/$name" ] || git -C "$repo" show-ref -q --verify "refs/heads/agents/$name"; do
    n=$((n+1)); name="$slug-$n"
  done
  ws="$root/.worktrees/$name"
  # -f: also if git still lists one there whose folder was deleted by hand
  git -C "$repo" worktree add -q -f -b "agents/$name" "$ws" "$start" >&2 || die "git could not make the worktree — nothing launched"
  printf 'branch=%s\nbase=%s\nstart=%s\n' "agents/$name" "$base" "$start" > "$(tree_note "$ws")"
  ui_ok "worktree .worktrees/$name on the branch agents/$name, made from ${base:-$(git -C "$ws" rev-parse --short HEAD)}"
  n=$(changes_in "$repo")
  [ "$n" = 0 ] || printf "    ${DIM}not in there: %s not committed in %s${NC}\n" "$(count_of "$n" file)" "$(short_path "$repo")" >&2
  bring_along "$repo" "$ws"
  [ "$root" = "$repo" ] || bring_along "$root" "$ws"
  if [ ! -f "$repo/.worktreeinclude" ] && [ ! -f "$root/.worktreeinclude" ]; then
    n=$(git -C "$root" check-ignore .env .env.local 2>/dev/null | while IFS= read -r slug; do [ ! -f "$root/$slug" ] || echo "$slug"; done)
    # shellcheck disable=SC2086
    [ -z "$n" ] || printf "    ${DIM}git ignores %s, so it is not in there. To have such files copied, name them in .worktreeinclude${NC}\n" "$(echo $n | sed 's/ / and /')" >&2
  fi
  [ ! -f "$ws/.gitmodules" ] || printf "    ${DIM}its submodules are empty. If the team needs them, there: git submodule update --init${NC}\n" >&2
  printf '%s\n' "$ws"
}

# bring_along <checkout> <worktree> — a new worktree has only what git knows. The files that git
# ignores and .worktreeinclude names, with patterns as in .gitignore, are copied into it. Claude
# Code does the same with the same file.
bring_along() {
  local from="$1" ws="$2" list n f
  [ -f "$from/.worktreeinclude" ] || return 0
  list=$(mktemp "${TMPDIR:-/tmp}/arkestra.XXXXXX") || return 0
  ( cd "$from" && git ls-files -z --others --ignored --exclude-from=.worktreeinclude -- . ':(exclude).worktrees' ':(exclude).agent-out' 2>/dev/null \
      | git check-ignore -z --stdin 2>/dev/null ) \
    | while IFS= read -r -d '' f; do
        case "$f" in */) continue ;; esac          # a repository of its own
        [ -e "$ws/$f" ] || printf './%s\0' "$f"    # ./ as a name may begin with a dash
      done > "$list" || true
  n=$(tr -dc '\0' < "$list" | wc -c | tr -d ' ')
  if [ "$n" -gt 0 ]; then
    if ( cd "$from" && COPYFILE_DISABLE=1 tar -cf - --null -T "$list" ) | ( cd "$ws" && tar -xpf - )
    then ui_ok "copied what .worktreeinclude names: $(count_of "$n" file)"
    else ui_err "not everything that .worktreeinclude names could be copied"; fi
  fi
  rm -f "$list"
}

# go_to_team <command> — status, log, add and so on are about the team of the folder they run in.
# In one without a team they are about the one that has a worktree of its own in this repository.
# Not for a lead: it only ever means its own team.
go_to_team() {
  local top d some="" up="" pick opts="" n
  case "$1" in status|log|wait|dispatch|model|map|add|remove|restore|merge) : ;; *) return 0 ;; esac
  if in_lead; then return 0; fi
  top=$(git rev-parse --show-toplevel 2>/dev/null) || return 0
  [ ! -s "$top/.agent-out/PANES.md" ] || return 0
  while IFS= read -r d; do
    [ -s "$d/.agent-out/PANES.md" ] || continue
    some=$(printf '%s\n%s' "$some" "$d")
    if [ -n "$(team_in "$d")" ]; then up=$(printf '%s\n%s' "$up" "$d"); opts=$(printf '%s\n%s' "$opts" ".worktrees/${d##*/}")
    else opts=$(printf '%s\n%s' "$opts" ".worktrees/${d##*/}  (not running)"); fi
  done <<EOF
$(own_trees "$top")
EOF
  some="${some#?}" up="${up#?}" opts="${opts#?}"
  [ -n "$some" ] || return 0
  # what is left of a team that was stopped does not get in the way of one that runs
  if [ "$1" != restore ] && [ "$(printf '%s\n' "$up" | grep -c .)" = 1 ]; then some="$up"; fi
  n=$(printf '%s\n' "$some" | grep -c .)
  if [ "$n" -gt 1 ]; then
    can_ask || die "$n teams have a worktree of their own here. Go to the folder of the one you mean: $(printf '%s\n' "$opts" | awk '{printf "%s%s", s, $1; s=", "}')"
    pick=$(ui_choose "which team?" "$opts"); pick="${pick%% *}"
    [ -n "$pick" ] || die "no team chosen"
    some=$(printf '%s\n' "$some" | grep "/$pick\$" || true)
    [ -d "$some" ] || die "there is no team in '$pick'"
  fi
  cd "$some" || return 0
  printf "  ${GRAY}the team in %s:${NC}\n" ".worktrees/${some##*/}" >&2
}

# =====================================================================
# style_session — modern status bar + pane borders for the arkestra session.
# Uses omarchy terminal palette slots (colour1..8) so it tracks the theme.
# =====================================================================
style_session() {
  local s="$SESSION"
  local left_len=$(( ${#s} + 14 ))
  [ "$left_len" -lt 32 ] && left_len=32
  [ "$left_len" -gt 80 ] && left_len=80
  # session-scoped chrome
  tmux set -t "$s" mouse on
  tmux set -t "$s" status-position top
  tmux set -t "$s" status-justify left
  tmux set -t "$s" status-style "bg=colour0,fg=colour8"
  tmux set -t "$s" status-left  " #[fg=colour4,bold]arkestra: #S#[default]   "
  tmux set -t "$s" status-left-length "$left_len"
  tmux set -t "$s" status-right "#[fg=colour8]%H:%M "
  tmux set -t "$s" status-right-length 10
  tmux set -t "$s" pane-active-border-style "fg=colour2"
  tmux set -t "$s" pane-border-style "fg=colour8"
  tmux set -t "$s" automatic-rename off
  tmux set -t "$s" allow-rename off
}
# style_windows — how the team's windows look in that bar. Window by window, once all are
# there: set globally, it would change the user's other sessions as well.
style_windows() {
  local w
  for w in $(tmux list-windows -t "$SESSION" -F '#{window_id}'); do
    tmux setw -t "$w" window-status-format         "#[fg=colour8] #W #[default]"
    tmux setw -t "$w" window-status-current-format "#[fg=colour2,bold] #W #[default]"
    tmux setw -t "$w" window-status-separator " "
    tmux setw -t "$w" window-status-activity-style "none"
    tmux setw -t "$w" window-status-bell-style "none"
  done
}

# ignore_scratch <repo> — keep arkestra's folders out of git. Noted in the repo's own
# exclude file, which its worktrees share, and not in .gitignore: that one belongs to
# the project, and a change to it would end up in somebody's commit.
ignore_scratch() {
  local f p
  f=$(cd "$1" && git rev-parse --git-path info/exclude 2>/dev/null) || return 0
  case "$f" in /*) : ;; *) f="$1/$f" ;; esac
  mkdir -p "$(dirname "$f")"
  for p in .agent-out/ .worktrees/; do
    if grep -qxF "$p" "$f" 2>/dev/null; then continue; fi
    [ -z "$(tail -c 1 "$f" 2>/dev/null)" ] || echo >> "$f"      # a last line without an end
    echo "$p" >> "$f"
  done
}

# =====================================================================
# MULTIPLEXER: Rex first, tmux as the fallback
# =====================================================================
# A team runs on Rex whenever a Rex server on this machine answers, and on tmux
# otherwise. ARKESTRA_MUX=rex|tmux (or --mux) forces one. Only LAUNCH decides:
# after that the pane ids in PANES.md say which multiplexer a team lives on, so
# dispatch/wait/model follow the team whatever the variable says later.
MUX="tmux"            # set by select_mux at launch
REX_MIN_API=18        # oldest server API revision this was tested against
REX_STATE="${XDG_STATE_HOME:-$HOME/.local/state}/arkestra/rex"   # one file per team
REX_BIN=""; REX_ENDPOINT=""; REX_SES=""; REX_WHY=""; REX_OWN=""

# rex_find_bin — path of Superlogical's rex. Unrelated programs share the name
# (a Perl deploy tool, an old GNU one), so ask it for its API revision.
rex_find_bin() {
  local c
  for c in "$(command -v rex 2>/dev/null || true)" "${REX_BIN_DIR:+$REX_BIN_DIR/rex}"; do
    [ -n "$c" ] && [ -x "$c" ] || continue
    "$c" version 2>/dev/null | grep -q '^api: revision' && { printf '%s' "$c"; return 0; }
  done
  return 1
}

# rex_cli <args...> — rex, pinned to the server the team lives on. Naming the
# server matters: a pane on a non-default server is not told which one it is on.
rex_cli() {
  if [ -n "$REX_ENDPOINT" ]; then "$REX_BIN" --autostart=false -S "$REX_ENDPOINT" "$@"
  else "$REX_BIN" --autostart=false "$@"; fi
}

# json_field <key> — first value of a scalar key, from JSON on stdin (no jq).
json_field() {
  tr ',{}' '\n\n\n' | sed -n "s/^[[:space:]]*\"$1\":[[:space:]]*\"\{0,1\}\([^\"]*\)\"\{0,1\}[[:space:]]*\$/\1/p" | head -1
}
# rex_first_block — the block a create call made, from its JSON on stdin.
rex_first_block() { tr -d '\n' | sed -n 's/.*"block_ids": *\[ *"\(block:[^"]*\)".*/\1/p'; }

# rex_detect [autostart] — is there a usable Rex server? Sets REX_BIN and
# REX_ENDPOINT, or REX_WHY. By default it never STARTS a server: looking for Rex
# must not be the thing that launches it.
rex_detect() {
  local who api
  REX_WHY=""; REX_ENDPOINT=""
  REX_BIN=$(rex_find_bin) || { REX_WHY="the rex command is not on PATH"; return 1; }
  who=$("$REX_BIN" --autostart="${1:-false}" --timeout 5s whoami --json 2>/dev/null) \
    || { REX_WHY="no Rex server is running"; return 1; }
  REX_ENDPOINT=$(printf '%s\n' "$who" | json_field endpoint)
  api=$(printf '%s\n' "$who" | json_field api_revision)
  # the panes have to run where the repo is
  case "$REX_ENDPOINT" in unix://*) : ;;
    *) REX_WHY="the Rex server at ${REX_ENDPOINT:-?} is not on this machine"; return 1 ;; esac
  case "$api" in ""|*[!0-9]*) api=0 ;; esac
  [ "$api" -ge "$REX_MIN_API" ] \
    || { REX_WHY="the Rex server is too old (API $api, need $REX_MIN_API)"; return 1; }
}

# select_mux — decide where this launch goes. Sets MUX.
select_mux() {
  case "${ARKESTRA_MUX:-auto}" in
    rex)  rex_detect true || die "cannot use Rex: $REX_WHY"; MUX=rex ;;
    tmux) command -v tmux >/dev/null 2>&1 || die "tmux is not installed"; MUX=tmux ;;
    auto)
      if rex_detect; then MUX=rex
      elif command -v tmux >/dev/null 2>&1; then
        MUX=tmux
        # silent when Rex simply is not there; explain when it is but was passed over
        [ -z "$REX_BIN" ] || printf "  ${YELLOW}!${NC} ${DIM}using tmux: %s${NC}\n" "$REX_WHY" >&2
      elif [ -n "$REX_BIN" ] && rex_detect true; then MUX=rex      # the only option: start it
      else die "needs Rex (https://www.superlogical.com/rex) or tmux — $REX_WHY"; fi ;;
    *) die "the multiplexer must be rex, tmux or auto (got '$ARKESTRA_MUX')" ;;
  esac
}

# =====================================================================
# REX BACKEND
# =====================================================================
# Same contract as tmux (PANES.md, .agent-out/<role>.done and .out), reached
# differently. On tmux a dispatch TYPES a command into a shell and infers the
# outcome. On Rex the worker IS the pane's process, so:
#   - the exit code is the program's own, reported by the server
#   - .out is the pane's text: no script(1), no typescript, no de-ANSI pass
#   - closing the pane kills the worker and its children, however stuck they are
#     (only a process that moved to a session of its own, setsid, outlives it)
#   - a worker waiting on a prompt stays alive and a human can answer it
# The price: Rex cannot restart a program in an existing pane, so each dispatch
# opens a new pane in the old one's place and records the new id in PANES.md.
#
# Scratch files, all in .agent-out:
#   REX              session, server and rex binary of the team
#   .run-<role>.sh   the program the worker pane runs
#   .block-<role>    pane of the current run; a supervisor whose pane is no
#                    longer named here has been superseded and writes nothing
#   .sup-<role>      pid of that run's supervisor
#   <role>.blocked   present while the worker waits for a human; holds the reason

# rex_sessions — "session:<id> TAB <label>" for every session on the server.
rex_sessions() {
  rex_cli 'do' -e 'for _, s in ipairs(rex.call("session.list").sessions) do print(s.session_id .. "\t" .. s.label) end' 2>/dev/null
}
rex_blocks() {  # session -> one block id per line
  rex_cli 'do' -s "$1" -e 'for _, b in ipairs(rex.session.list_blocks{}.blocks) do print(b.block_id) end' 2>/dev/null
}

# rex_load_team <out> — point rex_cli at the server and session of the team
# whose .agent-out this is. The binary is recorded because an orchestrator may
# run commands with a trimmed PATH and no REX_* variables (Codex does).
rex_load_team() {
  local f="$1/REX" b
  [ -f "$f" ] || die "$f is missing — $(restart_hint)"
  REX_SES=$(sed -n 's/^session=//p' "$f")
  REX_ENDPOINT=$(sed -n 's/^server=//p' "$f")
  b=$(sed -n 's/^bin=//p' "$f")
  if [ -x "$b" ]; then REX_BIN="$b"
  else REX_BIN=$(rex_find_bin) || die "the rex command is not on PATH"; fi
}

# rex_open <name> <workspace> <place> <anchor> [flags] -- <cmd...> — open a pane with that
# name and the folder on top, and echo its id. place: left | right | above | below the anchor,
# a pane; after | before the anchor, a tab; or tab:<label>, a new tab at the end.
rex_open() {
  local name ws="$2" place="$3" anchor="$4" made id; name=$(rex_title "$1" "$2"); shift 4
  case "$place" in
    tab:*|after|before)
           made=$(rex_cli window new -s "$REX_SES" "${place#tab:}" --focus=false -c "$ws" --json "$@") || return 1
           id=$(printf '%s\n' "$made" | rex_first_block)
           case "$place" in tab:*) : ;; *)
             rex_cli window move -s "$REX_SES" "$(printf '%s\n' "$made" | json_field window_id)" "--$place" "$anchor" >/dev/null 2>&1 || true ;; esac
           rex_cli block rename -s "$REX_SES" "$id" "$name" >/dev/null 2>&1 || true ;;
    *)     made=$(rex_cli split -s "$REX_SES" -b "$anchor" --split="$place" --label "$name" \
                    --focus=false -c "$ws" --json "$@") || return 1
           id=$(printf '%s\n' "$made" | rex_first_block) ;;
  esac
  [ -n "$id" ] && printf '%s' "$id"
}

# rex_open_idle <role> <cli> <out> <place> <anchor> — a pane showing the role's banner
# above a plain shell, same as an idle tmux worker.
rex_open_idle() {
  rex_open "$(pane_name "$1" "$2")" "${3%/.agent-out}" "$4" "$5" -- \
    sh -c "cat $(shquote "$3/.banner-$1") 2>/dev/null; exec $(shquote "${SHELL:-/bin/sh}")"
}

# launch_rex <roles> <repo> <workspace> — one Rex session per team.
launch_rex() {
  local roles="$1" repo="$2" ws="$3" out="$3/.agent-out"
  local r made orch pane label model harness
  for r in $roles; do
    eval "model=\${RESOLVED_$r}"; eval "harness=\${RESOLVED_H_$r}"
    banner_for "$r" "$harness" "$model" > "$out/.banner-$r"
  done

  set -- $roles
  if [ "$#" -eq 2 ]; then label=$(tab_name Orchestrator "$@"); else label=$(tab_name Orchestrator "$1"); fi
  made=$(rex_cli new "$SESSION" --window "$label" -c "$ws" --interactive --json -- bash "$out/.orch.sh") \
    || die "Rex could not create the session"
  REX_SES=$(printf '%s\n' "$made" | json_field session_id)
  orch=$(printf '%s\n' "$made" | rex_first_block)
  [ -n "$REX_SES" ] && [ -n "$orch" ] || die "Rex returned no session or pane id"
  # without a name of its own, Rex would show the one of the CLI
  rex_cli block rename -s "$REX_SES" "$orch" "$(rex_title "$(pane_name lead "$ORCH")" "$ws")" >/dev/null 2>&1 || true
  printf 'session=%s\nserver=%s\nbin=%s\n' "$REX_SES" "$REX_ENDPOINT" "$REX_BIN" > "$out/REX"
  lead_note "$out" pane "$orch"
  # Rex sessions carry no metadata of ours, so remember what this one is for.
  # `stop` only ever touches sessions that have a file here.
  mkdir -p "$REX_STATE"
  printf 'root=%s\nworkspace=%s\n' "$repo" "$ws" > "$REX_STATE/${REX_SES#session:}"

  rex_place() {  # role  place  anchor -> sets pane, records it in PANES.md
    eval "model=\${RESOLVED_$1}"; eval "harness=\${RESOLVED_H_$1}"
    pane=$(rex_open_idle "$1" "$harness" "$out" "$2" "$3") || {
      rex_cli kill "$REX_SES" >/dev/null 2>&1 || true
      rm -f "${REX_STATE:?}/${REX_SES#session:}"
      die "Rex could not open a pane for the $(role_name "$1") — nothing launched"
    }
    printf '%-7s pane=%s  harness=%s  model=%s\n' "$1" "$pane" "$harness" "$model" >> "$out/PANES.md"
  }
  rex_place "$1" right "$orch"
  if [ "$#" -eq 2 ]; then rex_place "$2" below "$pane"
  else
    shift
    while [ "$#" -gt 0 ]; do
      rex_place "$1" "tab:$(tab_name "$1" ${2:+"$2"})" ""
      shift
      if [ "$#" -gt 0 ]; then rex_place "$1" right "$pane"; shift; fi
    done
  fi
}

# rex_probe <pane> — one snapshot of a pane, in one round trip. Sets:
#   P_STATE  ok | gone (pane or session closed) | down (server did not answer)
#   P_EXIT   exit code; empty while the program runs (negative = killed by signal)
#   P_FG     name of the foreground program
#   P_ASK    what the program itself says it is blocked on (OSC 7501); else empty
#   P_SIG    checksum of the text, changes on any redraw — the progress signal
#   P_TEXT   the end of the pane's text
# Asking for the CURRENT state, not waiting for an event, is deliberate: a worker
# can exit before anyone subscribes, and that event is never sent again.
REX_PROBE='
local T, id = "com.superlogical.terminal", rex.args.block
local function call(m, a)
  a = a or {}
  a.block_id = id
  return rex.block.call(T, m, a)
end
local p, err = call("process")
if p == nil then
  if tostring(err):find("not_found", 1, true) then rex.stop(3) end
  rex.stop(4)
end
local code, fg, ask, text = "", "", "", ""
if p.last_exit then code = tostring(p.last_exit.exit_code) end
if p.foreground then fg = p.foreground.name end
local st = call("program_status")
if st and st.records then
  for _, r in ipairs(st.records) do
    if r.state == "blocked" then
      ask = r.kind or "input"
      if r.msg then ask = ask .. ": " .. r.msg end
    end
  end
end
local s = call("format", { trim = true, unwrap = true })
if s and s.content then text = s.content end
print(code) print(fg) print(ask) print(#text) print(text:sub(-20000))'
rex_probe() {
  local raw rc=0
  P_STATE=ok; P_EXIT=""; P_FG=""; P_ASK=""; P_SIG=""; P_TEXT=""
  raw=$(rex_cli 'do' -s "$REX_SES" -e "$REX_PROBE" "block=$1" 2>/dev/null) || rc=$?
  case "$rc" in 0) : ;; 3) P_STATE=gone; return 0 ;; *) P_STATE=down; return 0 ;; esac
  P_EXIT=$(printf '%s\n' "$raw" | sed -n 1p)
  P_FG=$(printf '%s\n' "$raw" | sed -n 2p)
  P_ASK=$(printf '%s\n' "$raw" | sed -n 3p)
  P_SIG=$(printf '%s\n' "$raw" | tail -n +4 | cksum)
  P_TEXT=$(printf '%s\n' "$raw" | tail -n +5)
}

is_shell_name() {
  case "$1" in ""|sh|bash|zsh|fish|dash|ksh|nu|login) return 0 ;; *) return 1 ;; esac
}

# rex_dispatch <role> <pane> <harness> <model> <task> <out>
rex_dispatch() {
  local role="$1" old="$2" harness="$3" model="$4" task="$5" out="$6"
  local ws="${6%/.agent-out}" new cmd title view="" name; name=$(role_name "$role")
  rex_load_team "$out"

  # Look before touching anything: a dispatch that cannot run must leave the last
  # result alone, and must not kill something the user is doing in that pane.
  rex_probe "$old"
  case "$P_STATE" in
    down) die "the Rex server is not answering — nothing dispatched" ;;
    gone) team_load "$out" || die "the team's Rex session is gone — nothing dispatched; $(restart_hint)"
          place_for "$role" "$out" "$(layout_of "$out")"
          old="" ;;                       # only the pane was closed: open a new one there
  esac
  if [ -n "$old" ] && [ -z "$P_EXIT" ]; then
    if [ "$(cat "$out/.block-$role" 2>/dev/null)" = "$old" ]; then
      # A blocked worker may be replaced: dispatching again is how the lead gives up on it.
      [ -f "$out/$role.blocked" ] || die "the $name is still working — nothing dispatched; run: $INVOKE wait $role"
    elif ! is_shell_name "$P_FG"; then
      die "the $name pane is running '$P_FG' — nothing dispatched; quit it first"
    fi
  fi

  keep_run "$role" "$out"
  tree_before "$role" "$out"
  if has_view "$harness"; then view=1; cmd=$(view_script "$role" "$task")
  else cmd=$(worker_cmd "$harness" "$model" "$(compose_task "$role" "$task")")
       cmd="cat \"\$header\"
$cmd
ec=\$?"; fi
  run_banner_for "$role" "$harness" "$model" "$task" > "$out/.runhdr-$role"
  title="$name: $(printf '%s' "$task" | tr '\n\r\t' '   ' | clip 72)"
  # The pane's program. Its own status reports (OSC 7501) put the worker's state
  # on the Rex tab: working while it runs, error if it failed. Success goes back
  # to idle, not "done" — the orchestrator reads the result, so a finished worker
  # is not something the human has to look at.
  {
    printf '#!/usr/bin/env bash\nexport PATH=%s\n' "$(shquote "$PATH")"
    printf 'app=%s\ntitle=%s\nheader=%s\n' \
      "$(shquote "$harness")" "$(shquote "$title")" "$(shquote "$out/.runhdr-$role")"
    cat <<'EOF'
say() { printf '\033]7501;state=%s:app=%s:msg=%s\033\\' "$1" "$app" "$(printf '%s' "$2" | base64 | tr -d '\n')"; }
trap cut=1 INT    # Ctrl-C reaches the worker; its exit is still reported
say working "$title"
EOF
    run_tools "$role" "$out" "$CHECK"
    printf '%s\n' "$cmd"
    cat <<'EOF'
wrap_up
if [ "$ec" = 0 ]; then say idle "$title"; else say error "$title"; fi
exit "$ec"
EOF
  } > "$out/.run-$role.tmp"
  mv -f "$out/.run-$role.tmp" "$out/.run-$role.sh"   # new inode: bash reads a running script as it goes

  # The new run writes these itself, at once, so the old ones go before it starts.
  if [ -n "$view" ]; then new_view "$role" "$out" "$harness"; else new_view "$role" "$out"; fi

  # The lead gives up on a worker that asks. Its watchdog stands down first, or it would take
  # this for the end of the run, and clear away what now belongs to the new one.
  [ -n "$P_EXIT" ] || { rm -f "${out:?}/.block-$role"; end_procs "$role" "$out"; }

  # --interactive reads ~/.zshrc and friends, where API keys often live; a tmux
  # worker gets them from the interactive shell it is typed into.
  if [ -n "$old" ]; then
    new=$(rex_open "$(pane_name "$role" "$harness")" "$ws" below "$old" --keep-open --interactive -- bash "$out/.run-$role.sh")
  else
    new=$(open_pane "$role" "$out" "$(pane_name "$role" "$harness")" "exec bash $(shquote "$out/.run-$role.sh")" "--keep-open --interactive")
  fi || die "Rex could not open a pane for the $name — nothing dispatched"

  # From here the old run is history. Name the new pane first, so the old run's
  # supervisor sees it was replaced and does not report its pane as closed.
  printf '%s\n' "$new" > "$out/.block-$role"
  rm -f "${out:?}/$role.done" "${out:?}/$role.out" "${out:?}/$role.blocked" "${out:?}/.waker-$role"
  dispatched "$role" "$out" "$harness" "$model" "$task"
  panes_update "$role" "$new" - - "$out/PANES.md"
  if [ -n "$old" ]; then rex_cli block close -s "$REX_SES" "$old" >/dev/null 2>&1 || true
  else name_tab "$role" "$out"; fi
  rex_start_supervisor "$role" "$new" "$out"

  say_dispatched "$role" Rex "$out"
}

rex_start_supervisor() {  # role  pane  out
  ( set +e; trap '' HUP; rex_supervise "$1" "$2" "$3" ) >/dev/null 2>&1 </dev/null &
  echo "$!" > "$3/.sup-$1"
}

# rex_collect <role> <pane> <out> — save the pane's text as <role>.out, from
# arkestra's own header on (shell startup noise comes before it).
rex_collect() {
  if [ -f "$3/.view-$1" ]; then view_collect "$1" "$3"; return 0; fi
  local o="$3/$1.out" t="$3/.out-$1.tmp"
  rex_cli capture -s "$REX_SES" -b "$2" --trim --unwrap > "$t" 2>/dev/null || return 1
  if grep -q '^╭─ ▶ ' "$t"; then sed '1,/^╰─$/d' "$t"; else cat "$t"; fi | sed '/^  ── after the run$/,$d' > "$o"
  rm -f "${3:?}/.out-$1.tmp"
}

# put_result <role> <run> <out> <code> <summary> — write .done: the exit code, the summary,
# and the facts. A run that did not come to its end has none yet, so they are looked up
# now. Moved into place so `wait` never reads half.
put_result() {
  [ -f "$3/.facts-$1" ] || facts "$1" "$3" > "$3/.facts-$1" 2>/dev/null
  date +%s > "$3/.ended-$1"
  { printf '%s\n%s\n' "$4" "$5"; cat "$3/.facts-$1"; } > "$3/.done-$1.tmp" && mv -f "$3/.done-$1.tmp" "$3/$1.done"
  rm -rf "${3:?}/.tree-$1" "${3:?}/.checking-$1" "${3:?}/.procs-$1"
}

# late_result <mark> <role> <run> <out> <code> <summary> — the same for a watchdog, whose run
# may no longer be the role's: only if <mark> still names it, and there is no result yet.
# Asked again after looking up the facts, which can take a second.
late_result() {
  local mark="$1" facts; shift
  is_current() { [ "$(cat "$mark" 2>/dev/null)" = "$2" ] && [ ! -f "$3/$1.done" ]; }
  is_current "$@" || return 1
  if [ ! -f "$3/.facts-$1" ]; then
    facts=$(facts "$1" "$3" 2>/dev/null) || true
    is_current "$@" || return 1
    { [ -z "$facts" ] || printf '%s\n' "$facts"; } > "$3/.facts-$1"
  fi
  put_result "$@"
}

# rex_result <role> <pane> <out> <code> <summary>
rex_result() {
  late_result "$3/.block-$1" "$@" || return 0
  rm -f "${3:?}/$1.blocked"
}

# rex_reclaim <role> <pane> <out> — keep the output, then swap the stuck worker
# for an idle pane. Closing a pane also ends programs that ignore signals, so
# there is nothing to escalate to.
rex_reclaim() {
  local idle cli
  rex_collect "$1" "$2" "$3"
  note_procs "$1" "$3"
  cli=$(sed -n "s/^$1 .*harness=\([^ ]*\).*/\1/p" "$3/PANES.md")
  idle=$(rex_open_idle "$1" "$cli" "$3" below "$2") && panes_update "$1" "$idle" - - "$3/PANES.md"
  rex_cli block close -s "$REX_SES" "$2" >/dev/null 2>&1 || true
  end_procs "$1" "$3"
}

# rex_supervise <role> <pane> <out> — follow one run to its result. Same limits
# as the tmux watchdog (ARKESTRA_STALL, ARKESTRA_TIMEOUT, ARKESTRA_HARD_STRICT;
# see cmd_dispatch), with one difference: a worker waiting on a prompt is not
# killed. It is marked <role>.blocked, `wait` tells the lead, and once a human
# answers in the pane the run simply goes on.
rex_supervise() {
  local role="$1" pane="$2" out="$3"
  local d="$out/$role.done" b="$out/$role.blocked"
  local hard="${ARKESTRA_TIMEOUT:-300}" view="$out/.view-$role" ev="$out/$role.events.jsonl"
  local now quiet late code sum verdict reason asked="" last_sig="" sig seen who=""
  limits "$role" "$out"
  now=$(date +%s)
  local deadline=$(( now + hard )) last_change="$now" last_ok="$now"

  while [ ! -f "$d" ] && [ "$(cat "$out/.block-$role" 2>/dev/null)" = "$pane" ]; do
    rex_probe "$pane"; now=$(date +%s)
    if [ "$P_STATE" = gone ]; then
      end_procs "$role" "$out"
      rex_result "$role" "$pane" "$out" 1 "CLOSED: the pane was closed before the worker finished"; break
    elif [ "$P_STATE" = down ]; then      # a restart or a hiccup: give it a moment
      if [ $(( now - last_ok )) -ge "$L_SOON" ]; then
        end_procs "$role" "$out"
        rex_result "$role" "$pane" "$out" 1 "LOST: the Rex server stopped answering"; break
      fi
      sleep 2; continue
    fi
    last_ok="$now"
    note_procs "$role" "$out"
    if [ -s "$out/.who-$role" ] && [ "$(head -n 1 "$out/.who-$role")" != "$who" ]; then      # another took over
      who=$(head -n 1 "$out/.who-$role"); limits "$role" "$out"
      last_sig=""; [ "${ARKESTRA_HARD_STRICT:-0}" = 1 ] || deadline=$(( now + hard ))      # its time begins now
      rex_cli block rename -s "$REX_SES" "$pane" "$(rex_title "$(pane_name "$role" "$who")" "${out%/.agent-out}")" >/dev/null 2>&1 || true
    fi

    if [ -n "$P_EXIT" ]; then
      rex_collect "$role" "$pane" "$out"
      code="$P_EXIT"; case "$code" in -*) code=1; end_procs "$role" "$out" ;; esac      # killed from outside
      # the LAST summary line: a CLI that echoes its prompt shows our request first
      if [ -f "$view" ]; then sum=$(cat "$out/.sum-$role" 2>/dev/null)
      else sum=$(sed -n 's/^[[:space:]]*SUMMARY: *//p' "$out/$role.out" 2>/dev/null | tail -n 1); fi
      [ -n "$sum" ] || sum=$(grep -v '^[[:space:]]*$' "$out/$role.out" 2>/dev/null | tail -n 1)
      if [ "$code" = 0 ] && [ -z "$sum" ]; then code=1; sum="$EMPTY_RUN"; fi
      rex_result "$role" "$pane" "$out" "$code" "$sum"; break
    fi

    # With events, only they are progress: the pane has a clock that runs by itself.
    if [ -f "$view" ]; then sig=$(size_of "$ev"); seen="$sig"; else sig="$P_SIG"; seen=""; fi
    if [ -f "$out/.checking-$role" ]; then sig="$sig|check"; fi
    if [ "$sig" != "$last_sig" ]; then
      last_sig="$sig"; last_change="$now"
      if [ "$asked" = screen ]; then asked=""; rm -f "${out:?}/$role.blocked"; fi
    fi
    # The program's own word beats reading the screen, in both directions.
    if [ -n "$P_ASK" ]; then
      asked=program; last_change="$now"; printf '%s\n' "$P_ASK" > "$b"
    elif [ "$asked" = program ]; then
      asked=""; last_change="$now"; rm -f "${out:?}/$role.blocked"
    fi

    # a marker we did not write is a leftover of a run this one replaced
    if [ -z "$asked" ] && [ -f "$b" ]; then rm -f "${out:?}/$role.blocked"; fi

    quiet=$(( now - last_change )); verdict=""; late=0
    [ "$now" -lt "$deadline" ] || late=1
    if [ "$late" = 1 ] && [ "${ARKESTRA_HARD_STRICT:-0}" = 1 ]; then
      verdict="TIMEOUT: exceeded the ${hard}s cap"      # strict means strict, prompt or not
    elif [ -z "$asked" ]; then                          # a human takes as long as they take
      verdict=$(hang_verdict "$role" "$out" "$quiet" "$late" "$seen") || verdict=""
      if [ ! -f "$view" ] && { [ -n "$verdict" ] || [ "$quiet" -ge "$L_SOON" ]; } \
         && reason=$(printf '%s\n' "$P_TEXT" | prompt_reason); then
        asked=screen; printf '%s\n' "$reason" > "$b"; verdict=""
      fi
    fi
    if [ -n "$verdict" ]; then
      # reclaim BEFORE the result: the lead may dispatch the moment it reads it
      rex_reclaim "$role" "$pane" "$out"
      rex_result "$role" "$pane" "$out" 124 "$verdict"; break
    fi
    # returns the moment the worker exits; otherwise this is the tick
    rex_cli wait -s "$REX_SES" "$pane" --for 2s >/dev/null 2>&1 || sleep 1
  done
}

# supervisor_alive <pid> — and still one of ours: after a reboot the recorded pid
# may belong to some other program, and trusting it would make `wait` hang.
supervisor_alive() {
  local args
  [ -n "$1" ] && kill -0 "$1" 2>/dev/null || return 1
  args=$(ps -o args= -p "$1" 2>/dev/null) || return 0      # cannot tell: believe it
  case "$args" in ""|*dispatch*|*wait*|*wake*|*" restore"*|*" add "*|*" remove "*) return 0 ;; *) return 1 ;; esac
}

# rex_wait <role> <out> — block until .done exists. Returns 75 instead if the
# worker is waiting for a human: the lead has to say so, not sit on it.
rex_wait() {
  local role="$1" out="$2" pane pid why i tick=0 name; name=$(role_name "$1")
  local d="$out/$role.done" b="$out/$role.blocked"
  [ -f "$out/.block-$role" ] || die "nothing has been dispatched to the $name yet"
  rex_load_team "$out"
  while [ ! -f "$d" ]; do
    pane=$(cat "$out/.block-$role" 2>/dev/null) || die "the team was stopped, or the $name got another task, while waiting for it"
    # Nothing else would ever write .done, or notice an answered prompt, if the
    # supervisor died (a reboot, a killed process group). Make sure there is one
    # before believing what the last one left behind, then look every 5s or so.
    if [ $(( tick % 25 )) -eq 0 ]; then
      pid=$(cat "$out/.sup-$role" 2>/dev/null || true)
      if ! supervisor_alive "$pid"; then
        [ -f "$d" ] || { rm -f "${out:?}/$role.blocked"; rex_start_supervisor "$role" "$pane" "$out"; }
      fi
    fi
    tick=$(( tick + 1 ))
    if [ -f "$b" ]; then
      # outlast a supervisor tick (2s), so a prompt answered a moment ago is not reported
      i=0
      while [ "$i" -lt 15 ] && [ -f "$b" ] && [ ! -f "$d" ]; do sleep 0.2; i=$((i+1)); done
      if [ -f "$b" ] && [ ! -f "$d" ]; then
        why=$(cat "$b" 2>/dev/null || true)
        printf "${YELLOW}? %s IS WAITING FOR A HUMAN${NC}  %s\n" "$name" "$why" >&2
        if wakes_lead "$out"; then
          printf '%s\n' "$why" > "$out/.wake-$role"       # the hook goes on from here
          printf "  ${YELLOW}↳ It is alive, not failed. Tell the user to answer it in the %s pane, and end your turn: its result will come to you by itself.${NC}\n" "$name" >&2
        else
          printf "  ${YELLOW}↳ It is alive, not failed. Tell the user to answer it in the %s pane, then run: %s wait %s${NC}\n" "$name" "$INVOKE" "$role" >&2
        fi
        return 75
      fi
      continue
    fi
    sleep 0.2
  done
}

# rex_refresh_banner <role> <out> <cli> — show a changed CLI and model on an idle pane. One
# still showing a worker's output is left alone; the next run gets a pane of its own.
rex_refresh_banner() {
  local pane
  rex_load_team "$2"
  pane=$(awk -v r="$1" '$1==r{sub(/^pane=/, "", $2); print $2; exit}' "$2/PANES.md")
  [ "$(cat "$2/.block-$1" 2>/dev/null)" != "$pane" ] || return 0
  rex_probe "$pane"
  if [ "$P_STATE" = ok ] && [ -z "$P_EXIT" ] && is_shell_name "$P_FG"; then
    rex_cli block rename -s "$REX_SES" "$pane" "$(rex_title "$(pane_name "$1" "$3")" "${2%/.agent-out}")" >/dev/null 2>&1 || true
    rex_cli send -s "$REX_SES" -b "$pane" "clear; cat $(shquote "$2/.banner-$1")" >/dev/null 2>&1 \
      && rex_cli send-key -s "$REX_SES" -b "$pane" enter >/dev/null 2>&1 || true
  fi
}

# --- Rex teams, for sessions/stop ------------------------------------
# Only sessions arkestra launched are ever listed or stopped. A Rex server holds
# the user's whole working day, so "every session" is not ours to offer.
rex_teams() {
  local id label
  rex_sessions | while IFS="$(printf '\t')" read -r id label; do
    if [ -f "$REX_STATE/${id#session:}" ]; then printf '%s\n' "$id"; fi
  done
}
rex_team_field() { sed -n "s/^$2=//p" "$REX_STATE/${1#session:}" 2>/dev/null || true; }   # id  root|workspace
rex_label() { rex_sessions | awk -F'\t' -v i="$1" '$1==i{print $2; exit}'; }

# rex_owns_out <id> <workspace> — is that .agent-out still this team's? A newer
# team launched in the same workspace takes it over.
rex_owns_out() { [ -n "$2" ] && [ "$(sed -n 's/^session=//p' "$2/.agent-out/REX" 2>/dev/null)" = "$1" ]; }

# rex_team_id <label> — the one team with that label; fails on none or several.
rex_team_id() {
  local id hit=""
  [ -n "$REX_ENDPOINT" ] || return 1
  for id in $(rex_teams); do
    [ "$(rex_label "$id")" = "$1" ] || continue
    [ -z "$hit" ] || return 1
    hit="$id"
  done
  [ -n "$hit" ] && printf '%s' "$hit"
}

# rex_show <id> <label> — bring a team up in the Rex app. Rex has no terminal
# client to attach, so this asks the app, which allows it only with Remote
# Control on; otherwise say where to click.
rex_show() {
  local apps
  apps=$(rex_cli 'do' -e 'for _, c in ipairs(rex.call("client.list").clients) do
    if c.info and c.info.kind == "app" then print(c.client_id) end end' 2>/dev/null || true)
  if [ "$(printf '%s\n' "$apps" | grep -c .)" = 1 ] \
     && rex_cli -C "$apps" 'do' session.select "session_id=$1" >/dev/null 2>&1; then
    printf "  ${GREEN}✓${NC} showing ${B}%s${NC} in Rex\n" "$2" >&2
  else
    printf "  ${GRAY}·${NC} open ${B}%s${NC} from the session list in Rex\n" "$2" >&2
    printf "    ${DIM}(to let arkestra switch to it, turn on Remote Control in Rex's settings)${NC}\n" >&2
  fi
}

# rex_stop_team <id> — kill the session. If we are running INSIDE it, that would
# kill us before the cleanup, so close the other panes now and set REX_OWN; the
# caller kills the session last.
rex_stop_team() {
  local id="$1" ws blocks b label own="${REX_BLOCK:-${ARKESTRA_BLOCK:-}}"
  label=$(rex_label "$id"); ws=$(rex_team_field "$id" workspace)
  # with no current run named, supervisors stand down instead of reporting a closed pane
  if rex_owns_out "$id" "$ws"; then rm -f "${ws:?}/.agent-out/.block-"*; fi
  blocks=$(rex_blocks "$id" || true)
  if [ -n "$own" ] && printf '%s\n' "$blocks" | grep -qxF -- "$own"; then
    for b in $blocks; do
      [ "$b" = "$own" ] || rex_cli block close -s "$id" "$b" >/dev/null 2>&1 || true
    done
    REX_OWN="$id"
  else
    rex_cli kill "$id" >/dev/null 2>&1 || { ui_err "could not stop $label"; return 1; }
  fi
  printf "  ${GREEN}✓${NC} stopped ${B}%s${NC}\n" "$label" >&2
}

# =====================================================================
# LAUNCH: compose the brief, then build the panes (launch_rex, or the tmux
# half below); all workers run in the SHARED workspace.
# =====================================================================
launch() {
  local roles="$1" repo="$2" ws="$3"
  ignore_scratch "$repo"
  local out="$ws/.agent-out"; mkdir -p "$out"
  : > "$out/PANES.md"   # role -> pane map the orchestrator reads to dispatch
  local r; for r in $PRIORITY; do forget_runs "$r" "$out"; done      # of an earlier team
  rm -f "${out:?}/.down"
  last_run "$out" > "$out/.log-before"
  rm -f "${out:?}/.lead" "${out:?}/PLAN" "${out:?}/.log-plan"      # and what it was working towards

  lead_note "$out" cli "$ORCH"; lead_note "$out" name "$SESSION"; lead_note "$out" root "$repo"
  lead_note "$out" team "$SESSION, $(date +%s)"
  # shellcheck disable=SC2086
  layout_new $roles > "$out/.layout"
  # the lead must dispatch only to roles that are on this team
  local rr rm rh
  for rr in $roles; do
    eval "rm=\${RESOLVED_$rr}"; eval "rh=\${RESOLVED_H_$rr}"
    printf '%s %s %s\n' "$rr" "$rh" "$rm"
  done | write_brief "$out"
  lead_settings "$out"

  rm -f "${out:?}/REX" "${out:?}/.wakes" "${out:?}/.news" "${out:?}/.lead-session"
  lead_script "$out" "$(lead_command "$out")"
  open_team "$roles" "$repo" "$ws"
  team_ready "team launched"
}

# forget_runs <role> <out> — a new start for this role. What its last run left is kept in log/.
forget_runs() {
  keep_run "$1" "$2"
  # Its watchdog first, or it would report the end that comes now as a result. Without
  # these it stands down.
  rm -f "${2:?}/.current-$1" "${2:?}/.block-$1" "${2:?}/.open-$1" "${2:?}/.log-$1" "${2:?}/.who-$1" "${2:?}/$1.blocked" \
    "${2:?}/.wake-$1" "${2:?}/.waker-$1" "${2:?}/.waiter-$1"
  [ -f "$2/$1.done" ] || end_procs "$1" "$2"
  rm -f "${2:?}/.sup-$1"
}

# open_team <roles> <repo> <workspace> — a session with a pane for the lead, which runs
# .orch.sh, and one for each role.
open_team() {
  local roles="$1" repo="$2" ws="$3" out="$3/.agent-out"
  if [ "$MUX" = rex ]; then launch_rex "$roles" "$repo" "$ws"; return; fi

  # SESSION is already a unique name (resolve_session); do NOT kill siblings.
  # Start the orchestrator as the pane command instead of typing it with
  # send-keys; this keeps the launch command out of visible scrollback.
  tmux new-session -d -s "$SESSION" -n w0 -c "$ws" "bash $(shquote "$out/.orch.sh")"
  tmux set -t "$SESSION" @arkestra_root "$repo"
  tmux set -t "$SESSION" @arkestra_workspace "$ws"
  tmux set -t "$SESSION" @arkestra_path "$(short_path "$ws")"
  style_session                                       # modern status bar + pane borders
  local lead; lead=$(tmux display -p -t "$SESSION:w0" '#{pane_id}')
  lead_note "$out" pane "$lead"
  tmux_title "$lead" "$(pane_name lead "$ORCH")"

  set -- $roles
  local n=$#

  # idle_cmd: the shell command a worker pane LAUNCHES with — print the banner,
  # then exec an interactive shell. The banner is program OUTPUT, never a typed
  # command, so it can't echo or wrap (the old `send-keys cat` bug).
  idle_cmd() {
    local role="$1" model harness
    eval "model=\${RESOLVED_$role}"; eval "harness=\${RESOLVED_H_$role}"
    banner_for "$role" "$harness" "$model" > "$out/.banner-$role"
    echo "clear; cat $(shquote "$out/.banner-$role"); exec ${SHELL:-/bin/zsh}"
  }
  record() {  # role  pane_id
    local role="$1" pid="$2" model harness
    eval "model=\${RESOLVED_$role}"; eval "harness=\${RESOLVED_H_$role}"
    printf '%-7s pane=%s  harness=%s  model=%s\n' "$role" "$pid" "$harness" "$model" >> "$out/PANES.md"
    tmux_title "$pid" "$(pane_name "$role" "$harness")"
  }
  # split a pane and run the worker's idle command; echo the NEW pane's id.
  split_idle() {  # role  target  flags...
    local role="$1" tgt="$2"; shift 2
    tmux split-window -P -F '#{pane_id}' "$@" -t "$tgt" -c "$ws" "$(idle_cmd "$role")"
  }

  if [ "$n" -le 2 ]; then
    [ "$n" -ge 1 ] && record "$1" "$(split_idle "$1" "$SESSION:w0" -h -p 50)"
    [ "$n" -eq 2 ] && record "$2" "$(split_idle "$2" "$SESSION:w0.1" -v -p 50)"
    tmux rename-window -t "$SESSION:w0" "$(tab_name Orchestrator "$@")"
    tmux select-pane -t "$SESSION:0.0"           # focus orchestrator (by index; w0 renamed above)
  else
    record "$1" "$(split_idle "$1" "$SESSION:0" -h -p 50)"
    tmux rename-window -t "$SESSION:0" "$(tab_name Orchestrator "$1")"; shift
    local win=1
    while [ "$#" -gt 0 ]; do
      local r1="$1" r2=""
      local wid; wid=$(tmux new-window -P -F '#{window_id}' -t "$SESSION" -c "$ws" "$(idle_cmd "$1")")
      record "$1" "$(tmux display -p -t "$wid" '#{pane_id}')"
      shift
      [ "$#" -gt 0 ] && { r2="$1"; record "$1" "$(split_idle "$1" "$wid" -h -p 50)"; shift; }
      tmux rename-window -t "$wid" "$(tab_name "$r1" ${r2:+"$r2"})"
      win=$((win+1))
    done
  fi
  style_windows
}

# team_ready <title> — and how to get there
team_ready() {
  if [ "$MUX" = rex ]; then
    ui_title "$1" "in Rex"
    printf "  ${GREEN}✓${NC} session  ${B}%s${NC}  ${GRAY}(in Rex's session list, or: %s attach %s)${NC}\n" "$SESSION" "$INVOKE" "$SESSION" >&2
    printf "  ${GRAY}·${NC} stop     ${DIM}%s stop${NC}\n" "$INVOKE" >&2
    return 0
  fi
  ui_title "$1"
  printf "  ${GREEN}✓${NC} attach   ${B}tmux attach -t %s${NC}\n" "$SESSION" >&2
  printf "  ${GRAY}·${NC} next window ${DIM}Ctrl-b n${NC}   ${GRAY}·${NC} zoom ${DIM}Ctrl-b z${NC}   ${GRAY}·${NC} stop ${DIM}%s stop${NC}\n" "$INVOKE" >&2
}

# =====================================================================
# THE LEAD: its instructions, its program, its conversation
# =====================================================================
#   .lead          what `restore` has to know: cli, pane, the team's name and repo, and the
#                  mark in the instructions ("team") by which Codex' conversation is found
#   .orch.sh       the program of its pane
#   .lead-up       pid of that program, only there while the lead runs
#   .lead-session  what Claude Code says about the conversation when it begins
#   .news          what the lead has to be told about the team
lead_field() { sed -n "s/^$2=//p" "$1/.lead" 2>/dev/null || true; }      # out  key
lead_note() {  # out  key  value
  { grep -v "^$2=" "$1/.lead" 2>/dev/null || true; printf '%s=%s\n' "$2" "$3"; } > "$1/.lead.tmp" && mv -f "$1/.lead.tmp" "$1/.lead"
}
brief_of() { if [ "$ORCH" = codex ]; then echo "$1/ORCHESTRATOR-CODEX.md"; else echo "$1/ORCHESTRATOR.md"; fi; }

# write_brief <out> — the lead's instructions, with the roles on its team, so that it gives
# tasks to nobody else. On stdin a line for each: role, CLI, model.
# Claude keeps the strict delegation prompt, while Codex gets a lead/reviewer prompt of its
# own. One file avoids multiline shell-quoting, and claude rejects mixing an inline prompt
# with the file flag.
write_brief() {
  local out="$1" brief src r cli model; brief=$(brief_of "$out"); src="$(self_dir)/${brief##*/}"
  # Without its brief the lead would do the work itself, so do not start one.
  [ -f "$src" ] || die "the lead's instructions are missing: $src"
  {
    # {{INVOKE}} -> the command this install answers to (arkestra / ark), so the lead
    # dispatches via a command that exists here.
    sed "s|{{INVOKE}}|$INVOKE|g" "$src"
    printf '\nTHIS TEAM (%s) has exactly these roles — dispatch ONLY to them, never any other:\n' "$(lead_field "$out" team)"
    while read -r r cli model; do
      printf '  - %s: the %s (%s · %s)\n' "$r" "$(role_name "$r")" "$cli" "$model"
    done
    printf 'The user may change the team while you work. News from arkestra then says so, and "%s status" lists who is on it now: look there before you say that a role is missing.\n' "$INVOKE"
    printf 'If a task needs a role that is not on the team, tell the user (do NOT dispatch it). If they want it on the team: %s add <role>\n' "$INVOKE"
    where_it_works "${out%/.agent-out}"
  } > "$brief.tmp"
  mv -f "$brief.tmp" "$brief"
}
# where_it_works <workspace> — what the lead has to know about the branch, to put in there
where_it_works() {
  local base on; on=$(git -C "$1" symbolic-ref -q --short HEAD 2>/dev/null || true)
  printf '\nWHERE THIS TEAM WORKS: in %s, %s.\n' "$1" "$([ -n "$on" ] && echo "on the branch $on" || echo 'on no branch (a detached HEAD)')"
  if ! own_tree "$1"; then
    printf 'That is the own checkout of the user, so there is nothing to merge. Do not switch branches there unless the user asks for it.\n'; return 0
  fi
  base=$(tree_field "$1" base)
  printf 'That is a git worktree which belongs to this team alone. Commits stay on its branch, and what is not committed is in no branch at all.\n'
  [ -z "$base" ] || printf 'The branch was made from %s. Bring the commits there with "%s merge", but only if the user asks for it; never check out %s here, and leave the other folders of this repository alone.\n' "$base" "$INVOKE" "$base"
}
team_roles() { awk 'NF {print $1}' "$1/PANES.md" 2>/dev/null || true; }
team_brief() { sed -E 's/^([^ ]+) +pane=[^ ]+ +harness=([^ ]+) +model=/\1 \2 /' "$1/PANES.md" | write_brief "$1"; }

# lead_command <out> [<conversation> [<first words>]] — how the lead is started. It gets its
# brief via each CLI's native instruction surface. Claude has a system-prompt file flag.
# Codex runs in auto mode (-a never) with full filesystem access so it can control the
# multiplexer's socket for dispatch/model/stop, and uses invocation-scoped
# developer_instructions so the TUI stays idle for the human's actual first task instead of
# arkestra's control brief.
# ARKESTRA_ORCH tells the commands it runs that a lead runs them (in_lead).
lead_command() {
  local brief id="${2:-}" say=""; brief=$(shquote "$(brief_of "$1")")
  [ -z "${3:-}" ] || say=" $(shquote "$3")"
  case "$ORCH" in
    codex) printf 'ARKESTRA_ORCH=codex codex %s-a never -s danger-full-access -c developer_instructions="$(cat %s)"%s%s' \
             "${id:+resume }" "$brief" "${id:+ $id}" "$say" ;;
    *)     printf 'ARKESTRA_ORCH=claude claude --settings %s --append-system-prompt-file %s%s%s' \
             "$(shquote "$1/lead.json")" "$brief" "${id:+ --resume $id}" "$say" ;;
  esac
}

# lead_script <out> <command> [<other command>] — write .orch.sh. The other command is for a
# conversation that the CLI does not find after all: it says so and ends at once.
lead_script() {
  local out="$1" v val
  {
    echo '#!/usr/bin/env bash'
    # A Rex pane gets a fresh login environment, a tmux pane that of the server. Hand over the
    # PATH that passed pre-flight and arkestra's own settings, or `arkestra dispatch` could be
    # missing, or behave differently, in the lead's shell.
    printf 'export PATH=%s\n' "$(shquote "$PATH")"
    if [ "$MUX" = rex ]; then
      # a pane is not told when it runs on a server other than the default one
      printf 'export REX_SERVER=%s\n' "$(shquote "$REX_ENDPOINT")"
      # REX_* is hidden from the commands some orchestrators run (Codex); `stop`
      # needs to know which pane it is in.
      echo 'export ARKESTRA_BLOCK="${REX_BLOCK:-}"'
    fi
    for v in ARKESTRA_INVOKE ARKESTRA_STALL ARKESTRA_COMMAND ARKESTRA_TIMEOUT ARKESTRA_HARD_STRICT ARKESTRA_VIEW ARKESTRA_PRIVATE \
             XDG_CONFIG_HOME XDG_STATE_HOME; do
      eval "val=\${$v:-}"
      if [ -n "$val" ]; then printf 'export %s=%s\n' "$v" "$(shquote "$val")"; fi
    done
    echo 'trap : INT'      # Ctrl-C ends the orchestrator, not the pane
    printf 'up=%s\necho "$$" > "$up"\nclear\n' "$(shquote "$out/.lead-up")"
    if [ -n "${3:-}" ]; then
      printf 'began=$(date +%%s)\n%s || [ $(( $(date +%%s) - began )) -gt 8 ] || {\n%s\n}\n' "$2" "$3"
    else printf '%s\n' "$2"; fi
    printf 'rm -f "$up"\n'
    printf '[ ! -d %s ] || printf "\\n  The orchestrator has ended. Its team is still there. To go on where it stopped: %%s restore\\n\\n" %s\n' \
      "$(shquote "$out")" "$(shquote "$INVOKE")"
    printf 'exec %s\n' "$(shquote "${SHELL:-/bin/sh}")"
  } > "$out/.orch.sh.tmp"
  mv -f "$out/.orch.sh.tmp" "$out/.orch.sh"      # new inode: bash reads a running script as it goes
  echo "starting $(date +%s)" > "$out/.lead-up"
}

# lead_runs <out> — does it? It has a moment to start. Of a team from before .lead nobody
# can tell, so yes.
lead_runs() {
  local up; [ -f "$1/.lead" ] || return 0
  up=$(cat "$1/.lead-up" 2>/dev/null || true)
  case "$up" in
    "") return 1 ;;
    starting*) [ $(( $(date +%s) - ${up#starting } )) -lt 20 ] ;;
    *) kill -0 "$up" 2>/dev/null || return 1
       case "$(ps -o args= -p "$up" 2>/dev/null || true)" in ""|*.orch.sh*) return 0 ;; *) return 1 ;; esac ;;
  esac
}

# lead_conversation <out> — the id of the one it had, if that can be continued. There is none
# before the user has said something.
lead_conversation() {
  local id="" f team
  case "$ORCH" in
    codex)
      # Codex tells nobody its id, but what it was told is in the file: the mark of this team
      team=$(lead_field "$1" team); [ -n "$team" ] || return 0
      f=$(find "${CODEX_HOME:-$HOME/.codex}/sessions" -name 'rollout-*.jsonl' -newer "$1/.log-before" \
            -exec grep -lF -- "THIS TEAM ($team)" {} + 2>/dev/null | while read -r f; do
              # the lead's own, not one of the helpers that it starts
              ! head -n 1 "$f" | grep -qE '"source": ?"cli"' || printf '%s\n' "$f"
            done | tr '\n' '\0' | xargs -0 ls -t 2>/dev/null | head -n 1) || true
      id=$(printf '%s' "${f##*/}" | sed -n -E 's/^rollout-.*-([0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12})\.jsonl$/\1/p') ;;
    *)
      id=$(json_field session_id < "$1/.lead-session" 2>/dev/null) || id=""
      case "$id" in ""|*[!0-9a-zA-Z-]*) return 0 ;; esac
      ls "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"/projects/*/"$id.jsonl" >/dev/null 2>&1 || id="" ;;
  esac
  printf '%s' "$id"
}

# tell_lead <out> <text> — what has changed, unless it has just done that itself. It gets to
# know with the user's next message (Claude, by a hook) or with the next command it runs.
tell_lead() { in_lead || printf '%s\n' "$2" >> "$1/.news"; }
lead_news() {
  # whoever gets to rename the file is the one to tell it
  mv "$1/.news" "$1/.news.$$" 2>/dev/null || return 0
  echo "News from arkestra about your team:"; sed 's/^/- /' "$1/.news.$$"; rm -f "$1/.news.$$"
}

hear_news() {  # <command> — in front of what a lead gets to read anyway
  in_lead || return 0
  case "$1" in dispatch|wait|status|log) lead_news "$(git rev-parse --show-toplevel 2>/dev/null)/.agent-out" ;; esac
}

# lead_settings <out> — settings for the Claude lead, on top of the user's own:
#   env     Claude Code ends a command after 2 minutes unless the model asks for more, 10
#           at most. `wait` may take as long as the worker does.
#   hooks   the wake-up. After every command and at the end of every turn, one hook per
#           role looks whether that role has a new task (.wake-<role>). If so it stays,
#           in the background, and brings the result: with asyncRewake, exit code 2 hands
#           the hook's stderr to Claude, and wakes it if it is idle. See cmd_wake.
#           There is one for every role, as one can join the team later.
#           SessionStart leaves a mark, because hooks can be switched off: without it
#           `dispatch` tells the lead to call `wait`. It also notes which conversation this
#           is (.lead-session), so that `restore` can go on with it.
#           UserPromptSubmit brings what the user has changed about the team (lead_news).
lead_settings() {
  local out="$1" r hooks="" cmd line=""
  {
    printf '#!/usr/bin/env bash\nout=%s\n' "$(shquote "$out")"
    # the usual case, many times an hour: nothing to do, and nothing loaded for it
    declare -f lead_news
    printf 'case "$1" in line|log) : ;; news) lead_news "$out"; exit 0 ;;\n'
    printf 'start) touch "$out/.wakes"; cat > "$out/.lead-session"; exit 0 ;;\n'
    printf '*) [ -f "$out/.wake-$1" ] || exit 0; set -- wake "$1" ;; esac\n'
    printf '[ "$1" != log ] || echo "What this team has done so far, according to arkestra:"\n'
    printf 'cd "${out%%/*}" && ARKESTRA_INVOKE=%s exec bash %s "$@"\n' \
      "$(shquote "$INVOKE")" "$(shquote "$(self_dir)/arkestra.sh")"
  } > "$out/.wake.sh"
  json_str() { printf '"%s"' "$(printf '%s' "$1" | sed 's/[\\"]/\\&/g')"; }
  for r in $PRIORITY; do
    cmd=$(json_str "bash $(shquote "$out/.wake.sh") $r")
    hooks="$hooks${hooks:+, }{\"type\": \"command\", \"command\": $cmd, \"asyncRewake\": true, \"timeout\": 86400}"
  done
  # A status line that the user has set up stays: ours would replace it.
  if ! grep -qs '"statusLine"' "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json" \
         "${out%/*}/.claude/settings.json" "${out%/*}/.claude/settings.local.json"; then
    line="
  \"statusLine\": {\"type\": \"command\", \"command\": $(json_str "bash $(shquote "$out/.wake.sh") line"), \"refreshInterval\": 5},"
  fi
  cat > "$out/lead.json" <<EOF
{
  "env": {"BASH_DEFAULT_TIMEOUT_MS": "3600000", "BASH_MAX_TIMEOUT_MS": "3600000"},$line
  "hooks": {
    "SessionStart": [
      {"hooks": [{"type": "command", "command": $(json_str "bash $(shquote "$out/.wake.sh") start")}]},
      {"matcher": "compact", "hooks": [{"type": "command", "command": $(json_str "bash $(shquote "$out/.wake.sh") log")}]}
    ],
    "UserPromptSubmit": [{"hooks": [{"type": "command", "command": $(json_str "bash $(shquote "$out/.wake.sh") news")}]}],
    "PostToolUse": [{"matcher": "Bash", "hooks": [$hooks]}],
    "Stop": [{"hooks": [$hooks]}]
  }
}
EOF
}

# compose_task <role> <task> — the text a worker is actually given: the task, the
# commit contract for the git role, and the SUMMARY request every result needs.
compose_task() {
  local role="$1" task="$2"
  # GIT ROLE: the worker has no /commit slash-command, and the orchestrator must
  # NOT reason about messages/branches. So we bake the commit contract into the
  # task here: ONE commit per file/folder (NOT git add -A into one lump),
  # single-line conventional message, <=50 chars, NO body/description.
  local ftask="$task"
  if [ "$role" = git ]; then
    ftask="$task

COMMIT RULE (follow exactly; do NOT think, just apply):
- Commit ONLY the files the task names, if it names any. Leave every other change as it is: do not commit, stash, discard or reset it.
- ONE commit per file OR per folder. NEVER lump everything into a single commit. Do NOT 'git add -A' then commit once.
- A folder may be one commit ONLY if every file in it is the exact same change (e.g. a rename); otherwise commit file by file.
- For each: stage just that file/folder (git add <path>) then commit it before staging the next.
- Message format: <type>(<scope>): <description>  — types: feat fix docs style ref test chore
- SINGLE LINE ONLY. No body, no description, no extra paragraphs. Max 50 chars total. Lowercase. No trailing period.
- Use: git commit -m \"<message>\"  (one -m only; never a second -m or a heredoc body)."
  fi
  # A reader's answer is its work, and the lead gets it word for word.
  if ! writes "$role"; then
    ftask="$ftask

Your last message is handed on as it is, so put everything you found into it: the most important first, with file:line, no more than about 60 lines."
  fi
  if [ -n "$CHECK" ]; then
    ftask="$ftask

When you are finished, this command is run to check your work, and it must succeed: $CHECK"
  fi
  # ask the worker to end with a one-line summary so .done carries a real signal.
  ftask="$ftask

When done, print a final line starting with SUMMARY: that states in <=15 words what you changed or found. If you could not do the task, make that line \"SUMMARY: NOT DONE: \" and the reason."
  printf '%s' "$ftask"
}

# =====================================================================
# `arkestra dispatch <role> "<task>"` — the ORCHESTRATOR uses this to run a
# real headless task in a role's pane. Looks up the pane+model from PANES.md,
# sends the headless command (which writes .agent-out/<role>.done on exit).
# =====================================================================
# one_dispatch <out> — wait for our turn. A dispatch looks whether pane and files are free, and
# marks them as taken up to a second later; to another one in between they would look free as
# well. The lock is a link that "points" to the process which holds it: made in one step, and
# it tells whether its owner is still there.
LOCK=""
one_dispatch() {
  local lock="$1/.dispatching" i=0 pid
  until ln -sn "$$" "$lock" 2>/dev/null; do
    pid=$(readlink "$lock" 2>/dev/null || true)
    if [ -n "$pid" ] && ! supervisor_alive "$pid"; then
      [ "$(readlink "$lock" 2>/dev/null || true)" != "$pid" ] || rm -f "$lock"
      continue
    fi
    i=$((i+1)); [ "$i" -le 300 ] || die "another command has been changing this team for a minute — nothing done; try again"
    sleep 0.2
  done
  LOCK="$lock"; trap next_dispatch EXIT
}
next_dispatch() { [ -z "$LOCK" ] || rm -f "$LOCK"; LOCK=""; }

cmd_dispatch() {
  local role="" task="" waits="" effort=""
  # the options count wherever they stand: leads put them before the task and after it
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --wait)   waits=1 ;;
      --check)  shift; CHECK="${1:-}"; [ -n "$CHECK" ] || die "--check needs a command" ;;
      --effort) shift; effort="${1:-}"
                is_effort "$effort" || die "--effort is $EFFORTS" ;;
      *) if [ -n "$role" ]; then task="$task${task:+ }$1"
         else case "$1" in -*) die "dispatch: unknown option '$1'" ;; esac; role="$1"; fi ;;
    esac
    [ "$#" -eq 0 ] || shift
  done
  [ -n "$role" ] && [ -n "$task" ] || die "dispatch [--wait] [--check \"<command>\"] [--effort low|medium|high|xhigh] <role> \"<task>\""
  role=$(role_id "$role")
  local repo; repo=$(git rev-parse --show-toplevel 2>/dev/null) || die "not in a git repo"
  local out="$repo/.agent-out"
  [ ! -f "$out/PANES.md" ] || one_dispatch "$out"
  local line; line=$(awk -v r="$role" '$1==r{print; exit}' "$out/PANES.md" 2>/dev/null || true)
  if [ -z "$line" ] && is_role "$role" && [ -s "$out/PANES.md" ]; then
    die "the $(role_name "$role") is not on this team — nothing dispatched. If the user wants it: $INVOKE add $role"
  fi
  [ -n "$line" ] || die "role '$role' not found in PANES.md (is the team running?)"
  local pane harness model
  pane=$(echo "$line"    | sed -E 's/.*pane=([^ ]+).*/\1/')
  harness=$(echo "$line" | sed -E 's/.*harness=([^ ]+).*/\1/')
  model=$(echo "$line"   | sed -E 's/.*model=(.+)$/\1/')   # model is last; may contain spaces
  # Two writers in one tree ruin each other's work. A lead that is woken, not blocked, is
  # free to start one too early.
  if in_lead && writes "$role"; then
    local w; w=$(writer_at_work "$role" "$out")
    [ -z "$w" ] || die "the $(role_name "$w") is still working on the shared files — nothing dispatched, as the $(role_name "$role") would write there too; dispatch again once that result is there"
  fi
  # committing and pushing takes the user's keys and logins
  if [ "$role" = git ]; then local ARKESTRA_PRIVATE=show COMMITS=1; fi
  CHAIN=$(chain_for "$role" "$harness" "$model" "$out" "$effort")
  local own cli="$harness" was="$model"
  read -r harness own model <<EOF
$CHAIN
EOF
  EFFORT="${own#-}"
  if [ "$cli $was" != "$harness $model" ]; then
    SWITCHED="to $harness · $model, as $cli failed $(awk -F '\t' -v c="$cli" -v m="$was" -v now="$(date +%s)" '
      $2==c && $3==m { l = int((now - $1) / 60 + 1) " min ago: " $4 } END { print l }' "$out/.down")"
  fi
  if [ -n "$effort" ] && [ -z "$(harness_spec "$harness" effort x)" ]; then
    printf "  ${YELLOW}!${NC} %s cannot be told how hard to think — --effort does nothing here\n" "$harness" >&2
  fi
  WAITS="$waits"
  case "$pane" in
    block:*) rex_dispatch "$role" "$pane" "$harness" "$model" "$task" "$out" ;;
    *)       tmux_dispatch "$role" "$pane" "$harness" "$model" "$task" "$out" ;;
  esac
  next_dispatch
  [ "$role" = git ] || map_hint "$task" "$out"
  if [ -n "$waits" ]; then cmd_wait "$role" || DISPATCHED=$?; fi
}

# tmux_type <pane> <command> — into its shell. A pane that is scrolled back takes the keys for
# itself, so it leaves that first. (-q is not in every tmux.)
tmux_type() {
  tmux copy-mode -q -t "$1" 2>/dev/null || tmux send-keys -t "$1" -X cancel 2>/dev/null || true
  tmux send-keys -t "$1" "$2" Enter
}

# tmux_dispatch <role> <pane> <harness> <model> <task> <out>
tmux_dispatch() {
  local role="$1" pane="$2" harness="$3" model="$4" task="$5" out="$6"
  # Is the pane still there? A human may have closed it. Look before touching anything: a
  # dispatch that cannot run must leave the last result alone.
  team_load "$out" || die "the team's tmux session is gone — nothing dispatched; $(restart_hint)"
  if ! is_open "$role" "$out"; then
    reopen "$role" "$out" || die "tmux could not open a pane for the $(role_name "$role") — nothing dispatched"
    pane=$(pane_id "$role" "$out")
  fi
  local pane_pid; pane_pid=$(tmux display -p -t "$pane" '#{pane_pid}' 2>/dev/null || true)
  tmux_ready "$role" "$pane_pid" "$out"

  # Give this run a name, and write it down BEFORE the old result goes. The previous
  # run's watchdog may still be around, and to it a missing .done means "my worker is
  # still busy": it would report this run as hung, and interrupt it.
  local mark="$out/.current-$role" run view="" cmd
  run="$$-$(date +%s)"
  keep_run "$role" "$out"
  tree_before "$role" "$out"
  echo "$run" > "$mark"; echo "$pane_pid" > "$out/.pid-$role"
  rm -f "$out/$role.done" "$out/$role.out" "$out/.waker-$role"
  if has_view "$harness"; then view=1; new_view "$role" "$out" "$harness"; else new_view "$role" "$out"; fi
  tmux_title "$pane" "$(pane_name "$role" "$harness")"
  dispatched "$role" "$out" "$harness" "$model" "$task"

  # The run's program. The pane is sent only its name: a terminal takes in no more than
  # 1 KB of typed text at a time while the shell is still busy, and the rest of a longer
  # command would be lost. Result:
  #   <role>.out    everything the worker showed, as plain text
  #   <role>.done   line 1 = exit code, line 2 = the worker's SUMMARY, or its last line
  # The lead reads .done (tiny), and opens .out only when it needs detail.
  {
    printf '#!/usr/bin/env bash\ntrap cut=1 INT\n'
    run_tools "$role" "$out" "$CHECK"
    if [ -n "$view" ]; then
      view_script "$role" "$task"
      declare -f view_collect
    else
      # Under a PTY (pty_wrap), so the CLI keeps its colors in the pane. The typescript
      # goes to .out.raw.
      cmd=$(worker_cmd "$harness" "$model" "$(compose_task "$role" "$task")")
      run_banner_for "$role" "$harness" "$model" "$task" > "$out/.runhdr-$role"
      # shellcheck disable=SC2016  # for the program, not for us
      printf 'empty=%s\ncat "$out/.runhdr-$role"\n%s\nec=$?\n' "$(shquote "$EMPTY_RUN")" \
        "$(pty_wrap "trap : INT; $cmd 2>&1" "$(shquote "$out/$role.out.raw")")"
      cat <<'EOF'
# Strip, in order: color and cursor escapes; carriage returns; backspace/EOT bytes; the
# "^D" that BSD script starts with, and the lines util-linux's puts around it all. As bytes:
# sed would stop at one that is no UTF-8.
view_collect() {
  LC_ALL=C sed -E -e "s/$(printf '\033')\[[0-9;]*[a-zA-Z]//g; s/$(printf '\r')//g; s/[$(printf '\010\004')]//g; 1s/^\^D//" \
    -e '1{/^Script started on /d;}' -e '${/^Script done on /d;}' "$out/$role.out.raw" 2>/dev/null | valid > "$out/$role.out"
  if [ "$ec" = 0 ] && ! grep -q '[^[:space:]]' "$out/$role.out"; then ec=1; echo "$empty" | tee "$out/$role.out"; fi
  # the LAST summary line: a CLI that echoes its prompt shows our request first
  sum=$(sed -n 's/^[[:space:]]*SUMMARY: *//p' "$out/$role.out" | tail -n 1)
  [ -n "$sum" ] || sum=$(grep -v '^[[:space:]]*$' "$out/$role.out" | tail -n 1)
}
EOF
    fi
    printf 'mark=%s run=%s\n' "$(shquote "$mark")" "$(shquote "$run")"
    cat <<'EOF'
# Once the watchdog has given up on this run, or the role has another one, a late
# finish must not report over that. Moved into place, so `wait` never reads half.
mine() { [ "$(cat "$mark" 2>/dev/null)" = "$run" ]; }
mine || exit 0
view_collect "$role" "$out"      # an empty answer turns into a failure here
wrap_up
mine || exit 0
[ ! -f "$out/.view-$role" ] || view_collect "$role" "$out"      # with what wrap_up added
put_result "$role" "$run" "$out" "$ec" "$sum"
EOF
  } > "$out/.run-$role.tmp"
  mv -f "$out/.run-$role.tmp" "$out/.run-$role.sh"     # new inode: bash reads a running script as it goes
  tmux_type "$pane" "clear; bash $(shquote "$out/.run-$role.sh")"
  tmux_start_supervisor "$role" "$pane" "$run" "$out"

  say_dispatched "$role" "$pane" "$out"
}

# dispatched <role> <out> — a new run: note when it began, and that nobody knows its result
dispatched() {
  date +%s > "$2/.since-$1"; : > "$2/.open-$1"
  new_run "$@"
}
# reported <role> <out> — now the lead knows
reported() { local f; for f in open wake waker waiter; do rm -f "${2:?}/.$f-$1"; done; }

writes() { case "$1" in coding|impl|git) return 0 ;; *) return 1 ;; esac; }
# writer_at_work <role> <out> — another role that writes and has no result yet
writer_at_work() {
  local r
  for r in $PRIORITY; do
    if [ "$r" != "$1" ] && writes "$r" && [ ! -f "$2/$r.done" ] \
       && { [ -f "$2/.current-$r" ] || [ -f "$2/.block-$r" ]; }; then echo "$r"; return 0; fi
  done
}

# say_dispatched <role> <where> <out> — and what the lead has to do next
say_dispatched() {
  local next="then: $INVOKE wait $1"
  if [ -n "$WAITS" ]; then next="waiting for its result"
  elif wakes_lead "$3"; then
    : > "$3/.wake-$1"
    next="its result will come to you by itself: end your turn, do not wait"
  fi
  limits "$1" "$3"
  printf "${GREEN}dispatched${NC} %s -> %s  ${GRAY}(%s; hung after %ss of silence)${NC}\n" "$(role_name "$1")" "$2" "$next" "$L_STALL"
}

# pane_busy <pid> — does something run in front of this shell? If ps cannot tell, no.
pane_busy() {
  # shellcheck disable=SC2046
  set -- $(ps -o pgid= -o tpgid= -p "$1" 2>/dev/null)
  [ "$#" -eq 2 ] && [ "$1" != "$2" ]
}

# tmux_ready <role> <pane pid> <out> — refuse to type into a pane that is not at its
# shell. A worker at work would get the text as input, or run the task after its own and
# report into the new one's files; an editor the user opened there would, too.
tmux_ready() {
  local role="$1" i=0 run age name; name=$(role_name "$1")
  run=$(cat "$3/.current-$role" 2>/dev/null || true)
  if [ -n "$run" ] && [ ! -f "$3/$role.done" ]; then
    case "$run" in
      "ended "*) ! supervisor_alive "$(cat "$3/.sup-$role" 2>/dev/null || true)" \
                   || die "the $name hung and is being ended — nothing dispatched; run: $INVOKE wait $role" ;;
      *) age=$(( $(date +%s) - ${run##*-} ))           # typed a moment ago: not started yet
         if pane_busy "$2" || [ "$age" -lt 5 ]; then
           die "the $name is still working — nothing dispatched; run: $INVOKE wait $role"
         fi ;;
    esac
  fi
  # the result is there a moment before the pane is back at its shell
  while pane_busy "$2"; do
    i=$((i+1)); [ "$i" -le 25 ] || die "something is running in the $name pane — nothing dispatched; quit it first"
    sleep 0.2
  done
}

tmux_start_supervisor() {  # role  pane  run  out
  ( set +e; trap '' HUP; tmux_supervise "$1" "$2" "$3" "$4" ) >/dev/null 2>&1 </dev/null &
  echo "$!" > "$4/.sup-$1"
}

# tmux_result <role> <run> <out> <code> <summary>
tmux_result() { late_result "$3/.current-$1" "$@" || true; }

# tmux_supervise <role> <pane> <run> <out> — the watchdog: follow one run to its result.
# Even with auto-approve flags, a worker can hang (a prompt the flag failed to suppress,
# a deadlock, a stuck network call) — then .done never appears and the orchestrator
# waits forever. So silence is timed, and hang_verdict decides when it has lasted too
# long (see limits); past the wall-clock cap (ARKESTRA_TIMEOUT) less is enough, but a
# worker that keeps showing progress is never ended for being slow, unless
# ARKESTRA_HARD_STRICT=1 makes the cap absolute.
# PROGRESS IS MEASURED FROM TWO SOURCES, and either one counts:
#   1. the pane's visible content (tmux capture-pane), and
#   2. the size of the live output file: the events, or the typescript (.out.raw).
# For a typescript the pane is the reliable one. BSD `script` (macOS) BLOCK-buffers
# it: a worker printing a line a second leaves .out.raw at 0 bytes for minutes.
# Watching the file alone killed healthy macOS workers as "hung" — measured: 20s of
# visible per-second output with .out.raw still empty. Events are written at once,
# also those that show nothing in the pane, such as a model thinking.
tmux_supervise() {
  local role="$1" pane="$2" run="$3" out="$4"
  local d="$out/$role.done" mark="$out/.current-$role" pane_pid
  local hard="${ARKESTRA_TIMEOUT:-300}" view="" grows="$out/$role.out.raw"
  local now sig last_sig="" quiet late reason verdict="" code=124 seen="" who=""
  pane_pid=$(cat "$out/.pid-$role" 2>/dev/null)
  if [ -f "$out/.view-$role" ]; then view=1; grows="$out/$role.events.jsonl"; fi
  limits "$role" "$out"
  now=$(date +%s)
  local deadline=$(( now + hard )) last_change="$now"
  # A new tmux server hands out the same pane numbers again, so go by the process:
  # what looks like our pane may be another team's.
  same_pane() { [ "$(tmux display -p -t "$pane" '#{pane_pid}' 2>/dev/null)" = "$pane_pid" ]; }

  # Over when the run has its result, or is no longer the role's current one (the role
  # got a new task, or the team was stopped).
  while [ ! -f "$d" ] && [ "$(cat "$mark" 2>/dev/null)" = "$run" ]; do
    if ! same_pane; then
      code=1; verdict="CLOSED: the pane was closed before the worker finished"; break
    fi
    now=$(date +%s)
    note_procs "$role" "$out"
    if [ -s "$out/.who-$role" ] && [ "$(head -n 1 "$out/.who-$role")" != "$who" ]; then      # another took over
      who=$(head -n 1 "$out/.who-$role"); limits "$role" "$out"; tmux_title "$pane" "$(pane_name "$role" "$who")"
      last_sig=""; [ "${ARKESTRA_HARD_STRICT:-0}" = 1 ] || deadline=$(( now + hard ))      # its time begins now
    fi
    # PROGRESS SIGNATURE: the pane's visible content plus the size of the output.
    # cksum over capture-pane is cheap and changes on any redraw — including a
    # spinner tick, which is exactly the "still thinking" evidence a
    # size-based check misses while script buffers.
    # With events, only they are progress: the pane has a clock that runs by itself.
    sig=$(size_of "$grows")
    [ -z "$view" ] || seen="$sig"
    [ -n "$view" ] || sig="$sig|$(tmux capture-pane -p -t "$pane" 2>/dev/null | cksum 2>/dev/null)"
    if [ -f "$out/.checking-$role" ]; then sig="$sig|check"; fi
    if [ "$sig" != "$last_sig" ]; then last_sig="$sig"; last_change="$now"; fi
    quiet=$(( now - last_change ))
    late=0; [ "$now" -lt "$deadline" ] || late=1
    if [ "$late" = 1 ] && [ "${ARKESTRA_HARD_STRICT:-0}" = 1 ]; then
      verdict="TIMEOUT: exceeded the ${hard}s cap"; break
    fi
    # Look for a prompt first: a pane frozen ON A PROMPT is blocked on a human, not
    # wedged, and that is the difference between "retry it" and "go approve
    # something". The sentinel's line 2 is what `wait` prints to the orchestrator, so
    # the distinction has to be carried there. (A step view cannot show one.)
    if [ -z "$view" ] && [ "$quiet" -ge "$L_SOON" ] && reason=$(pane_blocked_reason "$pane"); then
      verdict="BLOCKED: waiting on $reason after ${quiet}s (headless worker: no one can answer it)"; break
    fi
    if verdict=$(hang_verdict "$role" "$out" "$quiet" "$late" "$seen"); then break; fi
    verdict=""
    sleep 3
  done

  # If WE declared the hang (not a clean finish), reclaim the pane: SIGINT the
  # stuck process so the pane's shell survives and returns to its idle banner —
  # otherwise a zombie worker would eat the next dispatch's keystrokes. Marking the
  # run as ended first keeps the interrupted worker from writing a result of its own.
  # Escalate to respawn only if C-c doesn't land the pane back at idle within a
  # couple seconds. The result comes LAST: the lead may dispatch the moment it is
  # there, and must not find a pane that is still being cleaned up.
  [ -n "$verdict" ] && [ ! -f "$d" ] && [ "$(cat "$mark" 2>/dev/null)" = "$run" ] || return 0
  echo "ended $run" > "$mark"
  note_procs "$role" "$out"
  if same_pane; then tmux send-keys -t "$pane" C-c 2>/dev/null || true; sleep 2; fi
  end_procs "$role" "$out"
  if same_pane; then
    now=0; until shell_in_front "$pane_pid" || [ "$now" -ge 10 ]; do now=$((now+1)); sleep 0.1; done
    # Is the pane back at its shell? Ask the terminal which process group is in
    # front. The NAME of the front process will not do: the worker's wrapper is a
    # bash as well, so a worker that ignores Ctrl-C used to pass for an idle shell.
    if same_pane && ! shell_in_front "$pane_pid"; then
      # still wedged -> hard reclaim: respawn the pane to a fresh idle shell that
      # re-shows the role's banner (same as launch).
      tmux respawn-pane -k -t "$pane" \
        "clear; cat $(shquote "$out/.banner-$role") 2>/dev/null; exec ${SHELL:-/bin/zsh}" 2>/dev/null
    fi
  fi
  [ -z "$view" ] || [ -s "$out/$role.out" ] || view_collect "$role" "$out"
  tmux_result "$role" "ended $run" "$out" "$code" "$verdict"
}

# tmux_wait <role> <out> — block until .done exists
tmux_wait() {
  local role="$1" out="$2" mark="$2/.current-$1" d="$2/$1.done" i=0 run name; name=$(role_name "$1")
  [ -f "$d" ] || [ -f "$mark" ] || die "nothing has been dispatched to the $name yet"
  while [ ! -f "$d" ]; do
    run=$(cat "$mark" 2>/dev/null) || die "the team was stopped, or the $name got another task, while waiting for it"
    # Without a watchdog nothing would ever end a run whose worker is gone (a reboot, a
    # killed process group), so make sure there is one, now and every 5s or so.
    if [ $(( i % 10 )) -eq 0 ] && ! supervisor_alive "$(cat "$out/.sup-$role" 2>/dev/null)" && [ ! -f "$d" ]; then
      case "$run" in
        "ended "*) tmux_result "$role" "$run" "$out" 124 "STALL: the worker hung and was ended" ;;
        *) tmux_start_supervisor "$role" "$(sed -n "s/^$role .*pane=\([^ ]*\).*/\1/p" "$out/PANES.md")" "$run" "$out" ;;
      esac
    fi
    i=$((i+1)); sleep 0.5
  done
}

# =====================================================================
# `arkestra wait <role>` — BLOCK until the role's .done exists, then print
# its two lines and exit with the worker's own exit code. This is the
# orchestrator's ONE move after dispatch: a single blocking call instead of a
# poll loop in Claude's context (which burns tokens re-reading state). The
# dispatch watchdog guarantees a .done appears within the timeout, so this can
# never hang forever. Output is deliberately tiny and fixed-format.
#   exit 0  -> success   nonzero -> the worker failed   124 -> timed out/hung
#   exit 75 -> (Rex) alive, but waiting for a human to answer it in its pane
# =====================================================================
cmd_wait() {
  local any="" roles="" open="" r one rc=0 repo out
  while [ "$#" -gt 0 ]; do
    case "$1" in --any) any=1 ;; -*) die "wait [--any] [<role>...]" ;; *) roles="$roles $(role_id "$1")" ;; esac; shift
  done
  repo=$(git rev-parse --show-toplevel 2>/dev/null) || die "not in a git repo"
  out="$repo/.agent-out"
  # PANES.md confirms the role is on this team; otherwise there's nothing to wait on.
  for r in $roles; do
    awk -v r="$r" '$1==r{f=1} END{exit !f}' "$out/PANES.md" 2>/dev/null \
      || die "role '$r' not on the running team (no $r line in PANES.md)"
  done
  for r in ${roles:-$PRIORITY}; do [ ! -f "$out/.open-$r" ] || open="$open $r"; done
  if [ -z "$roles" ]; then
    [ -n "$open" ] || die "wait [--any] [<role>...] — nothing to wait for: every result has been reported"
    roles="$open"
  elif [ -n "$any" ] && [ -n "$open" ]; then roles="$open"; fi      # not the same one twice
  # While the lead waits, the hooks keep quiet; what `wait` has reported is old news.
  if wakes_lead "$out"; then for r in $roles; do echo "$$" > "$out/.waiter-$r"; done; fi
  if [ -n "$any" ]; then wait_any "$roles" "$out"; return; fi
  for r in $roles; do
    one=0; await_result "$r" "$out" || one=$?
    if [ "$one" = 0 ]; then reported "$r" "$out"; show_result "$r" "$out" || one=$?; fi
    [ "$rc" != 0 ] || rc="$one"
  done
  return "$rc"
}

# wait_any <roles> <out> — the first of them that has a result, or needs a human
wait_any() {
  local tmp r p rc="" left="" pids=""
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/arkestra.XXXXXX")
  for r in $1; do
    ( rc=0; await_result "$r" "$2" > "$tmp/$r.txt" 2>&1 || rc=$?; echo "$rc" > "$tmp/$r.rc" ) &
    pids="$pids $r:$!"
  done
  while [ -z "$rc" ]; do
    for p in $pids; do
      r="${p%%:*}"
      kill -0 "${p#*:}" 2>/dev/null || { rc=$(cat "$tmp/$r.rc" 2>/dev/null || echo 1); break; }
    done
    [ -n "$rc" ] || sleep 0.2
  done
  for p in $pids; do
    [ "${p%%:*}" != "$r" ] || continue
    left="$left${left:+, }$(role_name "${p%%:*}")"
    kill "${p#*:}" 2>/dev/null || true; wait "${p#*:}" 2>/dev/null || true
  done
  cat "$tmp/$r.txt" >&2
  rm -rf "${tmp:?}"
  if [ "$rc" = 0 ]; then reported "$r" "$2"; show_result "$r" "$2" || rc=$?; fi
  [ -z "$left" ] || printf "  ${GRAY}no result yet: %s (then: %s wait --any)${NC}\n" "$left" "$INVOKE"
  return "$rc"
}

# wakes_lead <out> — does a result come to the lead by itself? Only to a Claude lead, and
# only if its hooks run.
wakes_lead() { [ "${ARKESTRA_ORCH:-}" = claude ] && [ -f "$1/.wakes" ]; }

# cmd_wake <role> — not a command for people: the Claude lead's hooks run it (see
# lead_settings). Waits for the role's result in the background and hands it over.
#   .wake-<role>    there is something to wait for. Holds the question that the lead has
#                   been told about already, if its worker is waiting for a human
#   .waker-<role>   pid of the watcher whose word counts; gone once the lead knows
#   .waiter-<role>  pid of a `wait` that the lead runs itself
# Exit code 2 wakes the lead; anything else is silent.
cmd_wake() {
  local role="${1:-}" out told text rc=0
  out="$(git rev-parse --show-toplevel 2>/dev/null)/.agent-out"
  # several hooks may look at once; whoever gets to rename the file is the one
  mv "$out/.wake-$role" "$out/.wake-$role.$$" 2>/dev/null || return 0
  told=$(cat "$out/.wake-$role.$$"); rm -f "$out/.wake-$role.$$"
  echo "$$" > "$out/.waker-$role"
  while [ -n "$told" ] && [ ! -f "$out/$role.done" ] && [ "$(cat "$out/$role.blocked" 2>/dev/null)" = "$told" ]; do sleep 1; done

  text=$(await_result "$role" "$out" 2>&1) || rc=$?
  if [ "$rc" != 0 ] && [ "$rc" != 75 ]; then return 0; fi                    # the team was stopped
  if [ "$(cat "$out/.waker-$role" 2>/dev/null)" != "$$" ]; then return 0; fi     # already known, or replaced
  if supervisor_alive "$(cat "$out/.waiter-$role" 2>/dev/null || true)"; then return 0; fi
  rm -f "$out/.waker-$role"
  lead_runs "$out" || return 0      # it is gone, and `restore` lets the next one know
  if [ "$rc" = 0 ]; then rm -f "$out/.open-$role"; text=$(show_result "$role" "$out" 2>&1) || true; fi
  printf '%s\n' "$text" | sed "s/$(printf '\033')\[[0-9;]*m//g" >&2
  return 2
}

# await_result <role> <out> — block until it is there, or return 75: waits for a human.
# Block in this subprocess — NOT in the orchestrator's context. The watchdog writes a 124
# sentinel if the worker hangs, so this is bounded.
await_result() {
  if grep -q "^$1 .*pane=block:" "$2/PANES.md"; then rex_wait "$1" "$2"
  else tmux_wait "$1" "$2"; fi
}

# read_result <role> <out> — sets R_CODE and R_SUM from .done, and R_WORD, what to call it.
# A worker that says "NOT DONE" has ended well, but its task is not done: that is a failure.
read_result() {
  R_CODE=$(sed -n 1p "$2/$1.done" 2>/dev/null); R_CODE="${R_CODE:-1}"
  R_SUM=$(sed -n 2p "$2/$1.done" 2>/dev/null)
  case "$R_CODE:$R_SUM" in
    [01]:"NOT DONE"*) R_CODE=1; R_WORD="NOT DONE"; R_SUM=$(printf '%s' "$R_SUM" | sed 's/^NOT DONE[: -]*//') ;;
    0:*)           R_WORD="done" ;;
    124:BLOCKED:*) R_WORD="BLOCKED ON A PROMPT" ;;
    124:*)         R_WORD="TIMED OUT/HUNG" ;;
    *) if sed 1,2d "$2/$1.done" 2>/dev/null | grep -q '^check: FAILED'; then R_WORD="CHECK FAILED"
       else R_WORD="FAILED (exit $R_CODE)"; fi ;;
  esac
}

# show_result <role> <out> — tell it in a few lines, and return the worker's exit code
show_result() {
  local role="$1" out="$2" log=".agent-out/$1.out" name; name=$(role_name "$1")
  read_result "$role" "$out"
  if [ "$R_CODE" = 0 ]; then
    printf "${GREEN}✓ %s done${NC}  %s\n" "$name" "$R_SUM"
    sed -e 1,2d -e 's/^/  /' "$out/$role.done"
    writes "$role" || show_answer "$role" "$out"
    return 0
  fi
  {
    printf "${RED}✗ %s %s${NC}  %s\n" "$name" "$R_WORD" "$R_SUM"
    sed -e 1,2d -e 's/^/  /' "$out/$role.done"
    [ "$R_WORD" != "CHECK FAILED" ] || log=".agent-out/$role.check"
    # They need different responses from the lead: a prompt no headless worker can answer,
    # and everything else.
    if [ "$R_WORD" = "BLOCKED ON A PROMPT" ]; then
      printf "  ${YELLOW}↳ The worker is waiting for input nobody can give. Tell the user what to approve (check the %s pane); retrying the same task will block again.${NC}\n" "$name"
    elif [ "${ARKESTRA_ORCH:-}" = codex ]; then
      printf "  ${YELLOW}↳ Decide next step: inspect %s, retry narrower, swap model, or ask.${NC}\n" "$log"
    else
      printf "  ${YELLOW}↳ HALT: do NOT do this work yourself. Report it; inspect %s only if needed.${NC}\n" "$log"
    fi
  } >&2
  # exit code mirrors the worker so a caller (or the orchestrator) can branch on it.
  return "$R_CODE"
}

# show_answer <role> <out> — what a reader found, in full: that is its work, and 15 words
# do not hold it. Asking for a file costs the lead another request, so a long answer is
# all that is left in one.
show_answer() {
  local f="$2/$1.answer.md" n
  if [ ! -f "$f" ]; then [ ! -f "$2/$1.out" ] || cp "$2/$1.out" "$f"; fi      # a CLI without events
  n=$(grep -c '[^[:space:]]' "$f" 2>/dev/null) || return 0
  [ "$n" -gt 1 ] || return 0
  if [ "$(size_of "$f")" -le 6000 ]; then
    printf "\nThe %s's answer, in full (also in .agent-out/%s.answer.md):\n\n" "$(role_name "$1")" "$1"; cat "$f"
  else
    printf "  its answer, %s lines: .agent-out/%s.answer.md\n" "$n" "$1"
  fi
}

# =====================================================================
# `arkestra ping` — does every role answer? The pre-flight knows which models a CLI
# lists, but not whether its login still works. So this asks each for a word, all at the
# same time, in an empty folder.
# =====================================================================
# ping_one <folder> <cli> <model> — leaves "ok" or "fail", the seconds, and the reason
ping_one() {
  local d="$1" text="Reply with the single word ok. Do not use any tools." cmd view="" p i=0 ec=0 t0 res="" why=""
  mkdir -p "$d/w"; git init -q "$d/w" >/dev/null 2>&1 || true
  if has_view "$2"; then view=1; cmd=$(harness_spec "$2" events "$(shquote "$3")" "$(shquote "$text")")
  else cmd=$(worker_cmd "$2" "$3" "$text"); fi
  t0=$(date +%s)
  [ ! -f "${d%/*}/stop" ] || return 0
  ( cd "$d/w" && exec bash -c "$cmd" ) > "$d/out" 2> "$d/err" </dev/null & p=$!
  proc_line "$p" > "$d/.procs-ping"
  while kill -0 "$p" 2>/dev/null; do
    i=$((i+1))
    if [ "$i" -gt $(( ${ARKESTRA_PING:-60} * 5 )) ] || [ -f "${d%/*}/stop" ]; then
      end_procs ping "$d"; wait "$p" 2>/dev/null || true
      printf 'fail\n%s\nno answer within %ss\n' "$(( $(date +%s) - t0 ))" "${ARKESTRA_PING:-60}" > "$d/result"; return 0
    fi
    sleep 0.2
  done
  wait "$p" 2>/dev/null || ec=$?
  if [ -n "$view" ]; then
    res=$(render result "$2" "$d/w" < "$d/out" 2>/dev/null | head -n 2) || true
    case "$res" in ok*) : ;; *) [ "$ec" != 0 ] || ec=1; why=$(printf '%s\n' "$res" | sed -n 2p) ;; esac
  elif [ "$ec" = 0 ] && ! grep -q '[^[:space:]]' "$d/out"; then ec=1; why="it ended without an answer"; fi
  if [ "$ec" != 0 ] && [ -z "$why" ]; then
    why=$(cat "$d/out" "$d/err" | sed "s/$(printf '\033')\[[0-9;?]*[a-zA-Z]//g" | grep -v '^{' | no_stack | reason) || true
  fi
  rm -f "$d/.procs-ping"
  printf '%s\n%s\n%s\n' "$([ "$ec" = 0 ] && echo ok || echo fail)" "$(( $(date +%s) - t0 ))" "${why:-exit code $ec}" > "$d/result"
}

ping_end() {  # <folder with one folder per question>
  local d; : > "$1/stop"
  for d in "$1"/*/; do [ ! -f "$d/.procs-ping" ] || end_procs ping "${d%/}" & done
  wait; rm -rf "$1"
}

cmd_ping() {
  local roles="" r harness model tmp key pids="" rc=0 sec why name last=""
  for r in "$@"; do
    r=$(role_id "$r"); is_role "$r" || die "ping [<role>...] — roles: $PRIORITY"
    roles="$roles $r"
  done
  if [ -z "$roles" ]; then
    for r in $PRIORITY; do if command -v "$(harness_for "$r")" >/dev/null 2>&1; then roles="$roles $r"; fi; done
  fi
  [ -n "$roles" ] || die "none of the CLIs is installed; run: $INVOKE install"
  # Hiding private files can mean adding a profile to a CLI's settings, and there is
  # nothing to hide here: a question changes nobody's settings.
  export ARKESTRA_PRIVATE=show
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/arkestra.XXXXXX")
  # a script's background jobs do not get Ctrl-C, so end what still runs
  # shellcheck disable=SC2064
  trap "ping_end '${tmp:?}'" EXIT
  trap 'exit 130' INT; trap 'exit 143' TERM
  for r in $roles; do
    harness=$(harness_for "$r"); model=$(conf_get "$r"); [ -n "$model" ] || model=$(default_for "$harness")
    chain_for "$r" "$harness" "$model" /nonexistent | sed "s/^/$r /"
  done > "$tmp/all"
  while read -r r harness EFFORT model <&3; do      # those with the same CLI and settings share an answer
    EFFORT="${EFFORT#-}"; key=$(printf '%s' "$harness $model $EFFORT" | tr -c 'a-zA-Z0-9' _)
    printf '%s\t%s\t%s\t%s\n' "$r" "$key" "$harness" "$model" >> "$tmp/list"
    [ ! -d "$tmp/$key" ] || continue
    mkdir "$tmp/$key"; ping_one "$tmp/$key" "$harness" "$model" 3<&- & pids="$pids $!"
  done 3< "$tmp/all"
  while IFS="$(printf '\t')" read -r r key harness model; do
    # shellcheck disable=SC2086
    while [ ! -s "$tmp/$key/result" ] && kill -0 $pids 2>/dev/null; do sleep 0.2; done
    [ -s "$tmp/$key/result" ] || printf 'fail\n0\nit could not be asked\n' > "$tmp/$key/result"
    sec=$(sed -n 2p "$tmp/$key/result"); why=$(sed -n 3p "$tmp/$key/result" | clip 200)
    name=$(role_name "$r"); if [ "$r" = "$last" ]; then name="  or"; fi; last="$r"
    if [ "$(head -n 1 "$tmp/$key/result")" = ok ]; then
      printf "  ${GREEN}✓${NC} ${B}%-12s${NC}  ${CYAN}%s${NC} ${GRAY}· %s${NC}  answered in %ss\n" "$name" "$harness" "$model" "$sec"
    else
      rc=1; printf "  ${RED}✗${NC} ${B}%-12s${NC}  ${CYAN}%s${NC} ${GRAY}· %s${NC}\n                  %s\n" "$name" "$harness" "$model" "$why"
    fi
  done < "$tmp/list"
  return "$rc"
}

# =====================================================================
# `arkestra log` — every task of the team and what came of it. A role's files are
# overwritten by its next task, so each run also has a folder of its own, log/<number>.
# =====================================================================
run_list() {
  local d
  for d in "$1"/log/*/; do d="${d%/}"; d="${d##*/}"; case "$d" in *[!0-9]*) : ;; *) echo "$d" ;; esac; done | sort -n
}
last_run() { local n; n=$(run_list "$1" | tail -n 1); echo "${n:-0}"; }

# new_run <role> <out> <cli> <model> <task> — a folder for the run that has just begun
new_run() {
  local n; mkdir -p "$2/log" || return 0; n=$(last_run "$2")
  while n=$((n+1)); ! mkdir "$2/log/$n" 2>/dev/null; do [ "$n" -lt 99999 ] || return 0; done
  printf '%s\n' "$1" "$3" "$4" "${EFFORT:-}" "$(cat "$2/.since-$1")" "$(date +%H:%M)" > "$2/log/$n/who"
  printf '%s\n' "$5" > "$2/log/$n/task"
  echo "$n" > "$2/.log-$1"
}
# keep_run <role> <out> — copy the result of the role's last run there, if it has one
keep_run() {
  local n f
  n=$(cat "$2/.log-$1" 2>/dev/null) && [ -d "$2/log/$n" ] && [ -f "$2/$1.done" ] || return 0
  for f in "done" out answer.md check; do [ ! -f "$2/$1.$f" ] || cp "$2/$1.$f" "$2/log/$n/$f" || true; done
  for f in ended tokens changed; do cp "$2/.$f-$1" "$2/log/$n/$f" 2>/dev/null || true; done
  if [ -s "$2/.who-$1" ]; then      # who really did it
    f=$(sed -n 1p "$2/log/$n/who"; cat "$2/.who-$1"; sed 1,4d "$2/log/$n/who"); printf '%s\n' "$f" > "$2/log/$n/who"
  fi
}
# runs <out> <total only?> — the list, or its last line. One awk for all of it, as a long
# day has a hundred runs.
runs() {
  local r n before live=" " files="" names=""
  before=$(cat "$1/.log-before" 2>/dev/null || echo 0)
  for r in $PRIORITY; do
    names="$names$r=$(role_name "$r");"
    keep_run "$r" "$1"
    [ -f "$1/$r.done" ] || ! supervisor_alive "$(cat "$1/.sup-$r" 2>/dev/null || true)" || live="$live$(cat "$1/.log-$r" 2>/dev/null) "
  done
  for n in $(run_list "$1"); do
    [ "$n" -gt "$before" ] || continue
    for r in who task ended "done" tokens; do [ ! -s "$1/log/$n/$r" ] || files="$files $n/$r"; done
  done
  [ -n "$files" ] || return 0
  # shellcheck disable=SC2086
  # LC_ALL=C: macOS's awk gives up on a byte that is not UTF-8, and any output can have one
  ( cd "$1/log" && LC_ALL=C awk -v now="$(date +%s)" -v live="$live" -v total="${2:-}" -v before="$before" -v names="$names" \
      -v green="$(printf "$GREEN")" -v red="$(printf "$RED")" -v cyan="$(printf "$CYAN")" \
      -v gray="$(printf "$GRAY")" -v bold="$(printf "$B")" -v nc="$(printf "$NC")" '
    function short(t, n,   w, k, i, u) {      # by words, as some awks count bytes
      if (length(t) <= n) return t
      k = split(t, w, " "); u = w[1]
      for (i = 2; i <= k && length(u) + length(w[i]) < n; i++) u = u " " w[i]
      return u " …"
    }
    function role(id,   i, k, l, p) {
      k = split(names, l, ";"); for (i = 1; i <= k; i++) { split(l[i], p, "="); if (p[1] == id) return p[2] }
      return id
    }
    function took(s) { return s < 60 ? s "s" : s < 3600 ? int(s / 60) "m " s % 60 "s" : int(s / 3600) "h " int(s % 3600 / 60) "m" }
    function amount(t) { return t < 1000 ? t : t < 1000000 ? int(t / 1000 + 0.5) "k" : int(t / 100000 + 0.5) / 10 "M" }
    FNR == 1 { split(FILENAME, f, "/"); n = f[1]; what = f[2]; if (what == "who") order[++runs] = n }
    what == "who" { who[n, FNR] = $0 }
    what == "task" && task[n] == "" { sub(/^[ \t]*(GOAL|Goal)[: \t]*/, ""); sub(/^[ \t]+/, ""); task[n] = $0 }
    what == "ended" { ended[n] = $0 }
    what == "done" { if (FNR == 1) code[n] = $0; else if (FNR == 2) sum[n] = $0
                     else if (/^changed: [0-9]/) { sub(/^changed: /, ""); sub(/:.*/, ""); changed[n] = $0 }
                     else if (/^committed: /) changed[n] = $0
                     else if (/^check: FAILED/) checked[n] = 1 }
    what == "tokens" { used += $0 }
    END {
      for (i = 1; i <= runs; i++) {
        n = order[i]; s = sum[n]; c = code[n]; end = ended[n]; word = ""
        if (c == "") { end = now
          if (index(live, " " n " ")) { mark = cyan "▶"; working++ } else { mark = gray "–"; s = "given up"; end = who[n, 5]; lost++ } }
        else if (c == 0 && s !~ /^NOT DONE/) { mark = green "✓"; good++ }
        else { mark = red "✗"; bad++; if (checked[n]) word = "CHECK FAILED: " }
        if (end == "") end = who[n, 5]
        time = end - who[n, 5]; if (time < 0) time = 0
        all += time
        if (total) continue
        printf "  %s%3d%s  %s  %s%-12s%s  %-7s  %s%s %s\n", gray, n, nc, who[n, 6], bold, role(who[n, 1]), nc, took(time), mark, nc, short(task[n], 78)
        s = short(word s, 100); if (changed[n] != "") s = s (s == "" ? "" : " · ") changed[n]
        if (s != "") printf "%39s%s%s%s\n", "", gray, s, nc
      }
      line = (total ? "" : "\n") "  " runs (runs == 1 ? " task: " : " tasks: ") good + 0 " done"
      if (bad) line = line ", " bad " failed"
      if (lost) line = line ", " lost " given up"
      if (working) line = line ", " working " at work"
      line = line " · " took(all) " of work"; if (used) line = line " · " amount(used) " tokens"
      print line
    }' $files )
}
cmd_log() {
  local repo out d n f
  repo=$(git rev-parse --show-toplevel 2>/dev/null) || die "not in a git repo"
  out="$repo/.agent-out"; n="${1:-}"
  if [ -z "$n" ]; then
    d=$(runs "$out") || true
    if [ -n "$d" ]; then printf '%s\n' "$d"; printf "  ${GRAY}one of them in full: %s log <number>${NC}\n" "$INVOKE"
    else printf "  no task was given to a team here yet.\n"; fi
    return 0
  fi
  case "$n" in *[!0-9]*) die "log [<number>]" ;; esac
  d="$out/log/$n"; [ -f "$d/who" ] || die "there is no task $n here; the list: $INVOKE log"
  for f in $PRIORITY; do keep_run "$f" "$out"; done
  printf "  ${B}%s${NC} ${GRAY}· %s · %s · %s${NC}\n\n" "$(role_name "$(sed -n 1p "$d/who")")" "$(sed -n 2p "$d/who")" "$(sed -n 3p "$d/who")" "$(sed -n 6p "$d/who")"
  sed 's/^/  │ /' "$d/task"; echo
  if [ -f "$d/out" ]; then cat "$d/out"; fi
  if [ -f "$d/done" ]; then
    printf "\n  ${B}result${NC}  exit code %s\n" "$(head -n 1 "$d/done")"; sed -e 1d -e 's/^/  /' "$d/done"
  else printf "  ${GRAY}no result yet${NC}\n"; fi
}

# =====================================================================
# `arkestra status` — a line per role: what it does now, or how it ended. Only looks:
# nothing is changed or started.
# =====================================================================
# role_state <line of PANES.md> <out> [<bytes>] — sets S_ROLE, S_NAME, S_CLI, S_COLOR, S_STATE, S_MORE.
# With <bytes> only the end of a long report is read, which is enough for the step.
role_state() {
  local line="$1" out="$2" since cli model
  S_ROLE="${line%% *}"; S_NAME=$(role_name "$S_ROLE"); S_MORE=""
  S_CLI=$(printf '%s' "$line" | sed -E 's/.*harness=([^ ]+).*/\1/'); model=$(printf '%s' "$line" | sed -E 's/.*model=(.+)$/\1/')
  if [ -s "$out/.who-$S_ROLE" ]; then S_CLI="$(sed -n 1p "$out/.who-$S_ROLE") · $(sed -n 2p "$out/.who-$S_ROLE"), for $S_CLI"
  else S_CLI="$S_CLI · $model"; fi
  if [ ! -f "$out/.current-$S_ROLE" ] && [ ! -f "$out/.block-$S_ROLE" ]; then S_COLOR="$GRAY"; S_STATE="idle"
  elif [ -f "$out/$S_ROLE.done" ]; then
    read_result "$S_ROLE" "$out"; S_MORE="$R_SUM"
    if [ "$R_CODE" = 0 ]; then S_COLOR="$GREEN"; S_STATE="done"; else S_COLOR="$RED"; S_STATE="$R_WORD"; fi
  elif [ -f "$out/$S_ROLE.blocked" ]; then
    S_COLOR="$YELLOW"; S_STATE="asks you"; S_MORE="$(cat "$out/$S_ROLE.blocked" 2>/dev/null) (answer in its pane)"
  else
    since=$(cat "$out/.since-$S_ROLE" 2>/dev/null || date +%s)
    S_COLOR="$CYAN"; S_STATE="works, $(took $(( $(date +%s) - since )))"
    if ! supervisor_alive "$(cat "$out/.sup-$S_ROLE" 2>/dev/null || true)"; then
      S_COLOR="$YELLOW"; S_STATE="unknown"; S_MORE="nothing watches this run any more; $INVOKE wait $S_ROLE looks after it"
    elif [ -f "$out/.checking-$S_ROLE" ]; then S_MORE="check: $(cat "$out/.checking-$S_ROLE" 2>/dev/null || true)"
    elif cli=$(cat "$out/.view-$S_ROLE" 2>/dev/null); then
      S_MORE=$(tail -c "${3:-99999999}" "$out/$S_ROLE.events.jsonl" 2>/dev/null | render now "$cli" "${out%/.agent-out}" 2>/dev/null || true)
    fi
  fi
}

cmd_status() {
  local repo out line runs="" back=""
  repo=$(git rev-parse --show-toplevel 2>/dev/null) || die "not in a git repo"
  out="$repo/.agent-out"
  [ -s "$out/PANES.md" ] || { printf "  no team is running here. All teams: %s sessions\n" "$INVOKE"; return 0; }
  if team_load "$out"; then runs=1
  else printf "  ${YELLOW}the team is not running any more. This is what it left:${NC}\n"; back=1; fi
  case "${runs:+$(lead_state "$out")}" in ""|up) : ;;
    *) back=1; printf "  ${B}%-12s${NC}  ${YELLOW}%-14s${NC}\n" Orchestrator "$(lead_state "$out")" ;; esac
  while IFS= read -r line; do
    [ -n "${line%% *}" ] || continue
    role_state "$line" "$out"
    if [ -n "$runs" ] && ! is_open "$S_ROLE" "$out"; then
      back=1
      case "$S_STATE" in
        idle|works*|unknown|"asks you") S_STATE=closed; S_COLOR="$YELLOW"; S_MORE="" ;;
        *) S_MORE="$S_MORE${S_MORE:+ · }its pane is closed" ;;
      esac
    fi
    printf "  ${B}%-12s${NC}  ${S_COLOR}%-14s${NC}  ${GRAY}%s${NC}\n" "$S_NAME" "$S_STATE" "$S_CLI"
    [ -z "$S_MORE" ] || printf "                %s\n" "$S_MORE"
  done < "$out/PANES.md"
  [ -z "$back" ] || in_lead || printf "  ${GRAY}to bring back what is closed: %s restore${NC}\n" "$INVOKE"
}

# `arkestra line` — the same for the bottom of the Claude lead's pane, where Claude Code
# shows it every few seconds (see lead_settings): a line for each worker at work, and one for
# the others. Nothing as long as no one had a task.
cmd_line() {
  local out line rest="" began="" sep=""
  out="$(git rev-parse --show-toplevel 2>/dev/null)/.agent-out"; [ -s "$out/PANES.md" ] || return 0
  while IFS= read -r line; do
    [ -n "${line%% *}" ] || continue
    role_state "$line" "$out" 65536
    [ "$S_STATE" = idle ] || began=1
    case "$S_STATE" in
      works*) printf "${CYAN}▶${NC} ${B}%s${NC} ${GRAY}%s${NC}  %s\n" "$S_NAME" "${S_STATE#works, }" "$S_MORE" ;;
      "asks you"|unknown) printf "${YELLOW}! ${B}%s${NC} ${YELLOW}%s${NC}  %s\n" "$S_NAME" "$S_STATE" "$S_MORE" ;;
      *) rest="$rest$sep$S_COLOR$S_NAME $S_STATE$NC"; sep=" ${GRAY}·${NC} " ;;
    esac
  done < "$out/PANES.md"
  if [ -n "$began" ] && [ -n "$rest" ]; then printf "$(printf '%s' "$rest" | sed 's/%/%%/g')\n"; fi
}

# =====================================================================
# `arkestra map` — EXPERIMENTAL, and therefore not in the help: the parts of a goal as a
# diagram, and how each is doing. It only looks, like status. What it shows comes from the
# runs in log/, so nobody has to report anything. The lead adds two things, if the user asks
# it to: the plan (map --plan, kept in PLAN), and a line "PART <id>" in each task.
# map.jq draws; here are the facts for it, the plan, and the pane.
# =====================================================================
# map_facts <out> — each line of the files that count, as "<file> <line number> <text>".
# Fails if one of them went away meanwhile: then the next look will do.
map_facts() {
  local out="$1" list="" r n f before plan cli
  before=$(cat "$out/.log-before" 2>/dev/null || true); plan=$(cat "$out/.log-plan" 2>/dev/null || true)
  before="${before:-0}"; [ "${plan:-0}" -le "$before" ] || before="$plan"
  # who is at work comes first: a result that arrives meanwhile is then read below, while the
  # other way round its worker would be neither at work nor finished
  for r in $PRIORITY; do
    [ -f "$out/.log-$r" ] && [ ! -f "$out/$r.done" ] || continue
    supervisor_alive "$(cat "$out/.sup-$r" 2>/dev/null || true)" || continue
    printf 'alive-%s\t1\t1\n' "$r"
    cli=$(cat "$out/.view-$r" 2>/dev/null) || continue
    printf 'now-%s\t1\t%s\n' "$r" "$(tail -c 65536 "$out/$r.events.jsonl" 2>/dev/null \
      | render now "$cli" "${out%/.agent-out}" 2>/dev/null | head -n 1)"
  done
  for n in $(run_list "$out"); do
    [ "$n" -gt "$before" ] || continue
    for f in who task ended "done" changed; do [ ! -s "$out/log/$n/$f" ] || list="$list log/$n/$f"; done
  done
  for r in $PRIORITY; do
    for f in ".log-$r" "$r.done" ".ended-$r" ".changed-$r" ".checking-$r" "$r.blocked"; do [ ! -s "$out/$f" ] || list="$list $f"; done
  done
  # shellcheck disable=SC2086  # none of these names has a space
  ( cd "$out" && LC_ALL=C awk '{ print FILENAME "\t" FNR "\t" $0 }' PLAN $list ) 2>/dev/null
}
# map_draw <frame|check> <columns> <rows> <color> <shape> — facts on stdin
map_draw() {
  local r names=""
  for r in $PRIORITY; do names="$names$r=$(role_name "$r");"; done
  jq -nRr --arg mode "$1" --argjson cols "$2" --argjson rows "$3" --argjson color "$4" --arg shape "$5" \
    --argjson now "$(date +%s)" --arg names "$names" -f "$(self_dir)/map.jq"
}
map_parts() { sed -nE 's/^ *([A-Za-z0-9_-]+) *:.*/\1/p' "$1/PLAN" 2>/dev/null | grep -vix goal | tr '\n' ' '; }
map_missing() {
  cat <<EOF
 This goal has no map yet (experimental). Tell the lead:

   Run "$INVOKE map --plan" and follow it for this goal.

 It then writes down the parts of the goal, and names the part in each task.
EOF
}

# map_plan <out> — take the lead's plan from stdin. Without one, say what it looks like.
map_plan() {
  local out="$1" text="" bad goal old ids
  [ -t 0 ] || text=$(tr -d '\r')
  if [ -z "$text" ]; then
    cat <<EOF
Give the parts of the goal, 3 to 9 of them, each something that can be checked on its own:

$INVOKE map --plan <<'PLAN'
goal: Log in with a magic link
tokens: token store | src/token.js
mailer: mailer | src/mail.js test/mail.test.js
api: login API | src/api/* | tokens mailer
review: security review | | api
PLAN

A part is  <id>: <name> | <its files> | <ids of the parts it needs>.  Files and needs may be
left out; * stands for anything. Then put a line "PART <id>" into every task you dispatch,
and use --check, as a part whose check has not passed is not shown as done.
If the plan changes, give all of it again, with the same goal line and the same ids.
EOF
    [ ! -s "$out/PLAN" ] || { printf '\nThe plan now:\n\n'; cat "$out/PLAN"; }
    return 0
  fi
  bad=$(printf '%s\n' "$text" | LC_ALL=C awk '{ print "PLAN\t" FNR "\t" $0 }' | map_draw check 80 24 0 auto) || die "the plan could not be read"
  [ -z "$bad" ] || die "not saved: $(printf '%s' "$bad" | tr '\n' ';' | sed 's/;/; /g') (the format: $INVOKE map --plan)"
  goal_of() { sed -nE 's/^ *[Gg][Oo][Aa][Ll] *: *//p' | head -n 1; }
  goal=$(printf '%s\n' "$text" | goal_of); old=$(goal_of 2>/dev/null < "$out/PLAN" || true)
  # what was done for an earlier goal is no news about this one
  if [ "$goal" != "$old" ] || [ ! -f "$out/.log-plan" ]; then last_run "$out" > "$out/.log-plan"; old=""; fi
  printf '%s\n' "$text" > "$out/PLAN.tmp"; mv -f "$out/PLAN.tmp" "$out/PLAN"; ids=$(map_parts "$out")
  printf "${GREEN}✓${NC} %s. Put a line \"PART <id>\" into every task: %s\n" \
    "$(if [ -n "$old" ]; then echo "the plan is changed, what was done still counts"; else echo "a new plan"; fi)" "${ids% }"
  printf "  the user can watch it with: %s map\n" "$INVOKE"
}
# map_hint <task> <out> — once there is a plan, a task that names no part of it is lost to it
map_hint() {
  local ids id
  [ -s "$2/PLAN" ] || return 0
  ids=$(map_parts "$2")
  id=$(printf '%s\n' "$1" | sed -nE 's/^ *PART:? +([A-Za-z0-9_-]+).*/\1/p' | head -n 1)
  case " $ids" in *" ${id:-?} "*) return 0 ;; esac
  printf "  ${YELLOW}!${NC} the task has no line \"PART <id>\" with a part of the plan (%s), so the map cannot place it\n" "${ids% }" >&2
}

# map_live <out> <shape> — until q or Ctrl-C, on a screen of its own
map_live() {
  local out="$1" shape="$2" size facts="" seen="" beat frame key saved color=1
  [ -z "${NO_COLOR:-}" ] || color=0
  saved=$(stty -g 2>/dev/null || true)
  # shellcheck disable=SC2064  # what it is now
  trap "printf '\033[?25h\033[?1049l'; stty '$saved' 2>/dev/null || true" EXIT
  trap 'exit 0' INT TERM HUP
  stty -echo 2>/dev/null || true
  printf '\033[?1049h\033[?25l'
  while :; do
    size=$(stty size 2>/dev/null) || size=""
    case "$size" in ""|0*|*" 0") size="24 80" ;; esac
    if [ ! -s "$out/PLAN" ]; then facts=""; else facts=$(map_facts "$out") || facts="gone"; fi
    # the clock runs while somebody works; for the ages of the results once a minute will do
    case "$facts" in *alive-*) beat=$(date +%s) ;; *) beat=$(( $(date +%s) / 60 )) ;; esac
    if [ "$facts" != gone ] && [ "$size $beat $facts" != "$seen" ]; then
      seen="$size $beat $facts"
      if [ -z "$facts" ]; then frame=$(map_missing)
      else frame=$(printf '%s\n' "$facts" | map_draw frame "${size#* }" "${size% *}" "$color" "$shape" 2>&1) || true; fi
      # over the old picture and in one go, so that nothing flickers
      printf '\033[?2026h\033[H%s\033[J\033[?2026l' "$(printf '%s\n' "$frame" | head -n "${size% *}" | sed "s/\$/$(printf '\033')[K/")"
    fi
    key=""
    if [ -t 0 ]; then IFS= read -rsn1 -t 1 key || true; else sleep 1; fi
    case "$key" in q|Q) exit 0 ;; esac
  done
}

cmd_map() {
  local repo out shape=auto plan="" facts
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --plan) plan=1 ;;
      --shape) shift; shape="${1:-}"
               case "$shape" in right|down|list) : ;; *) die "--shape is right, down or list" ;; esac ;;
      *) die "map [--shape right|down|list], or for the lead: map --plan" ;;
    esac
    shift
  done
  repo=$(git rev-parse --show-toplevel 2>/dev/null) || die "not in a git repo"
  out="$repo/.agent-out"
  command -v jq >/dev/null 2>&1 || die "the map needs jq (https://jqlang.org)"
  if [ -n "$plan" ]; then
    [ -s "$out/PANES.md" ] || die "no team is running here, so there is nothing to plan for"
    map_plan "$out"
  elif [ -t 1 ]; then map_live "$out" "$shape"
  elif [ ! -s "$out/PLAN" ]; then map_missing
  else
    facts=$(map_facts "$out") || facts=$(map_facts "$out") || die "the team is just going away"
    printf '%s\n' "$facts" | map_draw frame "${COLUMNS:-100}" 999 0 "$shape"
  fi
}

# =====================================================================
# `arkestra model [<role>] [[<harness>] <model>]` — change a LIVE team's worker
# model without restarting. Workers are stateless per-dispatch (dispatch reads
# harness/model from PANES.md each time), so rewriting PANES.md is enough — the
# orchestrator (pane 0) keeps all its context. Refreshes the worker's banner too.
# =====================================================================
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

cmd_model() {
  local role="${1:-}" a2="${2:-}" a3="${3:-}"
  local repo; repo=$(git rev-parse --show-toplevel 2>/dev/null) || die "not in a git repo"
  local panes="$repo/.agent-out/PANES.md"
  [ -f "$panes" ] || die "no running team found ($panes missing)"
  if [ -z "$role" ]; then
    local picked_role
    picked_role=$(ui_choose "worker to retarget:" "$(live_role_options "$panes")")
    role=$(choice_value "$picked_role")
    [ -n "$role" ] || die "nothing picked"
  fi
  role=$(role_id "$role")

  local line; line=$(awk -v r="$role" '$1==r{print; exit}' "$panes" 2>/dev/null)
  [ -n "$line" ] || die "role '$role' not on the running team (no $role line in PANES.md)"

  # Supported shapes:
  #   model
  #   model coding
  #   model coding <model>
  #   model coding opencode
  #   model coding opencode <model>
  local harness model pane current_harness current_model
  pane=$(printf '%s' "$line" | sed -E 's/.*pane=([^ ]+).*/\1/')
  current_harness=$(printf '%s' "$line" | sed -E 's/.*harness=([^ ]+).*/\1/')
  current_model=$(printf '%s' "$line" | sed -E 's/.*model=(.+)$/\1/')
  if [ -n "$a3" ]; then
    harness="$a2"
    model="$a3"
  elif [ -n "$a2" ]; then
    if is_harness "$a2"; then
      harness="$a2"
      if [ "$harness" = "$current_harness" ]; then
        model=$(pick_model_for_harness "$harness" "$current_model")
      else
        model=$(pick_model_for_harness "$harness")
      fi
    else
      harness="$current_harness"
      model="$a2"
    fi
  else
    harness=$(pick_harness_for_role "$role" "$current_harness")
    if [ "$harness" = "$current_harness" ]; then
      model=$(pick_model_for_harness "$harness" "$current_model")
    else
      model=$(pick_model_for_harness "$harness")
    fi
  fi

  valid_for "$harness" "$model" || printf "  ${YELLOW}!${NC} ${DIM}%s may not list '%s' — dispatching anyway${NC}\n" "$harness" "$model" >&2

  # rewrite ONLY this role's line; "-" keeps the pane, which a Rex dispatch may
  # have replaced since we read it.
  panes_update "$role" - "$harness" "$model" "$panes"
  # whoever asks for it by name wants it tried again, also if its service has just failed
  local down="$repo/.agent-out/.down"
  if [ -f "$down" ]; then
    awk -F '\t' -v c="$harness" -v m="$model" '!($2==c && $3==m)' "$down" > "$down.tmp" && mv -f "$down.tmp" "$down"
  fi

  # refresh the idle banner so the pane shows the new model (cosmetic but honest).
  local out="$repo/.agent-out"
  banner_for "$role" "$harness" "$model" > "$out/.banner-$role"
  case "$pane" in
    block:*) rex_refresh_banner "$role" "$out" "$harness" ;;
    *) tmux_title "$pane" "$(pane_name "$role" "$harness")"
       # not over a run that can still be read, nor into what somebody has opened there
       [ -f "$out/.current-$role" ] || pane_busy "$(tmux display -p -t "$pane" '#{pane_pid}' 2>/dev/null)" \
         || tmux_type "$pane" "clear; cat $(shquote "$out/.banner-$role")" 2>/dev/null || true ;;
  esac

  printf "  ${GREEN}✓${NC} ${B}%s${NC} ${GRAY}→${NC} ${CYAN}%s${NC} ${GRAY}·${NC} %s  ${DIM}(next dispatch uses it; orchestrator context kept)${NC}\n" \
    "$(role_name "$role")" "$harness" "$model" >&2
}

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

# team_load <out> — which panes does the team have now? Sets MUX, REX_SES or SESSION, and OPEN,
# a line for each pane: its id, its tab, its name. Fails if the session is not there.
OPEN=""
team_load() {
  OPEN=""
  if [ -f "$1/REX" ]; then
    MUX=rex
    ( rex_load_team "$1" ) 2>/dev/null || return 1
    rex_load_team "$1"
    OPEN=$(rex_cli 'do' -s "$REX_SES" -e 'for _, b in ipairs(rex.session.list_blocks{}.blocks) do
      if b.window_id then print(b.block_id .. " " .. b.window_id .. " " .. (b.label or "")) end end' 2>/dev/null) || OPEN=""
  else
    MUX=tmux
    SESSION=$(tmux list-sessions -F '#{session_name}:#{@arkestra_workspace}' 2>/dev/null \
      | awk -v w="${1%/.agent-out}" '{i=index($0, ":")} substr($0, i+1)==w {print substr($0, 1, i-1); exit}' || true)
    [ -z "$SESSION" ] || OPEN=$(tmux list-panes -s -t "=$SESSION" -F '#{pane_id} #{window_id} #{@arkestra_name}' 2>/dev/null) || OPEN=""
  fi
  [ -n "$OPEN" ]
}
# pane_id <role> <out> — its pane, or the one it had. "lead" is one, too.
pane_id() {
  local id
  if [ "$1" != lead ]; then sed -n "s/^$1 .*pane=\([^ ]*\).*/\1/p" "$2/PANES.md" 2>/dev/null || true; return 0; fi
  id=$(lead_field "$2" pane)
  [ -n "$id" ] || id=$(printf '%s\n' "$OPEN" | awk '$3=="Arkestra" && $4=="Orchestrator" {print $1; exit}')
  printf '%s\n' "$id"
}
# tab_of <role> <out> — the tab its pane is in; nothing if that is closed. Call team_load first.
tab_of() { printf '%s\n' "$OPEN" | awk -v p="$(pane_id "$1" "$2")" 'p != "" && $1==p {print $2; exit}'; }
is_open() { [ -n "$(tab_of "$1" "$2")" ]; }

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

# open_pane <role> <out> <name> <command> [<flags for Rex>] — in its place (see place_for);
# echoes its id. The pane that the user is in stays the active one.
open_pane() {
  local out="$2" ws="${2%/.agent-out}" name="$3" cmd="$4" id tab p top
  if [ "$MUX" = rex ]; then
    # shellcheck disable=SC2086
    id=$(rex_open "$name" "$ws" "${PLACE:-tab:$(role_name "$1")}" "$ANCHOR" ${5:-} -- sh -c "$cmd") || return 1
    top="$ANCHOR"
    for p in $COLUMN; do rex_cli block move -s "$REX_SES" "$p" below "$top" >/dev/null 2>&1 || true; top="$p"; done
    printf '%s' "$id"; return 0
  fi
  set -- -d -P -F '#{pane_id}' -c "$ws"
  case "$PLACE" in
    left)  id=$(tmux split-window "$@" -h -b ${COLUMN:+-f} -p 50 -t "$ANCHOR" "$cmd") ;;
    right) id=$(tmux split-window "$@" -h -p 50 -t "$ANCHOR" "$cmd") ;;
    above) id=$(tmux split-window "$@" -v -b -p 50 -t "$ANCHOR" "$cmd") ;;
    below) id=$(tmux split-window "$@" -v -p 50 -t "$ANCHOR" "$cmd") ;;
    *) false ;;
  esac 2>/dev/null || {      # a tab of its own, also if there is no room to split one once more
    tab=$(printf '%s\n' "$OPEN" | awk -v p="$ANCHOR" 'p == "" {t = $2} p != "" && ($1==p || $2==p) {t = $2; exit} END {print t}')
    id=$(tmux new-window "$@" -a -t "$tab" "$cmd") || return 1
    # not every tmux can put a window in front of another one, but all can swap them
    case "$PLACE" in before|left|above) tmux swap-window -d -s "$(tmux display -p -t "$id" '#{window_id}')" -t "$tab" ;; esac
  }
  tmux_title "$id" "$name"
  printf '%s' "$id"
}

# name_tab <role> <out> — the tab this role is in gets the names of all that are in it now
name_tab() {
  local r tab names=""
  team_load "$2" || return 0
  tab=$(tab_of "$1" "$2"); [ -n "$tab" ] || return 0
  for r in lead $PRIORITY; do
    [ "$(tab_of "$r" "$2")" = "$tab" ] || continue
    if [ "$r" = lead ]; then names="Orchestrator"; else names="$names${names:+ + }$(role_name "$r")"; fi
  done
  if [ "$MUX" = rex ]; then rex_cli window rename -s "$REX_SES" "$tab" "$names" >/dev/null 2>&1 || true
  else tmux rename-window -t "$tab" "$names" 2>/dev/null || true; style_windows; fi
}

# open_idle <role> <out> <cli> — a pane that shows the role's banner above a plain shell, where
# .layout wants it; echoes its id
open_idle() {
  open_pane "$1" "$2" "$(pane_name "$1" "$3")" \
    "clear; cat $(shquote "$2/.banner-$1") 2>/dev/null; exec $(shquote "${SHELL:-/bin/sh}")"
}

# settle <role> <out> — its pane is closed: make sure that a run which was going on there has a
# result. Its watchdog looks every few seconds; if there is none, nobody else would.
settle() {
  local role="$1" out="$2" i=0 text="CLOSED: the pane was closed before the worker finished"
  [ ! -f "$out/$role.done" ] && { [ -f "$out/.block-$role" ] || [ -f "$out/.current-$role" ]; } || return 0
  while [ "$i" -lt 60 ] && [ ! -f "$out/$role.done" ] && supervisor_alive "$(cat "$out/.sup-$role" 2>/dev/null || true)"; do
    i=$((i+1)); sleep 0.2
  done
  [ ! -f "$out/$role.done" ] || return 0
  end_procs "$role" "$out"
  if [ -f "$out/.block-$role" ]; then rex_result "$role" "$(cat "$out/.block-$role")" "$out" 1 "$text"
  else tmux_result "$role" "$(cat "$out/.current-$role")" "$out" 1 "$text"; fi
}

# reopen <role> <out> — a closed pane, back in its place. Call team_load first.
reopen() {
  local role="$1" out="$2" id cli
  settle "$role" "$out"
  cli=$(sed -n "s/^$role .*harness=\([^ ]*\).*/\1/p" "$out/PANES.md")
  place_for "$role" "$out" "$(layout_of "$out")"
  id=$(open_idle "$role" "$out" "$cli") || return 1
  panes_update "$role" "$id" - - "$out/PANES.md"
  name_tab "$role" "$out"
}

# =====================================================================
# `arkestra add`, `remove`, `restore` — change a team while it works, or bring back what was
# closed. The lead keeps its context: it is told what has changed (tell_lead).
# =====================================================================
team_out() {
  local repo; repo=$(git rev-parse --show-toplevel 2>/dev/null) || die "not in a git repo"
  [ -s "$repo/.agent-out/PANES.md" ] || die "there is no team here. Go to the folder that stands on top of its panes; all teams: $INVOKE sessions"
  printf '%s' "$repo/.agent-out"
}
# roles_from <command> <names...> — the short names; dies if one is none
roles_from() {
  local what="$1" r id roles=""; shift
  for r in "$@"; do
    id=$(role_id "$r")
    case "$r" in lead|[Oo]rchestrator) die "the orchestrator is always on the team. If its pane is closed: $INVOKE restore" ;; esac
    is_role "$id" || die "$what <role>... — roles: $PRIORITY"
    roles="$roles $id"
  done
  [ -n "$roles" ] || die "$what <role>... — roles: $PRIORITY"
  # shellcheck disable=SC2086
  order_roles $roles
}

cmd_add() {
  local out r id cli model line new="" lay roles
  roles=$(roles_from add "$@") || exit $?
  out=$(team_out) || exit $?
  for r in $roles; do [ -n "$(pane_id "$r" "$out")" ] || new="$new $r"; done
  team_load "$out" || die "the team is not running — $(restart_hint)"
  if [ -n "$new" ]; then preflight "$new" "nothing added" || exit $?; fi
  one_dispatch "$out"
  for r in $roles; do
    team_load "$out" || die "the team is not running — $(restart_hint)"
    line=$(awk -v r="$r" '$1==r' "$out/PANES.md")
    if [ -n "$line" ]; then
      if is_open "$r" "$out"; then ui_ok "the $(role_name "$r") is on the team already"
      elif reopen "$r" "$out"; then ui_ok "the $(role_name "$r") is back"
      else die "could not open a pane for the $(role_name "$r")"; fi
      continue
    fi
    eval "model=\${RESOLVED_$r:-}"; eval "cli=\${RESOLVED_H_$r:-}"
    [ -n "$cli" ] || die "the $(role_name "$r") has just left the team — nothing added"
    lay=$(layout_of "$out" | layout_add "$r")
    banner_for "$r" "$cli" "$model" > "$out/.banner-$r"
    place_for "$r" "$out" "$lay"
    id=$(open_idle "$r" "$out" "$cli") || die "could not open a pane for the $(role_name "$r") — nothing added"
    printf '%s\n' "$lay" > "$out/.layout"
    panes_put "$r" "$id" "$cli" "$model" "$out/PANES.md"
    name_tab "$r" "$out"; team_brief "$out"
    tell_lead "$out" "The user has added the $(role_name "$r") ($r, $cli · $model) to the team. From now on you can dispatch to it like to the others."
    ui_ok "the $(role_name "$r") is on the team: $cli · $model"
  done
  layout_of "$out" | layout_show
}

# cmd_remove <role>... — never one at work, nor something that the user has opened in its pane
cmd_remove() {
  local out r id name roles own="" n mate
  roles=$(roles_from remove "$@") || exit $?
  out=$(team_out) || exit $?
  one_dispatch "$out"
  for r in $roles; do [ -n "$(pane_id "$r" "$out")" ] || die "the $(role_name "$r") is not on this team — nothing removed"; done
  for r in $roles; do
    name=$(role_name "$r"); id=$(pane_id "$r" "$out")
    [ "$(team_roles "$out" | grep -c .)" -gt 1 ] || die "the $name is the only one left — nothing removed. To end the team: $INVOKE stop"
    if team_load "$out" && is_open "$r" "$out"; then
      [ -f "$out/$r.done" ] || { [ ! -f "$out/.block-$r" ] && [ ! -f "$out/.current-$r" ]; } \
        || die "the $name is still working — nothing removed. Wait for its result, or close its pane first"
      if [ "$id" = "$(own_pane)" ]; then own="$id"
      elif [ "$MUX" = rex ]; then
        rex_probe "$id"
        [ -n "$P_EXIT" ] || is_shell_name "$P_FG" || die "the $name pane is running '$P_FG' — nothing removed; quit it first"
        rex_cli block close -s "$REX_SES" "$id" >/dev/null 2>&1 || die "Rex could not close the $name pane — nothing removed"
      else
        ! pane_busy "$(tmux display -p -t "$id" '#{pane_pid}' 2>/dev/null)" || die "something is running in the $name pane — nothing removed; quit it first"
        tmux kill-pane -t "$id" 2>/dev/null || die "tmux could not close the $name pane — nothing removed"
      fi
    fi
    n=$(cat "$out/.log-$r" 2>/dev/null || true)
    [ -f "$out/.open-$r" ] || n=""      # a result that the lead does not know yet
    forget_runs "$r" "$out"; rm -f "${out:?}/$r.done"
    mate=$(layout_of "$out" | awk -v r="$r" '{ for (i = 1; i <= NF; i++) if ($i == r) { $i = ""; print; exit } }')
    layout_of "$out" | layout_drop "$r" > "$out/.layout.tmp"; mv -f "$out/.layout.tmp" "$out/.layout"
    panes_put "$r" "" "" "" "$out/PANES.md"
    for id in $mate; do name_tab "$id" "$out"; done
    team_brief "$out"
    tell_lead "$out" "The user has removed the $name ($r) from the team. Do not dispatch to it any more.${n:+ What came of its last task: $INVOKE log $n}"
    ui_ok "the $name has left the team${n:+; what came of its last task: $INVOKE log $n}"
  done
  layout_of "$out" | layout_show
  [ -n "$own" ] || return 0      # last, because it ends this process too
  next_dispatch
  if [ "$MUX" = rex ]; then rex_cli block close -s "$REX_SES" "$own" >/dev/null 2>&1; else tmux kill-pane -t "$own"; fi
}
# own_pane — the pane this command runs in
own_pane() {
  if [ "$MUX" = rex ]; then printf '%s' "${REX_BLOCK:-${ARKESTRA_BLOCK:-}}"
  elif [ -n "${TMUX:-}" ]; then printf '%s' "${TMUX_PANE:-}"; fi
}

cmd_restore() {
  local out r back="" missing="" lead say
  [ "$#" -eq 0 ] || die "restore — brings back every pane that was closed, and the orchestrator. It takes no names"
  out=$(team_out) || exit $?
  one_dispatch "$out"
  if ! team_load "$out"; then restore_team "$out"; return; fi
  for r in $(team_roles "$out"); do is_open "$r" "$out" || missing="$missing $r"; done
  for r in $missing; do
    team_load "$out" || true
    reopen "$r" "$out" || die "could not open a pane for the $(role_name "$r")"
    back="$back${back:+, }the $(role_name "$r")"
  done
  team_load "$out" || true
  lead=$(lead_state "$out")
  [ -z "$back" ] || ui_ok "back: $back"
  if [ "$lead" = up ]; then
    [ -n "$back" ] || ui_ok "nothing was closed: the whole team is there"
  else
    lead_again "$out"; say="$SAY"
    lead_reopen "$out" "$lead"
    [ -z "$say" ] || printf "    ${DIM}%s${NC}\n" "$say" >&2
  fi
  layout_of "$out" | layout_show
  [ -z "$LEAD_HERE" ] || { next_dispatch; exec bash "$out/.orch.sh"; }
}
# lead_state <out> — up, ended (its pane is still there) or closed. Call team_load first.
lead_state() {
  if ! is_open lead "$1"; then echo closed; elif lead_runs "$1"; then echo up; else echo ended; fi
}

# lead_again <out> — write what the lead's pane has to run so that it goes on where it was, and
# say in SAY what the user should know about that. The tasks whose results never reached it
# are named in its first message, as only a lead that has said something is told of results.
SAY=""
lead_again() {
  local out="$1" id r open="" words="" n; SAY=""
  ORCH=$(lead_field "$out" cli)
  [ -n "$ORCH" ] || { ORCH=claude; [ ! -f "$out/ORCHESTRATOR-CODEX.md" ] || ORCH=codex; }
  command -v "$ORCH" >/dev/null 2>&1 || die "$ORCH (orchestrator) is required"
  id=$(lead_conversation "$out")
  [ -n "$(lead_field "$out" team)" ] || lead_note "$out" team "$(date +%s)"      # a team from before there was a .lead
  team_brief "$out"; lead_settings "$out"
  for r in $(team_roles "$out"); do
    [ -f "$out/.open-$r" ] || continue
    open="$open${open:+, }the $(role_name "$r") ($([ -f "$out/$r.done" ] && echo finished || echo "at work"))"
    rm -f "${out:?}/.waker-$r" "${out:?}/.waiter-$r"
    if [ "$ORCH" = claude ] && [ -f "$out/.wakes" ]; then : > "$out/.wake-$r"; fi
  done
  if [ -n "$open" ]; then
    words="This is arkestra, not the user: your pane was closed, and you are back. You have not got the results of these workers yet: $open."
    if [ "$ORCH" = claude ] && [ -f "$out/.wakes" ]; then words="$words They come to you by themselves: end your turn now, do not wait."
    else words="$words Get them with: $INVOKE wait --any"; fi
  fi
  if [ -n "$id" ]; then SAY="It goes on with its conversation."
  else
    n=$(last_run "$out")
    SAY="It starts with an empty conversation, as there is none to go on with."
    if [ "$n" -gt "$(cat "$out/.log-before" 2>/dev/null || echo 0)" ]; then
      echo "You take over a team that was at work before you. What it did so far: $INVOKE log" >> "$out/.news"
    fi
  fi
  if [ -n "$id" ]; then lead_script "$out" "$(lead_command "$out" "$id" "$words")" "$(lead_command "$out" "" "$words")"
  else lead_script "$out" "$(lead_command "$out" "" "$words")"; fi
}

# lead_reopen <out> <state> — run that: in a new pane in the lead's place, or in the one it
# has if only the CLI has ended. If this is that pane, LEAD_HERE tells the caller to do it.
LEAD_HERE=""
lead_reopen() {
  local out="$1" id old cmd name; name=$(pane_name lead "$ORCH"); old=$(pane_id lead "$out")
  cmd="exec bash $(shquote "$out/.orch.sh")"
  if [ "$2" = ended ]; then
    if [ "$old" = "$(own_pane)" ]; then LEAD_HERE=1; ui_ok "back: the orchestrator"; return 0; fi
    if [ "$MUX" = rex ]; then
      rex_probe "$old"
      if [ -z "$P_EXIT" ]; then
        is_shell_name "$P_FG" || lead_busy "$out"
        rex_cli send -s "$REX_SES" -b "$old" "$cmd" >/dev/null 2>&1 \
          && rex_cli send-key -s "$REX_SES" -b "$old" enter >/dev/null 2>&1 || die "Rex could not start the orchestrator"
        id="$old"
      else PLACE=below; ANCHOR="$old"; COLUMN=""; fi      # its shell has ended as well
    else
      ! pane_busy "$(tmux display -p -t "$old" '#{pane_pid}' 2>/dev/null)" || lead_busy "$out"
      tmux_type "$old" "$cmd"; id="$old"
    fi
  else place_for lead "$out" "$(layout_of "$out")"; fi
  if [ -z "${id:-}" ]; then
    id=$(open_pane lead "$out" "$name" "$cmd" --interactive) || { rm -f "${out:?}/.lead-up"; die "could not open a pane for the orchestrator"; }
    [ "$2" != ended ] || rex_cli block close -s "$REX_SES" "$old" >/dev/null 2>&1 || true
  fi
  [ -n "$(lead_field "$out" cli)" ] || lead_note "$out" cli "$ORCH"
  lead_note "$out" pane "$id"
  name_tab lead "$out"
  # that is where the user wants to go on
  if [ "$MUX" = rex ]; then rex_cli block focus -s "$REX_SES" "$id" >/dev/null 2>&1 || true
  else tmux select-window -t "$(tab_of lead "$out")" 2>/dev/null && tmux select-pane -t "$id" 2>/dev/null || true; fi
  ui_ok "back: the orchestrator"
}
lead_busy() { rm -f "${1:?}/.lead-up"; die "something else is running in the orchestrator's pane; quit it first, then: $INVOKE restore"; }

# restore_team <out> — nothing is left of the session: every pane was closed, or the computer
# was restarted. The same team again, with what it has done so far.
restore_team() {
  local out="$1" ws="${1%/.agent-out}" root roles r line cli model mux=tmux old
  roles=$(team_roles "$out" | tr '\n' ' ')
  if [ -f "$out/REX" ] || grep -q 'pane=block:' "$out/PANES.md"; then mux=rex; fi
  if [ "$mux" = rex ]; then
    # A server that does not answer may still have the team.
    rex_detect true || die "cannot use Rex, where this team was: $REX_WHY"
    if [ -f "$out/REX" ]; then
      rex_load_team "$out"
      if rex_sessions | cut -f 1 | grep -qxF -- "$REX_SES"; then die "the team's Rex session is there, but does not answer; try again"; fi
      rm -f "${REX_STATE:?}/${REX_SES#session:}"
    fi
  fi
  ARKESTRA_MUX=$mux select_mux
  for r in $roles; do
    settle "$r" "$out"
    line=$(awk -v r="$r" '$1==r{print; exit}' "$out/PANES.md")
    cli=$(printf '%s' "$line" | sed -E 's/.*harness=([^ ]+).*/\1/'); model=$(printf '%s' "$line" | sed -E 's/.*model=(.+)$/\1/')
    eval "RESOLVED_$r=\"\$model\""; eval "RESOLVED_H_$r=\"\$cli\""
  done
  root=$(lead_field "$out" root); [ -d "$root" ] || root="$ws"
  SESSION=$(lead_field "$out" name)
  if [ -z "$SESSION" ] || session_exists "$SESSION"; then SESSION="$SESSION_PREFIX-$(auto_name)"; fi
  lead_again "$out"
  # shellcheck disable=SC2086
  layout_new $roles > "$out/.layout"
  old=$(cat "$out/PANES.md"); : > "$out/PANES.md"; rm -f "${out:?}/REX"
  if ! { ( open_team "$roles" "$root" "$ws" ) && team_load "$out"; }; then
    printf '%s\n' "$old" > "$out/PANES.md"; rm -f "${out:?}/.lead-up"
    die "the team could not be brought back"
  fi
  lead_note "$out" name "$SESSION"
  team_ready "the team is back"
  printf "  ${GRAY}·${NC} ${DIM}The orchestrator: %s${NC}\n" "$SAY" >&2
}

# =====================================================================
# `arkestra stop` — end the chosen team, then prune its worktree and .agent-out
# (--keep-out leaves sentinels/PANES.md for inspection). Only teams that arkestra
# launched are ever offered: the same server holds whatever else the user works on.
# =====================================================================
# tmux_teams — tmux sessions that are teams, by the mark that launch puts on them
tmux_teams() {
  tmux list-sessions -F '#{session_name}:#{@arkestra_root}' 2>/dev/null | sed -n 's/^\([^:]*\):..*/\1/p' || true
}

# team_field <team> root|workspace — a team is session:<id> on Rex, or a tmux session's
# name. The colon after that name matters: show-options wants a pane.
team_field() {
  case "$1" in
    session:*) rex_team_field "$1" "$2" ;;
    tree:*) if [ "$2" = root ]; then main_checkout "${1#tree:}"; else printf '%s\n' "${1#tree:}"; fi ;;
    *) tmux show-options -qv -t "=$1:" "@arkestra_$2" 2>/dev/null || true ;;
  esac
}

# team_matches_repo <team> <root> — was it launched for that repo or worktree?
team_matches_repo() {
  local f d
  for f in root workspace; do
    d=$(canonical_dir "$(team_field "$1" "$f")") || continue
    if [ "$d" = "$2" ]; then return 0; fi
  done
  return 1
}

current_arkestra_sessions() {
  local sessions="$1" root="$2" s
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    if team_matches_repo "$s" "$root"; then printf '%s\n' "$s"; fi
  done <<EOF
$sessions
EOF
}

# tmux_stop_team <session> — end it. From inside it, that would end us before the
# clean-up, so then only the other panes go now, and TMUX_OWN tells the caller to end
# the session last (as rex_stop_team does with REX_OWN).
TMUX_OWN=""
tmux_stop_team() {
  local t="$1" p panes
  panes=$(tmux list-panes -s -t "=$t" -F '#{pane_id}' 2>/dev/null || true)
  if [ -n "${TMUX:-}" ] && printf '%s\n' "$panes" | grep -qxF -- "${TMUX_PANE:-none}"; then
    for p in $panes; do
      [ "$p" = "$TMUX_PANE" ] || tmux kill-pane -t "$p" 2>/dev/null || true
    done
    TMUX_OWN="$t"
  else
    tmux kill-session -t "=$t" 2>/dev/null || { ui_err "could not stop $t"; return 1; }
  fi
  printf "  ${GREEN}✓${NC} stopped ${B}%s${NC}\n" "$t" >&2
}
# tmux_owns_out <session> <workspace> — is that .agent-out this team's?
tmux_owns_out() {
  local p
  for p in $(tmux list-panes -s -t "=$1" -F '#{pane_id}' 2>/dev/null || true); do
    if grep -qE "pane=$p( |\$)" "$2/.agent-out/PANES.md" 2>/dev/null; then return 0; fi
  done
  return 1
}

# =====================================================================
# FINISHING: look, ask, then do.
# =====================================================================
# With a team go its worktree and its branch, by `worktree remove --force` and `branch -D`:
# precisely the flags that override git's "you still have work here" refusals. Run blind,
# that silently destroys agent output: what is not committed is UNRECOVERABLE (never in
# the object store, no reflog), and commits that no branch names survive only until gc.
#
# So these are separate:
#
#   cleanup_plan     looks, and says what WOULD go and what of it is saved nowhere else.
#                    Deletes nothing and asks nothing, which is what makes it testable.
#   finish_ask       shows that, and asks what should become of it: before the team is ended,
#                    so that it can go on.
#   finish_do        does what was chosen, after looking once more: a worker may have
#                    written something in its last moment.
#   cleanup_execute  deletes exactly what the plan that it is handed lists.

# cleanup_plan <root> <workspace> <keep_out> — one tab-separated record per line:
#
#   WORKTREE <path>   clean | dirty:<n> | unknown     # files that are not committed
#   IGNORED  <path>   files:<n>                       # files that git ignores
#   COMMITS  <path>   detached:<n>                    # commits that no branch has
#   INSIDE   <path>   worktrees:<n>                   # somebody else's worktrees in there
#   BRANCH   <name>   merged | unmerged
#   OUTDIR   <path>   present                         # .agent-out, for a team in the checkout
cleanup_plan() {
  local root="$1" ws="$2" keep_out="${3:-0}" n br
  [ -n "$root" ] && [ -n "$ws" ] && [ -d "$ws" ] || return 0
  if [ "$ws" = "$root" ]; then
    if [ "$keep_out" = 0 ] && [ -d "$ws/.agent-out" ]; then printf 'OUTDIR\t%s\tpresent\n' "$ws/.agent-out"; fi
    return 0
  fi
  own_tree "$ws" || return 0
  n=$(trees_inside "$root" "$ws" | grep -c . || true)
  [ "$n" = 0 ] || printf 'INSIDE\t%s\tworktrees:%s\n' "$ws" "$n"
  # Ask for new files explicitly: with status.showUntrackedFiles=no, which many
  # set for speed, git would not mention the very files that cannot be restored.
  # And if git cannot answer, that is no proof that there is nothing.
  if ! tree_top "$ws" || ! n=$(git -C "$ws" status --porcelain --untracked-files=normal --ignore-submodules=none 2>/dev/null); then
    printf 'WORKTREE\t%s\tunknown\n' "$ws"
  else
    n=$(printf '%s\n' "$n" | grep -c . || true)
    if [ "$n" -gt 0 ]; then printf 'WORKTREE\t%s\tdirty:%s\n' "$ws" "$n"; else printf 'WORKTREE\t%s\tclean\n' "$ws"; fi
    n=$(ignored_in "$ws" "$root" | grep -c . || true)
    [ "$n" = 0 ] || printf 'IGNORED\t%s\tfiles:%s\n' "$ws" "$n"
    if ! git -C "$ws" symbolic-ref -q HEAD >/dev/null; then
      n=$(git -C "$ws" rev-list --count HEAD --not --branches --remotes --tags 2>/dev/null || echo 1)
      [ "$n" = 0 ] || printf 'COMMITS\t%s\tdetached:%s\n' "$ws" "$n"
    fi
  fi
  br=$(tree_branch "$ws")
  git -C "$root" show-ref -q --verify "refs/heads/$br" || return 0
  if branch_saved "$root" "$br" "$(tree_field "$ws" base)"; then printf 'BRANCH\t%s\tmerged\n' "$br"
  else printf 'BRANCH\t%s\tunmerged\n' "$br"; fi
}

# trees_inside <repo> <folder> — other worktrees below that folder. Git deletes them along
# with it, without a word.
trees_inside() {
  local d
  git -C "$1" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p' | while IFS= read -r d; do
    case "$d" in "$2"/*) [ ! -d "$d" ] || printf '%s\n' "$d" ;; esac
  done
}

# ignored_in <workspace> <main checkout> — the files there that git ignores, and so does not
# mention, but that would be lost: not what an install or a build makes again, and not what is
# the same in the main checkout (see bring_along).
ignored_in() {
  local e f
  git -C "$1" status --porcelain -z --ignored=matching --untracked-files=normal 2>/dev/null | while IFS= read -r -d '' e; do
    case "$e" in '!! '*) f="${e#???}"; e="${f%/}" ;; *) continue ;; esac
    case "$f" in .agent-out/|.worktrees/|.claude/settings.local.json) continue ;; esac
    case "${e##*/}" in
      node_modules|bower_components|.venv|venv|__pycache__|*.pyc|*.egg-info|.tox|.pytest_cache|.mypy_cache|.ruff_cache|\
      target|dist|build|.build|_build|deps|DerivedData|*.o|*.tsbuildinfo|.gradle|.terraform|.direnv|\
      .next|.nuxt|.svelte-kit|.turbo|.vite|.parcel-cache|.cache|coverage|.nyc_output|.DS_Store) continue ;;
    esac
    if [ -e "$2/$f" ] && diff -rq "$1/$f" "$2/$f" >/dev/null 2>&1; then continue; fi
    printf '%s\n' "$f"
  done
}

# branch_saved <repo> <branch> <base> — is its work anywhere else, so that the branch can go?
# On any other branch, not only on master: a team starts from whatever was checked out. Or on
# a remote. Or on the one it was made from, but with other commits.
branch_saved() {
  local to
  [ -z "$(git -C "$1" for-each-ref --contains "refs/heads/$2" --format='%(refname)' refs/heads refs/remotes refs/tags 2>/dev/null \
    | grep -v '^refs/heads/agents/' || true)" ] || return 0
  for to in "${3:-HEAD}" "${3:-HEAD}@{upstream}"; do
    if git -C "$1" rev-parse -q --verify "$to^{commit}" >/dev/null 2>&1 && same_changes "$1" "$2" "$to"; then return 0; fi
  done
  return 1
}

# same_changes <repo> <branch> <other> — are the changes of the branch on the other one, as
# after "rebase and merge" (commit by commit) or "squash and merge" (all in one)?
same_changes() {
  local from one all
  from=$(git -C "$1" merge-base "$2" "$3" 2>/dev/null) || return 1
  # "-" is a commit that the other one has as well. Nothing is said about merges, which may hold
  # changes of their own.
  all=$(git -C "$1" cherry "$3" "$2" 2>/dev/null) || return 1
  if [ -n "$all" ] && [ "$(git -C "$1" rev-list --merges --count "$from..$2")" = 0 ] \
     && ! printf '%s\n' "$all" | grep -q '^+'; then return 0; fi
  # one commit with all of it, only to compare: nothing points to it, so git drops it some day
  one=$(GIT_AUTHOR_NAME=arkestra GIT_AUTHOR_EMAIL=arkestra GIT_COMMITTER_NAME=arkestra GIT_COMMITTER_EMAIL=arkestra \
    git -C "$1" commit-tree "$2^{tree}" -p "$from" -m compare 2>/dev/null) || return 1
  case "$(git -C "$1" cherry "$3" "$one" 2>/dev/null)" in -*) return 0 ;; *) return 1 ;; esac
}

# plan_at_risk <plan> — succeed if the plan would destroy unsaved work.
# .agent-out never counts: it is arkestra's own scratch, rebuilt every launch.
# The tab has to be a real one: BSD grep reads \t as a tab, GNU grep as a plain
# "t", and a check that never matches here deletes unsaved work without asking.
plan_at_risk() {
  printf '%s\n' "$1" | grep -qE "$(printf '\t')((dirty|files|detached|worktrees):[0-9]+|unknown|unmerged)\$"
}

# plan_render <plan> <root> — what of it is saved nowhere else, for a person. Only called when
# there is something.
plan_render() {
  local kind path status ws base t; t=$(printf '\t')
  ws=$(printf '%s\n' "$1" | awk -F '\t' '$1=="WORKTREE"{print $2}')
  printf '%s\n' "$1" | while IFS="$t" read -r kind path status; do
    case "$status" in
      unmerged) base=$(tree_field "$ws" base); base=${base:-$(git -C "$2" symbolic-ref -q --short HEAD || echo HEAD)}
        local new; new=$(git -C "$2" log --format='%h %s' "$base..$path" 2>/dev/null || true)
        printf "    ${RED}!${NC} %s on %s\n" "$(count_of "$(printf '%s\n' "$new" | grep -c . || true)" commit)" "$path" >&2
        printf '%s\n' "$new" | head -5 | clip 90 | sed 's/^/        /' >&2
        [ "$(printf '%s\n' "$new" | grep -c . || true)" -le 5 ] || printf "        …\n" >&2 ;;
      dirty:*) printf "    ${RED}!${NC} %s not committed: %s\n" "$(count_of "${status#*:}" file)" \
        "$(git -C "$path" status --porcelain --untracked-files=normal 2>/dev/null | cut -c 4- | some_of)" >&2 ;;
      files:*) printf "    ${RED}!${NC} %s that git ignores: %s\n" "$(count_of "${status#*:}" file)" "$(ignored_in "$path" "$2" | some_of)" >&2 ;;
      detached:*) printf "    ${RED}!${NC} %s on no branch (a detached HEAD)\n" "$(count_of "${status#*:}" commit)" >&2 ;;
      worktrees:*) printf "    ${RED}!${NC} %s of somebody else in there: %s\n" "$(count_of "${status#*:}" worktree)" \
        "$(trees_inside "$2" "$path" | sed "s|^$path/||" | some_of)" >&2 ;;
      unknown) printf "    ${RED}!${NC} git cannot tell what is in it\n" >&2 ;;
    esac
  done
}
count_of() { if [ "$1" = 1 ]; then printf '1 %s' "$2"; else printf '%s %ss' "$1" "$2"; fi; }
some_of() { awk 'NR<=4 {s = s (NR>1 ? ", " : "") $0} END {if (NR>4) s = s " and " NR-4 " more"; print s}' | clip 120; }

# finish_ask <root> <workspace> <owned> <keep_out> <yes> <runs> — what should become of what the
# team made? Sets PLAN, and in DECISION what to do about it:
#   remove   it goes: nothing in it is lost, or the user said so
#   merge    its commits go to the branch it was made from; then what is saved goes
#   branch   the worktree goes, its branch stays
#   keep     all of it stays
#   cancel   nothing happens, and the team goes on
# owned=1: .agent-out is still this team's own, and not that of a later one.
PLAN="" DECISION=""
finish_ask() {
  local root="$1" ws="$2" opts="" pick br base rest=""
  PLAN="" DECISION=remove
  if [ "$ws" = "$root" ]; then
    if [ "$3" = 1 ]; then PLAN=$(cleanup_plan "$root" "$ws" "$4"); fi
    return 0
  fi
  if [ "$4" = 1 ]; then DECISION=keep; return 0; fi
  PLAN=$(cleanup_plan "$root" "$ws" 0)
  # what a worktree of somebody else holds is not ours to delete, whatever the user said about this one
  case "$PLAN" in INSIDE*) DECISION=keep ;; *) [ "$5" != 1 ] || return 0 ;; esac
  if plan_at_risk "$PLAN"; then
    printf "\n  ${YELLOW}⚠${NC} ${B}%s${NC} has something that is saved nowhere else:\n" ".worktrees/${ws##*/}" >&2
    plan_render "$PLAN" "$root"
    can_ask || DECISION=keep
  elif [ "$6" = 1 ] || ! can_ask; then return 0
  else
    printf "\n  ${B}%s${NC} was left by a team that no longer runs. All in it is saved elsewhere.\n" ".worktrees/${ws##*/}" >&2
  fi
  [ "$DECISION" != keep ] || return 0

  br=$(tree_branch "$ws"); base=$(tree_field "$ws" base)
  case "$PLAN" in *dirty:*|*files:*|*detached:*|*unknown*) rest=1 ;; esac
  case "$PLAN" in *unmerged*)
    if [ "$(git -C "$ws" symbolic-ref -q --short HEAD 2>/dev/null || true)" = "$br" ] && [ -n "$base" ] \
       && git -C "$root" show-ref -q --verify "refs/heads/$base"; then
      opts=$(printf 'merge %s into %s%s' "$br" "$base" "${rest:+  (the rest stays in the worktree)}")
    fi
    case "$PLAN" in *dirty:*|*detached:*|*unknown*) : ;;
      *) opts=$(printf '%s\nkeep the branch %s, delete the worktree' "$opts" "$br") ;; esac ;;
  esac
  if plan_at_risk "$PLAN"; then opts=$(printf '%s\nkeep all of it\ndelete all of it' "$opts")
  else opts=$(printf 'delete it\nkeep it'); fi
  opts=$(printf '%s\ncancel%s' "$opts" "$([ "$6" != 1 ] || echo ', the team goes on')")
  pick=$(ui_choose "what should become of it?" "$(printf '%s\n' "$opts" | sed '/^$/d')")
  case "$pick" in
    merge*) DECISION=merge ;;
    "keep the branch"*) DECISION=branch ;;
    keep*) DECISION=keep ;;
    "delete it") : ;;
    delete*) confirm_destructive "delete this work for good?" || DECISION=cancel ;;
    *) DECISION=cancel ;;
  esac
}

# finish_do <root> <workspace> <plan> <decision> <yes>
finish_do() {
  local root="$1" ws="$2" plan="$3" now own name=".worktrees/${2##*/}"
  if [ "$ws" = "$root" ]; then cleanup_execute "$root" "$plan"; return 0; fi
  [ -d "$ws" ] || return 0
  cd "$root" 2>/dev/null || cd /      # we may be in the folder that goes
  if [ "$4" = merge ]; then
    merge_tree "$ws" || { kept_tree "$ws"; return 0; }
  fi
  now=$(cleanup_plan "$root" "$ws" 0)
  case "$4" in
    keep) kept_tree "$ws"; return 0 ;;
    merge) if plan_at_risk "$now"; then kept_tree "$ws"; return 0; fi ;;
    *) if [ "$now" != "$plan" ] && [ "$5" != 1 ] && plan_at_risk "$now"; then
         ui_err "something was still written in $name while the team ended, so nothing was deleted"
         kept_tree "$ws"; return 0
       fi ;;
  esac
  own=$(git -C "$ws" symbolic-ref -q --short HEAD 2>/dev/null || true)
  [ "$4" != branch ] || now=$(printf '%s\n' "$now" | grep '^WORKTREE')
  cleanup_execute "$root" "$now"
  [ ! -d "$ws" ] || return 0
  if [ "$4" = branch ]; then ui_ok "removed $name; its work is on the branch $(printf '%s\n' "$plan" | awk -F '\t' '$1=="BRANCH"{print $2}')"
  elif [ -n "$own" ] && git -C "$root" show-ref -q --verify "refs/heads/$own"; then ui_ok "removed $name; its work is on the branch $own"
  else ui_ok "removed $name and its branch"; fi
}
kept_tree() {
  printf "  ${GRAY}kept %s, with its branch.${NC}\n    ${DIM}in that folder: %s restore goes on with it, %s stop finishes it${NC}\n" \
    ".worktrees/${1##*/}" "$INVOKE" "$INVOKE" >&2
}

# cleanup_execute <repo> <plan> — delete exactly what the plan lists, and nothing that it does
# not know to be ours.
cleanup_execute() {
  local repo="$1" plan="$2" kind path status said
  printf '%s\n' "$plan" | while IFS="$(printf '\t')" read -r kind path status; do
    case "$kind" in
      WORKTREE) said=$(git -C "$repo" worktree remove --force "$path" 2>&1) \
                  || ui_err "git could not remove $path: $(printf '%s\n' "$said" | tail -1)" ;;
      BRANCH)   git -C "$repo" branch -D "$path" >/dev/null 2>&1 || true ;;
      OUTDIR)   rm -rf "$path" && printf "  ${GRAY}cleared %s${NC}\n" "$path" >&2 ;;
    esac
  done
  # Tidy up after the worktree removals: prune stale admin entries and drop the
  # container dir when it is empty (rmdir refuses a non-empty one, which is the
  # behavior we want — a worktree we did not create must survive).
  git -C "$repo" worktree prune 2>/dev/null || true
  rmdir "$repo/.worktrees" 2>/dev/null || true
}

# cleanup_team <root> <workspace> <owned> <keep_out> <yes> — both in one, for a team that is gone
cleanup_team() {
  [ -n "$2" ] && [ -d "$2" ] || return 0
  finish_ask "$1" "$2" "$3" "$4" "$5" 1
  [ "$DECISION" = cancel ] || finish_do "$1" "$2" "$PLAN" "$DECISION" "$5"
}

# merge_tree <workspace> — bring the commits of a team's worktree into the branch that it was
# made from. All or nothing: if git cannot do it without a question, it is as before.
merge_tree() {
  local ws="$1" base from n at own="" busy said files msg
  base=$(tree_field "$ws" base)
  [ -n "$base" ] || { ui_err "it is not known from which branch $(tree_branch "$ws") was made, so merge it by hand"; return 1; }
  from=$(git -C "$ws" symbolic-ref -q --short HEAD 2>/dev/null) || { ui_err "the worktree is on no branch (a detached HEAD), so there is nothing that git could merge"; return 1; }
  git -C "$ws" show-ref -q --verify "refs/heads/$base" || { ui_err "the branch $base, from which $from was made, is gone"; return 1; }
  n=$(git -C "$ws" rev-list --count "$base..$from")
  if [ "$n" = 0 ]; then ui_ok "nothing to merge: $base has all commits of $from"; return 0; fi
  at=$(branch_home "$ws" "$base")
  if [ -d "$at" ]; then
    busy=$(team_in "$at")
    [ -z "$busy" ] || { ui_err "team $busy is at work where $base is open, and a merge would change its files: nothing merged"; return 1; }
    ! git -C "$at" rev-parse -q --verify MERGE_HEAD >/dev/null || { ui_err "in $(short_path "$at") another merge is not finished: nothing merged"; return 1; }
  else      # open nowhere: in a worktree that is only there for this
    at="$(main_checkout "$ws")/.worktrees/.merge-$$"; own=1
    git -C "$ws" worktree add -q -f "$at" "$base" >&2 || { ui_err "git could not open $base: nothing merged"; return 1; }
  fi
  # what git writes by itself is refused where commits have to follow a convention
  msg="chore(merge): $from into $base"; [ "${#msg}" -le 50 ] || msg="chore(merge): $from"
  if said=$(git -C "$at" merge --no-edit -m "$msg" "$from" 2>&1); then
    ui_ok "merged $(count_of "$n" commit) of $from into $base$([ -n "$own" ] || printf ', which is open in %s' "$(short_path "$at")")"
    [ -z "$(git -C "$at" remote 2>/dev/null)" ] || printf "    ${DIM}nothing was pushed${NC}\n" >&2
    n=0
  else
    files=$(git -C "$at" diff --name-only --diff-filter=U 2>/dev/null | some_of)
    if git -C "$at" rev-parse -q --verify MERGE_HEAD >/dev/null; then git -C "$at" merge --abort >/dev/null 2>&1 || true; fi
    if [ -n "$files" ]; then ui_err "$from and $base changed the same places, so nothing was merged: $files"
    else ui_err "git did not merge $from into $base:"; printf '%s\n' "$said" | head -6 | sed 's/^/    /' >&2; fi
    printf "    ${DIM}by hand, where %s is open: git merge %s${NC}\n" "$base" "$from" >&2
    n=1
  fi
  [ -z "$own" ] || git -C "$ws" worktree remove --force "$at" 2>/dev/null || true
  return "$n"
}

# `arkestra merge` — the same while the team is there. It goes on, on its own branch.
cmd_merge() {
  local out ws w n
  [ "$#" -eq 0 ] || die "merge — brings the commits of this team into the branch that its worktree was made from. It takes no names"
  out=$(team_out) || exit $?
  ws="${out%/.agent-out}"
  own_tree "$ws" || die "this team works in your own checkout, not in a worktree of its own, so there is nothing to merge"
  if in_lead; then
    w=$(writer_at_work "" "$out")
    [ -z "$w" ] || die "the $(role_name "$w") is still working on the files — nothing merged; merge when that result is there"
  fi
  n=$(changes_in "$ws")
  merge_tree "$ws" || exit 1
  tell_lead "$out" "The user has merged what is committed on $(git -C "$ws" symbolic-ref -q --short HEAD) into $(tree_field "$ws" base)."
  [ "$n" = 0 ] || printf "  ${YELLOW}!${NC} %s not committed, and so not in it\n" "$(count_of "$n" file)" >&2
}

# confirm_destructive <question> — y/N, defaulting to NO. Without a tty (a
# script, a hook, CI) it answers NO: an unattended run must never be the thing
# that deletes someone's work. `arkestra stop --yes` is the explicit opt-out.
confirm_destructive() {
  can_ask || return 1
  if [ "$HAS_GUM" = 1 ]; then
    # gum starts on the first button unless told otherwise, and Enter would delete
    gum confirm "$1" --affirmative="Delete" --negative="Keep" --default=false \
      --selected.background="7" --selected.foreground="0" && return 0
    return 1
  fi
  printf "  ${B}%s${NC} ${DIM}[y/N]${NC} " "$1" >&2
  local a; read -r a || true
  case "$a" in y|Y|yes) return 0 ;; *) return 1 ;; esac
}

session_options() {
  local sessions="$1" s out=""
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    local win attached state
    case "$s" in session:*)
      out=$(printf '%s\n%s\tRex\t%s' "$out" "$(rex_label "$s")" "$(rex_team_field "$s" workspace)"); continue ;;
    tree:*) out=$(printf '%s\n%s\tnot running, left its worktree' "$out" ".worktrees/${s##*/}"); continue ;; esac
    win=$(tmux list-windows -t "=$s" -F '#{window_name}' 2>/dev/null | head -1)
    attached=$(tmux display-message -p -t "=$s:" '#{session_attached}' 2>/dev/null || echo 0)
    if [ "${attached:-0}" -gt 0 ]; then state="attached"; else state="detached"; fi
    out=$(printf '%s\n%s\t%s\t%s' "$out" "$s" "$state" "${win:-unknown}")
  done <<EOF
$sessions
EOF
  printf '%s\n' "$out" | sed '/^$/d'
}

# team_list — what stop (teams) and sessions (all) can act on, one per line: Rex teams as
# session:<id>, tmux sessions by name (a tmux name cannot contain a colon).
# ARKESTRA_MUX limits it to one of the two, except that a Rex team's own lead
# (ARKESTRA_BLOCK) always sees Rex, whatever the user's shell profile says.
# Call rex_look first; it cannot be done here, in a subshell.
rex_look() {
  if [ "${ARKESTRA_MUX:-auto}" = tmux ] && [ -z "${ARKESTRA_BLOCK:-}" ]; then REX_ENDPOINT=""
  else rex_detect || REX_ENDPOINT=""; fi
}
team_list() {   # [all] — all: with the tmux sessions that are not teams
  if [ -n "$REX_ENDPOINT" ]; then rex_teams; fi
  if [ "${ARKESTRA_MUX:-auto}" = rex ]; then return 0; fi
  if [ "${1:-}" = all ]; then list_sessions; else tmux_teams; fi
}

# team_pick <header> <teams> — let the user choose one; echoes it as team_list does.
# Matched by row, not by name: a Rex team and a tmux session may share one.
team_pick() {
  local opts line n
  opts=$(session_options "$2")
  line=$(ui_choose "$1" "$opts")
  [ -n "$line" ] || return 0
  n=$(printf '%s\n' "$opts" | grep -nxF -- "$line" | head -1 | cut -d: -f1)
  if [ -n "$n" ]; then printf '%s\n' "$2" | sed -n "${n}p"
  else rex_team_id "$line" || printf '%s' "${line%%$'\t'*}"; fi      # a typed name
}

# left_trees <repo> — worktrees of teams that do not run any more, as targets for stop
left_trees() {
  local d
  own_trees "$1" | while IFS= read -r d; do [ -n "$(team_in "$d")" ] || printf 'tree:%s\n' "$d"; done
}
say_left() {
  [ -z "$1" ] || printf "  left by teams that no longer run: %s. To finish that: %s stop, in a terminal\n" \
    "$(printf '%s\n' "$1" | sed 's|.*/|.worktrees/|' | some_of)" "$INVOKE" >&2
}

cmd_stop() {
  local keep_out=0 all=0 current=0 assume_yes=0
  while [ "$#" -gt 0 ]; do case "$1" in
    --keep-out) keep_out=1 ;; --all) all=1 ;; --current) current=1 ;;
    --yes|-y) assume_yes=1 ;;
  esac; shift; done
  [ "$all" = 1 ] && [ "$current" = 1 ] && die "stop --current cannot be combined with --all"
  # A lead that ran into an error has "restarted" its team, which ended it as well.
  if in_lead && [ "$current" = 0 ]; then
    die "you lead a team, and this would end it and you — nothing stopped. If something does not work, tell the user. Only if they asked you to end this team: $INVOKE stop --current"
  fi

  rex_look
  local sessions targets="" top="" left=""
  sessions=$(team_list); top=$(git rev-parse --show-toplevel 2>/dev/null || true)
  [ -z "$top" ] || left=$(left_trees "$top")
  if [ "$current" = 1 ]; then
    local root count
    [ -n "$top" ] || die "stop --current must run inside a git repo"
    root=$(canonical_dir "$top") || die "cannot resolve repo path: $top"
    targets=$(current_arkestra_sessions "$sessions" "$root" || true)
    [ -n "$targets" ] || targets=$(printf '%s\n' "$left" | grep -xF "tree:$top" || true)
    count=$(printf '%s\n' "$targets" | grep -c . || true)     # grep fails on 0
    case "$count" in
      0) printf "  ${GRAY}no arkestra session for current repo: %s${NC}\n" "$top" >&2; say_left "$left"; return 0 ;;
      1) : ;;
      *) printf "  ${RED}✗${NC} stop --current matched multiple sessions for ${B}%s${NC}; nothing stopped.\n" "$top" >&2
         session_options "$targets" | cut -f1 | sed 's/^/    /' >&2
         exit 1 ;;
    esac
  elif [ "$all" = 1 ]; then targets="$sessions"
  else
    # what a team has left is a question, so it is only offered where somebody can answer
    targets="$sessions"
    ! can_ask || targets=$(printf '%s\n%s\n' "$sessions" "$left" | sed '/^$/d')
    if [ "$(printf '%s\n' "$targets" | grep -c .)" -gt 1 ]; then
      targets=$(team_pick "stop which team? (or --all)" "$targets")
      [ -n "$targets" ] || { printf "  ${DIM}cancelled.${NC}\n" >&2; return 0; }
    fi
  fi
  if [ -z "$targets" ]; then printf "  ${GRAY}no running teams.${NC}\n" >&2; say_left "$left"; return 0; fi

  # First all questions, and the end of each team right after its own; then what became of its
  # files. On another file handle, as the questions are answered on stdin.
  local t root ws owned runs i=0 n=0
  local roots wss plans dos
  while IFS= read -r t <&3; do
    [ -n "$t" ] || continue
    # what belongs to the team has to be asked while it still exists
    ws=$(team_field "$t" workspace); root=$(team_field "$t" root); owned=0 runs=1
    case "$t" in
      session:*) if rex_owns_out "$t" "$ws"; then owned=1; fi ;;
      tree:*)    owned=1 runs=0 ;;
      *)         if tmux_owns_out "$t" "$ws"; then owned=1; fi ;;
    esac
    PLAN="" DECISION=remove
    if [ -n "$ws" ] && [ -d "$ws" ]; then finish_ask "$root" "$ws" "$owned" "$keep_out" "$assume_yes" "$runs"; fi
    if [ "$DECISION" = cancel ]; then printf "  ${DIM}cancelled: nothing has changed.${NC}\n" >&2; continue; fi
    if [ "$owned" = 1 ]; then end_team_procs "$ws/.agent-out"; runs "$ws/.agent-out" total >&2 || true; fi
    case "$t" in session:*) rex_stop_team "$t" ;; tree:*) : ;; *) tmux_stop_team "$t" ;; esac || continue
    case "$t" in session:*) rm -f "${REX_STATE:?}/${t#session:}" ;; esac
    roots[n]="$root" wss[n]="$ws" plans[n]="$PLAN" dos[n]="$DECISION"; n=$((n+1))
  done 3<<EOF
$targets
EOF
  while [ "$i" -lt "$n" ]; do
    [ -z "${wss[i]}" ] || finish_do "${roots[i]}" "${wss[i]}" "${plans[i]}" "${dos[i]}" "$assume_yes"
    i=$((i+1))
  done
  # Last, because it ends this process too. From /, as our directory may be gone.
  if [ -n "$REX_OWN" ]; then cd / && rex_cli kill "$REX_OWN" >/dev/null 2>&1; fi
  if [ -n "$TMUX_OWN" ]; then cd / && tmux kill-session -t "=$TMUX_OWN" 2>/dev/null; fi
}

# =====================================================================
# `arkestra sessions` — list running teams (and tmux sessions) and go to one.
# Rex: show it in the app. tmux: inside an existing client we switch-client
# (attach refuses to nest); from a plain shell, attach. Pass a name to skip the
# picker.
# =====================================================================
cmd_sessions() {
  local want="$*"
  rex_look
  local sessions; sessions=$(team_list all)
  if [ -z "$sessions" ]; then printf "  ${GRAY}no running sessions.${NC}\n" >&2; return 0; fi

  local target=""
  if [ -n "$want" ]; then
    target=$(rex_team_id "$want") || {
      target="$want"
      [ "${ARKESTRA_MUX:-auto}" != rex ] && tmux has-session -t "=$target" 2>/dev/null || die "no session '$target'"
    }
  elif [ "$(printf '%s\n' "$sessions" | grep -c .)" = 1 ]; then
    target="$sessions"                                 # only one running
  else
    target=$(team_pick "attach session" "$sessions")
    [ -n "$target" ] || { printf "  ${DIM}cancelled.${NC}\n" >&2; return 0; }
  fi

  case "$target" in session:*) rex_show "$target" "$(rex_label "$target")"; return ;; esac

  if [ -n "${TMUX:-}" ]; then exec tmux switch-client -t "=$target"
  else exec tmux attach -t "=$target"; fi
}

is_harness() {
  case " $ALL_HARNESSES " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

choice_value() {
  local v="$1"
  case "$v" in "● "*) v="${v#● }" ;; "○ "*) v="${v#○ }" ;; esac
  case "$v" in *"  ("*) v="${v%%  (*}" ;; esac
  printf '%s' "$v"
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

# cmd_version — arkestra has no releases: the commit it is at
cmd_version() {
  local d v=""; d=$(self_dir)
  # not the commit of some other repository that a copy happens to lie in
  if git -C "$d" ls-files --error-unmatch arkestra.sh >/dev/null 2>&1; then
    v=$(git -C "$d" log -1 --date=short --format='%h (%cd)' 2>/dev/null || true)
    [ -z "$v" ] || git -C "$d" diff --quiet HEAD -- . 2>/dev/null || v="$v, with changes"
  fi
  echo "arkestra ${v:-of unknown version: git knows no commit of it in $d}"
}

main() {
  set_prefix   # scope session names to the current repo (before any subcommand)
  go_to_team "${1:-}"
  hear_news "${1:-}"
  case "${1:-}" in
    -h|--help|help) usage; exit 0 ;;
    version|--version) cmd_version; exit 0 ;;
    set) shift; cmd_set "$@"; exit 0 ;;
    dispatch) shift; cmd_dispatch "$@"; exit "$DISPATCHED" ;;
    status) cmd_status; exit 0 ;;
    line) cmd_line; exit 0 ;;
    map) shift; cmd_map "$@"; exit 0 ;;
    log) shift; cmd_log "$@"; exit 0 ;;
    ping) shift; cmd_ping "$@" && exit 0; exit $? ;;
    wait) shift; cmd_wait "$@" && exit 0; exit $? ;;
    wake) shift; cmd_wake "$@" && exit 0; exit $? ;;
    model) shift; cmd_model "$@"; exit 0 ;;
    add) shift; cmd_add "$@"; exit 0 ;;
    remove) shift; cmd_remove "$@"; exit 0 ;;
    restore) shift; cmd_restore "$@"; exit 0 ;;
    merge) shift; cmd_merge "$@"; exit 0 ;;
    stop) shift; cmd_stop "$@"; exit 0 ;;
    sessions|ls|attach) shift; cmd_sessions "$@"; exit 0 ;;
    install) exec bash "$(self_dir)/install.sh" ;;
    uninstall) exec bash "$(self_dir)/install.sh" --uninstall ;;
  esac
  if in_lead; then die "you lead a team that is running — starting another one is up to the user"; fi
  git rev-parse --git-dir >/dev/null 2>&1 || die "run inside a git repository"
  local repo; repo=$(git rev-parse --show-toplevel)

  # parse: positional roles + --<role> model overrides + --name <team> + --orch <cli>
  local want="" name="" start=0 orch="" where=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --name) shift; [ "$#" -gt 0 ] || die "--name needs a value"; name="$1" ;;
      --orch) shift; [ "$#" -gt 0 ] || die "--orch needs a value (claude|codex)"; orch="$1" ;;
      --mux) shift; [ "$#" -gt 0 ] || die "--mux needs a value (rex|tmux)"; ARKESTRA_MUX="$1" ;;
      --start) start=1 ;;
      --worktree) where=new ;;
      *)      # a role, or --<role> and a model for this session
        local rr; rr=$(role_id "${1#--}")
        is_role "$rr" || die "unknown arg '$1' (try: $INVOKE --help)"
        case "$1" in --*) shift; [ "$#" -gt 0 ] || die "--$rr needs a model"
          ! is_harness "$1" || [ "$1" = "$(harness_for "$rr")" ] \
            || die "--$rr takes a model of $(harness_for "$rr"), and $1 is another CLI. To use that one: $INVOKE set $rr $1 <model>"
          eval "OVR_$rr=\"\$1\"" ;; esac
        want="$want $rr" ;;
    esac
    shift
  done
  [ -n "$want" ] || { want="$PRIORITY"; ANY_TEAM=1; }      # an idle worker costs nothing

  local roles; roles=$(order_roles $want)
  [ -n "$roles" ] || die "no valid roles"

  # Validate an EXPLICIT --orch before anything prompts. resolve_session asks for
  # a team name, and making someone answer that only to be told their --orch was
  # a typo wastes the answer; a flag we can reject without asking is rejected
  # first. (Without --orch, pick_orchestrator is itself a prompt and stays below,
  # after the name, so the launch questions keep their natural order.)
  case "$orch" in ""|claude|codex) : ;;
    *) die "--orch must be claude or codex (got '$orch')" ;; esac

  ask_ahead "$roles"
  select_mux                                 # Rex if usable, else tmux
  SESSION=$(resolve_session "$name")         # unique <repo>-<name|N>; no collision
  ORCH=$(pick_orchestrator "$orch")          # claude (default) or codex for pane 0
  if [ -z "$orch" ] && ! lead_ready "$ORCH"; then      # nobody insisted on this one
    local other=codex; [ "$ORCH" = claude ] || other=claude
    if lead_ready "$other"; then
      printf "  ${YELLOW}!${NC} %s is not installed or not logged in, so %s leads this team\n" "$ORCH" "$other" >&2; ORCH="$other"
    fi
  fi
  command -v "$ORCH" >/dev/null 2>&1 || die "$ORCH (orchestrator) is required"
  [ -n "$where" ] || where=$(pick_workspace "$repo") || exit $?
  probe "$roles" || exit $?
  rm -rf "${ANSWERS:-/nonexistent}"; ANSWERS=""
  trap drop_fresh EXIT
  make_workspace "$where" "$repo" "${SESSION#"$SESSION_PREFIX"-}"
  launch "$TEAM" "$WORK_ROOT" "$WORK"
  FRESH=""

  # --start: jump straight into the team. Inside an existing tmux client we must
  # switch-client (attach refuses to nest); from a plain shell, attach.
  if [ "$start" -eq 1 ]; then
    if [ "$MUX" = rex ]; then rex_show "$REX_SES" "$SESSION"; return; fi
    if [ -n "${TMUX:-}" ]; then exec tmux switch-client -t "=$SESSION"
    else exec tmux attach -t "=$SESSION"; fi
  fi
}

# Run main only when executed directly, not when sourced (e.g. by tests).
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  main "$@"
fi
