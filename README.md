<div align="center">

<img width="200" height="175" alt="arkestra logo" src="https://github.com/user-attachments/assets/13219b00-0001-4886-86af-b9716f64c9f5" />

# arkestra

**A team of coding agents in your terminal, orchestrated by Claude Code or Codex.**

[![CI](https://github.com/arcbjorn/arkestra/actions/workflows/ci.yml/badge.svg?branch=master)](https://github.com/arcbjorn/arkestra/actions/workflows/ci.yml)

[Installation](#installation) · [Quick start](#quick-start) · [Commands](#commands) · [Documentation](#documentation)

</div>

arkestra runs several agent CLIs side by side in [Rex](https://www.superlogical.com/rex) or tmux.
You give one goal to the orchestrator. It splits the goal into tasks, delegates each task to a
specialist, reviews the results, and reports back to you.

```
┌─ Arkestra Orchestrator ─┬─ Architect ────┐
│                         │  Engineer      │
│  delegates, reviews,    │  Implementer   │  Each worker is a pane that runs
│  and integrates         │  Investigator  │  the agent CLI and model you choose.
│                         │  Git Operator  │
└─────────────────────────┴────────────────┘
```

- **Any CLI in any role.** Each role has its own agent CLI, model, effort, and fallbacks.
- **Results you can verify.** arkestra records which files a writer changed and runs the check that
  the orchestrator names, such as `npm test`. A failed check is a failed task.
- **No silent hangs.** A watchdog ends a worker that stops making progress and reports it.
- **Work you can follow.** Every worker shows its steps in its own pane, as they happen.
- **Safe to stop.** Teams can work in a git worktree of their own, and `arkestra stop` asks before
  it deletes anything that is not saved elsewhere.

## Installation

```bash
git clone https://github.com/arcbjorn/arkestra.git
cd arkestra
./install.sh
```

The installer checks your setup, offers to install `git` and `tmux` if they are missing, and links
`arkestra` and its short form `ark` into `~/.local/bin`. If that folder is not on your `PATH`, the
installer tells you how to add it. To update, run `git pull` in the clone.

### Requirements

- macOS or Linux, with `git`. The bash 3.2 that comes with macOS is sufficient.
- [Rex](https://www.superlogical.com/rex) (preferred) or [tmux](https://github.com/tmux/tmux).
- Claude Code or Codex as the orchestrator, installed and logged in.
- An agent CLI for each role, installed and logged in. One CLI can serve several roles, so Claude
  Code or Codex alone is enough to start.
- Optional: [`jq`](https://jqlang.org) for the step view, fallbacks, and token counts, and
  [`gum`](https://github.com/charmbracelet/gum) for richer prompts.

**Supported agent CLIs:** `claude`, `codex`, `opencode`, `pi`, `omp`, `agy`, `dsh`, `grok`, and
`kimi`. See [Agent CLIs](docs/CLIS.md) for links and setup notes.

## Quick start

Run arkestra in the git repository that you want to work on:

```bash
arkestra ping        # test the login and model of every role
arkestra --start     # start a team with all five roles and switch to it
```

arkestra asks for a team name, the orchestrator, and the place to work. It then lists the team, here
one with three roles, and starts it when you confirm:

```
pre-flight
    ROLE          HARNESS    MODEL                       SOURCE
  ● Architect     claude     opus                        default
  ● Implementer   claude     sonnet                      config
  ● Git Operator  claude     haiku                       default
```

In the orchestrator's pane, describe your goal. For example: *Add a password reset by email, with
tests, and commit it when the tests pass.*

Every role has a [default](#defaults), so no configuration is needed. If a role's CLI is missing,
its fallback takes over, or the role is left out. More ways to start:

```bash
arkestra arch coding git              # only these roles
arkestra --worktree --name login      # a named team in a git worktree of its own
arkestra set all claude sonnet        # use one CLI and model for every role
```

> [!IMPORTANT]
> Workers run unattended and do not ask for approval before they edit files or run commands. Use
> arkestra only in repositories that you trust, and read [Permissions and privacy](docs/PRIVACY.md).

## Roles

| Role         | Short name | Purpose                          | Kind   |
|--------------|------------|----------------------------------|--------|
| Architect    | `arch`     | architecture and second opinions | reader |
| Engineer     | `coding`   | complex code                     | writer |
| Implementer  | `impl`     | direct implementation            | writer |
| Investigator | `logs`     | log and code investigation       | reader |
| Git Operator | `git`      | commits and other git operations | writer |

Panes and results show the full name. Commands accept both, as in `arkestra set git` or
`arkestra set git-operator`.

The team shares one checkout, so writers take turns, while readers can run in parallel. After a
writer's task, arkestra reports what has changed. It does not prevent a reader from changing files.

### Defaults

<!-- defaults: written by `make readme` from defaults.conf -->
**As of 2026-12-25:**

| Role | Default | Fallbacks |
|------|---------|-----------|
| Architect | `claude` opus, xhigh | `codex` gpt-6.3-astra, xhigh |
| Engineer | `claude` opus, high | `codex` gpt-6.3-astra, high; `omp` opencode-go/kimi-k3.1-pro, high |
| Implementer | `claude` sonnet, high | `codex` gpt-6.2-sol, high |
| Investigator | `agy` Gemini Helium (High) | `dsh` opencode-go/deepseek-v4.1-flash, high |
| Git Operator | `claude` haiku, high | `dsh` opencode-go/deepseek-v4.1-flash, high |

<!-- /defaults -->

These defaults are the author's current choice, based on use and reading rather than on a benchmark.
Models change quickly, so check for newer ones if the date is several months old.

To change a role, run `arkestra set <role>`. [Choosing CLIs and models](docs/MODELS.md) covers
models, effort, fallbacks, and cost.

## How it works

```
        goal                 dispatch              run ends
  you ───────▶ orchestrator ──────────▶ worker ───────────────▶ check
                    ▲                                             │
                    └─────────────────────────────────────────────┘
                         result: summary, changed files, check
```

1. **The orchestrator delegates.** It writes a self-contained task for one role. Claude Code leaves
   all hands-on work to the team. Codex may also read code and run tests itself.
2. **A worker runs the task** in its own pane, without supervision. It keeps no memory between tasks
   and cannot ask you questions.
3. **arkestra verifies the outcome.** It compares the files before and after a writer's task, and
   runs the check if there is one. A worker that ends without an answer counts as failed, whatever
   its exit code.
4. **The result returns to the orchestrator.** Claude Code is woken by it, so you can keep talking
   in the meantime. Codex waits for it.
5. **The orchestrator continues, or reports the problem.** If the service behind a worker fails, for
   example because of a usage limit, the role's fallback takes over the task.

An idle worker is only a shell and uses no tokens.

## Commands

| Command                                      | Purpose                                                   |
|----------------------------------------------|-----------------------------------------------------------|
| `arkestra [<role>...]`                       | Start a team; without roles, all five                     |
| `arkestra sessions`, `arkestra attach`       | List the running teams and switch to one                  |
| `arkestra status`                            | Show what each worker is doing                            |
| `arkestra log [<number>]`                    | List all tasks of the team, or show one in full           |
| `arkestra model [<role>]`                    | Change the model of a worker in the running team          |
| `arkestra add <role>`, `arkestra remove <role>` | Change who is on the running team                      |
| `arkestra restore`                           | Reopen closed panes, the orchestrator, or the whole team  |
| `arkestra merge`                             | Merge the commits of a team's worktree into your branch   |
| `arkestra stop`                              | Stop a team and clean up after it                         |
| `arkestra set <role>`                        | Set the CLI, model, effort, and fallbacks of a role       |
| `arkestra ping`                              | Test the login and model of every role                    |
| `arkestra dispatch`, `arkestra wait`         | Give a task to a worker and wait for the result; used by the orchestrator |
| `arkestra install`, `arkestra uninstall`, `arkestra version` | Check the setup, remove arkestra, show the version |

`arkestra --help` lists all options, and the [reference](docs/REFERENCE.md) describes them in
detail.

## Documentation

| Page                                               | Contents                                                    |
|----------------------------------------------------|-------------------------------------------------------------|
| [Working with a team](docs/TEAMS.md)               | Starting, watching, changing, and stopping a team; worktrees; Rex and tmux |
| [Choosing CLIs and models](docs/MODELS.md)         | Models, effort, fallbacks, and cost                         |
| [Agent CLIs](docs/CLIS.md)                         | Supported CLIs, their setup, and their peculiarities        |
| [Permissions and privacy](docs/PRIVACY.md)         | What workers may do, and which files are closed to them     |
| [Reference](docs/REFERENCE.md)                     | Commands, options, results, exit codes, settings, and files |
| [Troubleshooting](docs/TROUBLESHOOTING.md)         | Messages and problems, with their solutions                 |
| [The map (experimental)](docs/MAP.md)              | A live diagram of the goal and its parts                    |
| [Internals](docs/INTERNALS.md)                     | How arkestra works, for contributors                        |

## Contributing

[CONTRIBUTING.md](CONTRIBUTING.md) explains the development setup, the tests, the commit rules, and
how to add an agent CLI.
