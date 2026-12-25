# Permissions and privacy

Workers run unattended: nobody is there to approve an action. This page describes what the agents
may do and which files are closed to them.

- [What agents may do](#what-agents-may-do)
- [What workers may read](#what-workers-may-read)
- [Side effects of the protection](#side-effects-of-the-protection)
- [Turning the protection off](#turning-the-protection-off)

## What agents may do

arkestra starts each worker in a mode that does not wait for approval:

| Agent                                     | Files and commands                                                |
|-------------------------------------------|-------------------------------------------------------------------|
| Worker: Codex                             | Codex's sandbox limits writing to the workspace and closes the network. For the Git Operator, the Git data of the repository and the network are open |
| Worker: Claude Code                       | Claude's `auto` mode: a second model decides which commands are safe. A refused command is not run |
| Worker: Grok                              | Grok's `auto` mode: Grok decides which commands are safe. If it wants to ask, the task fails, and the result names the command |
| Worker: opencode, pi, omp, agy, dsh, kimi | Commands run without approval                                      |
| Orchestrator: Claude Code                 | Your own permission settings in Claude Code apply                  |
| Orchestrator: Codex                       | Runs without a sandbox and without approval, because it has to reach Rex or tmux |

Use arkestra only in repositories that you trust. A [worktree](TEAMS.md#where-a-team-works) keeps
the changes of a team out of your folder, but it is not a security boundary.

**Your instructions still apply.** A Claude worker follows your `CLAUDE.md`, skills, and hooks. It
gets no MCP servers, because these can include the mail and files connected to your account.

**Pushing and merging.** `arkestra merge` never pushes. The Git Operator has the access that it
needs to push, and does so if a task tells it to.

## What workers may read

Whatever a worker reads is sent to the company behind its model. Workers have been observed
searching the chat histories of other agents. arkestra therefore closes private files to them where
the system allows it:

| Worker                                             | macOS  | Linux    |
|----------------------------------------------------|--------|----------|
| Codex                                              | closed | closed   |
| Grok                                               | closed | **open** |
| Claude Code, opencode, pi, omp, agy, dsh, and kimi | closed | **open** |
| The Git Operator, on any CLI                       | open   | open     |

The Git Operator is exempt because it needs your keys to push.

Private files are:

- SSH and GPG keys
- the logins of AWS, Azure, Google Cloud, and Kubernetes
- `.netrc`, stored Git passwords, and the password store of `pass`
- shell histories
- the logins, sessions, and histories of the agent CLIs

Everything else in your home folder stays readable, including instructions and skills. Each CLI can
also read its own login. Except for Claude Code and Codex, it can read its own earlier sessions as
well. A model on Amazon Bedrock or Google Vertex can read the login of its cloud.

**How it is enforced.** Codex uses its permission profiles, if its version has them (0.170 does);
arkestra tests this before each task, and if the test fails, Codex runs in its normal sandbox, which
does not close these files. For Grok, arkestra adds a profile named `arkestra` to
`~/.grok/sandbox.toml`. All other CLIs run inside the sandbox of macOS. If you have configured a
sandbox in the settings of Codex, Grok, or Claude Code, yours is used instead.
[Internals](INTERNALS.md#access-control) describes the details.

## Side effects of the protection

- A protected worker cannot use `ssh`, `aws`, or `kubectl` with your login.
- A program that brings its own sandbox does not start inside another one. Swift and Xcode projects
  are exempt from this, except with Codex and Grok. Chrome needs `--no-sandbox` in tests, which
  Playwright sets by itself.

## Turning the protection off

`export ARKESTRA_PRIVATE=show` opens private files to all roles.
