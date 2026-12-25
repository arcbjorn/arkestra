# Reference

Commands, options, results, settings, and files. `arkestra` and `ark` are the same command, and
`arkestra --help` prints a summary of this page.

- [Starting a team](#starting-a-team)
- [Team commands](#team-commands)
- [Setup commands](#setup-commands)
- [Orchestrator commands](#orchestrator-commands)
- [Results](#results)
- [Exit codes](#exit-codes)
- [Settings](#settings)
- [Files](#files)

In the syntax, `<name>` is a value that you supply, `[...]` is optional, and `...` can be repeated.
A `<role>` is the short or the full name of a role, such as `git` or `git-operator`. Files and saved
settings always use the short name. A `<cli>` is one of the [agent CLIs](CLIS.md).

## Starting a team

```
arkestra [<role>...] [<options>]
```

Starts a team in the current git repository. Without roles, it starts all five.
[Working with a team](TEAMS.md#starting-a-team) describes the launch.

| Option               | Effect                                                                        |
|----------------------|-------------------------------------------------------------------------------|
| `--name <team>`      | Names the team. Its session is called `<repo>-<team>`                         |
| `--orch <cli>`       | Chooses the orchestrator: `claude` (default) or `codex`                       |
| `--mux <name>`       | Chooses the multiplexer: `rex` or `tmux`. By default, Rex if its server runs, and tmux otherwise |
| `--worktree`         | Works in a new worktree, `.worktrees/<team>`, on the new branch `agents/<team>`, created from the current branch |
| `--start`            | Switches to the team after the launch                                         |
| `--<role> <model>`   | Uses another model of the role's CLI for this session. It also names the role, so `arkestra --git sonnet` starts only the Git Operator |

## Team commands

Except for `sessions` and `stop`, these commands concern the team of the current folder, or else the
team that works in one of the repository's [worktrees](TEAMS.md#commands-from-your-main-folder).

### sessions

`arkestra sessions [<name>]` lists the running teams of all repositories and switches to one.
`arkestra attach` is the same command.

### status

`arkestra status` shows what each worker is doing, or how its last task ended.

### log

`arkestra log [<number>]` lists all tasks since the launch. With a number, it shows one task in
full.

### model

`arkestra model [<role>] [[<cli>] <model>]` changes the model of a worker from its next task on. It
asks for whatever you leave out.

### add and remove

`arkestra add <role>...` adds roles to the running team, or reopens their closed panes.
`arkestra remove <role>...` removes roles, unless they are at work.

### restore

`arkestra restore` reopens every pane that was closed and the orchestrator with its conversation. If
the whole team is gone, for example after a restart of the computer, it builds the team again.

### merge

`arkestra merge` merges the commits of a team that has its own worktree into the branch from which
the worktree was created. The team keeps running. Nothing is merged if there are conflicts, or if
another team works where that branch is open.

### stop

`arkestra stop` stops a team and removes its worktree, its branch, and its `.agent-out` folder. It
asks before it deletes [unsaved work](TEAMS.md#stopping-a-team).

Without options, it considers the running teams of all repositories. If there are several, you
choose one. If the only running team belongs to another repository, arkestra asks before it stops
that team. Without a terminal, it stops nothing in this case, even with `--yes`. Use `--current` to
limit the command to the current repository. `arkestra stop` also offers what teams have left behind
that no longer run.

| Option       | Effect                                                                              |
|--------------|-------------------------------------------------------------------------------------|
| `--current`  | Stops the only team of the current repository. Does nothing if several match         |
| `--all`      | Stops every team that arkestra started                                              |
| `--keep-out` | Keeps `.agent-out`. If the team has a worktree of its own, the worktree and its branch stay as well |
| `--yes`      | Deletes unsaved work without asking                                                 |

## Setup commands

### set

`arkestra set` saves the CLI, the model, the effort, and the fallbacks of a role.
[Choosing CLIs and models](MODELS.md) explains them.

| Command                                                  | Effect                                             |
|----------------------------------------------------------|----------------------------------------------------|
| `arkestra set <role>`                                    | Asks for the CLI and the model                     |
| `arkestra set <role> <cli> [<model>]`                    | Sets them, and asks for a missing model            |
| `arkestra set <role> --effort <level>`                   | Sets the effort: `low`, `medium`, `high`, `xhigh`, or `default` for the setting of the CLI (`low` for the Git Operator) |
| `arkestra set <role> --fallback <cli> [<model>] [--effort <level>]` | Adds a fallback                         |
| `arkestra set <role> --fallback none`                    | Removes all fallbacks of the role                  |
| `arkestra set <role> default`                            | Restores arkestra's defaults for the role          |

With `all` as the role, the command applies to every role, as in `arkestra set all claude sonnet`.
In this form, name both the CLI and the model.

### ping

`arkestra ping [<role>...]` sends a one-word task to every role and its fallbacks, to test their
logins and models. CLIs that are not installed are listed, but not tested. The exit code is 1 if a
CLI does not answer, or if none of the CLIs of a role that you name is installed.

### install, uninstall, version, help

| Command              | Effect                                                                         |
|----------------------|--------------------------------------------------------------------------------|
| `arkestra install`   | Checks the requirements and offers to install `git` and `tmux` if they are missing |
| `arkestra uninstall` | Removes the links, arkestra's state, and its sandbox profile for Grok, and offers to remove your settings. The agent CLIs and the clone stay |
| `arkestra version`   | Prints the commit of the installed version                                      |
| `arkestra help`      | Prints the help, like `--help`                                                  |

## Orchestrator commands

The orchestrator uses these commands. They also work in a terminal and in scripts.

### dispatch

`arkestra dispatch <role> "<task>"` gives a task to a worker and returns at once.

| Option              | Effect                                                                        |
|---------------------|-------------------------------------------------------------------------------|
| `--wait`            | Waits for the result and prints it                                            |
| `--check "<command>"` | Runs this command in the workspace after the worker. If it fails, the task has failed |
| `--effort <level>`  | Sets the effort for this task: `low`, `medium`, `high`, or `xhigh`            |

An orchestrator cannot give a task to a writer (Engineer, Implementer, or Git Operator) while
another writer is at work.

### wait

`arkestra wait [--any] [<role>...]` waits for the results of these roles and prints them. Without
roles, it waits for all results that are still due. With `--any`, it returns as soon as the first
one is there. Its [exit code](#exit-codes) is that of the result.

## Results

A result begins with the outcome and the worker's own summary. The lines below it are facts that
arkestra determined itself:

```
✓ Engineer done  Fixed slug generation to replace every space. All tests pass.
  changed: 2 files +9 -1: src/slug.js +1 -1, test/slug.test.js +8
  ran: npm test ok
  check: ok, npm run lint
```

| Line        | Meaning                                                                                 |
|-------------|-----------------------------------------------------------------------------------------|
| `changed`   | For the Engineer and the Implementer: the files that differ from before the task, however they were changed. This includes your own edits in the meantime |
| `committed` | The number of new commits, for the Git Operator                                         |
| `check`     | The result of the command from `dispatch --check`                                       |
| `ran`       | Tests, builds, and linters that the worker ran itself, as far as arkestra recognizes them. The line says so if files changed afterwards |
| `switched`  | Another CLI did the task, and why (see [fallbacks](MODELS.md#fallbacks))                |

For the Architect and the Investigator, the full answer follows, or the name of its file if it is
long.

If a task did not succeed, the first line names the outcome:

| Outcome               | Meaning                                                                       |
|-----------------------|-------------------------------------------------------------------------------|
| `NOT DONE`            | The worker states that it could not do the task, and why                      |
| `CHECK FAILED`        | The worker finished, but the check did not succeed                            |
| `TIMED OUT/HUNG`      | The worker exceeded a [time limit](#time-limits) and was ended                |
| `BLOCKED ON A PROMPT` | The worker waited at a prompt and was ended                                   |
| `FAILED`              | The worker ended with an error. The summary states the reason                 |

The summary can begin with one of these words:

| Word         | Meaning                                                                    |
|--------------|----------------------------------------------------------------------------|
| `EMPTY`      | The worker ended without an answer                                         |
| `UNFINISHED` | The worker announced a step, performed it, and ended without a conclusion  |
| `STALL`      | The worker showed no progress for longer than the limit                    |
| `TIMEOUT`    | The worker exceeded `ARKESTRA_TIMEOUT`, and either showed no progress or `ARKESTRA_HARD_STRICT` is set |
| `CLOSED`     | The worker's pane was closed during the task                               |
| `LOST`       | The Rex server stopped responding                                          |

## Exit codes

`arkestra wait` and `arkestra dispatch --wait` return the exit code of the result:

| Code  | Meaning                                                                                   |
|-------|-------------------------------------------------------------------------------------------|
| 0     | The task is done                                                                          |
| 75    | The worker is waiting at a prompt (Rex only, without the step view). Answer it in the pane, then run `arkestra wait` again |
| 124   | arkestra ended the worker: it made no progress, exceeded a limit, or was blocked at a prompt |
| Other | The worker failed. The code is 1 if the check failed or the worker reported `NOT DONE`    |

## Settings

Set these environment variables in your shell profile, such as `~/.zshrc`. The orchestrator receives
the values of the shell in which you launch the team. Commands that you run yourself use the values
of their own terminal.

| Variable               | Default  | Effect                                                                  |
|------------------------|----------|-------------------------------------------------------------------------|
| `ARKESTRA_MUX`         | `auto`   | `rex` or `tmux` always uses this multiplexer, and limits `sessions` and `stop` to it |
| `ARKESTRA_VIEW`        | `steps`  | `raw` shows the CLI's own output instead of the [step view](TEAMS.md#the-step-view) |
| `ARKESTRA_PRIVATE`     | `hide`   | `show` opens [private files](PRIVACY.md) to all workers                 |
| `ARKESTRA_STALL`       | `600`    | Seconds without progress after which a worker is ended. The default for Grok is `90` |
| `ARKESTRA_COMMAND`     | `600`    | The same while the worker runs a command (known only with the step view), and for the check |
| `ARKESTRA_TIMEOUT`     | `300`    | Seconds after which half the limit is sufficient, for Grok or if you set `ARKESTRA_STALL` |
| `ARKESTRA_HARD_STRICT` | `0`      | `1` ends every task at `ARKESTRA_TIMEOUT`, even if it makes progress    |
| `ARKESTRA_PING`        | `60`     | Seconds that `arkestra ping` waits for an answer                        |
| `ARKESTRA_NO_GUM`      | `0`      | `1` uses plain prompts, which a script can answer                       |
| `ARKESTRA_INVOKE`      | its name | The command name in the help and in the orchestrator's instructions, for wrapper scripts |

### Time limits

A worker that makes progress is never ended, however long it takes, unless `ARKESTRA_HARD_STRICT` is
set. Progress means that the worker reports a step or that its output changes. Without progress,
these limits apply:

| Situation                                              | Default limit                                     |
|--------------------------------------------------------|---------------------------------------------------|
| The worker runs a command, or the check runs           | 600 seconds (`ARKESTRA_COMMAND`)                  |
| Any other time, for Grok, which streams its thinking   | 90 seconds, or 45 seconds after `ARKESTRA_TIMEOUT` |
| Any other time, for the other CLIs, which think silently | 600 seconds                                     |

`ARKESTRA_STALL` replaces the last two limits. If you set it, half of it is sufficient after
`ARKESTRA_TIMEOUT`, and the limit for commands is never lower than it.

## Files

### In the repository

| Path               | Contents                                                                       |
|--------------------|--------------------------------------------------------------------------------|
| `.agent-out/`      | The results of the team. arkestra excludes it through `.git/info/exclude`, so your `.gitignore` stays unchanged |
| `.worktrees/`      | The worktrees of the teams                                                     |
| `.worktreeinclude` | Your list of ignored files to [copy into each new worktree](TEAMS.md#files-in-a-new-worktree) |

`.agent-out/` contains these files for each role, under its short name, such as `coding.done`:

| File                  | Contents                                                                    |
|-----------------------|-----------------------------------------------------------------------------|
| `<role>.done`         | The exit code, the summary, and the facts, on separate lines                |
| `<role>.answer.md`    | The last message of the worker in full                                      |
| `<role>.out`          | The steps and the answer as plain text, or the CLI's own output             |
| `<role>.events.jsonl` | Everything that the CLI reported, including the output of every command     |
| `<role>.check`        | The output of the check                                                     |

### In your home folder

| Path                             | Contents                                                        |
|----------------------------------|-----------------------------------------------------------------|
| `~/.config/arkestra/agents.conf` | Your settings for each role                                     |
| `~/.local/state/arkestra/rex/`   | The Rex sessions that belong to arkestra                        |
| `~/.local/bin/arkestra`, `ark`   | Links to the clone                                              |

`XDG_CONFIG_HOME`, `XDG_STATE_HOME`, and `XDG_BIN_HOME` are respected.
