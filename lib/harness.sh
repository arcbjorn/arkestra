# shellcheck shell=bash
# =====================================================================
# HARNESS REGISTRY
# =====================================================================
# ONE block per agent CLI holds EVERYTHING arkestra knows about it. Before this,
# the same knowledge was smeared across five sibling `case` statements
# (default_for / valid_for / list_models_for / worker_cmd) plus install.sh's
# hints, so adding a harness meant editing six places and a miss was silent.
#
# Each harness answers a fixed set of FACETS via harness_spec <harness> <facet>:
#
#   models   one callable model id per line, sourced from the CLI itself.
#            Empty output = the CLI has no usable model (e.g. kimi logged out),
#            which `valid` treats as unavailable so probe blocks with a fix.
#   default  that CLI's own configured active model (the fallback when the user
#            set neither a --flag nor an agents.conf entry).
#   valid    is $2 callable for this CLI? Return 0/1. Runs with $2 = model.
#   worker   the HEADLESS command that runs ONE task and exits, echoed as a
#            string. Runs with $2 = pre-shquoted model, $3 = pre-shquoted task.
#            Must be non-interactive AND auto-approve permissions: no human
#            watches a worker pane mid-dispatch, so a prompt = a hang.
#   install  a one-line "how do I get this CLI" hint, shown by `arkestra install`.
#
# More are optional. The first and the last are for CLIs that report what they do as JSON events:
#
#   events   the worker command again, with that report switched on. The pane then
#            shows steps (see "the step view" below). Needs a translator of the same
#            name in render.jq.
#   effort   the flag that sets how hard the model thinks. Runs with $2 = low, medium,
#            high or xhigh. Empty if the CLI has no such flag.
#   thinks   "aloud" if the events also stream the model's thinking. Only then does a
#            short silence mean that something is wrong.
#
# To ADD a harness: append one block here and add its id to ALL_HARNESSES below.
# `tests/registry.bats` fails if any harness is missing any facet, so a
# half-wired CLI cannot reach a user.
#
# bash 3.2: no associative arrays, so the dispatch key is a "$harness:$facet"
# case. Facets that need multi-line logic call a helper defined below.

# The harnesses arkestra can run a WORKER on. codex and claude can lead the team as well.
ALL_HARNESSES="codex opencode pi omp agy dsh grok kimi claude"

is_harness() {
  case " $ALL_HARNESSES " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

harness_spec() {
  local h="$1" facet="$2" m="${3:-}" t="${4:-}"
  case "$h:$facet" in

  # ---- codex -------------------------------------------------------------
  codex:models)  # codex ships no model list; pi knows the openai-codex ids.
                 ask_cli pi --list-models | awk '/openai-codex/{print $2}' ;;
  codex:default) grep -iE '^[[:space:]]*model[[:space:]]*=' "$HOME/.codex/config.toml" 2>/dev/null \
                   | head -1 | sed -E 's/.*"([^"]+)".*/\1/' ;;
  codex:valid)   codex --help >/dev/null 2>&1 ;;              # trust config/-m
  codex:worker)  echo "codex exec $(codex_access)$(codex_commits)$(codex_never)$(effort_flag codex) -m $m $t" ;;
  codex:events)  echo "codex exec --json $(codex_access)$(codex_commits)$(codex_never)$(effort_flag codex) -m $m $t" ;;
  codex:effort)  if codex exec --help 2>/dev/null </dev/null | grep -q -e '--effort '; then echo "--effort $m"      # since 0.180
                 else echo "-c 'model_reasoning_effort=\"$m\"'"; fi ;;
  codex:install) echo "npm i -g @openai/codex  (the lead, or any role)" ;;

  # ---- opencode ----------------------------------------------------------
  opencode:models)  ask_cli opencode models ;;
  opencode:default) opencode_default ;;
  opencode:valid)   ask_cli opencode models | grep -qx "$m" ;;
  opencode:worker)  echo "$(fence .local/share/opencode "$m" "$t")opencode run$(opencode_flags) -m $m $t" ;;
  opencode:events)  echo "$(fence .local/share/opencode "$m" "$t")opencode run$(opencode_flags) --format json -m $m $t" ;;
  opencode:install) echo "https://opencode.ai  (any role)" ;;

  # ---- pi ----------------------------------------------------------------
  pi:models)  ask_cli pi --list-models | sed -n '2,$p' | awk '{print $1"/"$2}' ;;
  pi:default) pi_default ;;
  # provider/model or model, with or without a thinking level (:high). Exactly: pi
  # takes gpt-5 for some gpt-5-mini, and then the wrong model works on the task.
  pi:valid)   ask_cli pi --list-models | awk -v m="$m" '
                BEGIN { t=m; sub(/:(off|minimal|low|medium|high|xhigh|max)$/, "", t) }
                NR > 1 && ($2==m || $2==t || $1"/"$2==m || $1"/"$2==t) { f=1 } END { exit !f }' ;;
  pi:worker)  echo "$(fence .pi "$m" "$t")pi --approve --model $m$(effort_flag pi "$m") -p $t" ;;
  # for every piece of an answer or of output pi repeats all that came before it
  pi:events)  echo "( set -o pipefail; $(fence .pi "$m" "$t")pi --approve --mode json --model $m$(effort_flag pi "$m") -p $t \
    | grep --line-buffered -vE '^.\"type\":\"(message_update|tool_execution_update)\"' )" ;;
  pi:effort)  echo "--thinking $m" ;;
  pi:install) echo "npm i -g @earendil-works/pi-coding-agent  (any role)" ;;

  # ---- omp: oh my pi -----------------------------------------------------
  # It grew out of pi, but has logins, settings and models of its own. omp.yml is what
  # arkestra changes about it for a run.
  omp:models)  ask_cli omp models --json | grep -oE '"selector":"[^"]+"' | cut -d '"' -f 4 ;;
  omp:default) awk '/^[^ #]/{f = /^modelRoles:/} f && $1=="default:"{gsub(/["\047]/, "", $2); print $2; exit}' \
                 "$HOME/.omp/agent/config.yml" 2>/dev/null || true ;;
  omp:valid)   harness_spec omp models | awk -v m="$m" '
                 BEGIN { t=m; sub(/:(off|minimal|low|medium|high|xhigh|max)$/, "", t) } $0==m || $0==t { f=1 } END { exit !f }' ;;
  omp:worker)  omp_run "$m" "$t" ;;
  # like pi, it repeats all that came before for every piece
  omp:events)  echo "( set -o pipefail; $(omp_run "$m" "$t" " --mode json") \
    | grep --line-buffered -vE '^.\"type\":\"(message_update|tool_execution_update)\"' )" ;;
  omp:effort)  echo "--thinking $m" ;;
  omp:install) echo "curl -fsSL https://omp.sh/install | sh  (any role; oh my pi)" ;;

  # ---- agy ---------------------------------------------------------------
  agy:models)  ask_cli agy models | sed "s/^[^$(printf '\t')]*$(printf '\t') *//" ;;      # newer ones: id, tab, name
  agy:default) agy_default ;;
  agy:valid)   command -v agy >/dev/null 2>&1 ;;              # agy takes any label
  agy:worker)  echo "$(fence .gemini "$m" "$t")agy --dangerously-skip-permissions$(agy_model "$m") -p $t" ;;
  agy:events)  echo "$(fence .gemini "$m" "$t")agy --dangerously-skip-permissions$(agy_model "$m") --output-format stream-json -p $t" ;;
  agy:effort)  echo "--effort $m" ;;
  agy:install) echo "curl -fsSL https://antigravity.google/cli/install.sh | bash  (any role)" ;;

  # ---- dsh: DeepSeek Harness ---------------------------------------------
  # Its command line has no list of models. The first two it ships with, the third is the same
  # with a key for OpenCode Go; any other id, or provider/model, can be typed. dsh.yml passes on
  # the model and how hard it thinks. It knows no "medium", and thinks "high" by itself.
  dsh:models)  ! command -v dsh >/dev/null 2>&1 || printf 'deepseek-flash\ndeepseek-v4-pro\nopencode-go/deepseek-v4.1-flash\n' ;;
  dsh:default) ask_cli dsh headless --dump-config | awk '
                 /^- id: /{f = /agent-default-model$/} f && $1=="provider:"{p=$2} f && $1=="model:"{m=$2}
                 END{ if (m) print (p=="deepseek-official" ? "" : p "/") m }' ;;
  dsh:valid)   command -v dsh >/dev/null 2>&1 ;;              # it takes any label
  # its own sandbox would close the caches that npm or go build in, so it gets ours
  dsh:worker)  dsh_run "$m" "$t" ;;
  dsh:events)  dsh_run "$m" "$t" " --json" ;;
  dsh:effort)  case "$m" in medium) echo high ;; xhigh) echo max ;; *) echo "$m" ;; esac ;;
  dsh:install) echo "npm i -g @deepseek-ai/dsh  (any role; then DEEPSEEK_API_KEY=... in ~/.dsh/.env)" ;;

  # ---- reasonix: gone ----------------------------------------------------
  # no longer maintained since 2026-11-12; for those who still have it in agents.conf
  reasonix:models) echo "dsh, DeepSeek's own CLI, as reasonix is no longer maintained" ;;
  reasonix:valid)  return 1 ;;

  # ---- grok --------------------------------------------------------------
  # `grok models` bullet lines: "  * <id> (default)" / "  - <id>". Works
  # unauthenticated, so it is safe to probe before login.
  grok:models)  ask_cli grok models \
                  | sed -E -n 's/^[[:space:]]*[*-][[:space:]]+([^ ]+).*/\1/p' ;;
  grok:default) ask_cli grok models \
                  | sed -E -n 's/^Default model:[[:space:]]*(.+)$/\1/p' | head -1 ;;
  grok:valid)   harness_spec grok models | grep -qx "$m" ;;
  # -p is single-turn headless. With "auto" Grok itself judges what is safe to run; what it
  # would ask about is not run, and ends the work. The reason is on stderr.
  grok:worker)  echo "grok -p $t -m $m --permission-mode auto$(effort_flag grok)$(grok_access)" ;;
  grok:events)  echo "grok -p $t -m $m --permission-mode auto$(effort_flag grok)$(grok_access) --output-format streaming-json" ;;
  grok:effort)  echo "--reasoning-effort $m" ;;
  grok:thinks)  echo aloud ;;
  grok:install) echo "curl -fsSL https://x.ai/cli/unified/install.sh | bash  (any role; xAI's own Grok Build)" ;;

  # ---- kimi --------------------------------------------------------------
  # kimi REFUSES any model absent from config.toml's [models.*], even a real
  # alias (k3 / kimi-for-coding), so the configured list is the only truth.
  # `provider list --json` -> {"providers":{…},"models":{"<alias>":{…}}}; the
  # ALIASES are the keys of "models" (pretty-printed one per line at indent 4).
  # Logged out it prints "models":{} -> empty list -> probe blocks with /login.
  kimi:models)  ask_cli kimi provider list --json \
                  | sed -n '/"models"[[:space:]]*:/,/^  }/p' \
                  | sed -E -n 's/^    "([^"]+)"[[:space:]]*:.*/\1/p' ;;
  kimi:default) grep -iE '^[[:space:]]*default_model[[:space:]]*=' "$HOME/.kimi-code/config.toml" 2>/dev/null \
                  | head -1 | sed -E 's/.*"([^"]+)".*/\1/' ;;
  kimi:valid)   harness_spec kimi models | grep -qx "$m" ;;
  # -p runs one prompt and approves every action by itself; it refuses to run with -y.
  kimi:worker)  echo "$(fence .kimi-code "$m" "$t")kimi -p $t -m $m" ;;
  kimi:events)  echo "$(fence .kimi-code "$m" "$t")kimi --output-format stream-json -p $t -m $m" ;;
  kimi:install) echo "curl -fsSL https://code.kimi.com/kimi-code/install.sh | bash  (any role; then /login)" ;;

  # ---- claude ------------------------------------------------------------
  # Its command line has no list of models. These names always stand for the newest one
  # of a kind; a full id can be typed.
  claude:models)  ! command -v claude >/dev/null 2>&1 || printf 'opus\nsonnet\nhaiku\nfable\n' ;;
  claude:default) claude_default ;;
  claude:valid)   command -v claude >/dev/null 2>&1 ;;        # it takes any label
  claude:worker)  claude_run "$m" "$t" ;;
  claude:events)  claude_run "$m" "$t" " --output-format stream-json --verbose" ;;
  claude:effort)  echo "--effort $m" ;;
  claude:install) echo "curl -fsSL https://claude.ai/install.sh | bash  (the lead, or any role)" ;;

  # ---- unknown harness ---------------------------------------------------
  # Not in ALL_HARNESSES: best-effort so a user-typed CLI still does something
  # sane rather than failing cryptically.
  *:models)  : ;;
  *:default) : ;;
  *:valid)   command -v "$h" >/dev/null 2>&1 ;;
  *:worker)  echo "$h -p $t" ;;
  *:events|*:effort|*:thinks) : ;;
  *:install) echo "(no install hint registered)" ;;
  esac
}

# ---- facet accessors: the names the rest of arkestra calls. Each is a thin
# wrapper so call sites read intentionally and the registry stays the one
# place that knows per-CLI specifics.

# that CLI's own configured active model (empty if it has none)
default_for() { harness_spec "$1" default; }

# effort_flag <cli> [<model>] — for the worker command, with a space in front. A model
# whose name says how hard it thinks ("x:high", "X (High)") is left alone: agy refuses both.
effort_flag() {
  local f
  case "${2:-}" in *:off\'|*:minimal\'|*:low\'|*:medium\'|*:high\'|*:xhigh\'|*:max\'|*\(*\)\') return 0 ;; esac
  [ -z "$EFFORT" ] || { f=$(harness_spec "$1" effort "$EFFORT"); [ -z "$f" ] || printf ' %s' "$f"; }
}

# one callable model id per line, straight from the CLI; nothing invented
list_models_for() { harness_spec "$1" models; }

# is $2 callable for harness $1? An empty model is never valid.
valid_for() { [ -n "${2:-}" ] || return 1; harness_spec "$1" valid "$2"; }

# the headless one-task command for a dispatch (model/task are quoted here, once)
worker_cmd() {
  local harness="$1" model="$2" task="$3" m t
  m=$(shquote "$model"); t=$(shquote "$task")
  harness_spec "$harness" worker "$m" "$t"
}

# "how do I install this CLI" hint (used by install.sh)
install_hint_for() { harness_spec "$1" install; }

# ---- questions to the CLIs. "Which models do you have" takes one or two seconds each
# time, and several roles ask the same. So within a launch each is asked only once, and
# ahead: while the person still answers the questions about the team (ask_ahead).
ANSWERS="" ASKING=""
ask_cli() {
  local f t
  [ -n "$ANSWERS" ] || { "$@" 2>/dev/null; return; }
  f="$ANSWERS/$(printf '%s' "$*" | tr -c 'a-zA-Z0-9' _)"
  if [ ! -f "$f" ]; then t=$(mktemp "$f.XXXXXX"); "$@" > "$t" 2>/dev/null || true; mv -f "$t" "$f"; fi
  cat "$f"
}
ask_ahead() {  # <roles>
  local r h seen=" "
  ANSWERS=$(mktemp -d "${TMPDIR:-/tmp}/arkestra.XXXXXX") || { ANSWERS=""; return 0; }
  trap 'rm -rf "${ANSWERS:-/nonexistent}"' EXIT
  for r in $1; do
    for h in $(harness_for "$r") $(fallbacks_for "$r" | cut -d ' ' -f 1); do
      case "$seen" in *" $h "*) continue ;; esac
      seen="$seen$h "
      ( default_for "$h"; valid_for "$h" x ) >/dev/null 2>&1 </dev/null &
      ASKING="$ASKING $!"
    done
  done
}

# ---- what a worker may not read ---------------------------------------
# A worker runs unsupervised and sends what it reads to its model. One was seen
# searching the transcripts of other agents, so keys, logins, histories and
# transcripts are off limits. Not the agents' whole folders: Grok takes instructions
# and skills from ~/.claude, Codex its own from ~/.codex.
# Codex and Grok have a sandbox that can do it, the others get one (fence).
# ARKESTRA_PRIVATE=show turns it off.
PRIVATE=".ssh .gnupg .aws .azure .kube .config/gcloud .netrc .git-credentials .password-store
  .zsh_history .bash_history .local/share/fish/fish_history
  .claude/projects .claude/file-history .claude/paste-cache .claude/uploads .claude/history.jsonl .claude/.credentials.json
  .codex/sessions .codex/archived_sessions .codex/history.jsonl .codex/auth.json
  .grok/sessions .grok/auth.json .gemini/oauth_creds.json .gemini/tmp
  .gemini/antigravity-cli/conversations .gemini/antigravity-cli/conversation_summaries.db
  .gemini/antigravity-cli/brain .gemini/antigravity-cli/history.jsonl .local/share/opencode
  .pi/agent/sessions .pi/agent/auth.json .omp/.env .omp/agent/.env .omp/agent/sessions .omp/agent/agent.db .reasonix/.env .reasonix/projects
  .dsh/.credentials.yaml .dsh/.env .dsh/sessions .dsh/storages
  .kimi-code/sessions .kimi-code/credentials .kimi-code/oauth .kimi-code/user-history"

# fence <folder> <model> <task> — what goes in front of a CLI that has no sandbox for this, so that it
# and all it starts cannot open private files. <folder> is the CLI's own, which it needs.
# macOS only: Linux would take bubblewrap, which was not tested.
fence() {
  local f part at rest home rules="" free top
  [ "${ARKESTRA_PRIVATE:-hide}" != show ] && [ -x /usr/bin/sandbox-exec ] || return 0
  home=$(real_path "$HOME")
  case "$home" in *[\"\\]*) return 0 ;; esac
  for f in $PRIVATE; do
    case "$f" in "$1"/*|"$1") continue ;; esac
    case "$2:$f" in *bedrock*:.aws|*vertex*:.config/gcloud) continue ;; esac      # such a model logs in there
    # a link anywhere on the way? Looking costs nothing, resolving each path would
    at="$HOME"; rest="$f/"; part=""
    while [ -n "$rest" ]; do
      at="$at/${rest%%/*}"; rest="${rest#*/}"
      if [ -L "$at" ]; then part=$(real_path "$HOME/$f"); break; fi
    done
    rules="$rules (subpath \"${part:-$home/$f}\")"
  done
  # ps has special rights, with which nothing starts in a sandbox; it opens no files. Swift
  # and Xcode bring a sandbox of their own, and one does not start inside another. The task
  # counts too: it may be to start such a project.
  free="(literal \"/bin/ps\")"; top=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
  case "$3$(git -C "$top" ls-files -co --exclude-standard -- '*Package.swift' '*.pbxproj' 2>/dev/null | head -n 1)" in
    *[Ss]wift*|*[Xx]code*|*.pbxproj*) free="$free (literal \"/usr/bin/sandbox-exec\")" ;;
  esac
  rules="(version 1)(allow default)(deny file-read* file-write*$rules)(allow process-exec (with no-sandbox) $free)"
  printf 'sandbox-exec -p %s ' "$(shquote "$rules")"
}

# codex_access — the flags for a Codex worker: write in the workspace, not outside, and
# do not read the above. Permission profiles are new in Codex, so this one is tried
# first (no model is called), with a file it has to hide. If it does not, or the user
# has set up access in Codex's settings, it is the plain sandbox.
codex_access() {
  local plain="-s workspace-write" conf="${CODEX_HOME:-$HOME/.codex}/config.toml"
  local f deny="" flags probe try i=0
  if [ "${ARKESTRA_PRIVATE:-hide}" = show ] \
     || grep -qE '^[[:space:]]*(\[?sandbox_workspace_write|\[?permissions|default_permissions)' "$conf" 2>/dev/null
  then echo "$plain"; return 0; fi
  case "$HOME" in *[\"\\]*) echo "$plain"; return 0 ;; esac      # would need escaping
  probe=$(mktemp "${TMPDIR:-/tmp}/arkestra.XXXXXX") || { echo "$plain"; return 0; }
  echo open > "$probe"
  for f in $PRIVATE; do deny="$deny\"$HOME/$f\"=\"deny\","; done
  deny="${deny%,}"
  flags="-c 'default_permissions=\"arkestra\"' -c 'permissions.arkestra.extends=\":workspace\"' -c"
  try=$(shquote "permissions.arkestra.filesystem={$deny,\"$probe\"=\"deny\"}")
  # shellcheck disable=SC2016  # $0 is for the sh in the sandbox
  try="codex sandbox $flags $try sh -c $(shquote 'cat "$0" 2>/dev/null || echo hidden') $(shquote "$probe")"
  eval "exec $try" > "$probe.out" 2>/dev/null </dev/null &
  while kill -0 "$!" 2>/dev/null && [ "$i" -lt 50 ]; do i=$((i+1)); sleep 0.1; done     # 0.03s, if it works
  kill "$!" 2>/dev/null || true
  if [ "$(cat "$probe.out")" = hidden ]
  then printf '%s %s\n' "$flags" "$(shquote "permissions.arkestra.filesystem={$deny}")"
  else echo "$plain"; fi
  rm -f "$probe" "$probe.out"
}

# codex_commits — for the Git Operator. Codex keeps .git closed even where it may write, and the
# network too, so it could neither commit nor push. A worktree has a folder of its own in
# there, which is closed separately.
codex_commits() {
  [ -n "${COMMITS:-}" ] || return 0
  local own all
  own=$(git rev-parse --absolute-git-dir 2>/dev/null) && all=$(cd "$(git rev-parse --git-common-dir)" && pwd -P) || return 0
  printf ' --add-dir %s' "$(shquote "$all")"
  [ "$own" = "$all" ] || printf ' --add-dir %s' "$(shquote "$own")"
  printf " -c 'sandbox_workspace_write.network_access=true'"
}

# codex_never — nobody can answer, so it should not ask, but do without. Until 0.170 that was
# what "codex exec" did by itself. What the user has set up about approvals stays.
codex_never() {
  grep -qE '^[[:space:]]*approval' "${CODEX_HOME:-$HOME/.codex}/config.toml" 2>/dev/null || printf " -c 'approval_policy=\"never\"'"
}

# grok_profile_drop — take our profile out of Grok's settings again (uninstall)
grok_profile_drop() {
  local f="${GROK_HOME:-$HOME/.grok}/sandbox.toml" rest
  grep -q '^# arkestra: keeps' "$f" 2>/dev/null || return 1
  rest=$(sed '/^# arkestra: keeps/,/^# arkestra: end/d' "$f")
  if [ -n "$rest" ]; then printf '%s\n' "$rest" > "$f"; else rm -f "$f"; fi
}

# grok_access — the same for Grok, which takes a profile only from its own settings
# folder, so ours is kept there. It changes nothing else about what Grok may do: its
# stricter profiles also block the caches that npm or go build in.
# macOS only: on Linux it needs bubblewrap and is untested. A sandbox the user has
# chosen for Grok stays.
grok_access() {
  local dir="${GROK_HOME:-$HOME/.grok}" f have want
  [ "${ARKESTRA_PRIVATE:-hide}" != show ] && [ -z "${GROK_SANDBOX:-}" ] \
    && [ "$(uname -s)" = Darwin ] && [ -d "$dir" ] || return 0
  if awk '/^[[:space:]]*\[/{s=/^[[:space:]]*\[sandbox\]/} s && /^[[:space:]]*profile[[:space:]]*=/{f=1} END{exit !f}' "$dir/config.toml" 2>/dev/null
  then return 0; fi
  grok --help 2>/dev/null | grep -q -- '--sandbox' || return 0
  want=$(
    printf '# arkestra: keeps its Grok workers out of private files. Written by arkestra; do not edit.\n'
    printf '[profiles.arkestra]\nextends = "devbox"\ndeny = ['
    for f in $PRIVATE; do [ "${f#.grok/}" != "$f" ] || printf '"~/%s", ' "$f"; done
    printf ']\n# arkestra: end'
  )
  f="$dir/sandbox.toml"
  have=$(sed -n '/^# arkestra: keeps/,/^# arkestra: end/p' "$f" 2>/dev/null || true)
  if [ "$have" != "$want" ]; then
    [ -n "$have" ] || printf "  ${GRAY}note: adding the profile 'arkestra' to %s, so that Grok workers cannot read private files${NC}\n" "$f" >&2
    grok_profile_drop || true
    { [ ! -s "$f" ] || echo; printf '%s\n' "$want"; } >> "$f" 2>/dev/null || return 0
  fi
  printf ' --sandbox arkestra'
}

# ---- multi-line default-model helpers (facets above delegate here) ----

# opencode's ACTIVE model = recent[0] in its state file (what the TUI launches
# with), NOT opencode.jsonc's "model" (a stale profile). Fall back to jsonc.
opencode_default() {
  local mj="${XDG_STATE_HOME:-$HOME/.local/state}/opencode/model.json"
  if [ -f "$mj" ]; then
    sed -E 's/.*"recent":\[\{"providerID":"([^"]+)","modelID":"([^"]+)".*/\1\/\2/' "$mj" 2>/dev/null | head -1
  else
    grep -iE '"model"[[:space:]]*:' "$HOME/.config/opencode/opencode.jsonc" 2>/dev/null \
      | head -1 | sed -E 's/.*"model"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/'
  fi
}

# opencode_flags — since version 2 the work is done by a background service that all opencode
# windows share. It goes on after the worker is gone, so ours gets a server of its own.
# Version 2 also has a new name for "do not ask".
opencode_flags() {
  local help; help=$(opencode run --help 2>/dev/null </dev/null || true)
  case "$help" in *--standalone*) printf ' --standalone' ;; esac
  case "$help" in *"--auto "*) printf ' --auto' ;; *) printf ' --dangerously-skip-permissions' ;; esac
}

omp_run() {  # <model> <task> [<more options>]
  printf '%somp -p%s --no-session --no-title --auto-approve --config %s --model %s%s -- %s\n' \
    "$(fence .omp "$1" "$2")" "${3:-}" "$(shquote "$(self_dir)/omp.yml")" "$1" "$(effort_flag omp "$1")" "$2"
}

dsh_run() {  # <model> <task> [<more options>]
  local go=""
  # dsh knows OpenCode Go, but not that it should use it. What the user has set up goes first.
  case "$1" in "'opencode-go/"*) grep -qs 'opencode-go' "${DSH_HOME:-$HOME/.dsh}/profiles/headless/cordis.patch.yml" || go="ARKESTRA_DSH_GO=1 " ;; esac
  printf '%sARKESTRA_DSH_MODEL=%s ARKESTRA_DSH_EFFORT=%s %sdsh headless --patch %s --permission-mode danger-full-access%s -- %s\n' \
    "$go" "$1" "$(effort_flag dsh "$1" | tr -d ' ')" "$(fence .dsh "$1" "$2")" "$(shquote "$(self_dir)/dsh.yml")" "${3:-}" "$2"
}

# claude_run <model> <task> [<more options>] — with "auto" a second model judges what is safe
# to run. What it would ask about is refused, and Claude is told that nobody can answer.
#   - No MCP servers: they include the mail, calendar and files that somebody connected to
#     their Claude account.
#   - Nothing in the background: the run would end before it does. arkestra has limits of
#     its own, so a command may take longer than Claude's two minutes.
#   - No saved session, so that old ones can stay closed to it (see PRIVATE).
claude_run() {
  local none="" box f
  case "$(claude --help 2>/dev/null </dev/null || true)" in *--permission-prompts*) none=" --permission-prompts none" ;; esac
  # Claude's own sandbox does not start inside another, and then no command would run at all
  box=$(fence .claude/.credentials.json "$1" "$2")
  for f in "$HOME/.claude/settings.json" .claude/settings.json .claude/settings.local.json; do
    if [ -f "$f" ] && tr -d ' \t\r\n' < "$f" | grep -q '"sandbox":{.*"enabled":true'; then box=""; fi
  done
  printf 'CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1 BASH_DEFAULT_TIMEOUT_MS=600000 %sclaude -p --model %s --permission-mode auto%s%s --strict-mcp-config --no-session-persistence%s -- %s\n' \
    "$box" "$1" "$none" "$(effort_flag claude)" "${3:-}" "$2"
}
# "default" is a name that Claude knows: what the account is set to
claude_default() {
  local m; m=$(sed -E -n 's/^[[:space:]]*"model"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' "$HOME/.claude/settings.json" 2>/dev/null | head -1)
  echo "${m:-default}"
}

# agy stores no user default, but logs the selected model label on each run.
# Read the newest cli log; fall back to "agy default".
# "agy default" stands for whatever agy is set to. It is no name that agy knows.
agy_model() { [ "$1" = "'agy default'" ] || printf ' --model %s' "$1"; effort_flag agy "$1"; }
agy_default() {
  local log; log=$(ls -t "$HOME/.gemini/antigravity-cli/log/"cli-*.log 2>/dev/null | head -1)
  if [ -n "$log" ]; then
    local m; m=$(grep -oE 'selected model override to backend: label="[^"]+"' "$log" 2>/dev/null \
      | tail -1 | sed -E 's/.*label="([^"]+)".*/\1/')
    [ -n "$m" ] && { echo "$m"; return; }
  fi
  echo "agy default"
}

# pi's configured default provider/model from ~/.pi/agent/settings.json
pi_default() {
  local s="$HOME/.pi/agent/settings.json"
  [ -f "$s" ] || { ask_cli pi --list-models | sed -n '2p' | awk '{print $1"/"$2}'; return; }
  local prov mdl
  prov=$(sed -E -n 's/.*"defaultProvider"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' "$s" | head -1)
  mdl=$(sed -E -n 's/.*"defaultModel"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' "$s" | head -1)
  [ -n "$mdl" ] || { ask_cli pi --list-models | sed -n '2p' | awk '{print $1"/"$2}'; return; }
  if [ -n "$prov" ]; then echo "$prov/$mdl"; else echo "$mdl"; fi
}

# ---- banner_for: a compact, fancy idle banner for a worker pane (no echoed cmd).
# Printed by spawn() via a cleared line so only the banner shows, not the command.
banner_for() {
  local role="$1" harness="$2" model="$3"
  printf '\033[38;5;8m┌─ \033[38;5;4m%s\033[38;5;8m · \033[38;5;6m%s\033[38;5;8m · %s\n│  \033[38;5;3midle\033[38;5;8m · orchestrator dispatches here\n└─\033[0m\n' \
    "$(role_name "$role")" "$harness" "$model"
}

# ---- run_banner: a styled header printed in the pane right before a dispatched
# task runs, so a human scanning panes instantly sees WHO is reasoning about WHAT.
# This is arkestra's own chrome (we own/style it); the worker's native output
# follows below it, in the CLI's own colors (preserved via the PTY wrapper). The
# task is truncated to one tidy line.
run_banner_for() {
  local role="$1" harness="$2" model="$3" task="$4"
  local t; t=$(printf '%s' "$task" | tr '\n' ' ' | clip 72)
  printf '\033[38;5;8m╭─ \033[1;38;5;2m▶ %s\033[0;38;5;8m · \033[38;5;6m%s\033[38;5;8m · %s\n│  \033[38;5;7m%s\033[38;5;8m\n╰─\033[0m\n' \
    "$(role_name "$role")" "$harness" "$model" "$t"
}

# ---- pty_wrap: emit a command that runs $1 (a shell command STRING) under a
# pseudo-TTY via script(1), teeing the raw typescript to $2. The PTY makes each
# CLI think it's interactive, so it keeps its native COLORS/formatting in the pane
# instead of falling back to the de-colored "piped" mode. script's flags differ by
# OS (BSD vs util-linux), so we branch. Exit code of the inner command propagates.
#   $1 = command string   $2 = raw-typescript file path (already shquoted by caller)
pty_wrap() {
  local cmd="$1" rawfile="$2"
  case "$(uname -s)" in
    Darwin|*BSD) echo "script -q $rawfile bash -c $(shquote "$cmd")" ;;   # BSD: file then command
    *)           echo "script -q -e -c $(shquote "$cmd") $rawfile" ;;     # util-linux: -e returns child code, -c command, file last
  esac
}
