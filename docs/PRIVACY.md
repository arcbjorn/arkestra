# What a worker can read

A worker decides by itself what it reads, and what it reads goes to the company behind its
model. One was seen searching the chat histories of other agents. So private files are
closed to it, as far as its CLI has a sandbox that can do that:

| worker CLI       | private files                                                            |
|------------------|--------------------------------------------------------------------------|
| Codex            | closed on macOS and Linux, if its version has permission profiles (0.170 does; it is tried before each task) |
| Grok             | closed on macOS, open on Linux. arkestra adds a profile named `arkestra` to `~/.grok/sandbox.toml` |
| opencode, pi, omp, agy, dsh, Kimi, Claude | closed on macOS, open on Linux. arkestra starts them inside the sandbox of the system |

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

[INTERNALS.md](INTERNALS.md#what-a-worker-may-read) explains how each CLI is held back.
