<div align="center">

<img width="200" height="175" alt="Arkestra Logo" src="https://github.com/user-attachments/assets/13219b00-0001-4886-86af-b9716f64c9f5" />

# arkestra

**A team of CLI coding agents in [Rex](https://www.superlogical.com/rex) or tmux, orchestrated by Claude (or Codex).**

</div>

You give the lead one goal; it delegates scoped tasks to cheaper specialist
agents, reviews their work, and integrates. Invoked as `arkestra` (or the
short alias `ark`).

Teams launch in **Rex** when it is running, and in **tmux** otherwise. Both work
the same way; Rex adds a few things tmux cannot do ([compare](#rex-or-tmux)).

```
┌─ Arkestra Orchestrator ─┬─ Architect ───────┐
│  delegates · reviews ·  │  Engineer         │  each worker = a pane with the
│  integrates             │  Implementer      │  agent CLI and model of your choice,
│                         │  Investigator     │  runs headless, signals done via a
└─────────────────────────┴─ Git Operator ────┘  sentinel file
```

## Install

```bash
git clone https://github.com/arcbjorn/arkestra.git
cd arkestra
./install.sh
```

It checks what is there, offers to install missing system packages, and links `arkestra` and
`ark` into `~/.local/bin`. If that folder is not on your `PATH`, it says so, and how to add it.
To update, run `git pull` in the clone; to check your setup again, `arkestra install`; to undo
it, `arkestra uninstall`.

You need:

- **[Rex](https://www.superlogical.com/rex)** (preferred) or **tmux**, and `git`
- **a lead**: `claude` or `codex`, logged in
- **a CLI for each role**, logged in. Any role can use any of the [agent CLIs](#agent-clis), so
  the lead's own is [enough to start](#quick-start).
- `jq`, for the [steps in the panes](#what-a-worker-pane-shows), for
  [fallbacks](#when-a-cli-cannot-work) and for token counts. Recent macOS versions include it.
- `gum`, if you like nicer prompts. Without it they are plain text.

Runs on macOS (its stock bash 3.2 is fine) and Linux.

## Agent CLIs

Install the ones you need by their own instructions, and log in to each once.
`arkestra install` lists which are there.

| CLI        | used for           | website                                              |
|------------|--------------------|------------------------------------------------------|
| `claude`   | the lead, any role | https://docs.claude.com/claude-code                  |
| `codex`    | the lead, any role | https://github.com/openai/codex                      |
| `opencode` | any role           | https://opencode.ai                                  |
| `pi`       | any role           | https://pi.dev                                       |
| `omp`      | any role           | https://omp.sh                                       |
| `agy`      | any role           | https://antigravity.google                           |
| `dsh`      | any role           | https://github.com/deepseek-ai/deepseek-harness      |
| `grok`     | any role           | https://docs.grok.com/build/overview                 |
| `kimi`     | any role           | https://www.kimi.com/code/docs/en/                   |
| `rex`      | multiplexer (preferred) | https://www.superlogical.com/rex                |
| `tmux`     | multiplexer (fallback)  | https://github.com/tmux/tmux                    |
| `jq`       | steps, fallbacks (optional) | https://jqlang.org                         |
| `gum`      | TUI (optional)     | https://github.com/charmbracelet/gum                 |

[docs/CLIS.md](docs/CLIS.md) has what is special about some of them: where the keys go, which
plans they can use, and where each one's own model is read from.

## Quick start

**Every role has a [default](#defaults)**, so there is nothing to set up first. A role whose CLI you
do not have goes to its fallback, or is left out. With Claude Code alone, all but the Investigator
work. To give every role the same CLI:

```bash
arkestra set all claude sonnet
```

In the git repository you want to work on:

```bash
arkestra ping                            # do all logins and models work?
arkestra                                 # the whole team, all five roles
arkestra arch coding git                 # only these
arkestra --name api coding impl          # a named team (run several at once)
ark coding git --start                   # short alias; launch and jump straight in
```

It asks for a name for the team, who leads it, and where it should work, shows who will do what,
and starts when you say yes. `--name`, `--orch` and `--worktree` answer these ahead
([where a team works](#where-a-team-works)).

```
pre-flight
    ROLE          HARNESS    MODEL                       SOURCE
  ● Architect     claude     opus                        default
  ● Implementer   claude     sonnet                      config
  ● Git Operator  claude     haiku                       default
```

If you name no roles, one is left out if its CLI is missing or does not offer the model. An idle
worker is only a shell: it uses no tokens until it gets a task.

Open the team: it is a new session in Rex's session list, or a tmux session to attach to
(`--start` takes you there). Then tell the orchestrator what you want. It gives the right tasks
to the right agents.

`arkestra` and `ark` are the same command. Its help and the lead's instructions use the name you
typed.

## Roles and models

| role     | on its pane  | use case                      |
|----------|--------------|-------------------------------|
| `arch`   | Architect    | architecture / second opinion |
| `coding` | Engineer     | complex coding                |
| `impl`   | Implementer  | direct implementation         |
| `logs`   | Investigator | log / code investigation      |
| `git`    | Git Operator | git operations                |

Panes, tabs and results show the full name, so that is what you can call them when you talk
to the lead: "ask the Architect". Commands take both, as in `arkestra dispatch architect`
or `arkestra set git-operator`. Settings and file names use the short one.

A harness is the agent CLI a role runs on. Any role can use any of them: codex,
opencode, pi, omp, agy, dsh, grok, kimi or claude.

### Defaults

<!-- defaults: written by `make readme` from defaults.conf -->
**As of 2026-12-25:**

| role | does it | if that cannot work |
|------|---------|---------------------|
| Architect | `claude` opus, xhigh | `codex` gpt-6.3-astra, xhigh |
| Engineer | `claude` opus, high | `codex` gpt-6.3-astra, high; `omp` opencode-go/kimi-k3.1-pro, high |
| Implementer | `claude` sonnet, high | `codex` gpt-6.2-sol, high |
| Investigator | `agy` Gemini Helium (High) | `dsh` opencode-go/deepseek-v4.1-flash, high |
| Git Operator | `claude` haiku, high | `dsh` opencode-go/deepseek-v4.1-flash, high |

<!-- /defaults -->

This is what the author uses, chosen by reading and by use, not by a benchmark. Models change
fast: if the date is some months ago, look for newer ones.

- **Nothing to copy:** a role that you have not set yourself is as in this table.
- **Once you choose a role's CLI or model, all of that role is yours**: its effort and fallbacks no
  longer come from here. `arkestra set <role> default` goes back, `arkestra set all default` for all.
- A fallback sends the task to another company, if you have that CLI and are logged in there. That
  way one limit or outage does not stop a role. `arkestra set <role> --fallback none` turns it off.
- Opus with a high effort uses up a plan quickly. `arkestra set all claude sonnet` is cheaper.
- `omp` and `dsh` use an OpenCode Go plan here ([where the key goes](docs/CLIS.md)).
- `opus`, `sonnet` and `haiku` always stand for the newest one of their kind. The other names have
  a version in them: `arkestra set <role>` lists what a CLI offers today.
- The lead is not in the table: it runs with the model and effort that Claude Code or Codex itself
  is set to. The author has Opus with `xhigh` there.

### Which model

Per role you can set both the **harness** (which CLI) and the **model**. What counts, highest
first:

1. `--<role> <model>` flag — this session only
2. `~/.config/arkestra/agents.conf` — what you have saved
3. arkestra's [defaults](#defaults)

```bash
arkestra set git                     # picker: harness, then model -> saved
arkestra set git claude haiku        # the same without the picker
arkestra set all claude sonnet       # the same for every role
arkestra set git default             # back to the defaults
arkestra git --git sonnet            # another model of the role's CLI, this time only
```

The picker lists the CLI's real models; you can also type any callable id.

**How hard a model thinks** decides much of the time and the price of a task. The lead can
choose it per task (`--effort low` for a small, clear change), and you can set it per role:

```bash
arkestra set coding --effort medium     # low, medium, high or xhigh; saved
arkestra set coding --effort default    # back to how the CLI itself is set up
```

Without either, each CLI does as it is set up. Only the git role then starts at `low`, which is
enough for most commits. This works for Codex, Grok, pi, omp, agy, dsh and Claude, unless the
model's name already says how hard it thinks, as in `<model>:high`. A model that does
not have a level gets the nearest one from omp and dsh.

### When a CLI cannot work

A login expires, a plan reaches its limit, a service is down. Give a role somebody who takes
over then, or several, in the order you want:

```bash
arkestra set coding claude opus --effort high
arkestra set coding --fallback codex <model> --effort high
arkestra set coding --fallback omp <model>
arkestra set coding --fallback none     # remove them all
```

- **During a task**, the next one starts at once, in the same pane, and gets the same task. If
  the first had already changed files, it is told to look at them and go on from there. The
  result has a line about it: `switched: to codex · <model>, as claude failed: …`.
- **Only for a failing service**: a login, a limit, a model or a CLI that is not there, a server
  that does not answer. A worker that could not do the task, a failed check and a hang stay failures
  that the lead hears about.
- **The Git Operator** hands over only what it has not begun. Nobody else could tell how far a
  commit or a push had got.
- **For 15 minutes** tasks go to the next one right away. Then the first gets another chance,
  or at once if you ask for it: `arkestra model coding claude opus`.
- **At launch**, a role whose CLI or model is not there starts with its fallback.
- **The lead** has one as well, but only at launch: if Claude is not installed or not logged
  in, Codex leads. If the lead reaches its limit later, start again with `--orch codex`;
  `arkestra log` still has what was done.

`arkestra ping` asks the fallbacks too, so you learn about an expired key before you need it.
Handing over needs the [step view](#what-a-worker-pane-shows).

### Changing a model while the team runs

Workers keep nothing between tasks, so another model simply gets the next one:

```bash
arkestra model                          # picker: role, harness, then model
arkestra model coding                   # picker: harness, then model
arkestra model coding pi                # picker: pi model
arkestra model coding sonnet            # keep harness, new model
arkestra model git pi <model>           # switch harness + model
```

The orchestrator is not touched, and its conversation goes on. `set` saves a default for future
launches; `model` changes the team that is running, and is not saved.

### Changing the team while it works

```bash
arkestra add arch                       # the Architect joins; or its closed pane is opened again
arkestra remove git                     # the Git Operator leaves, unless it has a task right now
arkestra restore                        # open again all that was closed, the orchestrator too
```

Run them in any terminal in the project's folder, also in one of the team's own panes. Or ask the
orchestrator: "bring in the Architect". It does so only if you ask. What you change yourself it
hears with your next message, or from the next arkestra command that it runs.

**You closed a worker's pane?** Its next task opens it again, or `restore` does. If it was at work,
that task counts as failed (`CLOSED`): its changes stay, but it has to be given again.

**You closed the orchestrator's pane, or it quit?** The workers go on. `arkestra restore` starts it
again with its conversation, and it gets the results that came in meanwhile. If there is no
conversation yet, it starts with an empty one.

**Everything is gone**, because you closed the last pane or restarted the computer? `arkestra restore`
builds the same team again. Only after `arkestra stop` there is nothing left to restore.

Each pane has [its place](#layout--navigation), and comes back to it.

## How it works

How one task flows:

```
  orchestrator                          worker pane (headless)
        │
        │   dispatch <role> "task"            ┌────────────────────┐
        ├────────────────────────────────────▶│  runs the CLI      │
        │                                     │  streams → .out    │
        │   is free to talk to you            │                    │
        │   until the result wakes   ┌───◀────┤  writes .done      │
        │   it (Codex: waits)        │        │  (exit + summary)  │
        ▼                            │        └─────────┬──────────┘
   ┌──────────┐                      │                  │ no progress?†
   │  .done   │◀─────────────────────┘                  ▼
   └────┬─────┘                                  ┌──────────────┐
        │                                        │  watchdog    │
   exit 0 ──▶ read result: summary · files       │  has it been │
        │     changed · check · next task        │  silent too  │
        │                                        │  long?*      │
        │                                        └──────┬───────┘
   ≠0 / 124 ──▶ stop · tell you why                     │ write 124: hung
        ▲                                               │  + free the pane
        └───────────────────────────────────────────────┘
```

<sub>* how long is too long depends on what the CLI shows and on whether a command is running: see [Settings](#settings).</sub><br>
<sub>† progress = the pane's visible content changing **or** the worker's output or event file growing.</sub>

- **The lead is Claude (default) or Codex**, picked at launch or with
  `--orch <claude|codex>`. It gets instructions and the team's roster, delegates,
  reviews and integrates. A Claude lead is told never to do a worker's job itself. A Codex
  lead may also read the code and run the tests, but leaves the work to the team.
- **You can talk to a Claude lead while its workers work.** After a dispatch it ends its
  turn, and the result wakes it, however long that takes. A Codex lead waits instead.
- **Workers run without supervision**, one task per run, in a real terminal pane, so
  you can watch them ([what you see](#what-a-worker-pane-shows)). They keep no memory
  between tasks.
- **Everyone shares one workspace**: the current checkout, another branch, or a
  [worktree of the team's own](#where-a-team-works). Roles that write (Engineer, Implementer, Git Operator) take turns, and
  a lead that tries to start a second one is refused; roles that read (Architect,
  Investigator) run in parallel. A second team in the same checkout gets a worktree.
- **Nothing hangs forever.** A worker that shows no progress is ended and reported.
  One that keeps showing progress is left alone, however long it takes, and a command
  that prints nothing, like a long test run, gets 10 minutes.
- **An empty result is a failure.** A worker that ends without an answer, in the middle of
  its work, or with an error from its CLI is not "done", even if its exit code says so.
- **On macOS no worker can read your keys, logins and chat histories**, except the Git
  Operator, which has to push. On Linux only Codex workers are held back
  ([details](#what-a-worker-can-read)).
- **Workers cannot ask you anything.** What a worker is not allowed to do is not done, and a
  login that fails ends the task and is reported, or [somebody else](#when-a-cli-cannot-work)
  takes over. Only a CLI that shows its [own output](#what-a-worker-pane-shows) can stop at a
  prompt. In Rex you can answer it there; in tmux the lead tells you which prompt it was.
- **A result is more than the worker's word.** arkestra itself adds which files changed
  and whether the check passed, a command such as `npm test` that the lead can name for a
  task. If the check fails, so has the task ([results](#results)).
- **Reviews are cheap.** For a change the lead reads a few lines, and opens the diff only
  when something looks wrong. What a reviewer or investigator found it gets in full.

[docs/INTERNALS.md](docs/INTERNALS.md) explains the machinery: the files, how hangs
are told from work, and what differs between Rex and tmux.

## Where a team works

At launch you choose:

| choice                | what happens                                                                  |
|-----------------------|-------------------------------------------------------------------------------|
| the current branch    | the team works in your folder, on what is checked out. Just press Enter       |
| another branch        | your folder is switched to it. If it is open in another worktree, the team works there |
| a new worktree        | `.worktrees/<team>`, on a branch `agents/<team>` made from the current one. Your folder stays as it is |

The first is the simplest. Take a worktree if you want to go on working in the folder yourself,
or to look at the result before it is on your branch. `arkestra --worktree --name login`
does it without the question. If a team is at work in the folder already, a worktree is the only choice.

**A worktree has only what is committed.** The menu says how many of your files are not. To have
files that git ignores copied into each new one, name them in `.worktreeinclude`, with patterns as
in `.gitignore` (Claude Code [reads the same file](https://code.claude.com/docs/en/worktrees)):

```
.env
config/local.json
```

**From your main folder** `status`, `log`, `add`, `restore` and the other commands find the team in
its worktree, unless the folder has a team itself. If there are several, you are asked which one.

**`arkestra merge`** brings the team's commits into the branch it was made from, and the team goes on.
You can also tell the orchestrator to merge; it does so only if you ask. If both branches changed the
same places, nothing is merged and you are told which files. Nothing is ever pushed by it.

**At the end**, `arkestra stop` removes the worktree. If something in it is saved nowhere else, it shows
that and asks, before it ends the team:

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

What you keep can wait: `arkestra restore` goes on with it, and a later `arkestra stop` asks again.

## What a worker pane shows

The agent CLIs can report their work as events, and arkestra turns those into one line
per step: when, what, and how it went. A step appears when it starts, so you can see what
a quiet worker is busy with, and after ten seconds a clock runs beside it.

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

The output of a command is left out unless it fails. All of it is in
`.agent-out/<role>.events.jsonl`. In Rex the current step is also on the worker's tab.
`export ARKESTRA_VIEW=raw` shows every CLI's own output instead, and so does a missing `jq`.
opencode names a step only when it is finished, so its long commands show up late.

`arkestra status` tells the same in one line per role. Like `log` and `model` it is about the
team of the folder you are in, or else the one with [a worktree of its own](#where-a-team-works).

```
  Architect     done            claude · opus
                Two findings: the cache is never cleared, and slug() keeps spaces.
  Engineer      works, 1m 12s   claude · opus
                run npm test
  Git Operator  idle            claude · haiku
```

A Claude lead shows a short form of that at the bottom of its own pane, renewed every five
seconds. If you have a status line of your own in Claude Code, yours stays instead.

`arkestra log` lists every task since the launch, also those whose files were overwritten
by the role's next one, and `arkestra log 2` shows one in full:

```
    1  12:04  Architect     2m 10s   ✓ Review the cache layer for leaks
                                       Two findings: the cache is never cleared, and slug() keeps spaces.
    2  12:08  Engineer      51s      ✓ Every space in a slug becomes a hyphen
                                       Fixed slug generation to replace every space. · 1 file +1 -1

  2 tasks: 2 done · 3m 1s of work · 218k tokens
```

`arkestra stop` ends with that last line. When a Claude lead runs out of room and compacts its
conversation, it gets the list again, so that it knows what was done.

## Commands

```bash
arkestra [roles] [--<role> model] [--name <team>] [--orch claude|codex]
         [--mux rex|tmux] [--worktree] [--start]
arkestra sessions [name]             # list running teams and go to one
arkestra attach [name]               # alias for sessions
arkestra status                      # what every worker does now, or how it ended
arkestra log [number]                # every task so far; with a number, one in full
arkestra ping [role...]              # ask roles for one word: do login and model work?
arkestra set <role>                  # set harness + model for a role (saved)
arkestra set all <cli> <model>       # the same for every role
arkestra set <role> default          # back to the defaults (or: set all default)
arkestra set <role> --effort low     # how hard it thinks: low, medium, high, xhigh, default
arkestra set <role> --fallback <cli> <model>   # who takes over if its CLI cannot work
arkestra model [role] [[harness] model]   # hot-swap a LIVE worker's model
arkestra add <role>...               # put a role on the running team, or open its pane again
arkestra remove <role>...            # take a role off the running team
arkestra restore                     # open again all that was closed, with the orchestrator
arkestra merge                       # bring the commits of a team's worktree to your branch
arkestra dispatch <role> "<task>"    # (the orchestrator uses this)
    --wait                            #   and wait for the result
    --check "npm test"                #   run this afterwards; it must succeed
    --effort low                      #   low, medium, high or xhigh, for this task
arkestra wait [--any] [role...]      # wait for these results, or all that are due;
                                      # --any: until the first one is there
arkestra stop [--all] [--current] [--keep-out] [--yes]
                                      # stop a team (picks if several)
arkestra install                     # check/install deps (macOS + Arch/Linux)
arkestra uninstall                   # remove arkestra's own files
arkestra version                     # the commit it is at
```

`arkestra stop` only ever offers and stops teams that arkestra launched, in Rex and in
tmux; `--all` means all of those. `arkestra stop --current` stops the only team of the
current repo, and nothing if more than one matches. With a team go its worktree and
branch, if it had its own, and its `.agent-out`, unless `--keep-out` is set. Those of
other teams stay. What teams have left that no longer run is offered as well. A lead can only use `stop --current`, so that it does not end its own
team while trying to repair it.

**Stopping never silently discards agent work.** That is: files that are not committed, commits that
are on no other branch and no remote, and files that git ignores, except what an install or a build
makes again (`node_modules`, `dist`) and what is the same in your main folder. Arkestra shows them and
[asks](#where-a-team-works). With no terminal to ask (a script, a hook, CI) it keeps the work and says
so. `--yes` deletes it without asking.

## Results

Each worker leaves its result in `.agent-out/` in the workspace. Git ignores it: arkestra
lists it in the repo's `.git/info/exclude`, so your `.gitignore` stays as it is.

| file          | contents                                                  |
|---------------|-----------------------------------------------------------|
| `<role>.done` | line 1 is the exit code, line 2 a one-line summary, then what arkestra found out |
| `<role>.answer.md` | the worker's last message in full: for a reader, all that it found |
| `<role>.out`  | its steps and its answer as plain text, or the CLI's own output if there are no steps |
| `<role>.events.jsonl` | everything the CLI reported, with the output of every command |
| `<role>.check` | the output of the check, if the task had one             |

A Claude lead gets the result by itself. `arkestra wait <role>` prints the same and exits
with the worker's code, for a Codex lead and for scripts:

```
✓ Engineer done  Fixed slug generation to replace every space. All tests pass.
  changed: 2 files +9 -1: src/slug.js +1 -1, test/slug.test.js +8
  ran: npm test ok
  check: ok, npm run lint
```

- **`changed`** compares all files before and after the run, so it does not matter how they
  were changed. What you edit yourself in the meantime is in it too. For the git role it is
  **`committed`**, with the number of commits.
- **`check`** is the command from `dispatch --check`. If it fails, the result is
  `CHECK FAILED`, with the reason.
- **`ran`** lists tests, builds and linters that the worker ran by itself, as far as arkestra
  recognizes them, and says so if files were edited after that.
- **`switched`** says that another CLI did the task, and why
  ([details](#when-a-cli-cannot-work)).
- **`NOT DONE`** is what a worker is asked to write if it could not do the task. That counts
  as a failure, and the reason follows.

| exit code | meaning                                                                  |
|-----------|--------------------------------------------------------------------------|
| 0         | done                                                                     |
| 75        | Rex only, for a CLI that shows its own output: it is alive and asks something. Answer in its pane, then `wait` again |
| 124       | ended: no progress, over the time cap, or at a prompt in tmux. The summary says which |
| other     | the worker failed; 1 also if its check failed or it says `NOT DONE`       |

## Rex or tmux

Every launch picks one, in this order:

1. **Rex**, if its server is running on this machine (API revision 18 or newer;
   tested with 0.1.0-preview.21 and 1.0.1). arkestra never starts Rex behind your back
   while tmux can do the job.
2. **tmux** otherwise. If Rex is there but could not be used, it says why.

Force one with `--mux rex|tmux`, or for good with `export ARKESTRA_MUX=tmux`.
After launch there is nothing to choose: `dispatch`, `wait` and `model` follow the
team to wherever it runs, and teams of both kinds can run at once. `sessions` and
`stop` cover both, unless `ARKESTRA_MUX` is set: then they look only there.

|                             | Rex                                              | tmux                                        |
|-----------------------------|--------------------------------------------------|---------------------------------------------|
| a worker is                 | the pane's own program                           | a command typed into the pane's shell       |
| exit code                   | reported by Rex                                  | written by the wrapper around the worker    |
| `.out` (CLIs without steps) | the pane's text, as Rex holds it                 | a `script` recording, stripped of escapes   |
| a prompt (CLIs without steps) | stays alive; answer it and it goes on          | ended after 90s, reported                   |
| hung worker                 | pane closed, and all that it started is ended    | Ctrl-C, then the same, and the pane is restarted if need be |
| state at a glance           | working (and at what) / failed / asking, on the tab | only in the pane, or `arkestra status`   |
| results for a Claude lead   | wake it, and so does a worker at a prompt        | wake it                                    |

## Layout & navigation

- **≤2 workers**: one window — orchestrator left, workers stacked right.
- **>2 workers**: orchestrator + first worker in window 0, the rest 2-per-window.
- **The order is always the same**: Orchestrator, Architect, Engineer, Implementer, Investigator,
  Git Operator. A pane that was closed comes back to its place. One that is
  [added](#changing-the-team-while-it-works) goes beside its neighbor if there is room, or else
  into a tab of its own between the two. The panes that are there never move for it.

  ```
  at launch             Orchestrator + Architect | Engineer + Implementer | Git Operator
  Engineer closed       Orchestrator + Architect | Implementer | Git Operator
  its next task         Orchestrator + Architect | Engineer + Implementer | Git Operator
  Investigator added    Orchestrator + Architect | Engineer + Implementer | Investigator + Git Operator
  ```
- Tabs are named after who is in them, as in `Engineer + Implementer`.
- Every pane has its role, its CLI and the team's folder on top, as in
  `Architect · Codex · ~/projects/app`; the lead's is called `Arkestra Orchestrator`. In tmux
  (3.2 or newer) the folder is on the right, and shortened if there is no room for it.
- `arkestra sessions` / `arkestra attach [name]` lists the running teams and
  takes you to one.

**In Rex** (default shortcuts on macOS): `Ctrl+Tab` next tab · `Shift+Cmd+Enter`
zoom a pane · `Option+Cmd+arrows` move between panes. The team is in the session
list as `<repo>-<team>`. For `sessions` and `--start` to switch the app to it, turn
on Remote Control in Rex's settings; without it arkestra tells you which session to
open. Your other Rex sessions are never listed.

**In tmux**: `Ctrl-b n` next window · `Ctrl-b z` zoom a pane · click to focus
(mouse on). The status line identifies the team as `arkestra: <session-name>`.
`sessions` lists all tmux sessions, including non-arkestra dev sessions, with
attached/detached state and first window. Inside tmux it switches the current
client instead of nesting an attach.

## What a worker can read

A worker decides by itself what it reads, and what it reads goes to the company behind its model.
One was seen searching the chat histories of other agents. So SSH and GPG keys, cloud logins,
stored passwords, shell histories, and the logins and sessions of the agent CLIs are closed to it:

| worker                      | macOS  | Linux                                            |
|-----------------------------|--------|--------------------------------------------------|
| Codex                       | closed | closed                                           |
| all other CLIs              | closed | **open**                                         |
| the Git Operator, any CLI   | open: it has to push | open                               |

Everything else in your home folder can be read, on both. A worker that is held back cannot use
`ssh`, `aws` or `kubectl` with your login either. `export ARKESTRA_PRIVATE=show` opens the files
for all roles. [docs/PRIVACY.md](docs/PRIVACY.md) has the full list and the exceptions.

## The map (experimental)

`arkestra map` draws the goal as a diagram while the team works on it: a box for each part, arrows
to the parts that need it, and in each box what arkestra knows about it. It is an experiment, so
it may change or go away, and a team that you do not ask for a map works as it always did.
[docs/MAP.md](docs/MAP.md) shows how to use it.

## Settings

Environment variables. Put them in your shell profile (`~/.zshrc`, `~/.bashrc`): a
tmux server that is already running does not pass on what you set for one launch.

| variable               | default  | effect                                                      |
|------------------------|----------|-------------------------------------------------------------|
| `ARKESTRA_MUX`         | `auto`   | `rex` or `tmux` uses only that one ([details](#rex-or-tmux)) |
| `ARKESTRA_STALL`       | `90` or `600` | seconds of silence before a worker counts as hung: 90 for Grok, which streams its thinking, 600 for the others, which are silent while they think |
| `ARKESTRA_COMMAND`     | `600`    | the same, while the worker runs a command (known in the [step view](#what-a-worker-pane-shows)), and for the check |
| `ARKESTRA_TIMEOUT`     | `300`    | seconds after which less silence is enough: half of `ARKESTRA_STALL`, if you set that or the worker is Grok. Never ends a worker that shows progress |
| `ARKESTRA_PING`        | `60`     | seconds that `arkestra ping` waits for an answer             |
| `ARKESTRA_VIEW`        | `steps`  | `raw` shows every CLI's own output ([details](#what-a-worker-pane-shows)) |
| `ARKESTRA_PRIVATE`     | `hide`   | `show` lets all workers read keys, logins and histories ([details](#what-a-worker-can-read)) |
| `ARKESTRA_HARD_STRICT` | `0`      | `1` ends a worker at the cap even if it is busy or asking    |
| `ARKESTRA_NO_GUM`      | `0`      | `1` uses plain prompts, which can be answered from a script  |
| `ARKESTRA_INVOKE`      | its name | the command name to print in help and in the lead's instructions; for wrapper scripts |

| file                                   | contents                                   |
|----------------------------------------|--------------------------------------------|
| `~/.config/arkestra/agents.conf`       | your saved CLI, model, effort and fallbacks per role |
| `~/.local/state/arkestra/rex/`         | which Rex sessions are arkestra's            |
| `.agent-out/`, `.worktrees/`           | in the repo: results, and the teams' worktrees |
| `.worktreeinclude`                     | yours, in the repo: ignored files that a new worktree gets |

`XDG_CONFIG_HOME`, `XDG_STATE_HOME` and `XDG_BIN_HOME` are respected.

## Troubleshooting

**The team opens in tmux although I have Rex.** The launch says why: Rex is not
running, or is too old. Start it, or use `--mux rex` to insist. If it says nothing, the `rex`
command is not on your `PATH`.

**"not available for …", nothing launched.** The CLI does not offer that model right
now, or you are logged out of it. Pick another with `arkestra set <role>`, or log in
and try again.

**Every task of a role fails at once.** A CLI lists its models even if its key has expired.
`arkestra ping` asks every role for one word, all at the same time, and shows the reason if
one cannot answer. That costs a tiny request per CLI and model. A role can have
[somebody who takes over](#when-a-cli-cannot-work).

**A worker is reported as hung, but it was working.** If the message names a command,
that command took longer than 10 minutes without an end: raise `ARKESTRA_COMMAND`, or
tell the worker not to start servers in the foreground. Otherwise raise
`ARKESTRA_STALL`.

**"EMPTY: the worker ended without an answer".** The CLI said nothing and claimed
success, usually because its connection dropped or its quota ran out. Try again, or run
that CLI once by hand.

**"UNFINISHED: nothing was said after the last step".** The worker announced something, did
it, and stopped there. Its changes are in the workspace; look at them, then give it the
rest as a new task.

**"CHECK FAILED", but the work is fine.** The check runs in the workspace with `bash -c`,
right after the worker. Try the command there yourself. If it already failed before the
task, the worker was asked for something else than the check measures.

**The Claude lead waits instead of ending its turn.** Its hooks do not run, usually
because `disableAllHooks` is set in Claude Code's settings. It works, but you cannot talk
to it in the meantime.

**A worker cannot connect with SSH or a cloud login.** See
[what a worker can read](#what-a-worker-can-read).

**A worker keeps stopping at the same prompt.** Run that CLI once by hand in the
workspace and answer it there (trust this folder, log in); most remember it.

**"no team is running here", but there is one.** It belongs to another repository. The folder is on
top of every pane, and `arkestra sessions` lists all teams.

**Tests or the app fail in a worktree, but not in your folder.** It has nothing that git ignores: no
`.env`, no `node_modules`, and submodules are empty. Name the files in
[`.worktreeinclude`](#where-a-team-works), and tell the orchestrator to have the dependencies installed.

**The orchestrator came back with an empty conversation.** `restore` said so: you had not told it
anything yet, or Claude Code or Codex does not have the conversation any more. `arkestra log` has
all tasks and their results, and the orchestrator is told to look there.

**"a team named … is already running".** `arkestra sessions` takes you to it,
`arkestra stop` ends it, `--name <other>` starts a second one.

**`sessions` or `--start` does not switch the Rex app.** Turn on Remote Control in
Rex's settings. Without it, open the session it names yourself.

**A worktree is still there after `stop`.** It holds work that exists nowhere else, and there was no
terminal to ask in. Run `arkestra stop` again, in a terminal: it shows the work and asks.

## Development

arkestra is one bash script without a build step. `make` runs the checks:

```bash
make ci                      # everything CI runs: syntax, shellcheck, tests
make test                    # the tests, in parallel (a minute or two)
make test-one F=registry     # only the files or tests whose name matches
make install-hooks           # check commits before they are made
```

**Run `make ci` on a Mac before you push.** CI itself has only Linux with bash 5; what can break with
the bash 3.2 of macOS shows up only there.

The tests need `bats` and `shellcheck`; those for tmux, Rex or `jq` are skipped where these are
missing. They call no model and never touch your own
sessions, repos or settings. How they are built, and how to add an agent CLI (one
block in one place), is in [docs/INTERNALS.md](docs/INTERNALS.md#tests).

Commit messages are `<type>(<scope>): <description>`: one line, at most 50
characters, lowercase, type one of `feat fix docs style ref test chore`.
