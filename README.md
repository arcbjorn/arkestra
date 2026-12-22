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


## Quick start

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

## How it works

- **Orchestrator = Claude (default) or Codex**, always pane 0 — pick at launch
  or with `--orch <claude|codex>`. Each gets a tailored brief + roster through
  its native instruction surface: Claude via `--append-system-prompt-file`,
  Codex via `-a never -s danger-full-access` plus invocation-scoped
  `developer_instructions`. Codex needs full access as the orchestrator because
  it inspects/reviews the repo and controls Rex or tmux through its socket; Codex
  workers still run sandboxed with `codex exec -s workspace-write`. Codex is not
  seeded with a fake first prompt; the pane waits for your actual goal. The
  orchestrator delegates via `arkestra dispatch <role> "<task>"`, waits for each
  worker's sentinel, reviews the diff, and commits.
- **Workers run headless** with auto-approved permissions, in a real terminal, so
  each CLI keeps its **native colors/formatting** live in the pane (easy to
  follow the reasoning). When one finishes, `.agent-out/<role>.done` appears —
  line 1 = exit code, line 2 = a one-line summary. Full output is in
  `.agent-out/<role>.out` (clean text, no escapes).
- **Nothing waits forever.** A **stall** fires after `ARKESTRA_STALL`s (default
  90) without progress, where progress means that the pane's content changed.
  The `ARKESTRA_TIMEOUT` cap (default 300s) is a *progress-aware* backstop: past
  the cap it fires only if the worker has *also* gone quiet, so a healthy worker
  that keeps streaming is never killed mid-task — only one that's blown the cap
  **and** fallen silent (the real "wedged" shape). Either one ends the worker,
  reports exit 124 and leaves the pane ready for the next dispatch. Set
  `ARKESTRA_HARD_STRICT=1` to restore an absolute wall-clock guillotine.
- **Wedged is not the same as blocked.** Auto-approve flags do not cover every
  prompt (trust-this-directory, logins, some permissions). Both multiplexers
  recognize one on a frozen pane, and Rex also learns it at once from CLIs that
  report their status themselves.
  - *Rex*: the worker is left alone. `wait` returns **exit 75** with what is being
    asked, the lead passes it on to you, you answer in the worker's pane, and the
    run continues. No limit applies while it waits for you (except with
    `ARKESTRA_HARD_STRICT=1`).
  - *tmux*: the worker is ended and the sentinel says `BLOCKED: …`, so the lead
    tells you what to approve instead of retrying into the same prompt.
- **On Rex each dispatch opens a new pane** in the old one's place, because the
  worker is the pane's program. The finished pane stays, with its output, until
  that role's next task. Extra files for this live in `.agent-out`.
- **On tmux, progress is read from the pane itself** (`tmux capture-pane`), not
  just from the output file: BSD `script` on macOS block-buffers its typescript,
  so a worker printing a line a second can leave `.out.raw` at 0 bytes for
  minutes while visibly working — watching the file alone killed healthy workers
  as "hung". Either the pane changing or the file growing counts as alive.
- **One shared workspace.** All agents work in the same tree (current checkout,
  another branch, or a fresh worktree — chosen at launch). Writers
  (coding/impl/git) run **one at a time** (the orchestrator sequences them);
  readers (arch/logs) run in parallel.
- **Context-frugal review.** The lead reads the one-line summary + `git diff
  --stat`, opening full output only when something looks wrong.

## Roles

| role   | default CLI | use case                      |
|--------|-------------|-------------------------------|
| arch   | codex       | architecture / second opinion |
| coding | opencode    | complex coding                |
| impl   | pi          | direct implementation         |
| logs   | agy         | log / code investigation      |
| git    | pi          | git operations                |

Any role can run on any harness (codex/opencode/pi/agy/reasonix/grok/kimi) — see below.

## Configuring models & harnesses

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

## Development

arkestra has no build step — it is one bash script. `make` is only for the
checks:

```bash
make ci             # syntax + shellcheck + bats (exactly what CI runs)
make test           # the bats suite
make test-one F=registry   # one filter
make install-hooks  # enable the repo-local git hooks
```

The suite has two halves. `harness.bats`, `registry.bats` and `mux.bats` test
pure functions against stubbed CLIs. `cleanup.bats`, `integration.bats` (tmux) and
`rex.bats` (Rex) drive the real thing — real git repos with worktrees and
branches, and a real tmux or Rex server on a private socket with real panes, so
your own sessions are never touched — because the wiring they cover (a pane id reaching `PANES.md`, a task surviving `shquote` → `send-keys`,
an exit code making it back out, a `--force` delete not eating agent work) is
invisible to a unit test. The agent CLIs are stubbed throughout, so no model is
ever called; Rex, tmux and git are not. The end-to-end files skip themselves when
their multiplexer is not installed. `ARKESTRA_TEST_REX=<path to rex>` runs
`rex.bats` against a particular Rex build.

Everything a harness knows lives in **one registry block** per CLI in
`arkestra.sh` (`harness_spec`): its model list, its configured default, how to
validate a model, the headless command to run one task, and its install hint.
Adding a CLI means adding one block and its id to `ALL_HARNESSES` —
`tests/registry.bats` fails if any facet is missing, and `install.sh` picks the
new CLI up automatically.

The hooks (`make install-hooks`) run shellcheck before a commit and enforce the
commit format: `<type>(<scope>): <description>`, single line, ≤50 chars,
lowercase, types `feat fix docs style ref test chore`.

## Requirements

[Rex](https://www.superlogical.com/rex) (preferred) or `tmux`, one orchestrator CLI (`claude` or `codex`), plus the agent CLIs for the
roles you use (`codex`, `opencode`, `pi`, `agy`, `reasonix`, `grok`, `kimi`), and `gum` for the
nicest UI (falls back to plain prompts without it). Run `arkestra install`
to check.

Written to run on macOS (bash 3.2) and Arch/Linux. See `CONFIG-SNAPSHOT.md` for
how each CLI's active model is detected.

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
