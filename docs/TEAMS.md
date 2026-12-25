# Working with a team

This page follows a team from its launch to its end.

- [Starting a team](#starting-a-team)
- [Where a team works](#where-a-team-works)
- [Following the work](#following-the-work)
- [Changing a running team](#changing-a-running-team)
- [Reopening panes and teams](#reopening-panes-and-teams)
- [Stopping a team](#stopping-a-team)
- [Rex and tmux](#rex-and-tmux)
- [Panes and navigation](#panes-and-navigation)

## Starting a team

Run `arkestra` in a git repository. It asks for whatever the command line leaves open:

| Question                       | Option that answers it       | When you press Enter              |
|--------------------------------|------------------------------|-----------------------------------|
| What is the team called?       | `--name <team>`              | the next free number              |
| Who orchestrates?              | `--orch claude` or `--orch codex` | Claude Code                  |
| Where should the team work?    | `--worktree`                 | your folder, on the current branch |

It then lists the CLI and model of each role, and starts the team when you confirm. If you name no
roles, arkestra starts all five and leaves out those that cannot run. If you name a role that cannot
run, nothing is launched, and arkestra tells you why.

The team opens as a new session in Rex or tmux, named `<repo>-<team>`. `--start` switches to it.
Describe your goal in the orchestrator's pane.

**Several teams** can run at the same time, each in its own session. A second team in the same
checkout gets a git worktree of its own.

**The Git Operator** follows a built-in commit rule: one commit for each file or folder, with a
one-line message such as `fix(login): handle empty input`, at most 50 characters long.

## Where a team works

All workers of a team share one checkout. At launch you choose which one:

| Choice               | Effect                                                                            |
|----------------------|-----------------------------------------------------------------------------------|
| The current branch   | The team works in your folder, on the branch that is checked out                  |
| Another branch       | Your folder switches to that branch. If the branch is open in another worktree, the team works there |
| A new worktree       | The team works in `.worktrees/<team>`, on a new branch `agents/<team>` that is created from the current branch. Your folder stays as it is |

The current branch is the simplest choice. Use a worktree if you want to keep working in the folder
yourself, or to review the result before it reaches your branch.

### Files in a new worktree

A new worktree contains only committed files. The menu shows how many of your files are not
committed.

To copy files that git ignores into each new worktree, list them in `.worktreeinclude`, with the
same patterns as in `.gitignore`.
[Claude Code reads the same file](https://code.claude.com/docs/en/worktrees).

```
.env
config/local.json
```

### Commands from your main folder

`arkestra status`, `log`, `add`, `restore`, and the other team commands also work in your main
folder. If the folder has no team itself, they find the team in its worktree. If there are several,
arkestra asks which one you mean.

### Merging

`arkestra merge` merges the commits of the team into the branch that its worktree was created from.
The team keeps running. If there are conflicts, arkestra undoes the merge and lists the files. It
merges nothing while another team works where that branch is open. It never pushes. You can also ask
the orchestrator to merge; it does so only on request.

## Following the work

### The step view

Most of what a worker does appears in its pane as one line per step, with the time, the action, and
the result. A step appears when it starts. After ten seconds, a clock runs beside it.

```
╭─ ▶ Engineer · codex · gpt-6.3-astra
│  The tests fail. Find out why and fix src/slug.js.
╰─
  0:04 I'll run the tests to reproduce the failure, then check src/slug.js.
  0:06 run    npm test                                exit 1 16s
              ✖ slug (0.676292ms)
  0:28 plan   2/3  Replace every space
  0:28 edit   src/slug.js
  0:30 run    npm test                                ok 16s

  0:49 replace() only replaced the first space, so I used replaceAll().
  ──────────────────────────────────────────────────────────────
  DONE  51s   1 file · 2 commands, 1 failed · 98k tokens
  ran npm test ok
  Fixed slug generation to replace every space. All tests pass.
  changed   1 file +1 -1: src/slug.js +1 -1
  check     npm run lint: ok, 3s
```

The view shows the output of a command only if the command fails. The complete output is in
`.agent-out/<role>.events.jsonl`. In Rex, the tab of the worker shows its current step.

The step view needs `jq`. Without `jq`, or with `ARKESTRA_VIEW=raw`, each pane shows the CLI's own
output. OpenCode reports a step only when it has finished, so its long commands appear late.

### Status

`arkestra status` shows each worker with its current step or its last result:

```
  Architect     done            claude · opus
                Two findings: the cache is never cleared, and slug() keeps spaces.
  Engineer      works, 1m 12s   claude · opus
                run npm test
  Git Operator  idle            claude · haiku
```

If Claude Code is the orchestrator, a short form appears at the bottom of its pane and is updated
every five seconds. A status line of your own in Claude Code takes precedence.

### Log

`arkestra log` lists every task since the launch, and `arkestra log 2` shows task 2 in full:

```
    1  12:04  Architect     2m 10s   ✓ Review the cache layer for leaks
                                       Two findings: the cache is never cleared, and slug() keeps spaces.
    2  12:08  Engineer      51s      ✓ Every space in a slug becomes a hyphen
                                       Fixed slug generation to replace every space. · 1 file +1 -1

  2 tasks: 2 done · 3m 1s of work · 218k tokens
```

`arkestra stop` prints the last line again. When Claude Code compacts its conversation, the
orchestrator receives the list, so that it still knows what was done.

## Changing a running team

```bash
arkestra add arch            # add the Architect, or reopen its closed pane
arkestra remove git          # remove the Git Operator, unless it is at work
arkestra model coding        # give the Engineer another model
```

Run these commands in any terminal in the project's folder, or ask the orchestrator, for example
*"bring in the Architect"*. The orchestrator adds and removes roles only on request. It learns about
roles that you add or remove with your next message, or with the next arkestra command that it runs.
[Choosing CLIs and models](MODELS.md#changing-a-model-in-a-running-team) describes `arkestra model`.

## Reopening panes and teams

`arkestra restore` reopens everything that was closed:

| What was closed                 | What happens                                                                  |
|---------------------------------|-------------------------------------------------------------------------------|
| A worker's pane                 | The role's next task reopens it, and so does `arkestra restore`. If the worker was at work, its task counts as failed (`CLOSED`). Its changes stay, but the task has to be given again |
| The orchestrator's pane         | The workers continue. `arkestra restore` starts the orchestrator again, with its conversation and the results that arrived in the meantime |
| The whole team, or the computer | `arkestra restore` builds the same team again. After `arkestra stop`, this is possible only if you kept the worktree |

If the orchestrator had no conversation yet, it starts with an empty one. Every pane returns to
[its place](#panes-and-navigation).

## Stopping a team

`arkestra stop` ends a team that arkestra started, together with its worktree, its branch, and its
`.agent-out` folder. If several teams run, you choose one. If only one runs, `arkestra stop` ends
it, whichever repository it belongs to; `arkestra stop --current` considers only the current
repository. Other sessions are not affected.

**Unsaved work is never deleted silently.** The following counts as unsaved:

- files that are not committed
- commits that are on no other branch and on no remote
- ignored files, except those that an install or a build creates again, such as `node_modules` and
  `dist`, and those that are identical in your main folder

If a worktree contains unsaved work, arkestra shows it and asks before it ends the team:

```
  ⚠ .worktrees/login has something that is saved nowhere else:
    ! 2 commits on agents/login
        3f2c1aa feat(auth): check the password
        91be0d4 feat(auth): add the login form
what should become of it?
❯ merge agents/login into master
  keep the branch agents/login, delete the worktree
  keep all of it
  delete all of it
  cancel, the team goes on
```

You can return to a worktree that you keep: `arkestra restore` continues with it, and the next
`arkestra stop` asks again. Without a terminal, for example in a script or in CI, arkestra keeps
unsaved work and says so. With `--yes` it deletes the work without asking.

An orchestrator can only run `arkestra stop --current`, so that it cannot end its team by accident
while it tries to repair something. The [reference](REFERENCE.md#stop) lists all options.

## Rex and tmux

arkestra uses Rex if its server runs on this machine, and tmux otherwise. Rex needs API revision 18
or newer; versions 0.1.0-preview.21 and 1.0.1 were tested. If Rex is installed but cannot be used,
the launch states the reason. arkestra starts Rex itself only if you choose it, if tmux is not
available, or to restore a team that ran in Rex.

To choose one, use `--mux rex` or `--mux tmux` at launch, or set
[`ARKESTRA_MUX`](REFERENCE.md#settings) permanently. Commands about a team follow it to its
multiplexer, and teams of both kinds can run at the same time. `arkestra sessions` and
`arkestra stop` cover both, unless `ARKESTRA_MUX` is set.

Both work the same way, with these differences:

|                              | Rex                                               | tmux                                         |
|------------------------------|---------------------------------------------------|----------------------------------------------|
| State of a worker            | on its tab: the current step, failed, or asking   | in its pane, or with `arkestra status`       |
| A prompt in a pane without the step view | The worker waits. Answer it, and the task continues | The task ends after 90 seconds and is reported |
| A worker that hangs          | Its pane is closed and replaced                   | It is interrupted, and its pane is restarted if necessary |
| Output of a CLI without the step view | the text of the pane, as Rex keeps it    | a recording by `script`, without control characters |

## Panes and navigation

The order of the panes is fixed: Orchestrator, Architect, Engineer, Implementer, Investigator, Git
Operator. A team with one or two workers uses one tab, with the orchestrator on the left. In a
larger team, the orchestrator shares the first tab with the first worker, and the others follow in
pairs.

A closed pane returns to its place. An added role joins its neighbor's tab if there is room, or gets
a tab between its neighbors. Open panes never move to another tab:

```
at launch             Orchestrator + Architect | Engineer + Implementer | Git Operator
Engineer closed       Orchestrator + Architect | Implementer | Git Operator
its next task         Orchestrator + Architect | Engineer + Implementer | Git Operator
Investigator added    Orchestrator + Architect | Engineer + Implementer | Investigator + Git Operator
```

Each pane shows its role, its CLI, and the team's folder at the top, as in
`Architect · Codex · ~/projects/app`. In tmux, the folder is on the right, which needs tmux 3.2 or
newer.

`arkestra sessions` lists the running teams and switches to one.

| Action                    | Rex on macOS (default shortcuts) | tmux (default prefix)  |
|---------------------------|----------------------------------|------------------------|
| Next tab                  | `Ctrl+Tab`                       | `Ctrl+b`, then `n`     |
| Zoom a pane               | `Shift+Cmd+Enter`                | `Ctrl+b`, then `z`     |
| Move to another pane      | `Option+Cmd+arrow`               | click it               |

**In Rex**, `arkestra sessions` and `--start` can switch the app only if Remote Control is turned on
in Rex's settings. Otherwise arkestra names the session to open. Your other Rex sessions are never
listed.

**In tmux**, `arkestra sessions` also lists sessions that arkestra did not start. Inside tmux, it
switches the current client instead of nesting a second one.
