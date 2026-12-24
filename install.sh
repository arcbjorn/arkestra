#!/usr/bin/env bash
#
# arkestra install - cross-platform dependency check/setup (macOS + Arch Linux).
#
# arkestra itself is a single POSIX-ish bash script; "install" means: confirm
# the runtime deps are present and offer to install the ones a package manager
# can provide. The agent CLIs (claude/codex/opencode/pi/agy/dsh/grok/kimi) are installed
# out-of-band (npm/curl per their own docs) -- we only check + point you at them.
#
# bash 3.2 safe (macOS default bash). No associative arrays, no `\s`, no GNU-isms.
set -eu

RED='\033[38;5;1m'; GREEN='\033[38;5;2m'; YELLOW='\033[38;5;3m'
BLUE='\033[38;5;4m'; GRAY='\033[38;5;8m'; NC='\033[0m'
# %b, not %s: some messages carry a color of their own
ok()   { printf "  ${GREEN}ok${NC}    %b\n" "$*"; }
miss() { printf "  ${RED}miss${NC}  %b\n" "$*"; }
note() { printf "  ${YELLOW}note${NC}  %b\n" "$*"; }

CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/arkestra"

# How arkestra finds Rex, and its HARNESS REGISTRY of worker CLIs, come from
# arkestra.sh itself (sourced, not executed — a BASH_SOURCE guard keeps main from
# running), so what is checked here cannot drift from what a launch really does.
. "$(cd "$(dirname "$0")" && pwd)/arkestra.sh"

# ---- uninstall: remove arkestra's OWN files only (not the agent CLIs, not the
# submodule). Running teams are left alone: they may hold agent work, and
# `arkestra stop` is what checks for that. ----
if [ "${1:-}" = "--uninstall" ]; then
  printf "${BLUE}arkestra uninstall${NC} — removing arkestra's own files.\n"
  if [ -n "$(tmux_teams)" ]; then
    note "teams are still running in tmux — end them with 'arkestra stop'."
  fi
  if grok_profile_drop; then ok "removed the profile 'arkestra' from Grok's sandbox.toml"; fi
  # The list of Rex sessions that are ours.
  STATE_DIR="${REX_STATE%/rex}"
  if [ -d "$STATE_DIR" ]; then
    rex_look
    if [ -n "$REX_ENDPOINT" ] && [ -n "$(rex_teams)" ]; then
      note "teams are still running in Rex — end them with 'arkestra stop', then uninstall again."
    else rm -rf "${STATE_DIR:?}" && ok "removed $STATE_DIR"; fi
  fi
  if [ -d "$CONF_DIR" ]; then
    printf "  remove config dir %s ? [y/N] " "$CONF_DIR"; read -r a || true
    case "$a" in y|Y|yes) rm -rf "$CONF_DIR" && ok "removed $CONF_DIR" ;; *) note "kept $CONF_DIR" ;; esac
  else
    note "no config dir at $CONF_DIR"
  fi
  # remove the standalone symlinks if they point back at this repo's arkestra.sh
  SELF="$(cd "$(dirname "$0")" && pwd)/arkestra.sh"
  BIN_DIR="${XDG_BIN_HOME:-$HOME/.local/bin}"
  for name in arkestra ark; do
    link="$BIN_DIR/$name"
    if [ -L "$link" ] && [ "$(readlink "$link")" = "$SELF" ]; then
      rm -f "$link" && ok "removed $link"
    fi
  done
  note "agent CLIs (claude/codex/opencode/pi/agy) left untouched — uninstall those via their own tools."
  note "the arkestra repo/submodule itself is left in place — remove it via git if you want."
  printf "${GREEN}done.${NC}\n"
  exit 0
fi

# ---- detect platform + package manager ----
OS="$(uname -s)"
PM=""; PM_INSTALL=""
case "$OS" in
  Darwin)
    PLATFORM="macOS"
    if command -v brew >/dev/null 2>&1; then PM="brew"; PM_INSTALL="brew install"; fi ;;
  Linux)
    PLATFORM="Linux"
    if   command -v pacman >/dev/null 2>&1; then PM="pacman"; PM_INSTALL="sudo pacman -S --needed";
    elif command -v apt-get >/dev/null 2>&1; then PM="apt";    PM_INSTALL="sudo apt-get install -y";
    elif command -v dnf >/dev/null 2>&1;     then PM="dnf";    PM_INSTALL="sudo dnf install -y"; fi
    # is this Arch specifically?
    [ -f /etc/arch-release ] && PLATFORM="Arch Linux" ;;
  *) PLATFORM="$OS" ;;
esac

printf "${BLUE}arkestra install${NC}  platform: %s  package manager: %s\n\n" \
  "$PLATFORM" "${PM:-none found}"

# ---- multiplexer: Rex is preferred, tmux is the fallback. One is enough. ----
HAVE_REX=0
if rex_detect; then ok "rex (server running) — teams launch in Rex"; HAVE_REX=1
elif [ -n "$REX_BIN" ]; then note "rex is installed, but $REX_WHY — teams launch in tmux until that changes"
else note "rex not found ${GRAY}-> https://www.superlogical.com/rex${NC} (preferred; tmux is used without it)"; fi

# ---- system deps a package manager CAN provide ----
# tmux, and script(1) which gives tmux workers a pseudo-terminal, are only
# required when Rex is not usable.
SYS_MISSING=""
for dep in git tmux script; do
  if command -v "$dep" >/dev/null 2>&1; then
    case "$dep" in
      tmux)   ver="$(tmux -V 2>/dev/null)" ;;
      script) ver="ptty wrapper" ;;   # BSD script has no --version; just confirm presence
      *)      ver="$($dep --version 2>/dev/null | head -1)" ;;
    esac
    ok "$dep ($ver)"
  elif [ "$HAVE_REX" = 1 ] && [ "$dep" != git ]; then
    note "$dep not found (optional: only used when Rex is not running)"
  else miss "$dep"; SYS_MISSING="$SYS_MISSING $dep"; fi
done

if command -v jq >/dev/null 2>&1; then ok "jq ($(jq --version 2>/dev/null))"
else note "jq not found (optional: shows what Codex and Grok workers do, step by step)"; fi

# ---- agent CLIs: checked, not auto-installed (each has its own installer) ----
# Adding a harness to the registry in arkestra.sh makes it show up here.
printf "\n${BLUE}agent CLIs${NC} (install via their own docs if missing):\n"
check_cli() {  # name  hint
  if command -v "$1" >/dev/null 2>&1; then ok "$1"; else miss "$1  ${GRAY}-> $2${NC}"; fi
}
# claude is not a worker harness (it orchestrates), so it is checked explicitly.
check_cli claude "https://docs.claude.com/claude-code  (default orchestrator)"
for h in $ALL_HARNESSES; do
  check_cli "$h" "$(install_hint_for "$h")"
done

# ---- offer to install the system deps via the detected PM ----
if [ -n "$SYS_MISSING" ]; then
  printf "\n${YELLOW}missing system deps:${NC}%s\n" "$SYS_MISSING"
  if [ -n "$PM_INSTALL" ]; then
    printf "  install with: ${BLUE}%s%s${NC}\n" "$PM_INSTALL" "$SYS_MISSING"
    printf "  run it now? [y/N] "
    read -r ans || true
    case "$ans" in y|Y|yes) $PM_INSTALL $SYS_MISSING ;; *) note "skipped; install them yourself." ;; esac
  else
    case "$OS" in
      Darwin) note "no Homebrew found. Install it: https://brew.sh, then: brew install$SYS_MISSING" ;;
      *)      note "no supported package manager found; install$SYS_MISSING via your distro." ;;
    esac
  fi
else
  printf "\n${GREEN}all system deps present.${NC}\n"
fi

# ---- bash version note (macOS ships 3.2; the script is 3.2-safe) ----
bv="${BASH_VERSION:-unknown}"
case "$bv" in
  3.*) note "system bash is $bv (macOS default) - arkestra is written to run on it." ;;
esac

# ---- config dir ----
mkdir -p "$CONF_DIR"
ok "config dir: $CONF_DIR"

# ---- commands: symlink `arkestra` + `ark` into ~/.local/bin (the XDG user bin
# dir). Both point at this script; the name you type is what its help and the
# orchestrator brief print. If an `arkestra` is ALREADY on PATH from somewhere
# other than the symlink we'd create, a wrapper already provides it — skip.
BIN_DIR="${XDG_BIN_HOME:-$HOME/.local/bin}"
SELF="$(cd "$(dirname "$0")" && pwd)/arkestra.sh"
printf "\n${BLUE}commands${NC}\n"
existing="$(command -v arkestra 2>/dev/null || true)"
if [ -n "$existing" ] && [ "$existing" != "$BIN_DIR/arkestra" ]; then
  note "'arkestra' is already on PATH ($existing) — no symlinks created."
else
  mkdir -p "$BIN_DIR"
  for name in arkestra ark; do
    ln -sf "$SELF" "$BIN_DIR/$name" && ok "linked $BIN_DIR/$name -> arkestra"
  done
  case ":$PATH:" in
    *":$BIN_DIR:"*) : ;;
    *) note "$BIN_DIR is not on your PATH — add it: export PATH=\"$BIN_DIR:\$PATH\"" ;;
  esac
fi

printf "\n${GREEN}done.${NC} launch with ${BLUE}arkestra${NC} (or ${BLUE}ark${NC}); set defaults with ${BLUE}arkestra set <role>${NC}\n"
