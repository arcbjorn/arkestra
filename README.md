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
┌─ orchestrator ──────────┬─ arch    (codex)    ┐
│  delegates · reviews ·  │  coding  (opencode) │  each worker = a pane,
│  integrates             │  impl    (pi)       │  runs headless, signals
│                         │  logs    (agy)      │  done via a sentinel file
└─────────────────────────┴─ git     (pi)       ┘
```

<details>
<summary><b>Screenshots</b> — a 5-agent team across three windows (tmux)</summary>

<br>

**Window 1** — orchestrator + arch
<img width="1728" alt="orchestrator and arch" src="https://github.com/user-attachments/assets/d6b70a9c-c18b-4b22-9321-84c66fb09cc8" />

**Window 2** — coding + impl
<img width="1728" alt="coding and impl" src="https://github.com/user-attachments/assets/1fece8e8-b351-4a76-ac79-18c3b6f91fc6" />

**Window 3** — logs + git
<img width="1725" alt="logs and git" src="https://github.com/user-attachments/assets/706fecc9-73c9-4e53-8c3e-9aa5ea544e0d" />

</details>

## Install

```bash
git clone https://github.com/arcbjorn/arkestra.git
cd arkestra
./install.sh
```

It checks what is there, offers to install missing system packages, and links
`arkestra` and `ark` into `~/.local/bin`. To update, run `git pull` in that folder;
to check your setup again, `arkestra install`; to undo it, `arkestra uninstall`.

You need:

- **[Rex](https://www.superlogical.com/rex)** (preferred) or **tmux**, and `git`
- **a lead**: `claude` or `codex`
- **a CLI for each role you use**, logged in ([list](#clis-used)). Any role can use any
  of them (`arkestra set <role>`), so one is enough to start.
- `gum`, if you like nicer prompts. Without it they are plain text.

Runs on macOS (its stock bash 3.2 is fine) and Linux.

## Quick start

In the git repository you want to work on:

```bash
arkestra                         # default roles: coding arch git
arkestra arch coding impl logs git       # all roles
arkestra --name api coding impl          # a named team (run several at once)
ark coding git --start                   # short alias; launch and jump straight in
```

Pick the workspace, confirm the pre-flight table, and open the team: it is a new
session in Rex's session list, or a tmux session to attach to (`--start` takes
you there). Then tell the orchestrator what you want — it
dispatches the right agents.

> `arkestra` and `ark` are the same CLI — the command you type is what its help
> and the orchestrator's brief print back.

<img width="676" alt="workspace picker and pre-flight table" src="https://github.com/user-attachments/assets/c0e91c24-b78f-41d8-bfeb-f3de0d06e15c" />

## How it works

How one task flows — the orchestrator never touches the work, only the result:

```
  orchestrator                          worker pane (headless)
        │
        │   dispatch <role> "task"            ┌────────────────────┐
        ├────────────────────────────────────▶│  runs the CLI      │
        │                                     │  streams → .out    │
        │   wait <role>                       │                    │
        │   (blocks — no polling,    ┌───◀────┤  writes .done      │
        │    no token burn)          │        │  (exit + summary)  │
        ▼                            │        └─────────┬──────────┘
   ┌──────────┐                      │                  │ no progress?†
   │  .done   │◀─────────────────────┘                  ▼
   └────┬─────┘                                  ┌──────────────┐
        │                                        │  watchdog    │
   exit 0 ──▶ read summary · diff --stat ·       │  stall 90s   │
        │     integrate · next task              │  cap 300s*   │
        │                                        └──────┬───────┘
   ≠0 / 124 ──▶ HALT · report · never DIY               │ write 124:
        ▲                                               │  BLOCKED (on a
        │                                               │  prompt) or STALL
        └───────────────────────────────────────────────┘  + reclaim pane

   75 (Rex) ──▶ a worker is asking you something: it stays alive,
                you answer in its pane, the lead waits again
```

<sub>* cap is progress-aware: a worker still streaming output sails past it; it fires only once the worker is both past the cap and quiet.</sub><br>
<sub>† progress = the pane's visible content changing **or** the output file growing. macOS `script` buffers the file, so the pane is the reliable signal.</sub>

- **The lead is Claude (default) or Codex**, picked at launch or with
  `--orch <claude|codex>`. It gets instructions and the team's roster, delegates,
  reviews and integrates. It is told never to do a worker's job itself.
- **Workers run without supervision**, one task per run, in a real terminal pane, so
  you can watch them in their own colors. They keep no memory between tasks.
- **Everyone shares one workspace**: the current checkout, another branch, or a
  fresh worktree. Roles that write (coding, impl, git) take turns; roles that read
  (arch, logs) run in parallel.
- **Nothing hangs forever.** A worker that shows no progress is ended and reported.
  One that keeps working is left alone, however long it takes.
- **A question is not a hang.** If a worker stops at a permission or login prompt,
  the lead tells you which one, instead of retrying into the same prompt.
- **Reviews are cheap.** The lead reads a one-line summary and `git diff --stat`, and
  opens the full output only when something looks wrong.

[docs/INTERNALS.md](docs/INTERNALS.md) explains the machinery: the files, how hangs
are told from work, and what differs between Rex and tmux.

## Rex or tmux

Every launch picks one, in this order:

1. **Rex**, if its server is running on this machine (API revision 18 or newer;
   tested with 0.1.0-preview.21 and 1.0.1). arkestra never starts Rex behind your back
   while tmux can do the job.
2. **tmux** otherwise. If Rex is installed but could not be used, it says why.

Force one with `--mux rex|tmux`, or for good with `export ARKESTRA_MUX=tmux`.
After launch there is nothing to choose: `dispatch`, `wait` and `model` follow the
team to wherever it runs, and teams of both kinds can run at once. `sessions` and
`stop` cover both, unless `ARKESTRA_MUX` is set: then they look only there.

|                             | Rex                                              | tmux                                        |
|-----------------------------|--------------------------------------------------|---------------------------------------------|
| a worker is                 | the pane's own program                           | a command typed into the pane's shell       |
| exit code                   | reported by Rex                                  | written by the wrapper around the worker    |
| `.out`                      | the pane's text, as Rex holds it                 | a `script` recording, stripped of escapes   |
| worker asks for permission  | **stays alive; answer it and it goes on**        | killed after the stall window, reported     |
| hung worker                 | pane closed, which ends it even if it ignores signals | Ctrl-C, then the pane is restarted     |
| state at a glance           | working / failed / asking, on the tab            | —                                           |
| busy role                   | a second dispatch is refused                     | the second task is typed into the busy pane |
| `stop --all`                | arkestra's teams only                            | every tmux session                          |

## Roles

| role   | default CLI | use case                      |
|--------|-------------|-------------------------------|
| arch   | codex       | architecture / second opinion |
| coding | opencode    | complex coding                |
| impl   | pi          | direct implementation         |
| logs   | agy         | log / code investigation      |
| git    | pi          | git operations                |

A harness is the agent CLI a role runs on. Any role can use any of them: codex,
opencode, pi, agy, reasonix, grok or kimi.

## Models and harnesses

Per role you can set both the **harness** (which CLI) and the **model**.
Resolution, highest first:

1. `--<role> <model>` flag — this session only
2. `~/.config/arkestra/agents.conf` — your saved default
3. the CLI's own configured model — the fallback (empty conf = this)

```bash
arkestra set git                     # picker: harness, then model -> saved
arkestra coding --coding opencode/gpt-5.5   # one-session override
```

The picker lists the CLI's real models; you can also type any callable id.
[CONFIG-SNAPSHOT.md](CONFIG-SNAPSHOT.md) shows how each CLI's own model is found.

**Change a model mid-session** without losing orchestrator context. Workers are
stateless between dispatches (each runs headless, then exits), so swapping a
worker's model only needs to take effect on the *next* dispatch:

```bash
arkestra model                          # picker: role, harness, then model
arkestra model coding                   # picker: harness, then model
arkestra model coding pi                # picker: pi model
arkestra model coding opencode/claude-opus-4-8   # keep harness, new model
arkestra model git pi pi/mimo-v2.5-free          # switch harness + model
```

The orchestrator (pane 0) is untouched — its conversation survives.
`set` saves a default for future launches; `model` retargets the running team.

## Layout & navigation

- **≤2 workers**: one window — orchestrator left, workers stacked right.
- **>2 workers**: orchestrator + first worker in window 0, the rest 2-per-window.
- `arkestra sessions` / `arkestra attach [name]` lists the running teams and
  takes you to one.

**In Rex** (default shortcuts on macOS): `Ctrl+Tab` next tab · `Shift+Cmd+Enter`
zoom a pane · `Option+Cmd+arrows` move between panes. The team is in the session
list as `<repo>-<team>`. For `sessions` and `--start` to switch the app to it, turn
on Remote Control in Rex's settings; without it arkestra tells you which session to
open. Your other Rex sessions are never listed.

**In tmux**: `Option+Tab` next window · `Ctrl-b z` zoom a pane · click to focus
(mouse on). The status line identifies the team as `arkestra: <session-name>`.
`sessions` lists all tmux sessions, including non-arkestra dev sessions, with
attached/detached state and active window. Inside tmux it switches the current
client instead of nesting an attach.

## Commands

```bash
arkestra [roles] [--<role> model] [--name <team>] [--mux rex|tmux] [--start]
arkestra sessions [name]             # list running teams and go to one
arkestra attach [name]               # alias for sessions
arkestra set <role>                  # set harness + model for a role (saved)
arkestra model [role] [[harness] model]   # hot-swap a LIVE worker's model
arkestra dispatch <role> "<task>"    # (the orchestrator uses this)
arkestra wait <role>                 # (orchestrator) block on a worker's result
arkestra stop [--all] [--current] [--keep-out] [--yes]
                                      # stop a team (picks if several)
arkestra install                     # check/install deps (macOS + Arch/Linux)
arkestra uninstall                   # remove arkestra's own files
```

In Rex, `arkestra stop` only ever offers and stops teams that arkestra launched.
In tmux it lists all sessions, and `--all` is literal: it stops every tmux
session (plus every arkestra team in Rex). `arkestra stop --current` stops
the only arkestra session detected for the current repo and exits without
stopping anything if more than one matches. When it stops an arkestra session, it
prunes that session's `.worktrees/agents-*` branches and clears `.agent-out`
unless `--keep-out` is set.

**Stopping never silently discards agent work.** Pruning uses `worktree remove
--force` and `branch -D`, so before deleting anything arkestra checks each
worktree for uncommitted files and each `agents/*` branch for commits that exist
nowhere else. If it finds either, it shows what is at risk and asks. With no
terminal to ask (a script, a hook, CI) it keeps the work and says so — the
session still stops. Pass `--yes` to delete without being asked. Uncommitted
files in a worktree are genuinely unrecoverable once removed (they never reach
git's object store), which is why this defaults to keeping them.

## Results

Each worker leaves its result in `.agent-out/` in the workspace, which git ignores:

| file          | contents                                                  |
|---------------|-----------------------------------------------------------|
| `<role>.done` | line 1 is the exit code, line 2 a one-line summary         |
| `<role>.out`  | everything the worker printed, as plain text              |

`arkestra wait <role>` prints the summary and exits with the worker's code, so
scripts can use it as well as the lead:

| exit code | meaning                                                                  |
|-----------|--------------------------------------------------------------------------|
| 0         | done                                                                     |
| 75        | Rex only: the worker is alive and asking something. Answer in its pane, then `wait` again |
| 124       | ended: no progress, over the time cap, or (tmux) stuck at a prompt. The summary says which |
| other     | the worker failed                                                        |

## Settings

Environment variables. Put them in your shell profile (`~/.zshrc`, `~/.bashrc`): a
tmux server that is already running does not pass on what you set for one launch.

| variable               | default  | effect                                                      |
|------------------------|----------|-------------------------------------------------------------|
| `ARKESTRA_MUX`         | `auto`   | `rex` or `tmux` uses only that one ([details](#rex-or-tmux)) |
| `ARKESTRA_STALL`       | `90`     | seconds without progress before a worker counts as hung      |
| `ARKESTRA_TIMEOUT`     | `300`    | time cap in seconds; past it, a worker is ended as soon as it goes quiet for half of `ARKESTRA_STALL` |
| `ARKESTRA_HARD_STRICT` | `0`      | `1` ends a worker at the cap even if it is busy or asking    |
| `ARKESTRA_NO_GUM`      | `0`      | `1` uses plain prompts, which can be answered from a script  |
| `ARKESTRA_INVOKE`      | its name | the command name to print in help and in the lead's instructions; for wrapper scripts |

| file                                   | contents                                   |
|----------------------------------------|--------------------------------------------|
| `~/.config/arkestra/agents.conf`       | your saved CLI and model per role           |
| `~/.local/state/arkestra/rex/`         | which Rex sessions are arkestra's            |
| `.agent-out/`, `.worktrees/agents-*`   | in the repo: results, and fresh worktrees   |

`XDG_CONFIG_HOME`, `XDG_STATE_HOME` and `XDG_BIN_HOME` are respected.

## Troubleshooting

**The team opens in tmux although I have Rex.** The launch says why: Rex is not
running, or is too old. Start it, or use `--mux rex` to insist.

**"not available for …", nothing launched.** The CLI does not offer that model right
now, or you are logged out of it. Pick another with `arkestra set <role>`, or log in
and try again.

**A worker is reported as hung, but it was thinking.** Some CLIs print nothing for a
long time. Raise the limit, for example `export ARKESTRA_STALL=300`.

**A worker keeps stopping at the same prompt.** Run that CLI once by hand in the
workspace and answer it there (trust this folder, log in); most remember it.

**"a team named … is already running".** `arkestra sessions` takes you to it,
`arkestra stop` ends it, `--name <other>` starts a second one.

**`sessions` or `--start` does not switch the Rex app.** Turn on Remote Control in
Rex's settings. Without it, open the session it names yourself.

**A worktree is still there after `stop`.** It holds work that exists nowhere else.
Commit and merge it, or if you do not want it:
`git worktree remove --force .worktrees/agents-<id>` and `git branch -D agents/<id>`.

## Development

arkestra is one bash script without a build step. `make` runs the checks:

```bash
make ci                      # everything CI runs: syntax, shellcheck, tests
make test                    # the tests, in parallel (well under a minute)
make test-one F=registry     # only the files or tests whose name matches
make install-hooks           # check commits before they are made
```

The tests need `bats` and `shellcheck`. They call no model and never touch your own
sessions, repos or settings. How they are built, and how to add an agent CLI (one
block in one place), is in [docs/INTERNALS.md](docs/INTERNALS.md#tests).

Commit messages are `<type>(<scope>): <description>`: one line, at most 50
characters, lowercase, type one of `feat fix docs style ref test chore`.

## CLIs used

arkestra orchestrates these external CLIs — install the ones you need via their
own docs (`arkestra install` checks what's present):

| CLI        | role               | website                                              |
|------------|--------------------|------------------------------------------------------|
| `claude`   | orchestrator       | https://docs.claude.com/claude-code                  |
| `codex`    | arch / orchestrator | https://github.com/openai/codex                      |
| `opencode` | coding (default)   | https://opencode.ai                                  |
| `pi`       | impl/git (default) | https://pi.dev                                       |
| `agy`      | logs (default)     | https://antigravity.google                           |
| `reasonix` | any role           | https://github.com/esengine/deepseek-reasonix        |
| `grok`     | any role           | https://github.com/superagent-ai/grok-cli            |
| `kimi`     | any role           | https://www.kimi.com/code/docs/en/                   |
| `rex`      | multiplexer (preferred) | https://www.superlogical.com/rex                |
| `tmux`     | multiplexer (fallback)  | https://github.com/tmux/tmux                    |
| `gum`      | TUI (optional)     | https://github.com/charmbracelet/gum                 |
