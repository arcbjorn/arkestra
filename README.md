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
┌─ Arkestra Orchestrator ─┬─ Architect     (codex)    ┐
│  delegates · reviews ·  │  Engineer      (opencode) │  each worker = a pane,
│  integrates             │  Implementer   (pi)       │  runs headless, signals
│                         │  Investigator  (agy)      │  done via a sentinel file
└─────────────────────────┴─ Git Operator  (pi)       ┘
```

<details>
<summary><b>Screenshots</b> — a 5-agent team across three windows (tmux)</summary>

<br>

**Window 1** — Orchestrator + Architect
<img width="1728" alt="Orchestrator and Architect" src="https://github.com/user-attachments/assets/d6b70a9c-c18b-4b22-9321-84c66fb09cc8" />

**Window 2** — Engineer + Implementer
<img width="1728" alt="Engineer and Implementer" src="https://github.com/user-attachments/assets/1fece8e8-b351-4a76-ac79-18c3b6f91fc6" />

**Window 3** — Investigator + Git Operator
<img width="1725" alt="Investigator and Git Operator" src="https://github.com/user-attachments/assets/706fecc9-73c9-4e53-8c3e-9aa5ea544e0d" />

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
- `jq`, to see what the workers are doing [step by step](#what-a-worker-pane-shows).
  Recent macOS versions include it; without it you get those CLIs' own output.
- `gum`, if you like nicer prompts. Without it they are plain text.

Runs on macOS (its stock bash 3.2 is fine) and Linux.

## Quick start

In the git repository you want to work on:

```bash
arkestra                                 # the whole team, all five roles
arkestra arch coding git                 # only these
arkestra --name api coding impl          # a named team (run several at once)
ark coding git --start                   # short alias; launch and jump straight in
```

Without names, a role is left out if its CLI is missing or does not offer the model, and
the table says so. An idle worker is only a shell: it uses no tokens until it gets a task.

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
   ≠0 / 124 ──▶ HALT · report · never DIY               │ write 124:
        ▲                                               │  BLOCKED (on a
        │                                               │  prompt) or STALL
        └───────────────────────────────────────────────┘  + reclaim pane

   75 (Rex) ──▶ a worker is asking you something: it stays alive,
                you answer in its pane, and it goes on
```

<sub>* how long is too long depends on what the CLI shows and on whether a command is running: see [Settings](#settings).</sub><br>
<sub>† progress = the pane's visible content changing **or** the worker's output or event file growing.</sub>

- **The lead is Claude (default) or Codex**, picked at launch or with
  `--orch <claude|codex>`. It gets instructions and the team's roster, delegates,
  reviews and integrates. It is told never to do a worker's job itself.
- **You can talk to a Claude lead while its workers work.** After a dispatch it ends its
  turn, and the result wakes it, however long that takes. A Codex lead waits instead.
- **Workers run without supervision**, one task per run, in a real terminal pane, so
  you can watch them ([what you see](#what-a-worker-pane-shows)). They keep no memory
  between tasks.
- **Everyone shares one workspace**: the current checkout, another branch, or a
  fresh worktree. Roles that write (Engineer, Implementer, Git Operator) take turns, and
  a lead that tries to start a second one is refused; roles that read (Architect,
  Investigator) run in parallel. A second team needs a checkout of its own, so it gets a
  fresh worktree.
- **Nothing hangs forever.** A worker that shows no progress is ended and reported.
  One that keeps showing progress is left alone, however long it takes, and a command
  that prints nothing, like a long test run, gets 10 minutes.
- **An empty result is a failure.** A worker that ends without an answer, in the middle of
  its work, or with an error from its CLI is not "done", even if its exit code says so.
- **Codex and Grok workers cannot read your keys, logins and chat histories**
  ([details](#what-a-worker-can-read)).
- **A question is not a hang.** If a worker stops at a permission or login prompt,
  the lead tells you which one, instead of retrying into the same prompt.
- **A result is more than the worker's word.** arkestra itself adds which files changed
  and whether the check passed, a command such as `npm test` that the lead can name for a
  task. If the check fails, so has the task ([results](#results)).
- **Reviews are cheap.** For a change the lead reads a few lines, and opens the diff only
  when something looks wrong. What a reviewer or investigator found it gets in full.

[docs/INTERNALS.md](docs/INTERNALS.md) explains the machinery: the files, how hangs
are told from work, and what differs between Rex and tmux.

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
`export ARKESTRA_VIEW=raw` shows every CLI's own output instead. opencode names a step only
when it is finished, so its long commands show up late.

`arkestra status` tells the same in one line per role, wherever you are in the repo:

```
  Architect     done            codex · gpt-6.3-astra
                Two findings: the cache is never cleared, and slug() keeps spaces.
  Engineer      works, 1m 12s   grok · grok-4.5
                run npm test
  Git Operator  idle            pi · openai/gpt-5.5-mini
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
| `.out` (CLIs without steps) | the pane's text, as Rex holds it                 | a `script` recording, stripped of escapes   |
| worker asks for permission  | **stays alive; answer it and it goes on**        | ended after 90s, reported                   |
| hung worker                 | pane closed, and all that it started is ended    | Ctrl-C, then the same, and the pane is restarted if need be |
| state at a glance           | working (and at what) / failed / asking, on the tab | only in the pane, or `arkestra status`   |
| results for a Claude lead   | wake it, and so does a worker that asks something | wake it                                    |

## What a worker can read

A worker decides by itself what it reads, and what it reads goes to the company behind its
model. One was seen searching the chat histories of other agents. So private files are
closed to it, as far as its CLI has a sandbox that can do that:

| worker CLI       | private files                                                            |
|------------------|--------------------------------------------------------------------------|
| Codex            | closed, if its version has permission profiles (0.170 does; it is tried before each task) |
| Grok             | closed on macOS. arkestra adds a profile named `arkestra` to `~/.grok/sandbox.toml` |
| opencode, pi, omp, agy, dsh, Kimi, Claude | closed on macOS. arkestra starts them inside the sandbox of the system |

Private are SSH and GPG keys, the logins of AWS, Azure, Google Cloud and Kubernetes,
`.netrc`, stored Git passwords, shell histories, and the logins, sessions and histories
of the agent CLIs themselves. Everything else in your home folder can still be read,
instructions and skills included, and so can the CLI's own login, which it needs. With a
model of Amazon Bedrock or Google Vertex, that is the one of AWS or Google Cloud.

Nothing that brings a sandbox of its own starts inside another one. Swift and Xcode
projects are exempt from that for the CLIs that arkestra puts into the system's sandbox;
Chrome in a test needs `--no-sandbox`, which Playwright sets by itself.

Such a worker cannot use `ssh`, `aws` or `kubectl` with your login either. The git role
is exempt, since it has to push. `export ARKESTRA_PRIVATE=show` opens the files for all
roles. If you have set up a sandbox in the settings of Codex, Grok or Claude, yours is
used instead.

## Roles

| role     | on its pane  | default CLI | use case                      |
|----------|--------------|-------------|-------------------------------|
| `arch`   | Architect    | codex       | architecture / second opinion |
| `coding` | Engineer     | opencode    | complex coding                |
| `impl`   | Implementer  | pi          | direct implementation         |
| `logs`   | Investigator | agy         | log / code investigation      |
| `git`    | Git Operator | pi          | git operations                |

Panes, tabs and results show the full name, so that is what you can call them when you talk
to the lead: "ask the Architect". Commands take both, as in `arkestra dispatch architect`
or `arkestra set git-operator`. Settings and file names use the short one.

A harness is the agent CLI a role runs on. Any role can use any of them: codex,
opencode, pi, omp, agy, dsh, grok, kimi or claude.

## Models and harnesses

Per role you can set both the **harness** (which CLI) and the **model**.
Resolution, highest first:

1. `--<role> <model>` flag — this session only
2. `~/.config/arkestra/agents.conf` — your saved default
3. the CLI's own configured model — the fallback (empty conf = this)

```bash
arkestra set git                     # picker: harness, then model -> saved
arkestra set git claude haiku        # the same without the picker
arkestra coding --coding opencode/gpt-5.5   # one-session override
```

The picker lists the CLI's real models; you can also type any callable id.
[CONFIG-SNAPSHOT.md](CONFIG-SNAPSHOT.md) shows how each CLI's own model is found.

**How hard a model thinks** decides much of the time and the price of a task. The lead can
choose it per task (`--effort low` for a small, clear change), and you can set it per role:

```bash
arkestra set coding --effort medium     # low, medium, high or xhigh; saved
arkestra set coding --effort default    # back to how the CLI itself is set up
```

Without either, each CLI does as it is set up. Only the git role starts at `low`, because
commits need no thinking. This works for Codex, Grok, pi, omp, agy, dsh and Claude, unless the
model's name already says how hard it thinks, as in `openai/gpt-5.5:high`. A model that does
not have a level gets the nearest one from omp and dsh.

### When a CLI cannot work

A login expires, a plan reaches its limit, a service is down. Give a role somebody who takes
over then, or several, in the order you want:

```bash
arkestra set coding claude opus --effort high
arkestra set coding --fallback codex gpt-6.3-astra --effort high
arkestra set coding --fallback omp opencode-go/kimi-k3.1-pro
arkestra set coding --fallback none     # remove them all
```

- **During a task**, the next one starts at once, in the same pane, and gets the same task. If
  the first had already changed files, it is told to look at them and go on from there. The
  result has a line about it: `switched: to codex · gpt-6.3-astra, as claude failed: …`.
- **Only for a failing service**: a login, a limit, a model that is gone, a server that does
  not answer. A worker that could not do the task, a failed check and a hang stay failures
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
arkestra status                      # what every worker does now, or how it ended
arkestra log [number]                # every task so far; with a number, one in full
arkestra ping [role...]              # ask roles for one word: do login and model work?
arkestra set <role>                  # set harness + model for a role (saved)
arkestra set <role> --effort low     # how hard it thinks: low, medium, high, default
arkestra model [role] [[harness] model]   # hot-swap a LIVE worker's model
arkestra dispatch <role> "<task>"    # (the orchestrator uses this)
    --wait                            #   and wait for the result
    --check "npm test"                #   run this afterwards; it must succeed
    --effort low                      #   low, medium or high, for this task
arkestra wait [--any] [role...]      # wait for these results, or all that are due;
                                      # --any: until the first one is there
arkestra stop [--all] [--current] [--keep-out] [--yes]
                                      # stop a team (picks if several)
arkestra install                     # check/install deps (macOS + Arch/Linux)
arkestra uninstall                   # remove arkestra's own files
```

`arkestra stop` only ever offers and stops teams that arkestra launched, in Rex and in
tmux; `--all` means all of those. `arkestra stop --current` stops the only team of the
current repo, and nothing if more than one matches. With a team go its worktree and
branch, if it had its own, and its `.agent-out`, unless `--keep-out` is set. Those of
other teams stay. A lead can only use `stop --current`, so that it does not end its own
team while trying to repair it.

**Stopping never silently discards agent work.** Pruning uses `worktree remove
--force` and `branch -D`, so before deleting anything arkestra checks each
worktree for uncommitted files, new ones included, and each `agents/*` branch for
commits that exist nowhere else. If it finds either, it shows what is at risk and asks. With no
terminal to ask (a script, a hook, CI) it keeps the work and says so — the
session still stops. Pass `--yes` to delete without being asked. Uncommitted
files in a worktree are genuinely unrecoverable once removed (they never reach
git's object store), which is why this defaults to keeping them.

## Results

Each worker leaves its result in `.agent-out/` in the workspace. Git ignores it: arkestra
lists it in the repo's `.git/info/exclude`, so your `.gitignore` stays as it is.

| file          | contents                                                  |
|---------------|-----------------------------------------------------------|
| `<role>.done` | line 1 is the exit code, line 2 a one-line summary, then what arkestra found out |
| `<role>.answer.md` | the worker's last message in full: for a reader, all that it found |
| `<role>.out`  | everything the worker printed, as plain text              |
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
| 75        | Rex only: the worker is alive and asking something. Answer in its pane, then `wait` again |
| 124       | ended: no progress, over the time cap, or (tmux) stuck at a prompt. The summary says which |
| other     | the worker failed; 1 also if its check failed or it says `NOT DONE`       |

## The map (experimental)

`arkestra map` draws the goal as a diagram while the team works on it: a box for each part,
arrows to the parts that need it, and in each box what arkestra knows about it.

**This is an experiment.** It may change or go away, `arkestra --help` does not list it, and
nothing else depends on it. A team that you do not ask for a map works as it always did.

```
 Log in with a magic link                            2 of 5 parts done · 4m 45s

 ┌─ token store ───────── recheck 1m ─┐  ┌─ mailer ───────────────── done 2m ─┐
 │ src/token.js +85                   │  │ src/mail.js +30 -2                 │
 │ changed by login API               │  │ npm test mail ok (try 2)           │
 └──────────────────┬─────────────────┘  └──────────────────┬─────────────────┘
                    └───────────────────┬───────────────────┘
                                        ▼
                     ┌─ login API ────────────── done 1m ─┐
                     │ src/api/login.js +40               │
                     │ npm test api ok                    │
                     └──────────────────┬─────────────────┘
                    ┌───────────────────┴───────────────────┐
                    ▼                                       ▼
 ┌─ login page ────────── failed <1m ─┐  ┌╌ security review ╌╌╌╌╌╌╌╌╌╌ ready ╌┐
 │ src/pages/login.jsx +58            │  ╎ no files                           ╎
 │ the page is empty                  │  ╎ can start                          ╎
 └────────────────────────────────────┘  └╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌┘

 failed     login page: the page is empty
 recheck    token store: changed by login API, and npm test token has not
            passed since
 outside    package.json +3: in no part, changed by login API
```

1. Tell the lead, along with the goal: *Run `arkestra map --plan` and follow it for this
   goal.* It then writes down the parts, and names the part in every task it gives.
2. Run `arkestra map` in a pane or terminal of your own, in the team's folder. It keeps up by
   itself; `q` closes it.

| box     | meaning                                                                     |
|---------|-----------------------------------------------------------------------------|
| dashed  | not begun: `waits` for other parts, or is `ready`                           |
| thick   | somebody `works` on it now, or its check runs (`checks`), and for how long  |
| thin    | there is a result, and how old it is: `done`, `failed`, `recheck`, …        |

- **`done` is measured, not claimed**: the check of the part (`dispatch --check`) has passed
  since its files were last changed. If a later task changes them, the part is `recheck` until
  that check passes again, in whatever task. Without a check it stays `unchecked`.
- **`outside`** lists files that were changed but belong to no part of the plan.
- **Boxes do not move** while the team works, only when the plan or the size of the pane
  changes. The arrows go to the right if there is room and down if not; without room for
  boxes it is a list. `--shape right`, `--shape down` or `--shape list` prefers one of them.
- `arkestra map > map.txt` writes the picture once, as text.

What it cannot do: it knows only the parts that the lead wrote down, not what the code looks
like inside. A task without its part is missing in it, which the lead is told. Of a task that
changed more than 8 files, the others are only counted. It needs `jq`.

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
| `.agent-out/`, `.worktrees/agents-*`   | in the repo: results, and fresh worktrees   |

`XDG_CONFIG_HOME`, `XDG_STATE_HOME` and `XDG_BIN_HOME` are respected.

## Troubleshooting

**The team opens in tmux although I have Rex.** The launch says why: Rex is not
running, or is too old. Start it, or use `--mux rex` to insist.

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

**A Codex or Grok worker cannot connect with SSH or a cloud login.** See
[what a worker can read](#what-a-worker-can-read).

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
make test                    # the tests, in parallel (about a minute)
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
| `claude`   | orchestrator / any role | https://docs.claude.com/claude-code                  |
| `codex`    | arch / orchestrator | https://github.com/openai/codex                      |
| `opencode` | coding (default)   | https://opencode.ai                                  |
| `pi`       | impl/git (default) | https://pi.dev                                       |
| `omp`      | any role           | https://omp.sh                                       |
| `agy`      | logs (default)     | https://antigravity.google                           |
| `dsh`      | any role           | https://github.com/deepseek-ai/deepseek-harness      |
| `grok`     | any role           | https://docs.grok.com/build/overview                 |
| `kimi`     | any role           | https://www.kimi.com/code/docs/en/                   |
| `rex`      | multiplexer (preferred) | https://www.superlogical.com/rex                |
| `tmux`     | multiplexer (fallback)  | https://github.com/tmux/tmux                    |
| `jq`       | steps in the pane (optional) | https://jqlang.org                         |
| `gum`      | TUI (optional)     | https://github.com/charmbracelet/gum                 |

About five of them:

- **`claude`** can lead the team and also work in it, on the same login:
  `arkestra set coding claude opus`. Both then use up the same plan. A worker follows your
  `CLAUDE.md`, skills and hooks, but gets no MCP servers, as those can include the mail and
  files connected to your account. A second model judges what is safe to run (Claude's mode
  `auto`). What it refuses is not run, and the worker goes on without it.
- **`grok`** is xAI's own Grok Build, not the older community project of the same name on
  npm. Both of its lines work, 1.0 and the newer 2.0 ("unified"). From an up-to-date 1.0,
  `grok update --channel unified` changes to 2.0, which wants a new `grok login`;
  `grok update --legacy-stable` goes back. Grok judges by itself what is safe to run (its mode
  `auto`). If it wants to ask about a command, nobody can answer: the task fails, and the
  result names the command. With a model of your own instead of xAI's, it asks about most.
- **`omp`** is oh my pi. It grew out of pi, but has settings, logins and models of its own. New
  versions come almost daily, and some break things. Log in with `omp`, then `/login`, or put a
  key like `OPENCODE_API_KEY` in the environment or in `~/.omp/.env`. Do not use a Claude plan
  with it: Anthropic allows that only in its own apps.
- **`dsh`** is DeepSeek's own agent, DeepSeek Harness. It is a developer preview, and its
  makers announce breaking changes. It needs `DEEPSEEK_API_KEY`, in the environment or in
  `~/.dsh/.env`, or a login saved in its Web UI (`dsh web`). With a plan of OpenCode Go it is
  `OPENCODE_API_KEY` instead, and a model like `opencode-go/deepseek-v4.1-flash`. Models of
  other providers are `provider/model` too, after you have added the provider in
  `~/.dsh/profiles/headless/cordis.patch.yml`.
- **`reasonix`** is no longer supported, since it is no longer maintained. Besides `dsh`,
  `opencode` and `pi` can use DeepSeek's models with the same API key.
