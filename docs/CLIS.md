# Agent CLIs

Any role can run on any of these CLIs. Install the ones you need by their own instructions, and log
in to each once. `arkestra install` shows which are present, and `arkestra ping` tests whether they
work.

| CLI        | Product                     | Can orchestrate | Website                                          |
|------------|-----------------------------|-----------------|--------------------------------------------------|
| `claude`   | Claude Code                 | yes             | https://docs.claude.com/claude-code              |
| `codex`    | OpenAI Codex                | yes             | https://github.com/openai/codex                  |
| `opencode` | OpenCode                    | no              | https://opencode.ai                              |
| `pi`       | Pi                          | no              | https://pi.dev                                   |
| `omp`      | oh my pi                    | no              | https://omp.sh                                   |
| `agy`      | Google Antigravity          | no              | https://antigravity.google                       |
| `dsh`      | DeepSeek Harness            | no              | https://github.com/deepseek-ai/deepseek-harness  |
| `grok`     | Grok Build by xAI           | no              | https://docs.grok.com/build/overview             |
| `kimi`     | Kimi Code                   | no              | https://www.kimi.com/code/docs/en/               |

[Permissions and privacy](PRIVACY.md) compares what each of them may do.

## Setup notes

### Claude Code

Claude Code can orchestrate the team and also work in it, with the same login. Both then use the
same plan.

### Grok Build

`grok` is xAI's own CLI, not the older community project of the same name on npm. Both release lines
work: 1.0, and the newer 2.0 ("unified"). To change from an up-to-date 1.0 to 2.0, run
`grok update --channel unified` and log in again with `grok login`. `grok update --legacy-stable`
goes back.

With a custom model instead of one from xAI, Grok asks for approval of most commands. A worker
cannot answer, so the task fails when that happens.

### oh my pi

`omp` originates from `pi`, but has its own settings, logins, and models. New versions appear almost
daily, and some of them introduce regressions.

Log in with `/login` inside `omp`, or provide a key such as `OPENCODE_API_KEY`. omp looks for it in
the environment, in `~/.omp/agent/.env`, and in `~/.omp/.env`, in this order.

Do not use a Claude plan with omp. Anthropic permits its use only in Anthropic's own apps.

### DeepSeek Harness

`dsh` is a developer preview, and its makers announce breaking changes. It needs one of the
following:

- `DEEPSEEK_API_KEY`, in the environment or in `~/.dsh/.env`
- a login saved in its web interface, which `dsh web` opens
- `OPENCODE_API_KEY` for a plan of OpenCode Go, with a model such as `opencode-go/<model>`

Models of other providers are written as `<provider>/<model>`. Add the provider first in
`~/.dsh/profiles/headless/cordis.patch.yml`.

### OpenCode Go

`opencode`, `omp`, and `dsh` can all use the models of an OpenCode Go plan. Each of them stores the
key in its own place, so set it up in each one that you use.

## The model that a CLI is set to

Every role has a model from [arkestra's defaults](../README.md#defaults) or from your settings. The
only exception is a line in `agents.conf` that names a CLI without a model, such as
`coding opencode`. That role uses the model that the CLI itself is set to:

| CLI        | Source                                                                       |
|------------|------------------------------------------------------------------------------|
| `claude`   | `model` in its settings                                                      |
| `codex`    | `model` in `~/.codex/config.toml`                                            |
| `opencode` | the last model used in its own interface (`~/.local/state/opencode/model.json`), or else `opencode.jsonc` |
| `pi`       | the default in `~/.pi/agent/settings.json`                                   |
| `omp`      | `default` under `modelRoles` in `~/.omp/agent/config.yml`                    |
| `agy`      | the model of its last session, as it has no saved default                    |
| `dsh`      | the output of `dsh headless --dump-config`                                   |
| `grok`     | the output of `grok models`                                                  |
| `kimi`     | `default_model` in `~/.kimi-code/config.toml`                                |
