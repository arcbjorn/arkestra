# Troubleshooting

- [Launch](#launch)
- [Tasks](#tasks)
- [Worktrees](#worktrees)
- [The orchestrator](#the-orchestrator)

`arkestra status` and `arkestra log` show the state of the team. `arkestra ping` tests every login
and model. The steps and the answer of a worker are in `.agent-out/<role>.out`, and the complete
output of its commands is in `.agent-out/<role>.events.jsonl`.

## Launch

### The team opens in tmux although Rex is installed

The launch states the reason: Rex is not running, or it is too old. Start Rex, or use `--mux rex` to
insist on it. If the launch gives no reason, the `rex` command is not on your `PATH`.

### "not available for …", and nothing is launched

The CLI does not offer the model at the moment, or you are logged out of it. Log in, or choose
another model with `arkestra set <role>`.

### "a team named … is already running"

`arkestra sessions` switches to that team, and `arkestra stop` ends it. To start a second team, give
it another name with `--name`.

### "no team is running here", although one is

The team belongs to another repository. Every pane shows its folder at the top, and
`arkestra sessions` lists all teams.

### `sessions` or `--start` does not switch the Rex app

Turn on Remote Control in Rex's settings. Without it, open the session that arkestra names yourself.

## Tasks

### Every task of a role fails at once

The login or the plan of its CLI has probably expired. A CLI lists its models even then.
`arkestra ping` shows the reason. A [fallback](MODELS.md#fallbacks) keeps the role available in such
a case.

### A worker is reported as hung, but it was working

If the message names a command, the command ran for more than ten minutes without ending. Raise
`ARKESTRA_COMMAND`, or tell the worker not to start servers in the foreground. In all other cases,
raise `ARKESTRA_STALL`. The reference explains the [time limits](REFERENCE.md#time-limits).

### "EMPTY: the worker ended without an answer"

The CLI reported success but gave no answer. Usually its connection dropped, or its quota ran out.
Try again, or run the CLI once by hand.

### "UNFINISHED: nothing was said after the last step"

The worker announced a step, performed it, and stopped. Its changes are in the workspace. Review
them, and give the remaining work as a new task.

### "CHECK FAILED", although the work is correct

The check runs in the workspace with `bash -c`, right after the worker. Run the same command there
yourself. If it already failed before the task, the check measures something other than the task.

### A worker stops at the same prompt every time

Run its CLI once by hand in the workspace and answer the prompt, for example whether to trust the
folder. Most CLIs remember the answer.

### A worker cannot connect with SSH or a cloud login

On macOS, workers other than the Git Operator have no access to your keys and logins. On Linux, this
applies to Codex. See [Permissions and privacy](PRIVACY.md#side-effects-of-the-protection).

## Worktrees

### Tests or the app fail in a worktree, but not in your folder

A new worktree contains nothing that git ignores: no `.env` and no `node_modules`. Its submodules
are empty. List the files that it needs in [`.worktreeinclude`](TEAMS.md#files-in-a-new-worktree),
and tell the orchestrator to have the dependencies installed.

### A worktree still exists after `stop`

It contains [unsaved work](TEAMS.md#stopping-a-team), and there was no terminal in which arkestra
could ask. Run `arkestra stop` again in a terminal.

## The orchestrator

### Claude Code waits for results instead of ending its turn

Its hooks do not run, usually because `disableAllHooks` is set in the settings of Claude Code. The
team works nevertheless, but you cannot talk to the orchestrator while it waits.

### The orchestrator returns with an empty conversation

It had no conversation yet, or Claude Code or Codex no longer has it. `arkestra restore` says so.
All tasks and their results are still in `arkestra log`, and the orchestrator is told to look there.
