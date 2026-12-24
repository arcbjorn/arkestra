# Notes on the agent CLIs

The [README](../README.md#agent-clis) lists all of them. Here is what is special about some.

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
  key like `OPENCODE_API_KEY` in the environment, in `~/.omp/agent/.env` or in `~/.omp/.env`; the
  first of these counts. Do not use a Claude plan with it: Anthropic allows that only in its own
  apps.
- **`dsh`** is DeepSeek's own agent, DeepSeek Harness. It is a developer preview, and its
  makers announce breaking changes. It needs `DEEPSEEK_API_KEY`, in the environment or in
  `~/.dsh/.env`, or a login saved in its Web UI (`dsh web`). With a plan of OpenCode Go it is
  `OPENCODE_API_KEY` instead, and a model like `opencode-go/deepseek-v4.1-flash`. Models of
  other providers are `provider/model` too, after you have added the provider in
  `~/.dsh/profiles/headless/cordis.patch.yml`.

**One key for several:** with a plan of OpenCode Go, `opencode`, `omp` and `dsh` can all use its
models, but each keeps the key in a place of its own. `arkestra ping` shows which of them work.

## Where a CLI's own model is read from

Every role has a model from [arkestra's defaults](../README.md#defaults) or from you. Only a line in
`agents.conf` that names a CLI and no model, like `coding opencode`, gets the one that the CLI itself
is set to:

| CLI        | read from                                                              |
|------------|------------------------------------------------------------------------|
| `claude`   | `model` in its settings                                                |
| `codex`    | `model` in `~/.codex/config.toml`                                      |
| `opencode` | the model used last in its own window (`~/.local/state/opencode/model.json`), else `opencode.jsonc` |
| `pi`       | the default in `~/.pi/agent/settings.json`                             |
| `omp`      | `modelRoles`, `default` in `~/.omp/agent/config.yml`                   |
| `agy`      | what its last session used; it has no saved default                    |
| `dsh`      | `dsh headless --dump-config`                                           |
| `grok`     | `grok models`                                                          |
| `kimi`     | `default_model` in `~/.kimi-code/config.toml`                          |
