# Internals

How arkestra works inside, for people who change or debug it. To use arkestra, the
[README](../README.md) and the pages it links to are sufficient.
[CONTRIBUTING.md](../CONTRIBUTING.md) covers the development setup, the tests, and adding an agent
CLI.

**Overview** [Source files](#source-files) · [How a task runs](#how-a-task-runs) ·
[Working files](#working-files)

**Running a task** [The step view](#the-step-view) · [Facts and checks](#facts-and-checks) ·
[Fallbacks](#fallbacks) · [The log](#the-log) · [Detecting hangs](#detecting-hangs) ·
[Ending a run](#ending-a-run) · [Access control](#access-control)

**The team** [The order of panes](#the-order-of-panes) · [Workspaces](#workspaces) ·
[Stopping safely](#stopping-safely) · [Rex](#rex) · [tmux](#tmux)

**The orchestrator** [Instructions and launch](#instructions-and-launch) ·
[Restoring the conversation](#restoring-the-conversation) ·
[Waking the orchestrator](#waking-the-orchestrator)

**Experimental** [The map](#the-map-experimental)

Names in `code font` are functions unless stated otherwise. `grep -n '^name()' arkestra.sh lib/*.sh`
finds them. The code calls the orchestrator the *lead* and an agent CLI a *harness*. Settings and
file names use the short name of a role (`arch`). `role_name` returns the full name for everything
that a person reads, and `role_id` turns either name into the short one.

## Source files

`arkestra.sh` contains the entry point, the help, and the options of a launch. Everything else is in
`lib/`, with one file for each topic:

| File        | Contents                                                                              |
|-------------|---------------------------------------------------------------------------------------|
| `basics`    | Names of roles and CLIs, text helpers, questions to the user                          |
| `settings`  | Who does what: `agents.conf`, `defaults.conf`, `arkestra set`                         |
| `harness`   | Everything that is specific to one agent CLI, and the access control for workers      |
| `team`      | `PANES.md`: who is on the team, and in which pane                                     |
| `preflight` | The availability check, its table, and the confirmation before a launch               |
| `workspace` | The folder and branch that the team works on, and its worktree                        |
| `launch`    | The team's session and its panes                                                      |
| `layout`    | The order of the panes, as pure text processing                                       |
| `lead`      | The orchestrator: its instructions, its program, and its conversation                 |
| `mux`       | The choice between Rex and tmux, and what both have in common                         |
| `rex`       | The implementation for Rex                                                            |
| `tmux`      | The implementation for tmux                                                           |
| `dispatch`  | `arkestra dispatch`: whether a task may start, and what the worker is told            |
| `view`      | The step view, and handing a task to a fallback                                       |
| `facts`     | What a run changed, the check, and writing the result                                 |
| `watch`     | Detecting hangs, and ending a run completely                                          |
| `wait`      | `arkestra wait`, and waking the orchestrator                                          |
| `status`    | `arkestra status` and `arkestra log`                                                  |
| `ping`      | `arkestra ping`                                                                       |
| `map`       | The experimental `arkestra map`                                                       |
| `change`    | `arkestra add`, `remove`, `restore`, and `model`                                      |
| `sessions`  | Which teams exist, and `arkestra sessions`                                            |
| `stop`      | `arkestra stop`                                                                       |
| `finish`    | `arkestra merge`, and what `stop` may delete                                          |

The files in `lib/` contain only functions and settings, and loading them runs nothing. Their order
therefore does not matter, a test can load all of them and call one function, and the program in a
pane can receive copies of the functions that it needs (`run_tools`).

Outside `lib/`:

| File            | Contents                                                                          |
|-----------------|-----------------------------------------------------------------------------------|
| `render.jq`     | Draws the step view                                                               |
| `map.jq`        | Draws the map                                                                     |
| `defaults.conf` | The default CLI, model, effort, and fallbacks of each role                        |
| `dsh.yml`       | Passes the model and effort to `dsh`, which has no options for them, and adds OpenCode Go |
| `omp.yml`       | Stops `omp` from retrying for minutes and from moving long commands to the background |

## How a task runs

1. The orchestrator runs `arkestra dispatch <role> "<task>"`. `compose_task` adds a request for a
   final `SUMMARY:` line, the command that will check the work, the commit rule for the Git
   Operator, and, for readers, a note that their last message is passed on in full.
2. The role's line in `PANES.md` states the pane, CLI, and model. The form of the pane ID identifies
   the multiplexer: `block:…` is Rex, and `%N` is tmux. `dispatch`, `wait`, and `model` therefore
   need no setting to find the team.
3. The worker starts in its pane without supervision. A background process, the watchdog, follows
   it. `dispatch` returns at once.
4. A Claude orchestrator ends its turn, and a hook [wakes it](#waking-the-orchestrator) with the
   result. A Codex orchestrator uses `dispatch --wait` or `wait`, a single call that blocks until
   `<role>.done` exists. Polling would cost tokens each time.
5. When the worker ends, the program in its pane evaluates the run and executes the check
   (`wrap_up`).
6. Either the finished run or the watchdog writes `.done`, whichever comes first, and only once.
   `show_result` turns it into the lines that the orchestrator receives. `reported` records that it
   has them, so that `wait` without a role returns only results that are still due.

**Dispatches are serialized.** A dispatch checks whether the pane and the files are free, and marks
them as taken up to a second later. Two concurrent dispatches could both find them free: the second
would then delete the files of the first, or two writers would work at the same time. `one_dispatch`
therefore takes a lock, a link that names the process holding it. If that process no longer exists,
the next one takes over the lock. `add`, `remove`, and `restore` use the same lock, because they
change `PANES.md`.

## Working files

Each team has one folder, `.agent-out`, in its workspace. Both multiplexers use the same files.

**The interface** consists of the files that the orchestrator and the user may read:

| File                                         | Contents                                                  |
|----------------------------------------------|-----------------------------------------------------------|
| `PANES.md`                                   | The team: one line per role with its pane, CLI, and model |
| `ORCHESTRATOR.md` or `ORCHESTRATOR-CODEX.md` | The orchestrator's instructions, with the roster of this team |
| `<role>.done`                                | The result: exit code, summary, and facts                 |
| `<role>.answer.md`                           | The worker's last message. For a CLI without events, a copy of `.out`, made on request |
| `<role>.check`                               | The output of the check                                   |
| `<role>.out`                                 | The worker's output as plain text                         |
| `log/<number>/`                              | One run: `task`, `who`, and copies of the files above     |
| `PLAN`                                       | The parts of the goal, if there is a [map](#the-map-experimental) |

All other files are internal. They are useful only for debugging.

**The current run of a role**

| File                    | Contents                                                                       |
|-------------------------|--------------------------------------------------------------------------------|
| `.run-<role>.sh`        | The program that the pane runs                                                 |
| `.runhdr-<role>`        | The header above the steps: role, CLI, model, and task                         |
| `.since-<role>`         | When the run began                                                             |
| `.view-<role>`          | The CLI whose steps are shown. Missing if the CLI shows its own output         |
| `<role>.events.jsonl`   | The events that the CLI reported (step view only)                              |
| `<role>.err`            | What the CLI wrote to stderr (step view only)                                  |
| `<role>.out.raw`        | The step view or, on tmux, the recording by `script`, with control characters  |
| `.tree-<role>/`         | The state of the files before the run. Deleted when there is a result          |
| `.checking-<role>`      | The check, while it runs                                                       |
| `.procs-<role>`         | The processes of the run, each with its start time                             |
| `.sup-<role>`           | The process ID of the watchdog                                                 |
| `.block-<role>`         | Rex only: the pane of the run. A watchdog whose pane is not named here stops   |
| `<role>.blocked`        | Rex only: the question of the worker, while it is waiting for an answer        |
| `.current-<role>`       | tmux only: the name of the run. A watchdog whose run is not named here stops   |
| `.pid-<role>`           | tmux only: the process ID of the shell in the pane, to recognize a later pane with the same number |

**The result of a role**

| File                    | Contents                                                                       |
|-------------------------|--------------------------------------------------------------------------------|
| `.sum-<role>`           | The summary for `.done` (step view only)                                       |
| `.facts-<role>`         | The facts for `.done`                                                          |
| `.changed-<role>`       | All changed files with their line counts, up to 2,000, for the map             |
| `.ended-<role>`         | When the last run ended                                                        |
| `.tokens-<role>`        | The number of tokens, if the CLI reports it                                    |
| `.open-<role>`          | Exists until the orchestrator has received the result                          |
| `.log-<role>`           | The number of the last run in `log/`                                           |

**Fallbacks**

| File                    | Contents                                                                       |
|-------------------------|--------------------------------------------------------------------------------|
| `.down`                 | Which services failed, when, and why                                           |
| `.who-<role>`           | The CLI, model, and effort of the fallback. Missing if there was none          |
| `.switched-<role>`      | The `switched` line of the result                                              |

**The team**

| File                    | Contents                                                                       |
|-------------------------|--------------------------------------------------------------------------------|
| `REX`                   | Rex only: the session, the server, and the `rex` binary                        |
| `.layout`               | Which panes share a tab, with one line per tab                                 |
| `.banner-<role>`        | The text in an idle pane                                                       |
| `.dispatching`          | The lock for dispatches and changes to the team                                |
| `.log-before`           | The number of the last run before this team                                    |
| `.log-plan`             | The number of the last run before the goal in `PLAN`                           |

**The orchestrator**

| File                    | Contents                                                                       |
|-------------------------|--------------------------------------------------------------------------------|
| `.orch.sh`              | The program that its pane runs                                                 |
| `.lead`                 | Its CLI and pane, the name and repository of the team, and the mark in its instructions |
| `.lead-up`              | The process ID of `.orch.sh`. Exists only while the orchestrator runs          |
| `.lead-session`         | The ID of the conversation, as reported by Claude Code                         |
| `.news`                 | Changes to the team that the orchestrator has not been told about              |
| `lead.json`             | The settings for Claude Code                                                   |
| `.wake.sh`              | The program that its hooks run                                                 |
| `.wakes`                | Exists if the hooks run                                                        |
| `.wake-<role>`          | A result is due, and no hook waits for it yet                                  |
| `.waker-<role>`         | The process ID of the hook that waits                                          |
| `.waiter-<role>`        | The process ID of a `wait` that the orchestrator runs itself                   |

## The step view

*Source: `lib/view.sh`, `render.jq`*

A CLI with an `events` facet runs in its JSON mode. `view_script` writes the program, which both
multiplexers run:

    CLI --json < /dev/null | tee <role>.events.jsonl | jq -f render.jq | tee <role>.out.raw

- **One translator per CLI.** Each translator in `render.jq` turns the events of a CLI into a few
  common ones, such as the start of a step, its end, or a message. The rest of the view knows only
  these.
- **The view only appends.** No line is redrawn, so nothing flickers. The clock is the only
  exception (`beside`): when nothing has been printed for ten seconds, a second process draws it at
  the empty end of the line, where the result will appear. The view clears that part before it
  continues.
- **The view decides how the run ended.** Exit codes are not reliable, because a CLI can exit with 0
  after an error or without an answer. `render result` prints `ok` or `fail`, the summary, the
  checks that it recognized, and the answer. If the events contain no reason for a failure, `reason`
  takes it from stderr: the last line that begins with `error:`, or else the last line.
- **An announcement is not an answer.** If a worker announces a step, performs it, and ends, the run
  is reported as `UNFINISHED`, unless there was a `SUMMARY:` line.
- **Recognized checks are an estimate** based on the command (`check`): `npm test` is a check, and
  `rg "npm test"` is not. They are only informative. "Result not known" means that the exit code
  does not belong to the check, as in `npm test | tail`.
- **Later edits make a check outdated**, except failed edits and edits of `.md`, `.txt`, and `.rst`
  files.
- **The view is optional.** `has_view` tests it before every task and falls back to the CLI's own
  output, for example without `jq`. If the view fails during a run, the worker continues.
- **There are no prompts**, because the worker's input is empty.
- **In Rex**, `tell` puts the current step on the tab, as the message of the pane's status.

Peculiarities of the CLIs:

| CLI      | Peculiarity                                                                                     |
|----------|-------------------------------------------------------------------------------------------------|
| opencode | Reports a tool only when it has finished. Until then, only an open step is known (`busy`, `idle` in `render.jq`), which counts as a running command |
| pi       | Exits with 0 after an error. Repeats the whole message for every word; these lines are filtered out before they are saved |
| omp      | Like pi, with other tools. An `agent_end` that is not `isTerminal` ends an attempt, not the run  |
| kimi     | Reports errors only on stderr, and a failed command only in the output of that command          |
| dsh      | Reports messages and thoughts only when they are complete, but tools when they start. Reports no cost |
| claude   | Also reports the steps of its sub-agents (`parent_tool_use_id`). They are shown, but their messages are not the answer. The price is omitted, because most users have a plan |
| grok     | Ends a run as `cancelled` if it wanted to ask about a command. Only stderr names the command, so that line becomes the reason |

## Facts and checks

*Source: `lib/facts.sh`*

The summary is the worker's own statement. The program in the pane adds what can be verified. If a
run is cut off, the watchdog does this (`facts`, `put_result`).

- **`changed`** compares two snapshots of the working tree (`tree_before`, `tree_changes`). It
  exists only for writers. A snapshot is a `git add -A` into an index and an object folder that
  belong to arkestra, so the repository, its index, and its hooks are not touched. This covers edits
  through the shell, new files, and binary files, but not ignored files. It usually takes a few
  hundredths of a second. If the first snapshot takes more than five seconds, for example because of
  gigabytes of new files, the line is omitted.
- **`check`** runs in the pane, and only if the worker succeeded. `in_flight` reports it, so the
  watchdog treats it like a command of the worker. A failed check sets the exit code to 1. The
  reason is the first line of its output that looks like one, without the code and stack traces that
  some tools print around it.
- **`NOT DONE`** in a summary makes the run a failure, whatever its exit code (`read_result`).
- **Answers of readers** are part of the result if they have at most 6,000 characters, because
  opening a file would cost the orchestrator another request. Longer answers stay in their file.

`run_tools` copies these functions into the program of the pane. They can use only each other and
the variables that the program sets.

## Fallbacks

*Source: `lib/settings.sh`, `lib/view.sh`*

`fallbacks_for` reads the fallbacks of a role. `chain_for` puts them after the role's own CLI, and
moves every service that failed in the last 15 minutes (`.down`) to the end. The program in the pane
contains one function for each entry, `worker_1`, `worker_2`, and so on. It runs them in turn until
one ends for a reason other than a failing service (`out_of_service`).

- **Everything happens in the pane**, so it works the same way on both multiplexers. For all other
  parts of arkestra it is a single run with one snapshot, one check, and one result.
- **The reason must come from the CLI**: an error event, or the last line of stderr if there was no
  event. What the agent says never counts. Otherwise a worker that writes "the API key is missing"
  about the project would lose its task. `tests/harness.bats` contains real messages, and messages
  that must not count.
- **A refused command is not a failing service.** Grok names the command that it did not run, and
  that can contain words such as "login" or "billing".
- **A missing CLI is skipped.** The program looks for the CLI itself, because the sandbox or pipe
  that starts it has exit codes of its own.
- **Processes of the first CLI are ended** before the next one starts. Otherwise both could edit
  files.
- **The watchdog notices the change** through `.who-<role>` and `.view-<role>`. It restarts its
  measurement with the limits of the new CLI and corrects the title of the pane. `status` and `log`
  read `.who-<role>` as well. `PANES.md` does not change, because the role keeps its own CLI.
- **Every fallback costs time before a task**, because its CLI is asked for its options: up to a few
  tenths of a second.

## The log

*Source: `lib/status.sh`*

The next task of a role overwrites its files. `new_run` therefore creates a folder for each run,
`log/<number>/`, and `keep_run` copies the result there before the next dispatch or when the list is
requested. The originals stay in place, because they are the interface to the orchestrator. `mkdir`
assigns the numbers, so two concurrent dispatches cannot get the same one.

`runs` creates the list with a single `awk` over all folders. The number of tokens comes from the
last line of the step view, so it is unknown for a CLI that shows its own output.

## Detecting hangs

*Source: `lib/watch.sh`*

Each multiplexer has a watchdog (`rex_supervise`, `tmux_supervise`) that looks at the pane every few
seconds and describes what it sees. `watch_judge` decides what follows: continue, end the run, or
report that the worker waits at a prompt. This decision is the same for both multiplexers and needs
no pane, so `watch.bats` tests it with a simulated clock.

`limits` determines how long a run may be silent, and `hang_verdict` whether the limit is exceeded.
The [reference](REFERENCE.md#time-limits) lists the limits.

- **Why the limits differ.** A test suite prints nothing for minutes, Codex shows nothing while it
  thinks, and pi, Kimi, and agy show nothing until they are done. A limit of 90 seconds for all CLIs
  ended healthy workers. Grok streams its thinking (`thinks` facet), so a short limit is safe there.
- **What counts as progress.** With events, only their growth counts, because the clock changes the
  pane by itself. Without events, a change of the visible content or of the recording counts. The
  recording alone is not sufficient: macOS buffers it, so it can stay empty for minutes while the
  worker prints.
- **The verdict is checked twice.** A long command can end right after its silence was measured.
  Nothing is running at that moment, so the shorter limit would apply to a healthy worker. The
  verdict counts only if the events have not grown since the measurement.
- **A silent pane can be a prompt.** After 90 seconds, `prompt_reason` compares its last lines with
  known prompts, such as trusting a folder, y/n, or a login. The patterns must match the way a CLI
  asks, not words that occur in normal work: the word `login` alone once matched a worker that was
  editing `login.ts`.

## Ending a run

*Source: `lib/watch.sh`*

Most CLIs start commands in a process group or session of their own, which neither Ctrl-C nor a
closed pane reaches. Without further measures, a worker that was reported as hung could continue to
edit files.

- **All processes are recorded.** The program in the pane writes itself to `.procs-<role>` before it
  starts the worker. Every time the watchdog looks, it adds all processes below it (`note_procs`),
  so a process stays on the list even after its parent has ended. A process that starts and loses
  its parent between two looks can be missed.
- **`end_procs` ends them** and everything that they have started since, with TERM first and KILL
  after two seconds. It runs at every limit, after Ctrl-C, when a pane is closed, on `stop`, and
  before a blocked worker is replaced.
- **Process IDs are reused**, so each entry has a start time. A process whose start time differs is
  left alone.
- **After a normal end, nothing is ended.** A server that a worker started on purpose keeps running.
- **opencode 2** works in a background service that all its runs share, and that survives
  `opencode run`. The option `--standalone` gives each worker a server of its own
  (`opencode_flags`).

## Access control

*Source: `lib/harness.sh`*

[Permissions and privacy](PRIVACY.md) describes the rules for users. The variable `PRIVATE` lists
the closed paths. The sandbox that enforces them depends on the CLI:

- **Codex** receives a permission profile on its command line: `:workspace` plus the closed paths.
  `codex_access` first tests it by running `codex sandbox` with a file that has to stay hidden. If
  the test fails, or if the user's `config.toml` has rules of its own, Codex runs with
  `-s workspace-write`.
- **Grok** accepts profiles only from its settings folder, so `grok_access` maintains a marked block
  in `~/.grok/sandbox.toml`, which `uninstall` removes. The profile extends `devbox`, which adds no
  other limits; with `workspace`, npm and Go could not write their caches. On Linux this would need
  bubblewrap and is untested, so it is limited to macOS.
- **All other CLIs** have no suitable mechanism. `fence` starts them through `sandbox-exec` with a
  profile that allows everything except opening the closed paths. It applies to all processes that
  they start. Each CLI keeps access to its own folder, and a Bedrock or Vertex model to the login
  that it uses.

Details of `fence`:

- The system knows only real paths and ignores rules about links, so `real_path` resolves them.
- `ps` has special rights that a sandbox refuses, so it runs outside.
- A sandbox does not start inside another one. In a Swift or Xcode project, or if the task mentions
  one, `sandbox-exec` itself may run outside, because nothing could be built otherwise. A worker
  could use this to avoid the protection on purpose, but not by accident.
- `dsh` has a sandbox, but it closes everything outside the workspace to writing, including the
  caches of npm and Go. It runs with `danger-full-access`, so that only arkestra's sandbox applies.
- Claude saves no session (`--no-session-persistence`), so even its own old conversations can stay
  closed to it. Its own sandbox is off by default. If it is on, arkestra does not add another one,
  because Claude would then refuse to run any command.

**The Git Operator is exempt**, because it needs the keys to push. On Codex it also receives write
access to `.git` and to the network (`codex_commits`). Codex closes both by default, so it could not
commit otherwise.

## The order of panes

*Source: `lib/layout.sh`, `lib/mux.sh`*

The order is fixed: the orchestrator, followed by the roles as listed in the variable `PRIORITY`.
`.layout` has one line for each tab, such as `coding impl`. The first pane of a line takes the left
half of the tab. All others are stacked in the right half.

- **A new role** (`layout_add`) joins its neighbor if that neighbor's tab has only one pane.
  Otherwise it gets a tab of its own between its neighbors. If both neighbors share a tab, it goes
  between them, as this is the only way to keep the order. No other pane ever changes its tab.
- **A closed pane** keeps its place in `.layout`. `place_for` finds the open pane or tab next to
  that place, and `open_pane` creates the pane there. The role's next dispatch does this, and
  `restore` does it for all roles.
- **Which panes are open** is asked each time, in a single call (`team_load`). `PANES.md` records
  only the last pane of a role.
- **Rex can split a pane, but not a whole tab.** If the orchestrator returns to a tab with two
  stacked workers, it receives half of the upper pane, and the lower pane is then moved below that
  one again.

## Workspaces

*Source: `lib/workspace.sh`, `lib/finish.sh`*

`pick_workspace` only asks, and returns the choice: `here`, `new`, `branch <name>`, or a folder.
`make_workspace` carries it out after the pre-flight check and the confirmation, so a cancelled
launch changes nothing. If the launch fails later, `drop_fresh` removes the new worktree.

- **Worktrees are always created in the main checkout** (`main_checkout`), even if the launch was in
  another worktree. Git deletes a worktree with everything in it, which would include a nested one.
- **The metadata of a worktree** is in a file named `arkestra`, next to git's own data
  (`.git/worktrees/<name>/`). It records the branch, and the branch and commit that it was created
  from. It marks the worktree as arkestra's (`own_tree`) and disappears together with it. A user's
  worktree in the same folder is never touched.
- **`.worktreeinclude`** (`bring_along`): a file is copied if the list names it and git ignores it.
  Git evaluates both conditions (`ls-files`, `check-ignore`), so the patterns have their usual
  meaning.
- **`go_to_team`** runs before every command that concerns one team. If the folder has no team, it
  changes to the worktree of the team that has one. This does not apply to an orchestrator, which
  would otherwise give its tasks to another team.
- **`merge_tree`** merges in the checkout where the target branch is open, because git cannot open a
  branch twice, or in a temporary worktree. A merge with conflicts is undone. If a team is at work
  in that checkout, nothing is merged.

## Stopping safely

*Source: `lib/stop.sh`, `lib/finish.sh`*

`stop` removes worktrees with `--force` and branches with `-D`, so it has to check for unsaved work
itself:

1. `cleanup_plan` lists what would be deleted, and marks what is saved nowhere else
   (`plan_at_risk`).
2. `finish_ask` shows the marked items and asks what to do. This happens before the team ends, so
   the user can still cancel. Without a terminal, everything is kept.
3. The team ends.
4. `finish_do` checks again. If a worker has written something in the meantime, nothing is deleted.
5. `cleanup_execute` deletes exactly what the plan lists.

The following counts as saved nowhere else:

- **Files that are not committed**, including new ones. They are requested explicitly, because git
  would report a worktree full of new files as clean with `status.showUntrackedFiles=no`. If git
  cannot answer, this counts as unsaved work.
- **Commits** that no other branch, remote, or tag contains. After "squash and merge" or "rebase and
  merge", the target branch has different commits, so the changes are compared (`same_changes`).
- **Commits on no branch**, from work on a detached HEAD.
- **Ignored files** (`ignored_in`), except those that an install or a build creates again, and those
  that are identical in the main checkout.
- **A foreign worktree inside this one.** It is kept even with `--yes`.

Only the worktree of the stopped team is considered, and only if arkestra created it. Worktrees of
teams that no longer run (`left_trees`) are offered only in a terminal; `stop --current` inside such
a worktree finds it as well. A team that is stopped from one of its own panes loses its other panes
first and its session last. Otherwise the cleanup would end with it.

## Rex

*Source: `lib/rex.sh`*

`rex_detect` decides at launch whether Rex is usable: its server must run on this machine with API
revision 18 or newer.

- **The worker is the program of the pane.** Its exit code comes from Rex, and nothing has to be
  typed into a shell. In return, every dispatch needs a new pane, which takes the place of the old
  one. A finished pane stays until the next task of its role.
- **The watchdog polls** the state every two seconds instead of subscribing to events. A worker can
  exit before anyone subscribes, and Rex does not repeat that event. `rex wait` ends the pause early
  when the worker exits.
- **Prompts** can appear only without the step view. If the CLI reports its status to Rex, the
  prompt is recognized at once, and otherwise after 90 seconds from the screen. The worker is not
  ended: `wait` returns 75, no limit applies except a strict cap, and the run continues when
  somebody answers.
- **The pane of a hung worker is closed** and replaced, and its processes are
  [ended](#ending-a-run).
- **If the watchdog dies**, for example after a reboot, `wait` starts a new one.
- **If the server stops responding**, the run has 90 seconds to recover and is then reported as
  `LOST`.
- **The title of a pane is its label** (`rex_title`), which takes precedence over the title that the
  program sets. Rex has no second or right-aligned text there, so the folder follows the name.
- **A new pane starts with a fresh login environment.** This is one reason for `.orch.sh`.
- **Rex sessions carry no mark of their owner**, so each team has a file in
  `~/.local/state/arkestra/rex/`. `stop` and `sessions` see only the sessions listed there.

## tmux

*Source: `lib/tmux.sh`*

- **The pane receives only the name of a program**, `.run-<role>.sh`, through `send-keys`. The
  program runs the worker, either with the step view or inside `script`, so that the CLI sees a
  terminal, and writes `.done`. The task itself is never typed, because a terminal accepts only 1 KB
  while the shell is busy and discards the rest.
- **Nothing is typed into a pane that is not at its shell** (`tmux_ready`). A worker or an editor in
  the pane would take the text as input. `tmux_type` first leaves the scroll mode, which would
  otherwise take the keys.
- **The appearance is set for each window** (`style_windows`), not globally, because the same server
  runs the user's other sessions.
- **The watchdog** looks every three seconds at the size of the events, or else at the pane
  (`capture-pane`) and the size of the recording. If it dies, `wait` starts a new one.
- **A hung worker receives Ctrl-C.** After two seconds, its remaining processes are
  [ended](#ending-a-run). If the pane is still not at its shell, it is restarted. The result is
  written last, so that the next task cannot reach a pane that is still being cleaned up.
- **A worker at a prompt is ended as well**, because nobody could answer it in time. Its summary
  begins with `BLOCKED:`. This happens only without the step view.
- **Pane numbers and file names are reused** by the role's next task and by the next team. A
  watchdog therefore verifies that its run is still the current one, and that the pane is still the
  same process, before it reports or touches anything.
- **A closed pane** ends the run at once, reported as `CLOSED`.
- **Sessions are marked** with `@arkestra_root` and `@arkestra_workspace` at launch. `stop` sees
  only sessions with this mark.
- **A new pane has the environment of the tmux server**, which dates from the start of the server.
  `.orch.sh` therefore exports arkestra's settings itself.

## Instructions and launch

*Source: `lib/lead.sh`, `lib/preflight.sh`, `lib/ping.sh`*

`ORCHESTRATOR.md` (Claude Code) and `ORCHESTRATOR-CODEX.md` (Codex) contain the instructions. At
launch, `write_brief` replaces `{{INVOKE}}` with the command name in use and appends the roster.

- **Claude Code** receives the instructions through `--append-system-prompt-file`.
- **Codex** receives them as `developer_instructions`, and runs with
  `-a never -s danger-full-access`, because it has to reach the socket of the multiplexer. Codex as
  a worker stays in its sandbox.

Neither receives a first message, so the pane waits for the user's goal.

**The pane runs `.orch.sh`** (`lead_script`) on both multiplexers. It passes on the `PATH` that the
pre-flight check used and arkestra's own settings, records its process ID in `.lead-up` while the
orchestrator runs, and ends as a shell. This is how `lead_state` distinguishes an orchestrator that
has quit from a pane that was closed.

**The variable `ARKESTRA_ORCH` marks everything that the orchestrator runs** (`in_lead`). It is not
set in the shell that remains after the orchestrator quits. Some actions are refused when it is set,
because orchestrators have attempted them after an error: starting a team, stopping one other than
with `stop --current`, and starting a second writer.

**Models are requested ahead of time.** Each CLI takes one or two seconds to list its models.
`ask_ahead` asks all of them at once while the user answers the other questions, and `ask_cli` keeps
the answers until the pre-flight table is complete.

**A listed model does not prove a working login.** `arkestra ping` (`cmd_ping`) therefore runs a
real one-word task for each combination of CLI, model, and effort, in an empty folder. The launch
does not do this by itself, because it costs time and tokens.

## Restoring the conversation

*Source: `lib/lead.sh`, `lib/change.sh`*

`restore` continues the conversation of the orchestrator (`lead_conversation`):

- **Claude Code** reports the ID of the conversation to its hooks. The `SessionStart` hook records
  it, also after `/clear`.
- **Codex** does not report it, but stores the instructions with each conversation. The instructions
  of every team contain a unique mark (`THIS TEAM (…)`), so the newest file with that mark is the
  right one.
- **If the CLI does not find the conversation**, it ends at once, and `.orch.sh` starts it with a
  new one.
- **A restored orchestrator keeps its old instructions**, including the roster, in both CLIs.
  Changes to the team are therefore announced (`tell_lead`): a `UserPromptSubmit` hook prints
  `.news`, or the next `dispatch`, `wait`, `status`, or `log` of the orchestrator prints it before
  its own output.
- **Results that it never received** are named in a first message, the only case in which it gets
  one. A Claude orchestrator then ends that turn, which starts the hooks that deliver the results.
- **A hook that outlives its orchestrator stays silent** (`lead_runs`). Otherwise the result would
  count as delivered.

## Waking the orchestrator

*Source: `lib/lead.sh`, `lib/wait.sh`*

`lead_settings` writes `lead.json`, which Claude Code receives through `--settings`, in addition to
the user's own settings and hooks:

1. `dispatch` creates `.wake-<role>` and tells the orchestrator to end its turn.
2. After each command and at the end of each turn, Claude Code runs one hook per role. This includes
   roles that are not on the team, because Claude Code reads its settings only once and a role can
   join later. Without a `.wake-<role>`, the hook ends at once. Otherwise it takes the file away and
   waits for the result in the background (`cmd_wake`).
3. The hook prints the result to stderr and exits with 2. As an `asyncRewake` hook, it passes this
   text to the orchestrator and wakes it if it is idle.

- **Both events are necessary.** The hook after a command covers a turn that the user interrupts,
  for which Claude Code reports no `Stop`. The hook at the end of a turn covers a `dispatch` that
  ran in the background.
- **A result is delivered only once.** Renaming the file decides which hook waits. If the
  orchestrator calls `wait` itself, the hook stays silent.
- **On Rex, a question also wakes the orchestrator.** The hook stores the question in
  `.wake-<role>`, so that the next hook knows what was already reported, and continues to wait.
- **Hooks can be disabled.** The `SessionStart` hook creates `.wakes`. If the file is missing,
  `dispatch` tells the orchestrator to call `wait`. `lead.json` raises Claude Code's time limit for
  commands from two minutes to one hour for this case.
- **When the orchestrator quits**, Claude Code ends its hooks.

`lead.json` has two more purposes:

- **The status line.** `statusLine` runs `arkestra line` every five seconds. It reads only the last
  64 KB of a worker's events, because `jq` would need too long for a whole run. The setting is
  omitted if the user or the project has a status line.
- **The log after a compaction.** A `SessionStart` hook prints `arkestra log`, and Claude Code adds
  it to the new conversation.

This was tested with Claude Code 2.1.357. Its documentation describes `asyncRewake`, but not for
`Stop`.

## The map (experimental)

*Source: `lib/map.sh`, `map.jq`*

`arkestra map` shows the parts of a goal and their state. It is an experiment and therefore
isolated: the help and the orchestrator's instructions do not mention it, which `project.bats`
checks, and it reads only what the runs leave anyway. To remove it, delete `map.jq`, `map.bats`,
`lib/map.sh`, and the few lines that call it in `main`, `cmd_dispatch`, and `launch`.

- **The orchestrator adds two things**: the file `PLAN`, which `map_plan` checks and saves, and a
  line `PART <id>` in each task, which `new_run` keeps with the task. If a task has no such line,
  `map_hint` points this out, but the task is dispatched anyway.
- **A plan records where it begins** (`.log-plan`), so that a part does not inherit results of an
  earlier goal with the same ID. The same goal line updates the plan, and another one replaces it.
  `launch` removes both files.
- **`map_facts` collects, and `map.jq` evaluates and draws.** Every relevant line goes in as
  `<file> <line number> <text>`, and the whole picture comes out. Nothing is stored in between.
- **States are measured** (`judge` in `map.jq`). A part is done if its check has passed in the last
  run that changed one of its files, or in a later one, no matter whose task that was. Without a
  check, it is done only if its tasks changed nothing. The result names at most eight files, so the
  map uses the complete list in `.changed-<role>`.
- **The position of a box depends only on the plan and the pane**, never on progress, so boxes do
  not move while somebody watches.
- **A misleading arrow is worse than none.** `tracks` in `map.jq` measures how hard the arrows
  between two layers are to read. From 50 on, that drawing is not used. If neither direction works,
  the parts are shown as a list.
- **The live view** (`map_live`) checks once a second and draws only if something has changed. Each
  picture replaces the previous one in a single write, so nothing flickers.
