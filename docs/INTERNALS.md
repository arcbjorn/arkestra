# Internals

How arkestra works inside, for people changing it or debugging it. To use it, the
[README](../README.md) is enough.

- [One task, step by step](#one-task-step-by-step)
- [Files in `.agent-out`](#files-in-agent-out)
- [The step view](#the-step-view)
- [Telling a hang from work](#telling-a-hang-from-work)
- [On Rex](#on-rex)
- [On tmux](#on-tmux)
- [The lead](#the-lead)
- [Stopping without losing work](#stopping-without-losing-work)
- [Adding an agent CLI](#adding-an-agent-cli)
- [Tests](#tests)
- [Portability rules](#portability-rules)

Everything is in `arkestra.sh`, except the step view's layout, which is in `render.jq`.
Names in `code font` below are functions.

## One task, step by step

1. The lead runs `arkestra dispatch <role> "<task>"`. `compose_task` adds a request to
   end with a `SUMMARY:` line, and for the git role the commit rule.
2. The role's line in `PANES.md` says which pane, CLI and model to use. The pane ID
   also says which multiplexer the team is in: `block:…` is Rex, `%N` is tmux. That is
   why `dispatch`, `wait` and `model` need no setting to find it.
3. The worker starts in its pane, without supervision. A background process, the
   watchdog, follows it. `dispatch` returns at once.
4. The lead runs `arkestra wait <role>`, one call that blocks until
   `<role>.done` exists. Checking in a loop would cost the lead tokens each time.
5. `.done` is written once, by whoever gets there first: the finished worker or the
   watchdog. `wait` prints the summary and exits with the code.

## Files in `.agent-out`

In the workspace, one folder per team. The contract that both multiplexers share:

| file                                          | contents                                       |
|-----------------------------------------------|------------------------------------------------|
| `PANES.md`                                    | the team: one line per role with pane, CLI, model |
| `ORCHESTRATOR.md` or `ORCHESTRATOR-CODEX.md`  | the lead's instructions, with this team's roster |
| `<role>.done`                                 | the result: exit code, then a one-line summary |
| `<role>.out`                                  | the worker's output as plain text: its steps and answer, or whatever its CLI prints |

Working files, for debugging only:

| file               | multiplexer | contents                                              |
|--------------------|-------------|-------------------------------------------------------|
| `<role>.events.jsonl` | both     | what the CLI reported, with the output of every command (only with the step view) |
| `<role>.err`       | both        | what such a CLI wrote to stderr                       |
| `.view-<role>`     | both        | the CLI whose steps the current run shows; missing if it shows its own output |
| `.sum-<role>`      | both        | the summary that goes into `.done` (only with the step view) |
| `<role>.out.raw`   | both        | the step view or, on tmux, the `script` recording, before escapes are stripped |
| `.current-<role>`  | tmux        | name of the current run; a watchdog whose run is no longer named here stops |
| `REX`              | Rex         | the team's session, server and `rex` binary           |
| `.block-<role>`    | Rex         | the pane of the current run; a watchdog whose pane is no longer named here stops |
| `<role>.blocked`   | Rex         | what the worker is asking, while it is asking         |
| `.sup-<role>`      | Rex         | process ID of the watchdog                            |
| `.run-<role>.sh`   | both        | what the pane runs (on tmux only with the step view)  |
| `.orch.sh`         | Rex         | what the lead's pane runs                             |
| `.banner-<role>`   | both        | the text an idle pane shows                           |

## The step view

CLIs with an `events` facet are run in their JSON mode, by a program that `view_script`
writes and both multiplexers run:

    CLI --json < /dev/null | tee <role>.events.jsonl | jq -f render.jq | tee <role>.out.raw

- **`render.jq` has one translator per CLI**, which turns its events into a few common
  ones (a step starts, a step ends, a message, …). The rest only knows those.
- **It only appends.** No line is ever redrawn, so nothing flickers or jumps.
- **It decides how the run ended.** Exit codes are not enough: a CLI can exit with 0
  after an error, or without having answered. `render result` says `ok` or `fail` and
  gives the summary; if the events hold no reason, the last line of stderr is it.
- **It must not matter.** `has_view` tries it before every task and falls back to the
  CLI's own output, for example without `jq`. If it dies during a run, the worker goes on.
- **There can be no prompts**, since the worker's input is empty.

## Telling a hang from work

`limits` decides how long a run may be silent, `hang_verdict` whether it is over:

| the worker                                        | limit                        |
|---------------------------------------------------|------------------------------|
| is running a command, according to its events     | `ARKESTRA_COMMAND`, 600s     |
| streams its thinking (`thinks` facet: Grok)       | `ARKESTRA_STALL`, 90s        |
| shows nothing while it thinks (all others)        | `ARKESTRA_STALL`, 600s       |

- **Why not 90s for everybody:** a test suite prints nothing for minutes, Codex shows
  nothing while it thinks, and pi, Kimi and agy show nothing until they are done. That
  limit used to end healthy workers.
- **Past the cap** (`ARKESTRA_TIMEOUT`, 300s) half the limit is enough, but only where
  90s applies or `ARKESTRA_STALL` was set. `ARKESTRA_HARD_STRICT=1` makes the cap absolute.

**Progress means that the pane's visible content changed, or that the file behind it
grew.** For a `script` recording the file alone will not do: macOS buffers it, so a
worker printing a line a second can leave it empty for minutes. Events are written at once.

**A frozen pane is not always a hang.** After 90s `prompt_reason` looks at its last
lines for known prompts (trust this folder, y/n, please log in, …). If one matches, the
worker is waiting for a person, and is reported that way. The patterns must match how a
CLI asks, not words that work is full of: `login` alone once took a worker editing
`login.ts` for one that wants a password.

## On Rex

- **The worker is the pane's program**, so its exit code comes from Rex and there is
  nothing to type into a shell. The cost is that every dispatch needs a new pane, which
  takes the old one's place. The finished pane stays until the role's next task.
- **The watchdog** (`rex_supervise`) asks for the current state every 2 seconds instead
  of subscribing to events. A worker can exit before anyone subscribes, and that event
  is not sent again. `rex wait` ends the pause early when the worker exits.
- **Prompts.** CLIs that report their status to Rex are recognized at once, others from
  the screen after 90s. The worker is not ended: `wait` returns 75, no
  limit applies (except a strict cap), and the run goes on once somebody answers.
- **A hung worker's pane is closed** and replaced. Closing it ends the programs in it,
  also those that ignore signals. A process that moved itself into its own session
  (`setsid`) survives.
- **If the watchdog dies** (a reboot, say), `wait` starts a new one.
- **If the server stops answering**, the run is given 90s to recover, then reported as
  `LOST`.
- **A new pane gets a fresh login environment.** `.orch.sh` therefore hands the lead the
  `PATH` that passed pre-flight and arkestra's own settings.
- **Ownership.** Rex sessions carry no mark of ours, so each team has a file in
  `~/.local/state/arkestra/rex/`. `stop` and `sessions` only see sessions listed there.

`rex_detect` decides at launch whether Rex can be used: the server must be running, on
this machine, with API revision 18 or newer.

## On tmux

- **A task is typed into the pane's shell** with `send-keys`, wrapped in `script` so the
  CLI sees a terminal. The wrapper writes `.done`. With the step view, what is typed is
  the name of the program described above, and that writes `.done`.
- **The watchdog** looks every 3 seconds at the pane (`capture-pane`) and at the size of
  the recording or the events. Either one changing counts as progress.
- **A hung worker gets Ctrl-C**, and if the pane is not back at its shell 2 seconds
  later, the pane is restarted. The result is written after that, so the lead cannot
  send the next task into a pane that is still being cleaned up.
- **Pane numbers and file names get used again**, by the role's next task and by the next
  team. So a watchdog checks that its run is still the current one and that the pane is
  still the same process before it reports or touches anything.
- **A pane that is closed** ends the run at once, reported as `CLOSED`.
- **A worker at a prompt is ended too**, since no one could answer it in time. Its
  summary starts with `BLOCKED:`.
- **Settings** reach the lead through the tmux server's environment, which is the one it
  was started with.

## The lead

`ORCHESTRATOR.md` (Claude) and `ORCHESTRATOR-CODEX.md` (Codex) are the instructions.
At launch, `{{INVOKE}}` becomes the command name in use and the roster is appended.

- **Claude** gets them through `--append-system-prompt-file`.
- **Codex** gets them as `developer_instructions`, and runs with
  `-a never -s danger-full-access`: it has to reach the multiplexer's socket to
  dispatch. Codex as a worker stays sandboxed (`-s workspace-write`).

Neither gets a first message, so the pane waits for your goal.

## Stopping without losing work

`stop` removes worktrees with `--force` and branches with `-D`, so it looks first:

1. `cleanup_plan` lists what would go, and marks worktrees with uncommitted files and
   branches with commits that exist nowhere else.
2. `plan_at_risk` decides whether anything is marked. If so, you are asked; without a
   terminal to ask in, it is kept.
3. `cleanup_execute` does what the plan says. It never works out the list again, so
   what you agreed to is exactly what happens.

Only `.worktrees/agents-*` and `agents/*` are ever considered.

## Adding an agent CLI

Add one block to `harness_spec` and the name to `ALL_HARNESSES`:

| facet     | answers                                                     |
|-----------|-------------------------------------------------------------|
| `models`  | which models does it offer, one per line                    |
| `default` | which model is it set to                                    |
| `valid`   | is this model usable (exit code)                            |
| `worker`  | the command that runs one task without asking anything      |
| `install` | where to get it                                             |

Two more are optional, and give the CLI the [step view](#the-step-view):

| facet     | answers                                                     |
|-----------|-------------------------------------------------------------|
| `events`  | the `worker` command, reporting its work as JSON lines      |
| `thinks`  | `aloud`, if those lines also stream the model's thinking    |

They need a function of the CLI's name in `render.jq`. Record a real run first, one with a
slow command, a failing one, an edit and a long answer, and keep it in `tests/fixtures`:
what the CLIs send differs from what they document.

`tests/registry.bats` fails if one is missing. The pickers, pre-flight and `install.sh`
read the registry, so there is nothing else to change except the README's table, and
`tests/project.bats` reminds you of that.

## Tests

| file               | covers                                                             |
|--------------------|--------------------------------------------------------------------|
| `harness.bats`     | how each CLI's models, default and command are worked out          |
| `registry.bats`    | every CLI answers every question arkestra asks                     |
| `render.bats`      | the step view, from recorded runs of real CLIs                     |
| `mux.bats`         | the choice between Rex and tmux                                    |
| `cli.bats`         | arguments, prompts, pre-flight, installing, and what commands say  |
| `cleanup.bats`     | what `stop` deletes and what it keeps, in real git repos            |
| `integration.bats` | whole runs on a real tmux server                                   |
| `rex.bats`         | whole runs on a real Rex server                                    |
| `project.bats`     | portability, docs that match the code, the commit hook             |

Git, tmux and Rex are the real ones, because the mistakes that matter are invisible with
stand-ins: a pane ID that must reach `PANES.md`, quoting on the way into a pane, an exit
code on its way out. The servers are private, on sockets of their own. The agent CLIs
are always stubs.

`tests/run.sh` runs the files in parallel, and splits those that contain
`# shards: N` into N pieces, because the end-to-end tests mostly wait. So:

- **A test must not rely on another one** having run before it.
- **Wait for the thing itself** with `within <seconds> <command>`, not with a fixed
  `sleep`. A sleep is either too short on a busy machine or too long everywhere else.
- **Start arkestra through the file's helper** (`ark_in_repo`, `ark`). `dispatch` leaves
  a watchdog behind, and bats waits for any process that still holds its file handles.

| variable                | effect                                                       |
|-------------------------|--------------------------------------------------------------|
| `JOBS`                  | pieces at a time (default: one per CPU)                       |
| `ARKESTRA_TEST_REX`     | path of the `rex` to test against                            |
| `ARKESTRA_TEST_REQUIRE` | multiplexers whose absence is a failure, not a skip (`"tmux rex"`); CI sets it |

## Portability rules

arkestra runs on the bash 3.2 and BSD tools of macOS and on current Linux.
`tests/project.bats` checks the first three:

- **No `\t`, `\s`, `\w` in grep or sed patterns.** BSD and GNU disagree about them. Use
  `[[:space:]]`, or a real tab from `$(printf '\t')`.
- **No bash 4**: no associative arrays, `mapfile`, `${x,,}`. No `timeout`, `sed -i`,
  `readlink -f`.
- **Braces around a variable before a non-ASCII character**: `"${label}·"`. bash 3.2
  takes part of the character as part of the name.
- **`|| true` after a pipeline that may find nothing**, when its output is assigned.
  `set -e` otherwise ends the script there without a message.
