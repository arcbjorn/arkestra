# Choosing CLIs and models

Each role runs on an agent CLI with a model of that CLI. This page explains how to choose them, how
to set the effort, and what happens when a CLI is unavailable. Some messages of arkestra call the
agent CLI of a role its *harness*.

- [How the model of a role is decided](#how-the-model-of-a-role-is-decided)
- [Setting a role](#setting-a-role)
- [Effort](#effort)
- [Fallbacks](#fallbacks)
- [Changing a model in a running team](#changing-a-model-in-a-running-team)
- [The orchestrator's model](#the-orchestrators-model)
- [Cost](#cost)

## How the model of a role is decided

The first source that names a model for the role applies:

1. The option `--<role> <model>` of the launch, for this session only.
2. Your saved settings in `~/.config/arkestra/agents.conf`.
3. The [defaults](../README.md#defaults) of arkestra.

As soon as you set the CLI or model of a role, the whole role is yours: its effort and fallbacks no
longer come from the defaults. `arkestra set <role> default` restores them.

## Setting a role

```bash
arkestra set git                     # choose the CLI and model from a list
arkestra set git claude haiku        # set them directly
arkestra set all claude sonnet       # the same CLI and model for every role
arkestra set git default             # return to the default
arkestra set all default             # return to the defaults for every role
```

The list shows the models that arkestra can find for the CLI; for Codex, this needs `pi`. You can
also type any other model ID that the CLI accepts.

A saved CLI or model applies from the next launch on, and to roles that you add to a running team. A
saved effort or fallback applies from the next task on, also in a running team.

To use another model for one session only, name it at launch. It has to be a model of the role's
CLI:

```bash
arkestra git --git sonnet
```

`opus`, `sonnet`, and `haiku` always stand for the newest model of their kind. Other names usually
contain a version, so review them from time to time.

## Effort

The effort controls how long a model thinks. It has a large influence on the duration and price of a
task. The levels are `low`, `medium`, `high`, and `xhigh`.

```bash
arkestra set coding --effort medium     # save the effort of a role
arkestra set coding --effort default    # use the setting of the CLI itself
```

The orchestrator can choose another effort for a single task, for example `low` for a small and
clear change. If you set the CLI of a role yourself and name no effort, the CLI's own setting
applies. The exception is the Git Operator, which then starts at `low`, as most commits need little
thought.

Effort works for `claude`, `codex`, `grok`, `pi`, `omp`, `agy`, and `dsh`. It has no effect if the
model's name already contains a level, as in `<model>:high`. If a model does not support a level,
`omp` and `dsh` use the nearest one.

## Fallbacks

A login can expire, a plan can reach its limit, and a service can fail. A role can have one or more
fallbacks for these cases. They are tried in the order in which you add them:

```bash
arkestra set coding claude opus --effort high
arkestra set coding --fallback codex <model> --effort high
arkestra set coding --fallback omp <model>
arkestra set coding --fallback none     # remove all fallbacks of the role
```

**During a task**, the next fallback starts at once, in the same pane and with the same task. If the
first CLI had already changed files, the fallback is told to review them and to continue from there.
The result names the change: `switched: to codex · <model>, as claude failed: …`.

**Only a failing service triggers a fallback:** a login, a limit, a missing model or CLI, or a
server that does not respond. A task that the worker could not do, a failed check, and a hang are
reported to the orchestrator as failures.

**The Git Operator** hands a task over only if it has not started yet. Another CLI could not tell
how far a commit or a push had got.

**For the next 15 minutes**, tasks go directly to the fallback. After that, the first CLI is tried
again. To try it at once, name it: `arkestra model coding claude opus`.

**At launch**, a role whose CLI or model is unavailable starts with its fallback, unless you named
the model with `--<role>`.

A fallback can send a task to a different company. Run `arkestra set <role> --fallback none` if you
do not want that. Fallbacks need `jq` and the [step view](TEAMS.md#the-step-view). `arkestra ping`
tests the fallbacks too, so you learn about an expired login before you depend on it.

## Changing a model in a running team

Workers keep nothing between tasks, so a new model simply receives the next task. The orchestrator
and its conversation are not affected.

```bash
arkestra model                          # choose the role, CLI, and model from lists
arkestra model coding                   # choose the CLI and model of this role
arkestra model coding sonnet            # another model of the same CLI
arkestra model git pi <model>           # another CLI and model
```

`arkestra model` changes only the running team. Use `arkestra set` to change future launches.

## The orchestrator's model

The orchestrator uses the model and effort that Claude Code or Codex itself is set to. arkestra does
not change them.

If you do not name the orchestrator with `--orch` and the one you choose is not installed or not
logged in, the other one leads the team. There is no fallback during a session. If the orchestrator
reaches its limit, save the output of `arkestra log`, stop the team, and start a new one with
`--orch codex` or `--orch claude`. The new team begins with an empty log.

## Cost

- An idle worker uses no tokens.
- Opus with a high effort uses up a plan quickly. `arkestra set all claude sonnet` is cheaper.
- `omp` and `dsh` use an OpenCode Go plan in the defaults. [Agent CLIs](CLIS.md) explains where the
  key belongs.
- `arkestra ping` sends one small request for each combination of CLI, model, and effort.
- `arkestra log` shows the tokens of each task, if its CLI reports them.
