# Internals

How arkestra works inside, for people changing it or debugging it. To use it, the
[README](../README.md) is enough.

- [Where things are](#where-things-are)
- [One task, step by step](#one-task-step-by-step)
- [Files in `.agent-out`](#files-in-agent-out)
- [The step view](#the-step-view)
- [What a result holds](#what-a-result-holds)
- [Handing a task on](#handing-a-task-on)
- [The log of all runs](#the-log-of-all-runs)
- [The map (experimental)](#the-map-experimental)
- [Telling a hang from work](#telling-a-hang-from-work)
- [Ending a run](#ending-a-run)
- [Where a pane belongs](#where-a-pane-belongs)
- [Where a team works](#where-a-team-works)
- [On Rex](#on-rex)
- [On tmux](#on-tmux)
- [The lead](#the-lead)
- [Waking the lead](#waking-the-lead)
- [What a worker may read](#what-a-worker-may-read)
- [Stopping without losing work](#stopping-without-losing-work)
- [Adding an agent CLI](#adding-an-agent-cli)
- [Tests](#tests)
- [Portability rules](#portability-rules)

Names in `code font` below are functions, and `grep -n '^name()' arkestra.sh lib/*.sh` finds them.

## Where things are

`arkestra.sh` has the start, the help and the options of a launch. All else is in `lib/`, a file for
each topic:

| part        | what is in it                                                                    |
|-------------|----------------------------------------------------------------------------------|
| `basics`    | names of roles and CLIs, texts, questions to the user                            |
| `settings`  | who does what: `agents.conf`, `defaults.conf`, `arkestra set`                    |
| `harness`   | all that is known about each agent CLI, and what a worker may not read           |
| `team`      | `PANES.md`: who is on the team, in which pane                                    |
| `preflight` | is every role available? The table, and the question before a launch              |
| `workspace` | the folder and branch the team works on, and its worktree                        |
| `launch`    | the team's session and its panes                                                 |
| `layout`    | the order of the panes; only text in, text out                                   |
| `lead`      | the orchestrator: its instructions, its program, its conversation                |
| `mux`       | the choice of Rex or tmux, and what is done in both                              |
| `rex`       | the half for Rex                                                                 |
| `tmux`      | the half for tmux                                                                |
| `dispatch`  | `arkestra dispatch`: may it start, and what the worker is told                   |
| `view`      | the steps that a pane shows, and handing a task on                               |
| `facts`     | what a run really did, the check, and writing its result                         |
| `watch`     | is it still at work? And ending a run for good                                   |
| `wait`      | `arkestra wait`, and waking the lead                                             |
| `status`    | `arkestra status` and `log`                                                      |
| `ping`      | `arkestra ping`                                                                  |
| `map`       | the experimental `arkestra map`                                                  |
| `change`    | `arkestra add`, `remove`, `restore` and `model`                                  |
| `sessions`  | which teams there are, and `arkestra sessions`                                   |
| `stop`      | `arkestra stop`                                                                  |
| `finish`    | `arkestra merge`, and what `stop` may delete                                     |

The parts hold functions and settings, and nothing in them runs by itself. So their order does not
matter, a test can load them all and call one function, and a pane's program can get copies of
some (`run_tools`). `arkestra.sh` names each part, for whoever reads it and for the linter.

Beside them: `render.jq` draws the step view, `map.jq` the map, [`defaults.conf`](#adding-an-agent-cli)
has the defaults. `dsh.yml` passes the model and the effort on to `dsh`, which has no options for
them, and adds OpenCode Go; `omp.yml` keeps oh my pi from trying for minutes and from moving long
commands to the background.

## One task, step by step

1. The lead runs `arkestra dispatch <role> "<task>"`. `compose_task` adds a request to
   end with a `SUMMARY:` line, for the git role the commit rule, for readers that their
   last message is handed on in full, and the command that will check the work.
2. The role's line in `PANES.md` says which pane, CLI and model to use. The pane ID
   also says which multiplexer the team is in: `block:…` is Rex, `%N` is tmux. That is
   why `dispatch`, `wait` and `model` need no setting to find it.
3. The worker starts in its pane, without supervision. A background process, the
   watchdog, follows it. `dispatch` returns at once.
4. A Claude lead ends its turn, and a hook [wakes it](#waking-the-lead) with the result. A
   Codex lead uses `dispatch --wait` or `wait`, one call that blocks until `<role>.done`
   exists. Checking in a loop would cost the lead tokens each time.
5. When the worker has ended, its pane's program looks at what came of it and runs the check
   (`wrap_up`, see [below](#what-a-result-holds)).
6. `.done` is written once, by whoever gets there first: the finished run or the watchdog.
   `show_result` turns it into the lines that the lead gets, and `reported` notes that it
   knows, so that `wait` without a role takes only results that are still due.

**One dispatch at a time.** A dispatch looks whether the pane and the files are free, and marks
them as taken up to a second later. Two at once would both find them free: the second one then
cleared away the files of the first, or two writers were at work together. So `one_dispatch` waits
for its turn, with a link that names the process which has it. `add`, `remove` and `restore` take the
same turns, as they change `PANES.md`. If that one is gone, the next goes on.

## Files in `.agent-out`

In the workspace, one folder per team. The contract that both multiplexers share:

| file                                          | contents                                       |
|-----------------------------------------------|------------------------------------------------|
| `PANES.md`                                    | the team: one line per role with pane, CLI, model |
| `ORCHESTRATOR.md` or `ORCHESTRATOR-CODEX.md`  | the lead's instructions, with this team's roster |
| `<role>.done`                                 | the result: exit code, a one-line summary, then the facts |
| `<role>.answer.md`                            | the worker's last message; for a CLI without events a copy of `.out`, made when the lead asks |
| `<role>.check`                                | what the check printed                         |
| `<role>.out`                                  | the worker's output as plain text: its steps and answer, or whatever its CLI prints |
| `log/<number>/`                               | a run of its own: `task`, `who`, and copies of the files above |
| `PLAN`                                        | the parts of the goal, if the lead was asked for a [map](#the-map-experimental) |

Working files, for debugging only:

| file               | multiplexer | contents                                              |
|--------------------|-------------|-------------------------------------------------------|
| `<role>.events.jsonl` | both     | what the CLI reported, with the output of every command (only with the step view) |
| `<role>.err`       | both        | what such a CLI wrote to stderr                       |
| `.view-<role>`     | both        | the CLI whose steps the current run shows; missing if it shows its own output |
| `.sum-<role>`      | both        | the summary that goes into `.done` (only with the step view) |
| `.facts-<role>`    | both        | the facts that go into `.done`                        |
| `.tree-<role>/`    | both        | the picture of the files from before the run; gone when there is a result |
| `.changed-<role>`  | both        | all files that the run changed, with line counts (up to 2000), for the map |
| `.checking-<role>` | both        | the check, while it runs                              |
| `.dispatching`     | both        | a link that names the process which dispatches, or changes the team |
| `.layout`          | both        | which panes [share a tab](#where-a-pane-belongs), a line per tab |
| `.since-<role>`    | both        | when the current run began                            |
| `.who-<role>`      | both        | CLI, model and effort of whoever took the task over; missing if nobody did |
| `.switched-<role>` | both        | the lines about that for the result                   |
| `.down`            | both        | whose service failed, when and why                    |
| `.open-<role>`     | both        | there while the lead has not been told the result     |
| `<role>.out.raw`   | both        | the step view or, on tmux, the `script` recording, before escapes are stripped |
| `.current-<role>`  | tmux        | name of the current run; a watchdog whose run is no longer named here stops |
| `.pid-<role>`      | tmux        | process ID of the shell in the role's pane, which tells it from a later pane of the same number |
| `REX`              | Rex         | the team's session, server and `rex` binary           |
| `.block-<role>`    | Rex         | the pane of the current run; a watchdog whose pane is no longer named here stops |
| `<role>.blocked`   | Rex         | what the worker is asking, while it is asking         |
| `.sup-<role>`      | both        | process ID of the watchdog                            |
| `.log-<role>`      | both        | the number of the role's last run in `log/`           |
| `.log-before`      | both        | the last number of the team before this one           |
| `.log-plan`        | both        | the last number before the goal in `PLAN`             |
| `.ended-<role>`    | both        | when the last run ended                               |
| `.tokens-<role>`   | both        | how many tokens it used, if its CLI tells             |
| `.procs-<role>`    | both        | the processes of the current run, each with its start time |
| `.run-<role>.sh`   | both        | what the pane runs                                    |
| `lead.json`, `.wake.sh` | both   | the Claude lead's settings, and the program its hooks run |
| `.wakes`           | both        | there if the lead's hooks run                         |
| `.wake-<role>`     | both        | there is a result to wait for, and no hook does yet   |
| `.waker-<role>`, `.waiter-<role>` | both | process IDs of the hook that waits, and of a `wait` the lead runs itself |
| `.orch.sh`         | both        | what the lead's pane runs                             |
| `.lead`            | both        | the lead's CLI and pane, the team's name and repo, and the mark in its instructions |
| `.lead-up`         | both        | process ID of `.orch.sh`; only there while the lead runs |
| `.lead-session`    | both        | what Claude Code said about the conversation when it began, with its ID |
| `.news`            | both        | what the lead has to be told about its team           |
| `.banner-<role>`   | both        | the text an idle pane shows                           |

## The step view

CLIs with an `events` facet are run in their JSON mode, by a program that `view_script`
writes and both multiplexers run:

    CLI --json < /dev/null | tee <role>.events.jsonl | jq -f render.jq | tee <role>.out.raw

- **`render.jq` has one translator per CLI**, which turns its events into a few common
  ones (a step starts, a step ends, a message, …). The rest only knows those.
- **It only appends.** No line is ever redrawn, so nothing flickers or jumps. The one
  exception is the clock (`beside`): a second process draws it into the empty end of the
  line, where the result will be, once nothing was printed for ten seconds. After such a
  pause the view clears the rest of the line before it goes on.
- **It decides how the run ended.** Exit codes are not enough: a CLI can exit with 0
  after an error, or without having answered. `render result` says `ok` or `fail`, gives
  the summary, the checks that it saw, and the answer; if the events hold no reason for a
  failure, stderr does (`reason`): its last `error:` line, or else its last line.
- **What it says about checks is a guess** from the look of a command (`check`): `npm test`
  is one, `rg "npm test"` is not. It only informs. "Result not known" means that the exit
  code is not the check's own, as in `npm test | tail`.
- **A Rex tab gets the current step** (`tell`), as the message of the pane's status.
- **Words before work are no answer.** "I will run the tests now", the tests, and then the
  end is reported as `UNFINISHED`, unless there was a `SUMMARY:` line.
- **An edit that failed changed nothing**, so it does not make an earlier check outdated.
  Neither does one of a `.md`, `.txt` or `.rst` file.
- **It must not matter.** `has_view` tries it before every task and falls back to the
  CLI's own output, for example without `jq`. If it dies during a run, the worker goes on.
- **There can be no prompts**, since the worker's input is empty.

What is special about some CLIs:

- **opencode** reports a tool only when it has finished. Until then all that is known is that a
  step is open (`busy`, `idle`), which counts as a running command.
- **pi** exits with 0 after an error, and repeats the whole message for every word of it. Those
  lines are filtered out before they are saved.
- **omp** has pi's events with other tools in them. An `agent_end` that is not `isTerminal` is
  the end of an attempt, not of the run.
- **Kimi** reports errors only on stderr, and not that a command failed other than in its output.
- **dsh** reports a message or a thought only when it is complete, but every tool when it
  starts. It gives no cost.
- **Claude** also reports the steps of its sub-agents (`parent_tool_use_id`). They are shown,
  but their words are not the worker's answer. Its price is left out, since most people have
  a plan and do not pay per token.
- **Grok** ends a run as `cancelled` if it wanted to ask about a command. What it was is only
  on stderr, so that line becomes the reason.

## What a result holds

A summary is the worker's own word. The pane's program adds what can be known for sure, and
the watchdog does if a run is cut off (`facts`, `put_result`):

- **`changed`** comes from two pictures of the working tree, taken by `tree_before` and
  `tree_changes`: `git add -A` into an index and an object folder of arkestra's own, then a
  diff of the two trees. The repository, its index and its hooks are not touched. That also
  covers edits through the shell, new files and binary ones, but not what `.gitignore`
  covers. It takes some hundredths of a second. If it takes more than 5 seconds, before a run,
  because there are gigabytes of new files, there is no such line.
- **`check`** runs in the pane, with a clock beside it, only if the worker succeeded.
  `in_flight` names it, so the watchdog treats it like a command of the worker. A failure
  turns the exit code into 1. The reason is the first line of its output that looks like
  one, without the code and call stacks that some tools print around it.
- **`NOT DONE`** in a summary makes a run a failure (`read_result`), whatever its exit code.
- **Readers' answers** go to the lead word for word, in the result itself up to 6000
  characters: opening a file would cost it one more request. Longer ones stay in the file.

`run_tools` copies these functions into the pane's program, so they can only use each other,
and the variables it sets.

## Handing a task on

`fallbacks_for` reads a role's fallbacks, `chain_for` puts them behind the pane's own CLI, and
whoever failed in the last 15 minutes (`.down`) at the end. The pane's program has a function
for each of them, `worker_1`, `worker_2`, …, and runs them one after the other until one ends
for a reason that is not its service's (`out_of_service`).

- **It happens in the pane**, so it is the same for both multiplexers, and for everybody else
  it is still one run: one picture of the files before it, one check, one result.
- **The reason must come from the CLI**: an error event, or the last line of stderr if there
  was no event. What the agent says never counts, or a worker that writes "the API key is
  missing" about the project would lose its task. `tests/harness.bats` has a list of real
  messages, and of some that must not count.
- **A refusal is not a failing service.** Grok names the command that it did not run, and that can
  contain "login" or "billing". Another CLI might simply run it.
- **A CLI that is not there** is passed over too. What starts it, a sandbox or a pipe, has exit
  codes of its own, so the pane's program looks for the CLI by itself.
- **What the first one left running is ended** before the next starts, or both would edit.
- **`.who-<role>`** names whoever has the task now, `.view-<role>` changes with it. The watchdogs
  see that, start counting anew, with the new CLI's limits for silence, and correct the pane's
  title. `status` and `log` read it too. `PANES.md` does not change: the role stays with its own CLI.
- **Every fallback is one more CLI to ask about its options** before a task starts, which takes
  a few hundredths to tenths of a second each.

## The log of all runs

A role's files are overwritten by its next task. `new_run` therefore gives each run a folder,
`log/<number>/`, and `keep_run` copies the result there before the next dispatch, or when
somebody asks for the list. Copies, because the files at the top stay the contract with the
lead. `mkdir` hands out the numbers, so two dispatches at once cannot get the same one.

`runs` makes the list with a single `awk` over all folders. Tokens are read from the last
line of the step view, so a CLI that shows its own output has none.

## The map (experimental)

`arkestra map` shows the parts of a goal and how each is doing. It is an experiment, so it is
kept apart: it is not in the help, the lead's briefs do not mention it, and it only reads what
the runs leave anyway. `project.bats` checks the first two. To drop it, delete `map.jq`,
`map.bats`, `lib/map.sh`, and the few lines that call it: in `main`,
`cmd_dispatch` and `launch`.

- **The lead adds two things**: `PLAN` (`map_plan` checks and saves it), and a line
  `PART <id>` in each task, which `new_run` keeps with the task. `map_hint` tells it if a task
  has none, but dispatches anyway: a picture is no reason to stop work.
- **A plan knows where it begins** (`.log-plan`), so a part does not inherit the results of an
  earlier goal that used the same ID. The same goal line again is a change of the plan, another
  one is a new plan. `launch` removes both files.
- **`map_facts` collects, `map.jq` judges and draws.** Every line of the files that count goes
  in as `<file> <line number> <text>`, the whole picture comes out. Nothing is kept in between.
- **No state is anybody's word** (`judge`). A part is done if its check has passed in the last
  run that changed one of its files, or in a later one, whoever's task that was. Without a check
  it is done only if its tasks changed nothing. The result names 8 files at most, so the map takes
  the full list, `.changed-<role>`.
- **Where a box stands depends on the plan and the pane only**, never on what happens, so that
  nothing jumps while somebody looks.
- **An arrow that could be misread is worse than none.** `tracks` counts what makes the arrows
  between two layers hard to read; from 50 on, one of them seems to go where another one goes,
  and that drawing is not used. If neither shape is left, the parts are a list.
- **The pane** (`map_live`) looks once a second, and draws if something is different. The clock
  makes it different every second while somebody works. Each picture is written over the last
  one in one go, so that nothing flickers.

## Telling a hang from work

Each half has a watchdog (`rex_supervise`, `tmux_supervise`) that looks at the pane every few
seconds. It only says what it saw. `watch_judge` decides what follows from that: go on, end the run,
or tell somebody that it waits at a prompt. That is the same for both, and needs no pane, so
`watch.bats` goes through the cases with a clock of its own.

`limits` says how long a run may be silent, `hang_verdict` whether that is over:

| the worker                                        | limit                        |
|---------------------------------------------------|------------------------------|
| is running a command, according to its events     | `ARKESTRA_COMMAND`, 600s     |
| streams its thinking (`thinks` facet: Grok)       | `ARKESTRA_STALL`, 90s        |
| shows nothing while it thinks (all others)        | `ARKESTRA_STALL`, 600s       |

- **Why not 90s for everybody:** a test suite prints nothing for minutes, Codex shows
  nothing while it thinks, and pi, Kimi and agy show nothing until they are done. That
  limit used to end healthy workers.
- **It looks twice.** A long command can end right after its silence was measured. Then nothing
  is running any more, and by the short limit a healthy worker would seem to hang. So the
  verdict only counts if the events have not grown since.
- **Past the cap** (`ARKESTRA_TIMEOUT`, 300s) half the limit is enough, but only where
  90s applies or `ARKESTRA_STALL` was set. `ARKESTRA_HARD_STRICT=1` makes the cap absolute.

**Progress means that the events grew or, for a CLI without them, that the pane's visible
content or the recording behind it changed.** With events the pane does not count: the clock
in it runs by itself. For a `script` recording the file alone will not do: macOS buffers it, so a
worker printing a line a second can leave it empty for minutes. Events are written at once.

**A frozen pane is not always a hang.** After 90s `prompt_reason` looks at its last
lines for known prompts (trust this folder, y/n, please log in, …). If one matches, the
worker is waiting for a person, and is reported that way. The patterns must match how a
CLI asks, not words that work is full of: `login` alone once took a worker editing
`login.ts` for one that wants a password.

## Ending a run

Most CLIs start commands in a process group or session of their own. Ctrl-C and a closed pane
do not reach those: a worker reported as timed out could go on editing files. So:

- The pane's program writes itself to `.procs-<role>` before it starts the worker, and the
  watchdog adds all that runs below it, every time it looks (`note_procs`). A process whose
  parent has ended is no longer below anything, but it is on the list.
- `end_procs` ends what is on the list, and what those have started since: TERM first, KILL
  after 2 seconds. It runs at every limit, after Ctrl-C, when a pane was closed, on `stop`, and
  before a blocked worker is replaced.
- **Process IDs get used again**, so each is listed with its start time, and one that does not
  match is left alone.
- **What a worker leaves running on purpose** is only ended if the run is cut off, or by `stop`
  if the run is still going. After a normal end, a server it started stays.
- **opencode 2** works in a background service that all its runs share, and that goes on when
  `opencode run` is gone. `--standalone` gives a worker a server of its own (`opencode_own`).

A process that starts and loses its parent between two looks of the watchdog can be missed.

## Where a pane belongs

The order is fixed: the lead, then the roles as in `PRIORITY`. `.layout` has a line for each tab, such
as `coding impl`. The first one in a line has the left half of the tab, all others stand below each
other in the right one.

- **A new role** (`layout_add`) goes beside its neighbor in the order if that one's tab has only one
  pane, or else into a tab of its own between the two. If both neighbors share a tab, it goes there,
  between them: nothing else would keep the order. No other pane ever changes its tab.
- **A closed pane** keeps its place in `.layout`. `place_for` finds the open pane next to that place,
  or the tab, and `open_pane` splits it. The next dispatch does this, and `restore` for all of them.
- **What is open** is asked each time (`team_load`), in one call. `PANES.md` only says which pane a
  role had.
- **Rex can split a pane, but not a whole tab.** If the lead returns to a tab where two workers stand
  below each other, it gets half of the upper one, and then the lower one is moved below that again.

## Where a team works

`pick_workspace` only asks, and says what was chosen: `here`, `new`, `branch <name>` or a folder.
`make_workspace` does it, after the pre-flight and the last question, so a launch that is called off
has changed nothing. If the launch fails after that, `drop_fresh` takes the new worktree away again.

- **A worktree is always made in the main checkout** (`main_checkout`), also if the launch was in
  another worktree: git deletes a worktree with all that is in it, and that includes a second one.
- **What arkestra knows about it** is in a file `arkestra` next to what git keeps about the worktree
  (`.git/worktrees/<name>/`): its branch, the branch and the commit it was made from. It goes when the
  worktree goes, and marks it as ours (`own_tree`). A user's worktree in the same folder is never touched.
- **`.worktreeinclude`** (`bring_along`): a file is copied if that file names it and git ignores it. Both
  lists come from git (`ls-files`, `check-ignore`), so the patterns mean the same as elsewhere.
- **`go_to_team`** runs before a command that is about one team. If the folder has none, it changes to the
  worktree of the one that has. A lead never gets there: it would give its tasks to another team.
- **`merge_tree`** merges where the branch is open, as git cannot open one twice, or in a worktree that is only
  there for the merge. A merge with conflicts is taken back. A team at work in that folder is not disturbed.

## On Rex

- **The worker is the pane's program**, so its exit code comes from Rex and there is
  nothing to type into a shell. The cost is that every dispatch needs a new pane, which
  takes the old one's place. The finished pane stays until the role's next task.
- **The watchdog** (`rex_supervise`) asks for the current state every 2 seconds instead
  of subscribing to events. A worker can exit before anyone subscribes, and that event
  is not sent again. `rex wait` ends the pause early when the worker exits.
- **Prompts**, which only a CLI without the step view can show. If it reports its status to Rex,
  that is seen at once, otherwise on the screen after 90s. The worker is not ended: `wait` returns 75, no
  limit applies (except a strict cap), and the run goes on once somebody answers.
- **A hung worker's pane is closed** and replaced, and what the worker started is
  [ended](#ending-a-run).
- **If the watchdog dies** (a reboot, say), `wait` starts a new one.
- **If the server stops answering**, the run is given 90s to recover, then reported as
  `LOST`.
- **The name on top of a pane** is its label (`rex_title`). Rex has no second text and nothing
  right-aligned there, so the folder follows the name. The label wins over the title that the
  program in it sets. A pane without a label shows the program's, which is why the lead's
  gets one too.
- **A new pane gets a fresh login environment**, which is one reason for `.orch.sh`
  ([the lead](#the-lead)).
- **Ownership.** Rex sessions carry no mark of ours, so each team has a file in
  `~/.local/state/arkestra/rex/`. `stop` and `sessions` only see sessions listed there.

`rex_detect` decides at launch whether Rex can be used: the server must be running, on
this machine, with API revision 18 or newer.

## On tmux

- **The pane is sent the name of a program**, `.run-<role>.sh`, with `send-keys`. It runs
  the worker, with the step view or wrapped in `script` so that the CLI sees a terminal,
  and writes `.done`. The task itself is never typed: a terminal takes in 1 KB while the
  shell is busy, and drops the rest.
- **Nothing is typed into a pane that is not at its shell** (`tmux_ready`). A worker at
  work would take the text as input; so would an editor that you opened there. A pane that is
  scrolled back takes the keys for itself, so `tmux_type` leaves that mode first.
- **The look of the windows is set for each of them** (`style_windows`), not globally: the same
  server has your other sessions.
- **The watchdog** (`tmux_supervise`) looks every 3 seconds at the size of the events, or
  else at the pane (`capture-pane`) and the size of the recording.
- **A hung worker gets Ctrl-C.** After 2 seconds what is left of it is
  [ended](#ending-a-run), and if the pane is still not back at its shell, it is restarted.
  The result is written after that, so the lead cannot send the next task into a pane that
  is still being cleaned up.
- **Pane numbers and file names get used again**, by the role's next task and by the next
  team. So a watchdog checks that its run is still the current one and that the pane is
  still the same process before it reports or touches anything.
- **A pane that is closed** ends the run at once, reported as `CLOSED`.
- **If the watchdog dies**, `wait` starts a new one.
- **Ownership.** `launch` marks its sessions with `@arkestra_root` and
  `@arkestra_workspace`. `stop` only sees sessions with that mark.
- **A worker at a prompt is ended too** (again only without the step view), since no one could
  answer it in time. Its
  summary starts with `BLOCKED:`.
- **Settings** reach the lead through the tmux server's environment, which is the one it
  was started with.

## The lead

`ORCHESTRATOR.md` (Claude) and `ORCHESTRATOR-CODEX.md` (Codex) are the instructions.
At launch, `{{INVOKE}}` becomes the command name in use and the roster is appended (`write_brief`).

- **Claude** gets them through `--append-system-prompt-file`.
- **Codex** gets them as `developer_instructions`, and runs with
  `-a never -s danger-full-access`: it has to reach the multiplexer's socket to
  dispatch. Codex as a worker stays sandboxed.

Neither gets a first message, so the pane waits for your goal.

**Its pane runs `.orch.sh`** (`lead_script`), on both multiplexers. It hands over the `PATH` that
passed pre-flight and arkestra's own settings, notes its process ID in `.lead-up` while the lead runs,
and ends as a shell. So `lead_state` can tell a lead that has quit from a pane that was closed.

**`restore` goes on with its conversation** (`lead_conversation`):

- Claude Code tells its hooks the ID; the `SessionStart` hook writes it down, also after `/clear`.
- Codex tells it nobody. But it keeps the instructions with each conversation, and those of every
  team have a mark of their own (`THIS TEAM (…)`). The newest file with that mark is the one.
- If the CLI does not find the conversation, it ends at once, and `.orch.sh` starts it with a new one.
- **A resumed lead keeps its old instructions**, roster included, in both CLIs. What has changed
  therefore has to be said (`tell_lead`): `.news` is read out by a `UserPromptSubmit` hook, or in front
  of what the lead's next `dispatch`, `wait`, `status` or `log` prints.
- **Results that never reached it** are named in a first message, the only case where it gets one.
  A Claude lead then ends that turn, which starts the hooks that bring them.
- A hook that outlives its lead does not report: the result would count as known (`lead_runs`).

**Before a launch the CLIs are asked for their models**, which takes each one or two
seconds. `ask_ahead` does that for all of them at once, while the person still answers the
other questions, and `ask_cli` keeps the answers until the pre-flight table is done.

**A listed model is not proof of a working login.** `arkestra ping` (`cmd_ping`) runs a real
one-word task per CLI, model and effort, in an empty folder, for at most `ARKESTRA_PING`
seconds (60). The launch does not do that by itself, because it costs money and seconds.

**`ARKESTRA_ORCH` marks what a lead runs** (`in_lead`). It is set for the lead's process
only, not for the shell that is left when it quits. Some things are refused then, because
a lead that ran into an error has done them: starting or stopping a team, other than
`stop --current`, and starting a second writer.

## Waking the lead

`lead_settings` writes `lead.json`, which Claude Code gets with `--settings`, in addition to
the user's own settings and hooks:

1. `dispatch` leaves a `.wake-<role>` and tells the lead to end its turn.
2. After each command and at the end of each turn, Claude Code runs one hook per role, also for
   roles that are not on the team, as it reads its settings only once and they may join. If
   there is no `.wake-<role>`, it ends at once. If there is, it takes the file away and
   waits for the result, in the background (`cmd_wake`).
3. It prints the result to stderr and exits with 2. The hook is an `asyncRewake` one, so
   Claude Code hands that text to the lead, and wakes it if it is idle.

- **Why both events:** the first covers a turn that you interrupt, for which no `Stop` is
  reported; the second a `dispatch` that the lead ran in the background.
- **Only once.** Renaming the file decides which hook waits. If the lead calls `wait`
  anyway, the hook keeps quiet.
- **On Rex a question wakes the lead too.** The hook leaves the question in
  `.wake-<role>`, so the next one knows what was said already, and waits on.
- **Hooks can be switched off.** So a `SessionStart` hook leaves `.wakes`; without it,
  `dispatch` tells the lead to call `wait`. `lead.json` also raises Claude Code's limit for
  a command to an hour. By default it ends one after two minutes.
- **When the lead quits**, Claude Code ends its hooks.

`lead.json` does two more things:

- **The line at the bottom of its pane** is a `statusLine` that runs `arkestra line` every 5
  seconds. It reads only the last 64 KB of a worker's events: all of a long run would take
  jq too long. The setting would replace one of the user's own, so it is left out if there
  is one in the settings of the user or the project.
- **After a compaction** a `SessionStart` hook prints `arkestra log`, and Claude Code adds
  that to the new conversation.

Tested with Claude Code 2.1.357. The documentation describes `asyncRewake`, but not for
`Stop`.

## What a worker may read

`PRIVATE` lists what is closed. It is up to the CLI's own sandbox to enforce it:

- **Codex** gets a permission profile on its command line, `:workspace` plus those paths.
  `codex_access` first runs `codex sandbox` with a file that has to stay hidden. If it does
  not, or the user's `config.toml` has rules of its own, it is `-s workspace-write`.
- **Grok** only takes profiles from its settings folder, so `grok_access` keeps a marked
  block in `~/.grok/sandbox.toml`. It extends `devbox`, which adds no other limits: with
  `workspace`, npm and Go cannot write their caches. On Linux this would need bubblewrap
  and was not tested, so it is macOS only. `uninstall` takes the block out again.
- **opencode, pi, omp, agy, dsh, Kimi and Claude** have nothing for it. `fence` puts `sandbox-exec` in front of
  them, with a profile that allows everything but opening those paths. It holds for whatever
  they start. Each keeps its own folder, and a Bedrock or Vertex model the login it uses.
  - The system only knows real paths. A rule about a link is ignored, hence `real_path`.
  - `ps` has special rights, which a sandbox refuses, so it runs outside.
  - A sandbox does not start inside another one. In a Swift or Xcode project, or if the task
    speaks of one, `sandbox-exec` itself may run outside, or nothing could be built. There
    a worker could get around the block on purpose, but not by accident.
- **dsh** does have a sandbox, but one that closes everything outside the workspace to
  writing, npm's and Go's caches too. It is told `danger-full-access`, so that only ours holds.
- **Claude** saves no session (`--no-session-persistence`), so even its own old conversations
  can stay closed to it. It has a sandbox for commands too, off by default. If it is on, ours
  stays away: inside another sandbox it refuses to run any command.
- **The git role is exempt**: it needs the keys to push. On Codex it also gets write access to
  `.git` and the network (`codex_commits`). Codex closes both, so it could not commit at all, unless
  the user's own rules in `~/.codex/rules` allow it.

## Stopping without losing work

`stop` removes worktrees with `--force` and branches with `-D`, so it looks first:

1. `cleanup_plan` lists what would go, and marks what is saved nowhere else (`plan_at_risk`).
2. `finish_ask` shows that and asks: merge, keep the branch, keep all, delete, or cancel. This is before
   the team is ended, so it can go on. Without a terminal to ask in, all is kept.
3. The team is ended.
4. `finish_do` looks once more. If a worker has written something since, nothing is deleted.
5. `cleanup_execute` deletes what the plan lists, and nothing else.

What counts as saved nowhere else:

- **Files that are not committed**, new ones included.
- **Commits** that no other branch, remote or tag has. A branch that was merged in another way
  ("squash and merge", "rebase and merge") has other commits there, so its changes are compared
  (`same_changes`).
- **Commits on no branch**, from work on a detached HEAD.
- **Files that git ignores** (`ignored_in`), except what an install or a build makes again and what is the
  same in the main checkout.
- **A worktree of somebody else inside this one.** That is kept even with `--yes`.

And:

- Only the worktree of the team that is stopped is considered, and only if arkestra made it. Another
  team may be at work next to it.
- A team that no longer runs may have left a worktree (`left_trees`). It is offered as well, but only in a
  terminal, and always with a question.
- New files are asked for explicitly: with `status.showUntrackedFiles=no`, git would call a
  worktree full of them clean. If git cannot answer at all, that counts as unsaved work.
- A team stopped from inside loses its other panes first and its own session last, or the
  clean-up would end with it.

## Adding an agent CLI

Add one block to `harness_spec` and the name to `ALL_HARNESSES`:

| facet     | answers                                                     |
|-----------|-------------------------------------------------------------|
| `models`  | which models does it offer, one per line                    |
| `default` | which model is it set to                                    |
| `valid`   | is this model usable (exit code)                            |
| `worker`  | the command that runs one task without asking anything      |
| `install` | where to get it                                             |

Three more are optional. `events` gives the CLI the [step view](#the-step-view):

| facet     | answers                                                     |
|-----------|-------------------------------------------------------------|
| `effort`  | the flag for `low`, `medium`, `high` or `xhigh`; `worker` and `events` put it in with `effort_flag` |
| `events`  | the `worker` command, reporting its work as JSON lines      |
| `thinks`  | `aloud`, if those lines also stream the model's thinking    |

Events need a function of the CLI's name in `render.jq`. Record a real run first, one with a
slow command, a failing one, an edit and a long answer, and keep it in `tests/fixtures`:
what the CLIs send differs from what they document.

`tests/registry.bats` fails if one is missing. The pickers, pre-flight and `install.sh`
read the registry, so there is nothing else to change except its name for the panes
(`cli_name`) and the README's table, and the tests remind you of both.

**The defaults are in one place**, `defaults.conf`. To change them, edit that file and the date in it,
and run `make readme`, which writes the table in the README. The script and its help read the file
itself: `settings` puts it behind the user's `agents.conf`. Everywhere else an example says `<model>`
or uses a name without a version, such as `opus`; `tests/project.bats` checks that. The tests run
with defaults of their own (`tests/fixtures/defaults.conf`).

Roles have two names. The short one (`arch`) is in `PRIORITY`, in the settings and in all file
names; `role_name` gives the full one, for everything that a person reads, and `role_id` turns
either into the short one. A command that takes a role runs it through `role_id` first.

## Tests

| file               | covers                                                             |
|--------------------|--------------------------------------------------------------------|
| `harness.bats`     | how each CLI's models, default and command are worked out          |
| `registry.bats`    | every CLI answers every question arkestra asks                     |
| `render.bats`      | the step view, from recorded runs of real CLIs                     |
| `mux.bats`         | the choice between Rex and tmux                                    |
| `cli.bats`         | arguments, prompts, pre-flight, installing, and what commands say  |
| `worktree.bats`    | where a team works, merging, and what becomes of a worktree, in real git repos |
| `cleanup.bats`     | what `stop` must never delete, in real git repos                   |
| `integration.bats` | whole runs on a real tmux server                                   |
| `rex.bats`         | whole runs on a real Rex server                                    |
| `map.bats`         | the experimental map: states, plans, pictures; `arrows.jq` follows the arrows in made-up plans |
| `team.bats`        | `PANES.md`: its one reader and its one writer                      |
| `watch.bats`       | does a worker work, hang, or wait at a prompt? Without panes, with a clock of its own |
| `refusals.bats`    | what arkestra refuses to do, and that nothing has changed then     |
| `project.bats`     | portability, docs that match the code, the commit hook, the parts in `lib/` |

Whole runs use the real git, tmux and Rex, because some mistakes are invisible with stand-ins:
a pane ID that must reach `PANES.md`, quoting on the way into a pane, an exit code on its way
out. The servers are private, on sockets of their own. The agent CLIs are always stubs. What can
be decided without a pane is tested without one, as that takes no time: every case then gets a
test, and the whole runs only have to show that the parts fit together.

`tests/run.sh` runs the files in parallel, and splits those that contain
`# shards: N` into N pieces, because the end-to-end tests mostly wait. So:

- **CI covers Linux only**, so the macOS half is `make ci` on a Mac before a push. There
  `run.sh` puts the system's bash 3.2 first, even if a newer one is installed.
- **A test must not rely on another one** having run before it.
- **Wait for the thing itself** with `within <seconds> <command>`, not with a fixed
  `sleep`. A sleep is either too short on a busy machine or too long everywhere else.
- **Start arkestra through the file's helper** (`ark_in_repo`, `ark`). `dispatch` leaves
  a watchdog behind, and bats waits for any process that still holds its file handles.
- **A test ends after 3 minutes** (`BATS_TEST_TIMEOUT`), and `when_gone` ends its server if the
  run is killed and its teardown never comes. Such leftovers once ran for hours.
- **Nothing personal in fixtures.** A recorded run has home folders in it; `project.bats` looks.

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
