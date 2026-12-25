# Contributing

arkestra is written in bash and has no build step. This page covers what you need in order to change
it. [Internals](docs/INTERNALS.md) explains how it works.

- [Development setup](#development-setup)
- [Commit messages](#commit-messages)
- [Tests](#tests)
- [Portability](#portability)
- [Adding an agent CLI](#adding-an-agent-cli)
- [Changing the defaults](#changing-the-defaults)
- [Documentation](#documentation)

## Development setup

Install [bats](https://github.com/bats-core/bats-core) and [shellcheck](https://www.shellcheck.net),
and then enable the git hooks:

```bash
make install-hooks
```

| Command                    | Effect                                                              |
|----------------------------|---------------------------------------------------------------------|
| `make ci`                  | Runs everything that CI runs: syntax check, linter, and tests       |
| `make test`                | Runs all tests in parallel, which takes one to two minutes          |
| `make test-one F=registry` | Runs the test files and tests whose name matches                    |
| `make syntax lint`         | Checks the syntax and runs the linter                               |
| `make readme`              | Updates the table of defaults in the README                         |

**Run `make ci` on a Mac before you push.** CI runs only on Linux with bash 5, so an incompatibility
with the bash 3.2 of macOS shows up only there.

## Commit messages

The format is `<type>(<scope>): <description>`, as in `fix(login): handle empty input`:

- one line with at most 50 characters
- lowercase, without a period at the end
- one of the types `feat`, `fix`, `docs`, `style`, `ref`, `test`, and `chore`
- one goal for each commit

A git hook checks every commit, and CI checks the title of a pull request.

## Tests

The tests use [bats](https://github.com/bats-core/bats-core). They call no model, and they never
touch your own sessions, repositories, or settings. Tests that need tmux, Rex, or `jq` are skipped
if it is missing.

| File               | Covers                                                                          |
|--------------------|---------------------------------------------------------------------------------|
| `cli.bats`         | Arguments, prompts, pre-flight, installation, and the output of commands        |
| `refusals.bats`    | What arkestra refuses to do, and that nothing changes when it refuses           |
| `team.bats`        | Reading and writing `PANES.md`                                                  |
| `watch.bats`       | Whether a worker works, hangs, or waits at a prompt; with a simulated clock     |
| `harness.bats`     | The models, defaults, and commands of each CLI                                  |
| `registry.bats`    | That every CLI answers everything that arkestra asks                            |
| `render.bats`      | The step view, with recorded runs of real CLIs                                  |
| `mux.bats`         | The choice between Rex and tmux                                                 |
| `worktree.bats`    | Workspaces, merging, and the fate of a worktree, in real git repositories       |
| `cleanup.bats`     | What `stop` must never delete, in real git repositories                         |
| `integration.bats` | Whole runs on a real tmux server                                                |
| `rex.bats`         | Whole runs on a real Rex server                                                 |
| `map.bats`         | The experimental map: states, plans, and drawings. `arrows.jq` follows the arrows in generated plans |
| `project.bats`     | Portability, the agreement of docs and code, the commit hook, and the parts in `lib/` |

Whole runs use the real git, tmux, and Rex, because stand-ins hide some mistakes: a pane ID that has
to reach `PANES.md`, quoting on the way into a pane, or an exit code on its way out. The servers are
private and use sockets of their own. The agent CLIs are always stubs. Everything that can be
decided without a pane is tested without one, which is much faster.

### Writing tests

- **Keep tests independent.** `tests/run.sh` runs the files in parallel, and splits a file that
  contains `# shards: N` into N pieces.
- **Wait for a condition, not for a time.** Use `within <seconds> <command>` instead of `sleep`.
- **Start arkestra through the helper of the test file**, such as `ark_in_repo` or `ark`. `dispatch`
  leaves a watchdog running, and bats waits for every process that still holds its file handles.
- **Clean up servers even if the run is killed.** A test ends after three minutes
  (`BATS_TEST_TIMEOUT`), and `when_gone` ends its server if the teardown never runs.
- **Keep personal data out of fixtures.** Recorded runs contain home folders. `project.bats` checks
  for them.

| Variable                | Effect                                                                        |
|-------------------------|-------------------------------------------------------------------------------|
| `JOBS`                  | The number of pieces that run at the same time. The default is one per CPU    |
| `ARKESTRA_TEST_REX`     | The path of the `rex` to test against                                         |
| `ARKESTRA_TEST_REQUIRE` | Multiplexers whose absence is a failure instead of a skip, such as `"tmux rex"`. CI sets it |

On macOS, `run.sh` uses the system's bash 3.2, even if a newer bash is installed.

## Portability

arkestra runs with the bash 3.2 and the BSD tools of macOS, and on current Linux.
`tests/project.bats` checks the first three rules:

- **Do not use `\t`, `\s`, or `\w` in patterns for `grep` and `sed`.** BSD and GNU interpret them
  differently. Use `[[:space:]]`, or a real tab from `$(printf '\t')`.
- **Do not use features of bash 4 or tools that only GNU has:** associative arrays, `mapfile`,
  `${x,,}`, `timeout`, `sed -i`, or `readlink -f`.
- **Put braces around a variable before a non-ASCII character:** `"${label}·"`. Otherwise bash 3.2
  reads a part of the character as part of the name.
- **Add `|| true` to an assigned pipeline that can find nothing.** Otherwise `set -e` ends the
  script there without a message.

## Adding an agent CLI

1. Add a block to `harness_spec` in `lib/harness.sh`, and the name to `ALL_HARNESSES`.
2. Add the name for the panes to `cli_name`.
3. Add the CLI to the README and to the table in [Agent CLIs](docs/CLIS.md).

The block answers these questions, called *facets*:

| Facet     | Answer                                                                                |
|-----------|---------------------------------------------------------------------------------------|
| `models`  | The models that the CLI offers, one per line                                          |
| `default` | The model that the CLI is set to                                                      |
| `valid`   | Whether a model is usable, as the exit code                                           |
| `worker`  | The command that runs one task without asking anything                                |
| `install` | Where to get the CLI                                                                  |
| `effort`  | Optional: the option for `low`, `medium`, `high`, or `xhigh`. `worker` and `events` insert it with `effort_flag` |
| `events`  | Optional: the `worker` command, reporting its work as JSON lines. It enables the [step view](docs/INTERNALS.md#the-step-view) |
| `thinks`  | Optional: `aloud` if the events also stream the model's thinking                      |

`events` needs a function with the name of the CLI in `render.jq`. Record a real run first and store
it in `tests/fixtures`, because the output of the CLIs differs from their documentation. The run
should include a slow command, a failing command, an edit, and a long answer.

The pickers, the pre-flight check, and `install.sh` read the registry, so they need no change.
`tests/registry.bats` and `tests/project.bats` fail if something is missing.

## Changing the defaults

`defaults.conf` is the only place for the default CLIs, models, efforts, and fallbacks. Change the
file and the date in it, and then run `make readme`. The program and its help read the file
directly. The tests use defaults of their own (`tests/fixtures/defaults.conf`).

Everywhere else, write `<model>` or a name without a version, such as `opus`. `tests/project.bats`
checks this.

## Documentation

Every fact has one home, and other pages link to it:

| Page                                               | Contents                                                 |
|----------------------------------------------------|----------------------------------------------------------|
| [README.md](README.md)                             | What arkestra is, the installation, and the first steps  |
| [docs/TEAMS.md](docs/TEAMS.md)                     | How to work with a team                                  |
| [docs/MODELS.md](docs/MODELS.md)                   | How to choose CLIs, models, effort, and fallbacks        |
| [docs/CLIS.md](docs/CLIS.md)                       | What is specific to one agent CLI                        |
| [docs/PRIVACY.md](docs/PRIVACY.md)                 | What agents may do and read                              |
| [docs/REFERENCE.md](docs/REFERENCE.md)             | Every command, option, result, exit code, and setting    |
| [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) | Problems and their solutions                             |
| [docs/MAP.md](docs/MAP.md)                         | The experimental map                                     |
| [docs/INTERNALS.md](docs/INTERNALS.md)             | How arkestra works, including every working file         |

`tests/project.bats` checks that commands, options, settings, and working files are documented, and
that all links work.

Write in the present tense and address the reader as *you*. Use *orchestrator*, *worker*, *role*,
and *agent CLI* for the main concepts. In the code, the orchestrator is called *lead* and an agent
CLI *harness*.
