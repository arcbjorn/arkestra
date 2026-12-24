#!/usr/bin/env bats
#
# Tests for arkestra's per-harness plumbing (default_for / list_models_for /
# valid_for / worker_cmd) across every supported harness.
#
# arkestra.sh is sourced, not executed (a BASH_SOURCE guard keeps main from
# running), so its functions can be called directly. Each test stubs the CLIs
# and config files it needs onto an isolated PATH / HOME, so the suite is
# hermetic: nothing needs to be installed or configured on the machine.

load helpers

setup() { arkestra_setup; }
teardown() { arkestra_teardown; }

# ---------------------------------------------------------------------------
# harness registry
# ---------------------------------------------------------------------------

@test "all expected harnesses are recognized" {
  source_arkestra
  for h in codex opencode pi agy dsh grok kimi claude; do
    run is_harness "$h"
    [ "$status" -eq 0 ] || { echo "is_harness $h failed"; return 1; }
  done
}

@test "an unknown harness is rejected" {
  source_arkestra
  run is_harness nope
  [ "$status" -ne 0 ]
}

# ---------------------------------------------------------------------------
# codex
# ---------------------------------------------------------------------------

@test "codex default model comes from ~/.codex/config.toml" {
  mkdir -p "${FAKE_HOME}/.codex"
  printf 'model = "gpt-5.5-codex"\n' > "${FAKE_HOME}/.codex/config.toml"
  source_arkestra
  run default_for codex
  [ "$output" = "gpt-5.5-codex" ]
}

@test "codex model list is the openai-codex ids from pi" {
  stub_cli pi 'echo "provider model extra"; echo "openai-codex gpt-5.5-codex x"; echo "anthropic claude-opus x"'
  source_arkestra
  run list_models_for codex
  [ "$output" = "gpt-5.5-codex" ]
}

@test "codex worker_cmd is sandboxed workspace-write exec" {
  stub_cli codex 'exit 0'
  source_arkestra
  run worker_cmd codex gpt-5.5-codex "do it"
  [ "$output" = "codex exec -s workspace-write -c 'approval_policy=\"never\"' -m 'gpt-5.5-codex' 'do it'" ]
  # what the user has decided about approvals stays
  mkdir -p "$HOME/.codex"; echo 'approvals_reviewer = "auto-review"' > "$HOME/.codex/config.toml"
  run worker_cmd codex m "do it"
  [ "$output" = "codex exec -s workspace-write -m 'm' 'do it'" ]
}

@test "codex is told how hard to think in the way its version knows" {
  source_arkestra
  stub_cli codex 'echo "  -c, --config <key=value>"'
  [ "$(EFFORT=low effort_flag codex)" = " -c 'model_reasoning_effort=\"low\"'" ]
  stub_cli codex 'echo "      --effort <LEVEL>"'
  [ "$(EFFORT=low effort_flag codex)" = " --effort low" ]
}

# ---------------------------------------------------------------------------
# opencode
# ---------------------------------------------------------------------------

@test "opencode model list and validation use 'opencode models'" {
  stub_cli opencode '[ "$1" = "models" ] && { echo "anthropic/claude-opus-4-8"; echo "openai/gpt-5.5"; }'
  source_arkestra
  run list_models_for opencode
  [ "${lines[0]}" = "anthropic/claude-opus-4-8" ]
  [ "${lines[1]}" = "openai/gpt-5.5" ]
  run valid_for opencode "openai/gpt-5.5"
  [ "$status" -eq 0 ]
  run valid_for opencode "openai/nope"
  [ "$status" -ne 0 ]
}

@test "opencode default model comes from jsonc when no state file" {
  mkdir -p "${FAKE_HOME}/.config/opencode"
  printf '{ "model": "anthropic/claude-opus-4-8" }\n' \
    > "${FAKE_HOME}/.config/opencode/opencode.jsonc"
  source_arkestra
  run default_for opencode
  [ "$output" = "anthropic/claude-opus-4-8" ]
}

@test "opencode worker_cmd skips permissions" {
  stub_cli opencode ':'
  source_arkestra
  ARKESTRA_PRIVATE=show run worker_cmd opencode "openai/gpt-5.5" "task"
  [ "$output" = "opencode run --dangerously-skip-permissions -m 'openai/gpt-5.5' 'task'" ]
  stub_cli opencode 'printf "  --auto      Auto-approve permissions\n  --standalone  Run with a private server\n"'      # version 2
  ARKESTRA_PRIVATE=show run worker_cmd opencode "openai/gpt-5.5" "task"
  [ "$output" = "opencode run --standalone --auto -m 'openai/gpt-5.5' 'task'" ]
}

# ---------------------------------------------------------------------------
# pi
# ---------------------------------------------------------------------------

@test "pi model list is provider/model pairs from --list-models" {
  # First line is a header (skipped by the code), then provider+model rows.
  stub_cli pi 'echo "PROVIDER MODEL"; echo "anthropic claude-opus-4-8"; echo "openai gpt-5.5"'
  source_arkestra
  run list_models_for pi
  [ "${lines[0]}" = "anthropic/claude-opus-4-8" ]
  [ "${lines[1]}" = "openai/gpt-5.5" ]
}

@test "pi validation matches the bare model id" {
  stub_cli pi 'echo "PROVIDER MODEL"; echo "anthropic claude-opus-4-8"'
  source_arkestra
  run valid_for pi "anthropic/claude-opus-4-8"
  [ "$status" -eq 0 ]
  run valid_for pi "anthropic/ghost-model"
  [ "$status" -ne 0 ]
}

@test "pi validation takes the model itself, not one whose name contains it" {
  stub_cli pi 'printf "provider  model\nopenai  gpt-5-mini\nopenrouter  openai/gpt-oss:free\nzai  glm-4\n"'
  source_arkestra
  local m
  for m in openai/gpt-5-mini gpt-5-mini openai/gpt-5-mini:high openrouter/openai/gpt-oss:free glm-4; do
    valid_for pi "$m" || { echo "refused: $m"; false; }
  done
  for m in openai/gpt-5 mini google/glm-4 glm.4 model; do
    if valid_for pi "$m"; then echo "accepted: $m"; false; fi
  done
}

@test "pi default model comes from settings.json" {
  mkdir -p "${FAKE_HOME}/.pi/agent"
  printf '{ "defaultProvider": "anthropic", "defaultModel": "claude-opus-4-8" }\n' \
    > "${FAKE_HOME}/.pi/agent/settings.json"
  source_arkestra
  run default_for pi
  [ "$output" = "anthropic/claude-opus-4-8" ]
}

@test "pi worker_cmd approves and passes the model" {
  source_arkestra
  ARKESTRA_PRIVATE=show run worker_cmd pi "anthropic/claude-opus-4-8" "task"
  [ "$output" = "pi --approve --model 'anthropic/claude-opus-4-8' -p 'task'" ]
}

# ---------------------------------------------------------------------------
# omp: oh my pi
# ---------------------------------------------------------------------------

@test "omp lists the models it has a login for, and takes them with a level" {
  stub_cli omp '[ "$*" = "models --json" ] && echo "{\"models\":[{\"provider\":\"go\",\"id\":\"kimi-k3\",\"selector\":\"go/kimi-k3\"},{\"selector\":\"zai/glm-5\"}]}"'
  source_arkestra
  run list_models_for omp
  [ "$output" = $'go/kimi-k3\nzai/glm-5' ] || { echo "$output"; false; }
  valid_for omp go/kimi-k3 || false
  valid_for omp go/kimi-k3:high || false
  refute valid_for omp go/kimi
  refute valid_for omp kimi-k3
}

@test "omp default model comes from its settings" {
  source_arkestra
  [ -z "$(default_for omp)" ]
  mkdir -p "$FAKE_HOME/.omp/agent"
  printf 'theme:\n  default: dark\nmodelRoles:\n  smol: a/b\n  default: "go/kimi-k3"\n' > "$FAKE_HOME/.omp/agent/config.yml"
  [ "$(default_for omp)" = go/kimi-k3 ]
}

@test "omp asks nobody, keeps no session and gets arkestra's settings" {
  stub_cli omp 'printf "%s\n" "$@"'
  source_arkestra
  run eval "$(EFFORT=xhigh ARKESTRA_PRIVATE=show worker_cmd omp "a/b" "-fix 'it'")"
  [ "$output" = "-p
--no-session
--no-title
--auto-approve
--config
$(self_dir)/omp.yml
--model
a/b
--thinking
xhigh
--
-fix 'it'" ] || { echo "$output"; false; }
  [ -s "$(self_dir)/omp.yml" ]
  # as events: the exit code is its own, and the endless repeats are left out
  stub_cli omp 'echo "{\"type\":\"message_update\"}"; echo "$*"; exit 3'
  run eval "$(ARKESTRA_PRIVATE=show harness_spec omp events "'m'" "'t'")"
  [ "$status" -eq 3 ]
  [[ "$output" == *"--mode json"* && "$output" != *message_update* ]] || { echo "$output"; false; }
}

# ---------------------------------------------------------------------------
# agy
# ---------------------------------------------------------------------------

@test "agy model list is 'agy models'" {
  stub_cli agy '[ "$1" = "models" ] && { echo "gemini-3-pro"; echo "gemini-3-flash"; }'
  source_arkestra
  run list_models_for agy
  [ "${lines[0]}" = "gemini-3-pro" ]
  [ "${lines[1]}" = "gemini-3-flash" ]
}

@test "agy models are called by their names, not by id and name" {
  stub_cli agy 'printf "gemini-3-high\tGemini 3 (High)\ngemini-3-low\tGemini 3 (Low)\n"'
  source_arkestra
  run list_models_for agy
  [ "$output" = $'Gemini 3 (High)\nGemini 3 (Low)' ] || { echo "$output"; false; }
}

@test "agy validation only requires the CLI to exist" {
  stub_cli agy 'true'
  source_arkestra
  run valid_for agy "any-model"
  [ "$status" -eq 0 ]
}

@test "agy default falls back when no log exists" {
  source_arkestra
  run default_for agy
  [ "$output" = "agy default" ]
}

@test "agy worker_cmd skips permissions" {
  source_arkestra
  ARKESTRA_PRIVATE=show run worker_cmd agy "gemini-3-pro" "task"
  [ "$output" = "agy --dangerously-skip-permissions --model 'gemini-3-pro' -p 'task'" ]
}

# ---------------------------------------------------------------------------
# dsh (DeepSeek Harness)
# ---------------------------------------------------------------------------

@test "dsh default model comes from its settings, another provider with its name" {
  stub_cli dsh 'cat <<OUT
- id: agent
  name: "@deepseek-ai/dsh-agent"
- id: agent-default-model
  name: "@deepseek-ai/dsh-agent-default-model"
  config:
    provider: ${PROVIDER:-deepseek-official}
    model: deepseek-flash
- id: other
  config:
    model: no
OUT'
  source_arkestra
  [ "$(default_for dsh)" = "deepseek-flash" ]
  [ "$(PROVIDER=openrouter default_for dsh)" = "openrouter/deepseek-flash" ]
  run valid_for dsh "openrouter/deepseek/whatever"        # it has no list to check against
  [ "$status" -eq 0 ]
  rm "$BIN_DIR/dsh"; PATH="$BIN_DIR:/usr/bin:/bin"; run valid_for dsh "deepseek-flash"
  [ "$status" -ne 0 ]
}

@test "dsh gets the model and the effort through arkestra's patch" {
  stub_cli dsh 'printf "%s\n" "$ARKESTRA_DSH_MODEL|$ARKESTRA_DSH_EFFORT" "$@"'
  source_arkestra
  run eval "$(ARKESTRA_PRIVATE=show worker_cmd dsh "a/b" "-fix 'it'")"
  [ "$output" = "a/b|
headless
--patch
$(self_dir)/dsh.yml
--permission-mode
danger-full-access
--
-fix 'it'" ] || { echo "$output"; false; }
  [ -s "$(self_dir)/dsh.yml" ]
  run eval "$(EFFORT=medium ARKESTRA_PRIVATE=show harness_spec dsh events "'m'" "'t'")"
  [[ "$output" == "m|high"*"--json"* ]] || { echo "$output"; false; }      # it knows no medium
  [ "$(EFFORT=xhigh; harness_spec dsh effort xhigh)" = max ]
}

@test "dsh gets OpenCode Go from arkestra, unless the user has set it up" {
  source_arkestra
  ARKESTRA_PRIVATE=show
  [[ "$(worker_cmd dsh opencode-go/m t)" == "ARKESTRA_DSH_GO=1 "* ]] || false
  [[ "$(worker_cmd dsh deepseek-flash t)" != *DSH_GO* ]] || false
  mkdir -p "$HOME/.dsh/profiles/headless"; echo '      opencode-go: {apiKeyEnv: MY_KEY}' > "$HOME/.dsh/profiles/headless/cordis.patch.yml"
  [[ "$(worker_cmd dsh opencode-go/m t)" != *DSH_GO* ]] || false
}

# ---------------------------------------------------------------------------
# is it the service, or the task?
# ---------------------------------------------------------------------------

@test "the reason in stderr is the error, not the call stack after it" {
  source_arkestra
  run eval 'no_stack | reason' <<'EOF'
Working...
13553 |           return false;
13554 |         throw new Br(`No API key found for ${m.provider}.
                            ^
error: No API key found for opencode-go.

Use /login, set an API key environment variable, or create agent.db
      at #eo (/$bunfs/root/cli.js:13554:21)
      at async #di (/$bunfs/root/cli.js:8589:28)
EOF
  [ "$output" = "error: No API key found for opencode-go." ] || { echo "$output"; false; }
  run eval 'no_stack | reason' <<< $'it began\nand then the wifi was gone\n\nSee log: /x'
  [ "$output" = "and then the wifi was gone" ] || { echo "$output"; false; }
}

@test "another CLI gets the task only if a login, a limit or the service failed" {
  source_arkestra
  local out sum ec cut="" line; out=$(mktemp -d)
  ec=1
  while IFS= read -r sum; do
    out_of_service || { echo "not seen: $sum"; false; }
  done <<'EOF'
You've hit your session limit · resets 3pm
You've hit your usage limit. Upgrade to Pro or try again at 5:12 PM.
Credit balance is too low
Not logged in · Please run /login
Invalid API key · Fix external API key
OAuth token has expired. Please run /login
API Error: 529 Overloaded
API Error: Connection error.
Unable to connect to API (ECONNREFUSED)
There's an issue with the selected model (x). It may not exist or you may not have access to it.
exceeded retry limit, last status: 429 Too Many Requests
unexpected status 401 Unauthorized: 
stream disconnected before completion: error sending request
Selected model is at capacity. Please try a different model.
RESOURCE_EXHAUSTED (code 429): Individual quota reached. Resets in 2h.
model x is not recognized
No API key for provider: openai
401 Invalid credential (type=authentication_error)
429 5-hour usage limit reached. Resets in 3 hours. (type=GoUsageLimitError)
503: {"message":"upstream overloaded"}
no adapter registered for provider "opencode-go"
This API key has expired. Create a new one.
error: No API key found for opencode-go.
EOF
  while IFS= read -r sum; do
    refute out_of_service || { echo "wrongly: $sum"; false; }
  done <<'EOF'
NOT DONE: the api key is missing in the tests
UNFINISHED: nothing was said after the last step (run npm login). Before it: I will log in
EMPTY: the worker ended without an answer
exit code 1 after: fixed the rate limit
stopped at the limit of turns, before it was finished
stopped before it was finished (max_tokens)
stopped before it was finished (refusal)
stopped before it was finished (error_max_turns)
prompt is too long: 210000 tokens > 200000 maximum
permission required: Execute `rm -rf src/billing` was not run
permission required: Execute `timeout 60 npm test` was not run
permission required: Execute `git push --force origin network-fix` was not run
it broke in src/500.js line 401
EOF
  sum="the worker stopped before it was finished"
  refute out_of_service
  ec=127; out_of_service || false                          # no such program
  local cli=pi; ec=71; sum="pi is not installed"; out_of_service || false; ec=1; out_of_service || false
  sum="usage limit reached"; ec=0; refute out_of_service
  ec=130; refute out_of_service                            # Ctrl-C
  ec=1; cut=1; refute out_of_service
  rm -rf "$out"
}

@test "a role that is still on reasonix is told what to use instead" {
  stub_cli reasonix ':'
  source_arkestra
  run is_harness reasonix; [ "$status" -ne 0 ]
  run valid_for reasonix m; [ "$status" -ne 0 ]
  [[ "$(list_models_for reasonix)" == *dsh* ]]
}

# ---------------------------------------------------------------------------
# grok
# ---------------------------------------------------------------------------

# grok's `models` output shape: "Default model: <id>" + "* <id> (default)" / "- <id>".
grok_models_stub() {
  stub_cli grok '[ "$1" = "models" ] && cat <<OUT
You are not authenticated.

Default model: grok-4.5

Available models:
  * grok-4.5 (default)
  - grok-composer-2.5-fast
OUT'
}

@test "grok default model comes from 'grok models'" {
  grok_models_stub
  source_arkestra
  run default_for grok
  [ "$output" = "grok-4.5" ]
}

@test "grok model list parses both bullet styles" {
  grok_models_stub
  source_arkestra
  run list_models_for grok
  [ "${lines[0]}" = "grok-4.5" ]
  [ "${lines[1]}" = "grok-composer-2.5-fast" ]
}

@test "grok accepts a listed model and rejects others" {
  grok_models_stub
  source_arkestra
  run valid_for grok grok-4.5
  [ "$status" -eq 0 ]
  run valid_for grok bogus-model
  [ "$status" -ne 0 ]
  run valid_for grok ""
  [ "$status" -ne 0 ]
}

@test "grok worker_cmd is single-turn headless with auto approval" {
  source_arkestra
  run worker_cmd grok grok-4.5 "fix the parser bug"
  [ "$output" = "grok -p 'fix the parser bug' -m 'grok-4.5' --permission-mode auto" ]
}

# ---------------------------------------------------------------------------
# kimi
# ---------------------------------------------------------------------------

# kimi's `provider list --json` shape: model ALIASES are the keys of "models"
# (pretty-printed at indent 4). `/login` synthesizes these; logged out it is {}.
kimi_models_stub() {
  stub_cli kimi '[ "$1" = "provider" ] && [ "$2" = "list" ] && cat <<OUT
{
  "providers": {
    "kimi-code": {
      "type": "anthropic",
      "base_url": "https://api.kimi.com/coding/"
    }
  },
  "models": {
    "k3": {
      "provider": "kimi-code",
      "max_context_size": 262144
    },
    "kimi-for-coding": {
      "provider": "kimi-code",
      "max_context_size": 262144
    }
  }
}
OUT'
}

@test "kimi model list is the alias keys from 'provider list --json'" {
  kimi_models_stub
  source_arkestra
  run list_models_for kimi
  [ "${lines[0]}" = "k3" ]
  [ "${lines[1]}" = "kimi-for-coding" ]
  # provider ids and nested fields must never leak in as models.
  [ "${#lines[@]}" -eq 2 ]
}

@test "kimi default model comes from config.toml default_model" {
  mkdir -p "${FAKE_HOME}/.kimi-code"
  # a [models."k3"] section must NOT be mistaken for the default.
  printf 'default_model = "kimi-for-coding"\n\n[models."k3"]\nmax_context_size = 262144\n' \
    > "${FAKE_HOME}/.kimi-code/config.toml"
  source_arkestra
  run default_for kimi
  [ "$output" = "kimi-for-coding" ]
}

@test "kimi accepts a configured alias and rejects others" {
  kimi_models_stub
  source_arkestra
  run valid_for kimi k3
  [ "$status" -eq 0 ]
  run valid_for kimi bogus-model
  [ "$status" -ne 0 ]
  run valid_for kimi ""
  [ "$status" -ne 0 ]
}

@test "kimi with no configured models is unavailable (logged out)" {
  # Logged out, kimi reports empty objects and refuses every -m, so probe must
  # block rather than dispatch a model the CLI will reject.
  stub_cli kimi '[ "$1" = "provider" ] && [ "$2" = "list" ] && printf "{\n  \"providers\": {},\n  \"models\": {}\n}\n"'
  source_arkestra
  run list_models_for kimi
  [ -z "$output" ]
  run valid_for kimi kimi-for-coding
  [ "$status" -ne 0 ]
}

@test "kimi worker_cmd is single-turn headless, without the -y that it refuses" {
  source_arkestra
  ARKESTRA_PRIVATE=show run worker_cmd kimi kimi-for-coding "fix the parser bug"
  [ "$output" = "kimi -p 'fix the parser bug' -m 'kimi-for-coding'" ]
}

# ---------------------------------------------------------------------------
# what a worker may not read
# ---------------------------------------------------------------------------

# fake_codex <what its sandbox does> — hide: keeps to the profile; show: ignores it
fake_codex() {
  { echo '#!/usr/bin/env bash'
    echo '[ "$1" = sandbox ] || exit 0'
    case "$1" in
      hide) echo 'case "$*" in *"\"${*: -1}\"=\"deny\""*) echo hidden ;; *) cat "${@: -1}" ;; esac' ;;
      show) echo 'cat "${@: -1}"' ;;
      hang) echo 'exec sleep 60' ;;
    esac; } > "$BIN_DIR/codex"
  chmod +x "$BIN_DIR/codex"
}

@test "a Codex worker cannot read keys, logins and transcripts" {
  fake_codex hide
  source_arkestra
  local f c; c=$(worker_cmd codex m "do it")
  for f in .ssh .aws .claude/projects .codex/auth.json .grok/sessions; do
    [[ "$c" == *"\"$HOME/$f\"=\"deny\""* ]] || { echo "can read $f: $c"; false; }
  done
  # it may still write in the workspace, and the file used for the trial is gone from it
  [[ "$c" == *'extends=":workspace"'* && "$c" != *"/arkestra."* ]] || { echo "$c"; false; }
  # it is one command line that a shell takes apart as meant
  eval "set -- $c"
  [ "$1 $2 $3 $5 $7 $9 ${11}" = "codex exec -c -c -c -c -m" ]
}

@test "without a sandbox that does it, Codex runs as before" {
  local want="codex exec -s workspace-write -c 'approval_policy=\"never\"' -m 'm' 'do it'"
  source_arkestra
  fake_codex show
  [ "$(worker_cmd codex m "do it")" = "$want" ]
  fake_codex hang                                    # and does not keep the lead waiting
  local t0; t0=$(date +%s)
  [ "$(worker_cmd codex m "do it")" = "$want" ]
  [ $(( $(date +%s) - t0 )) -lt 15 ]
  fake_codex hide
  [ "$(ARKESTRA_PRIVATE=show worker_cmd codex m "do it")" = "$want" ]
  mkdir -p "$HOME/.codex"; echo '[sandbox_workspace_write]' > "$HOME/.codex/config.toml"
  [ "$(worker_cmd codex m "do it")" = "$want" ]       # the user's own rules win
}

@test "a Grok worker cannot read them either, and the user's profiles stay" {
  stub_cli uname 'echo Darwin'
  stub_cli grok 'echo "  --sandbox <PROFILE>"'
  mkdir -p "$HOME/.grok"; printf '[profiles.mine]\nextends = "strict"\n' > "$HOME/.grok/sandbox.toml"
  source_arkestra
  local f="$HOME/.grok/sandbox.toml" once p
  [[ "$(worker_cmd grok m "do it")" == *"--permission-mode auto --sandbox arkestra"* ]] || false
  grep -qx '\[profiles.mine\]' "$f"
  for p in .ssh .claude/projects .codex/sessions; do grep -qF "\"~/$p\"" "$f" || { cat "$f"; false; }; done
  # Grok itself needs these
  refute grep -qF '~/.grok/' "$f"
  once=$(cat "$f"); worker_cmd grok m "again" >/dev/null
  [ "$(cat "$f")" = "$once" ]
  # an outdated block is renewed, not doubled
  sed 's|"~/.ssh", ||' "$f" > "$f.old"; mv "$f.old" "$f"
  worker_cmd grok m "again" >/dev/null
  [ "$(cat "$f")" = "$once" ]
}

@test "Grok runs as before where that is not possible, or not wanted" {
  stub_cli uname 'echo Darwin'
  stub_cli grok 'echo "  --sandbox <PROFILE>"'
  source_arkestra
  local want="grok -p 'do it' -m 'm' --permission-mode auto"
  [ "$(worker_cmd grok m "do it")" = "$want" ]        # Grok was never set up here
  mkdir -p "$HOME/.grok"
  [ "$(ARKESTRA_PRIVATE=show worker_cmd grok m "do it")" = "$want" ]
  [ "$(GROK_SANDBOX=strict worker_cmd grok m "do it")" = "$want" ]
  printf '[sandbox]\nprofile = "strict"\n' > "$HOME/.grok/config.toml"
  [ "$(worker_cmd grok m "do it")" = "$want" ]
  rm "$HOME/.grok/config.toml"
  stub_cli uname 'echo Linux'
  [ "$(worker_cmd grok m "do it")" = "$want" ]
  stub_cli uname 'echo Darwin'; stub_cli grok 'echo "an older one"'
  [ "$(worker_cmd grok m "do it")" = "$want" ]
  [ ! -e "$HOME/.grok/sandbox.toml" ]
}

@test "the git role is told to commit the named files and nothing else" {
  source_arkestra
  [[ "$(compose_task git "commit a.txt")" == *"ONLY the files the task names"* ]] || false
  [[ "$(compose_task impl "fix it")" != *"COMMIT RULE"* ]] || false
}

# ---------------------------------------------------------------------------
# cross-cutting
# ---------------------------------------------------------------------------

# what a worker of that CLI can open: opened <cli> <model> <file in the home folder>...
opened() {
  local cli="$1" model="$2"; shift 2
  stub_cli "$cli" "case \"\$*\" in *--help*) exit ;; esac; for f in $*; do if cat \"\$HOME/\$f\" >/dev/null 2>&1; then printf '%s ' \$f; fi; done; ps -p \$\$ >/dev/null && echo ps"
  eval "$(worker_cmd "$cli" "$model" "task")"
}

@test "CLIs that cannot hide private files are kept out of them" {
  [ "$(uname -s)" = Darwin ] || skip "macOS only"
  source_arkestra
  local own="$HOME/.local/share/opencode"
  mkdir -p "$HOME/.ssh" "$HOME/.pi/agent" "$HOME/.gemini" "$HOME/.kimi-code/sessions" "$own" "$HOME/dots/aws" "$HOME/.config/gcloud"
  ln -s dots/aws "$HOME/.aws"                        # a link is no way around it
  local f; for f in .ssh/id .pi/agent/auth.json .gemini/oauth_creds.json .kimi-code/sessions/s .local/share/opencode/auth.json dots/aws/credentials .config/gcloud/adc notes; do echo x > "$HOME/$f"; done
  local all=".ssh/id .pi/agent/auth.json .gemini/oauth_creds.json .kimi-code/sessions/s .local/share/opencode/auth.json .aws/credentials .config/gcloud/adc notes"
  # each only what is its own, and what is not private
  [ "$(opened opencode a/b $all)" = ".local/share/opencode/auth.json notes ps" ] || { opened opencode a/b $all; false; }
  [ "$(opened pi a/b $all)" = ".pi/agent/auth.json notes ps" ]
  [ "$(opened agy m $all)" = ".gemini/oauth_creds.json notes ps" ]
  [ "$(opened kimi m $all)" = ".kimi-code/sessions/s notes ps" ]
  # models that log in with such a file
  [ "$(opened pi amazon-bedrock/m $all)" = ".pi/agent/auth.json .aws/credentials notes ps" ]
  [ "$(opened opencode google-vertex/m $all)" = ".local/share/opencode/auth.json .config/gcloud/adc notes ps" ]
  [ "$(ARKESTRA_PRIVATE=show opened pi a/b .ssh/id notes)" = ".ssh/id notes ps" ]
}

@test "a project that brings its own sandbox can still be built" {
  [ "$(uname -s)" = Darwin ] || skip "macOS only"
  source_arkestra
  mkdir -p "$HOME/p" "$HOME/.ssh"; echo x > "$HOME/.ssh/id"; pushd "$HOME/p" >/dev/null
  stub_cli pi 'sandbox-exec -p "(version 1)(allow default)" echo built 2>/dev/null; cat "$HOME/.ssh/id" 2>/dev/null; true'
  [ -z "$(eval "$(worker_cmd pi m task)")" ]
  # it is there, however deep, or the task is to make one
  git init -q . && mkdir -p a/b/c/d && touch a/b/c/d/Package.swift
  [ "$(eval "$(worker_cmd pi m task)")" = built ]
  rm -r a; [ "$(eval "$(worker_cmd pi m "Create a Swift package")")" = built ]
  [ -z "$(eval "$(worker_cmd pi m task)")" ]
  popd >/dev/null
}

# ---------------------------------------------------------------------------
# claude
# ---------------------------------------------------------------------------

@test "claude offers the names that stand for the newest models" {
  source_arkestra
  stub_cli claude 'exit 0'
  [ "$(list_models_for claude | tr '\n' ' ')" = "opus sonnet haiku fable " ]
  valid_for claude claude-some-model-1                     # it has no list to check against
  [ "$(default_for claude)" = default ]
  mkdir -p "$HOME/.claude"; printf '{\n  "env": {},\n  "model": "opus[1m]",\n  "hooks": {}\n}\n' > "$HOME/.claude/settings.json"
  [ "$(default_for claude)" = "opus[1m]" ]
  rm "$BIN_DIR/claude"; is_harness claude
  if PATH="$BIN_DIR:/usr/bin:/bin" valid_for claude opus; then echo "valid, but not installed"; false; fi
  [ -z "$(PATH="$BIN_DIR:/usr/bin:/bin" list_models_for claude)" ]
}

@test "a claude worker asks nobody, gets no MCP servers and leaves nothing running" {
  source_arkestra
  stub_cli claude 'case "$*" in --help) echo "$FLAGS"; exit ;; esac; printf "%s\n" "$CLAUDE_CODE_DISABLE_BACKGROUND_TASKS|$BASH_DEFAULT_TIMEOUT_MS" "$@"'
  export ARKESTRA_PRIVATE=show FLAGS="--permission-prompts <who>"
  run eval "$(EFFORT=low worker_cmd claude "opus[1m]" "-fix 'it'")"
  [ "$output" = "1|600000
-p
--model
opus[1m]
--permission-mode
auto
--permission-prompts
none
--effort
low
--strict-mcp-config
--no-session-persistence
--
-fix 'it'" ] || { echo "$output"; false; }
  FLAGS=""; run worker_cmd claude opus task                # older ones do not know it
  [[ "$output" != *permission-prompts* && "$output" == *"--permission-mode auto --strict"* ]] || { echo "$output"; false; }
  run harness_spec claude events "'opus'" "'task'"
  [[ "$output" == *"--output-format stream-json --verbose -- 'task'" ]] || { echo "$output"; false; }
}

@test "claude workers cannot read old conversations, unless its own sandbox is on" {
  [ "$(uname -s)" = Darwin ] || skip "macOS only"
  source_arkestra
  mkdir -p "$HOME/.ssh" "$HOME/.claude/projects/p" "$HOME/.claude/skills"
  local f all=".ssh/id .claude/projects/p/s.jsonl .claude/.credentials.json .claude/skills/s"
  for f in $all; do echo x > "$HOME/$f"; done
  [ "$(opened claude opus $all)" = ".claude/.credentials.json .claude/skills/s ps" ] || { opened claude opus $all; false; }
  printf '{ "enabledPlugins": {"p": true}, "sandbox": {\n "enabled": false } }' > "$HOME/.claude/settings.json"
  [ "$(opened claude opus $all)" = ".claude/.credentials.json .claude/skills/s ps" ]
  # a sandbox does not start inside another, and no command would run
  printf '{ "sandbox": {\n "network": {},\n "enabled": true } }' > "$HOME/.claude/settings.json"
  [ "$(opened claude opus $all)" = "$all ps" ] || { opened claude opus $all; false; }
}

@test "worker_cmd safely quotes a task containing a single quote" {
  source_arkestra
  run worker_cmd grok grok-4.5 "don't break"
  [ "$output" = "grok -p 'don'\''t break' -m 'grok-4.5' --permission-mode auto" ]
}

@test "role defaults map to the expected harnesses" {
  source_arkestra
  [ "$(default_harness arch)" = "codex" ]
  [ "$(default_harness coding)" = "opencode" ]
  [ "$(default_harness impl)" = "pi" ]
  [ "$(default_harness logs)" = "agy" ]
  [ "$(default_harness git)" = "pi" ]
}

@test "grok, kimi and claude are not wired as a default for any role" {
  source_arkestra
  for role in arch coding impl logs git; do
    run default_harness "$role"
    [ "$output" != "grok" ]
    [ "$output" != "kimi" ]
    [ "$output" != "claude" ]
  done
}
