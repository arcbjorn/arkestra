#!/usr/bin/env bash
#
# arkestra.sh - launch a team of CLI coding agents in Rex (or tmux), orchestrated
# by Claude (or Codex), coordinated via file sentinels. Invoked as `arkestra` / `ark`.
#
# How it works:
#   - The orchestrator is Claude (default) or Codex, in the left half of the first tab. It gets
#     its instructions and the list of its team at launch.
#   - Workers run without supervision, each in a pane that shows what it does. When one ends,
#     .agent-out/<role>.done has its exit code and what came of it.
#   - Rex is used whenever its server answers, tmux otherwise (select_mux). A pane's id says
#     which of the two it is in (block:... or %N), so every later command follows the team.
#   - All workers share ONE folder, chosen at launch. The orchestrator lets those that write
#     take turns; readers run side by side.
#   - Before a launch each role's model is checked against what its CLI really offers.
#
# This file has the start, the help and the options of a launch. All else is in lib/, and
# docs/INTERNALS.md explains it.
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
self_dir() { (cd "$(dirname "$(link_end "${BASH_SOURCE[0]}")")" && pwd); }
# link_end <path> — what a link, or a link to a link, leads to in the end
link_end() {
  local f="$1" to i=0
  while [ -L "$f" ] && [ "$i" -lt 20 ]; do
    i=$((i+1)); to=$(readlink "$f")
    case "$to" in /*) f="$to" ;; *) f="$(dirname "$f")/$to" ;; esac
  done
  printf '%s\n' "$f"
}

# The rest is in lib/, a file for each topic. They hold functions and settings, and nothing in
# them runs by itself, so their order does not matter.
LIB="$(self_dir)/lib"
# what it is made of
. "$LIB/basics.sh"      # names of roles and CLIs, texts, questions
. "$LIB/settings.sh"    # who does what: agents.conf, defaults.conf, `set`
. "$LIB/harness.sh"     # all that is known about each agent CLI
. "$LIB/team.sh"        # PANES.md: who is on the team, in which pane
# a team begins
. "$LIB/preflight.sh"   # is every role available?
. "$LIB/workspace.sh"   # the folder and branch it works on
. "$LIB/launch.sh"      # its session, its panes
. "$LIB/layout.sh"      # the order of the panes
. "$LIB/lead.sh"        # the orchestrator
# where it runs
. "$LIB/mux.sh"         # Rex or tmux, and what both have to do
. "$LIB/rex.sh"
. "$LIB/tmux.sh"
# a task
. "$LIB/dispatch.sh"    # `dispatch`
. "$LIB/view.sh"        # the steps that its pane shows
. "$LIB/facts.sh"       # what it really did, and its result
. "$LIB/watch.sh"       # does it hang? And ending it for good
. "$LIB/wait.sh"        # `wait`, and waking the lead
# looking after a team
. "$LIB/status.sh"      # `status`, `log`
. "$LIB/ping.sh"        # `ping`
. "$LIB/map.sh"         # `map`
. "$LIB/change.sh"      # `add`, `remove`, `restore`, `model`
# and its end
. "$LIB/sessions.sh"    # `sessions`: which teams there are
. "$LIB/stop.sh"        # `stop`
. "$LIB/finish.sh"      # `merge`, and what `stop` may delete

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
