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
# colors of the terminal's own palette, so that they fit its theme
RED='\033[38;5;1m'; GREEN='\033[38;5;2m'; YELLOW='\033[38;5;3m'
BLUE='\033[38;5;4m'; CYAN='\033[38;5;6m'; GRAY='\033[38;5;8m'; B='\033[1m'; DIM='\033[2m'; NC='\033[0m'
# A lead reads all this through a pipe, where the codes only cost it tokens.
if [ -n "${NO_COLOR:-}" ] || { [ ! -t 1 ] && [ ! -t 2 ] && [ "${1:-}" != line ]; }; then
  RED="" GREEN="" YELLOW="" BLUE="" CYAN="" GRAY="" B="" DIM="" NC=""
fi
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
    case "$r" in arch) what="architecture and second opinions" ;; coding) what="complex code" ;;
      impl) what="direct implementation" ;; logs) what="log and code investigation" ;; git) what="commits and other git operations" ;; esac
    printf '  %-7s %-13s %-9s %s\n' "$r" "$(role_name "$r")" "$(default_harness "$r")" "$what"
  done
}

usage() {
  # @ is the invocation placeholder; replaced with $INVOKE (arkestra / ark) so the
  # help matches how this install is actually driven. Not in the columns, as its width differs.
  sed "s|@|$INVOKE|g" <<'EOF'
@ - a team of coding agents in Rex or tmux, orchestrated by Claude Code or Codex

USAGE
  @ [<role>...] [<options>]     start a team; without roles, all five
  @ <command> [<arguments>]

ROLES, each with the agent CLI that it uses by default
EOF
  role_table
  sed "s|@|$INVOKE|g" <<'EOF'

  Commands accept the short and the full name, as in git or git-operator.

OPTIONS for starting a team
  --name <team>             name the team; its session is called <repo>-<team>
  --orch claude|codex       choose the orchestrator (default: claude)
  --mux rex|tmux            choose the multiplexer (default: Rex if its server runs, or else tmux)
  --worktree                work in a new git worktree, .worktrees/<team>, on a branch of its own
  --start                   switch to the team after the launch
  --<role> <model>          put this role on the team, with another model for this session

TEAM COMMANDS
  sessions [<name>]         list the running teams and switch to one (also: attach)
  status                    show what each worker is doing, or how its last task ended
  log [<number>]            list all tasks since the launch, or show one in full
  model [<role>] [[<cli>] <model>]
                            change the model of a worker, from its next task on
  add <role>...             add a role to the running team, or reopen its closed pane
  remove <role>...          remove a role from the running team, unless it is at work
  restore                   reopen what was closed: panes, the orchestrator with its
                            conversation, or the whole team after a restart
  merge                     merge the commits of a team's worktree into the original branch
  stop                      stop a team and remove its worktree; ask which one if several run, and
                            ask before deleting unsaved work or ending another project's team
      --current             stop the only team of this repository
      --all                 stop every team that arkestra started
      --keep-out            keep the results in .agent-out, and the worktree if there is one
      --yes                 delete unsaved work without asking

SETUP COMMANDS
  set <role> [<cli> [<model>]]
                            choose the CLI and model of a role; "all" stands for every role,
                            and then needs both
      --effort <level>      low, medium, high, xhigh, or default (as the CLI is set up)
      --fallback <cli> [<model>]
                            add a CLI that takes over when a login, a limit, or the service
                            of the first one fails; "none" removes all
  set <role> default        return to arkestra's defaults for this role
  ping [<role>...]          test the login and model of every role with a one-word task
  install                   check the requirements and offer to install git and tmux
  uninstall                 remove arkestra's links and state, and offer to remove your settings
  version                   print the installed version

ORCHESTRATOR COMMANDS, also for use in scripts
  dispatch <role> "<task>"  give a task to a worker
      --wait                wait for the result and print it
      --check "<command>"   run this command afterwards; if it fails, so has the task
      --effort <level>      low, medium, high, or xhigh, for this task
  wait [<role>...]          wait for the results of these roles, or for all that are due
      --any                 return as soon as the first result is there

  Exit codes: 0 done, 75 waiting for an answer in the worker's pane (Rex only),
  124 ended because it hung or was blocked at a prompt, any other: failed.

EXAMPLES
  @ --start                           all five roles, and switch to the team
  @ arch coding git                   only these roles
  @ --worktree --name login           a named team in a worktree of its own
  @ set all claude sonnet             one CLI and model for every role
  @ set coding --fallback codex <model> --effort high

The model of a role comes from --<role>, or else from ~/.config/arkestra/agents.conf, or else
from arkestra's defaults. Documentation: https://github.com/arcbjorn/arkestra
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
