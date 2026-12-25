# arkestra task runner
#
# ONE entry point for syntax/lint/test, used by both humans and CI. The point is
# that the two cannot drift: .github/workflows/ci.yml runs the same targets, and
# the pre-commit hook runs `make syntax lint`, so "it passed locally" and "it
# passed in CI" mean the same commands ran.
#
# make (not just/task/etc) on purpose: arkestra is plain bash with no build step,
# and make ships with macOS and every Linux distro. A fresh clone can
# run `make ci` with nothing installed but the test tools themselves.
#
# Kept to GNU Make 3.81 syntax — that is what macOS ships.

SHELL := /bin/bash
SCRIPTS := install.sh tests/run.sh docs/defaults.sh
PARTS := $(wildcard lib/*.sh)

.PHONY: help ci lint syntax test test-one readme install-hooks

help:
	@echo "arkestra targets:"
	@echo "  make ci             syntax + lint + test (what CI runs)"
	@echo "  make syntax         parse every script without executing it"
	@echo "  make lint           shellcheck every script"
	@echo "  make test           run the bats suite, in parallel"
	@echo "  make test-one F=x   run the test files or tests whose name matches x"
	@echo "  make readme         write the defaults into the README, after a change of defaults.conf"
	@echo "  make install-hooks  enable the repo-local git hooks"

# Everything CI runs, in CI's order. Run this before pushing.
ci: syntax lint test

# Parse every script without executing it. The cheapest possible gate, and it
# catches syntax errors shellcheck may not reach.
syntax:
	@for f in arkestra.sh $(PARTS) $(SCRIPTS); do bash -n "$$f" || exit 1; done; echo "syntax: ok"

# Shell-lint. shellcheck is the one gate that catches the whole class of bugs a
# large bash script is prone to: unquoted expansions, masked exit codes,
# bash-3.2 incompatibilities. It reads lib/ through arkestra.sh, all parts at once: one by one,
# every variable that another part sets would look like a mistake. Skipped (not failed) when
# absent locally, because CI enforces it — a missing linter must not block a commit on someone's
# laptop.
lint:
	@if command -v shellcheck >/dev/null 2>&1; then \
		shellcheck --severity=warning $(SCRIPTS) \
		&& shellcheck -x -a -P SCRIPTDIR/lib --severity=warning arkestra.sh && echo "shellcheck: clean"; \
	else \
		echo "shellcheck not installed — skipping (CI enforces it)."; \
		echo "  install: brew install shellcheck | pacman -S shellcheck"; \
	fi

# The bats suite is hermetic: it stubs every agent CLI onto an isolated PATH and
# HOME, so it never reads the real config or needs a CLI installed. run.sh runs
# the files side by side: most of their time is spent waiting, not computing.
test:
	@bash tests/run.sh

# Run a subset, by file or by test name: `make test-one F=registry`, `F='hung|stall'`
test-one:
	@test -n "$(F)" || { echo "usage: make test-one F=<filter>" >&2; exit 1; }
	@bash tests/run.sh '$(F)'

# defaults.conf is the one place for the defaults; the README has a table made from it.
readme:
	@bash docs/defaults.sh

# Point git at the repo-local hooks (conventional-commit + pre-commit lint).
install-hooks:
	@git config core.hooksPath .githooks
	@chmod +x .githooks/commit-msg .githooks/pre-commit
	@echo "installed git hooks from .githooks"
