# shellcheck shell=bash
# =====================================================================
# FINISHING: look, ask, then do.
# =====================================================================
# With a team go its worktree and its branch, by `worktree remove --force` and `branch -D`:
# precisely the flags that override git's "you still have work here" refusals. Run blind,
# that silently destroys agent output: what is not committed is UNRECOVERABLE (never in
# the object store, no reflog), and commits that no branch names survive only until gc.
#
# So these are separate:
#
#   cleanup_plan     looks, and says what WOULD go and what of it is saved nowhere else.
#                    Deletes nothing and asks nothing, which is what makes it testable.
#   finish_ask       shows that, and asks what should become of it: before the team is ended,
#                    so that it can go on.
#   finish_do        does what was chosen, after looking once more: a worker may have
#                    written something in its last moment.
#   cleanup_execute  deletes exactly what the plan that it is handed lists.

# cleanup_plan <root> <workspace> <keep_out> — one tab-separated record per line:
#
#   WORKTREE <path>   clean | dirty:<n> | unknown     # files that are not committed
#   IGNORED  <path>   files:<n>                       # files that git ignores
#   COMMITS  <path>   detached:<n>                    # commits that no branch has
#   INSIDE   <path>   worktrees:<n>                   # somebody else's worktrees in there
#   BRANCH   <name>   merged | unmerged
#   OUTDIR   <path>   present                         # .agent-out, for a team in the checkout
cleanup_plan() {
  local root="$1" ws="$2" keep_out="${3:-0}" n br
  [ -n "$root" ] && [ -n "$ws" ] && [ -d "$ws" ] || return 0
  if [ "$ws" = "$root" ]; then
    if [ "$keep_out" = 0 ] && [ -d "$ws/.agent-out" ]; then printf 'OUTDIR\t%s\tpresent\n' "$ws/.agent-out"; fi
    return 0
  fi
  own_tree "$ws" || return 0
  n=$(trees_inside "$root" "$ws" | grep -c . || true)
  [ "$n" = 0 ] || printf 'INSIDE\t%s\tworktrees:%s\n' "$ws" "$n"
  # Ask for new files explicitly: with status.showUntrackedFiles=no, which many
  # set for speed, git would not mention the very files that cannot be restored.
  # And if git cannot answer, that is no proof that there is nothing.
  if ! tree_top "$ws" || ! n=$(git -C "$ws" status --porcelain --untracked-files=normal --ignore-submodules=none 2>/dev/null); then
    printf 'WORKTREE\t%s\tunknown\n' "$ws"
  else
    n=$(printf '%s\n' "$n" | grep -c . || true)
    if [ "$n" -gt 0 ]; then printf 'WORKTREE\t%s\tdirty:%s\n' "$ws" "$n"; else printf 'WORKTREE\t%s\tclean\n' "$ws"; fi
    n=$(ignored_in "$ws" "$root" | grep -c . || true)
    [ "$n" = 0 ] || printf 'IGNORED\t%s\tfiles:%s\n' "$ws" "$n"
    if ! git -C "$ws" symbolic-ref -q HEAD >/dev/null; then
      n=$(git -C "$ws" rev-list --count HEAD --not --branches --remotes --tags 2>/dev/null || echo 1)
      [ "$n" = 0 ] || printf 'COMMITS\t%s\tdetached:%s\n' "$ws" "$n"
    fi
  fi
  br=$(tree_branch "$ws")
  git -C "$root" show-ref -q --verify "refs/heads/$br" || return 0
  if branch_saved "$root" "$br" "$(tree_field "$ws" base)"; then printf 'BRANCH\t%s\tmerged\n' "$br"
  else printf 'BRANCH\t%s\tunmerged\n' "$br"; fi
}

# trees_inside <repo> <folder> — other worktrees below that folder. Git deletes them along
# with it, without a word.
trees_inside() {
  local d
  git -C "$1" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p' | while IFS= read -r d; do
    case "$d" in "$2"/*) [ ! -d "$d" ] || printf '%s\n' "$d" ;; esac
  done
}

# ignored_in <workspace> <main checkout> — the files there that git ignores, and so does not
# mention, but that would be lost: not what an install or a build makes again, and not what is
# the same in the main checkout (see bring_along).
ignored_in() {
  local e f
  git -C "$1" status --porcelain -z --ignored=matching --untracked-files=normal 2>/dev/null | while IFS= read -r -d '' e; do
    case "$e" in '!! '*) f="${e#???}"; e="${f%/}" ;; *) continue ;; esac
    case "$f" in .agent-out/|.worktrees/|.claude/settings.local.json) continue ;; esac
    case "${e##*/}" in
      node_modules|bower_components|.venv|venv|__pycache__|*.pyc|*.egg-info|.tox|.pytest_cache|.mypy_cache|.ruff_cache|\
      target|dist|build|.build|_build|deps|DerivedData|*.o|*.tsbuildinfo|.gradle|.terraform|.direnv|\
      .next|.nuxt|.svelte-kit|.turbo|.vite|.parcel-cache|.cache|coverage|.nyc_output|.DS_Store) continue ;;
    esac
    if [ -e "$2/$f" ] && diff -rq "$1/$f" "$2/$f" >/dev/null 2>&1; then continue; fi
    printf '%s\n' "$f"
  done
}

# branch_saved <repo> <branch> <base> — is its work anywhere else, so that the branch can go?
# On any other branch, not only on master: a team starts from whatever was checked out. Or on
# a remote. Or on the one it was made from, but with other commits.
branch_saved() {
  local to
  [ -z "$(git -C "$1" for-each-ref --contains "refs/heads/$2" --format='%(refname)' refs/heads refs/remotes refs/tags 2>/dev/null \
    | grep -v '^refs/heads/agents/' || true)" ] || return 0
  for to in "${3:-HEAD}" "${3:-HEAD}@{upstream}"; do
    if git -C "$1" rev-parse -q --verify "$to^{commit}" >/dev/null 2>&1 && same_changes "$1" "$2" "$to"; then return 0; fi
  done
  return 1
}

# same_changes <repo> <branch> <other> — are the changes of the branch on the other one, as
# after "rebase and merge" (commit by commit) or "squash and merge" (all in one)?
same_changes() {
  local from one all
  from=$(git -C "$1" merge-base "$2" "$3" 2>/dev/null) || return 1
  # "-" is a commit that the other one has as well. Nothing is said about merges, which may hold
  # changes of their own.
  all=$(git -C "$1" cherry "$3" "$2" 2>/dev/null) || return 1
  if [ -n "$all" ] && [ "$(git -C "$1" rev-list --merges --count "$from..$2")" = 0 ] \
     && ! printf '%s\n' "$all" | grep -q '^+'; then return 0; fi
  # one commit with all of it, only to compare: nothing points to it, so git drops it some day
  one=$(GIT_AUTHOR_NAME=arkestra GIT_AUTHOR_EMAIL=arkestra GIT_COMMITTER_NAME=arkestra GIT_COMMITTER_EMAIL=arkestra \
    git -C "$1" commit-tree "$2^{tree}" -p "$from" -m compare 2>/dev/null) || return 1
  case "$(git -C "$1" cherry "$3" "$one" 2>/dev/null)" in -*) return 0 ;; *) return 1 ;; esac
}

# plan_at_risk <plan> — succeed if the plan would destroy unsaved work.
# .agent-out never counts: it is arkestra's own scratch, rebuilt every launch.
# The tab has to be a real one: BSD grep reads \t as a tab, GNU grep as a plain
# "t", and a check that never matches here deletes unsaved work without asking.
plan_at_risk() {
  printf '%s\n' "$1" | grep -qE "$(printf '\t')((dirty|files|detached|worktrees):[0-9]+|unknown|unmerged)\$"
}

# plan_render <plan> <root> — what of it is saved nowhere else, for a person. Only called when
# there is something.
plan_render() {
  local kind path status ws base t; t=$(printf '\t')
  ws=$(printf '%s\n' "$1" | awk -F '\t' '$1=="WORKTREE"{print $2}')
  printf '%s\n' "$1" | while IFS="$t" read -r kind path status; do
    case "$status" in
      unmerged) base=$(tree_field "$ws" base); base=${base:-$(git -C "$2" symbolic-ref -q --short HEAD || echo HEAD)}
        local new; new=$(git -C "$2" log --format='%h %s' "$base..$path" 2>/dev/null || true)
        printf "    ${RED}!${NC} %s on %s\n" "$(count_of "$(printf '%s\n' "$new" | grep -c . || true)" commit)" "$path" >&2
        printf '%s\n' "$new" | head -5 | clip 90 | sed 's/^/        /' >&2
        [ "$(printf '%s\n' "$new" | grep -c . || true)" -le 5 ] || printf "        …\n" >&2 ;;
      dirty:*) printf "    ${RED}!${NC} %s not committed: %s\n" "$(count_of "${status#*:}" file)" \
        "$(git -C "$path" status --porcelain --untracked-files=normal 2>/dev/null | cut -c 4- | some_of)" >&2 ;;
      files:*) printf "    ${RED}!${NC} %s that git ignores: %s\n" "$(count_of "${status#*:}" file)" "$(ignored_in "$path" "$2" | some_of)" >&2 ;;
      detached:*) printf "    ${RED}!${NC} %s on no branch (a detached HEAD)\n" "$(count_of "${status#*:}" commit)" >&2 ;;
      worktrees:*) printf "    ${RED}!${NC} %s of somebody else in there: %s\n" "$(count_of "${status#*:}" worktree)" \
        "$(trees_inside "$2" "$path" | sed "s|^$path/||" | some_of)" >&2 ;;
      unknown) printf "    ${RED}!${NC} git cannot tell what is in it\n" >&2 ;;
    esac
  done
}

# finish_ask <root> <workspace> <owned> <keep_out> <yes> <runs> — what should become of what the
# team made? Sets PLAN, and in DECISION what to do about it:
#   remove   it goes: nothing in it is lost, or the user said so
#   merge    its commits go to the branch it was made from; then what is saved goes
#   branch   the worktree goes, its branch stays
#   keep     all of it stays
#   cancel   nothing happens, and the team goes on
# owned=1: .agent-out is still this team's own, and not that of a later one.
PLAN="" DECISION=""
finish_ask() {
  local root="$1" ws="$2" opts="" pick br base rest=""
  PLAN="" DECISION=remove
  if [ "$ws" = "$root" ]; then
    if [ "$3" = 1 ]; then PLAN=$(cleanup_plan "$root" "$ws" "$4"); fi
    return 0
  fi
  if [ "$4" = 1 ]; then DECISION=keep; return 0; fi
  PLAN=$(cleanup_plan "$root" "$ws" 0)
  # what a worktree of somebody else holds is not ours to delete, whatever the user said about this one
  case "$PLAN" in INSIDE*) DECISION=keep ;; *) [ "$5" != 1 ] || return 0 ;; esac
  if plan_at_risk "$PLAN"; then
    printf "\n  ${YELLOW}⚠${NC} ${B}%s${NC} has something that is saved nowhere else:\n" ".worktrees/${ws##*/}" >&2
    plan_render "$PLAN" "$root"
    can_ask || DECISION=keep
  elif [ "$6" = 1 ] || ! can_ask; then return 0
  else
    printf "\n  ${B}%s${NC} was left by a team that no longer runs. All in it is saved elsewhere.\n" ".worktrees/${ws##*/}" >&2
  fi
  [ "$DECISION" != keep ] || return 0

  br=$(tree_branch "$ws"); base=$(tree_field "$ws" base)
  case "$PLAN" in *dirty:*|*files:*|*detached:*|*unknown*) rest=1 ;; esac
  case "$PLAN" in *unmerged*)
    if [ "$(git -C "$ws" symbolic-ref -q --short HEAD 2>/dev/null || true)" = "$br" ] && [ -n "$base" ] \
       && git -C "$root" show-ref -q --verify "refs/heads/$base"; then
      opts=$(printf 'merge %s into %s%s' "$br" "$base" "${rest:+  (the rest stays in the worktree)}")
    fi
    case "$PLAN" in *dirty:*|*detached:*|*unknown*) : ;;
      *) opts=$(printf '%s\nkeep the branch %s, delete the worktree' "$opts" "$br") ;; esac ;;
  esac
  if plan_at_risk "$PLAN"; then opts=$(printf '%s\nkeep all of it\ndelete all of it' "$opts")
  else opts=$(printf 'delete it\nkeep it'); fi
  opts=$(printf '%s\ncancel%s' "$opts" "$([ "$6" != 1 ] || echo ', the team goes on')")
  pick=$(ui_choose "what should become of it?" "$(printf '%s\n' "$opts" | sed '/^$/d')")
  case "$pick" in
    merge*) DECISION=merge ;;
    "keep the branch"*) DECISION=branch ;;
    keep*) DECISION=keep ;;
    "delete it") : ;;
    delete*) confirm_destructive "delete this work for good?" || DECISION=cancel ;;
    *) DECISION=cancel ;;
  esac
}

# finish_do <root> <workspace> <plan> <decision> <yes>
finish_do() {
  local root="$1" ws="$2" plan="$3" now own name=".worktrees/${2##*/}"
  if [ "$ws" = "$root" ]; then cleanup_execute "$root" "$plan"; return 0; fi
  [ -d "$ws" ] || return 0
  cd "$root" 2>/dev/null || cd /      # we may be in the folder that goes
  if [ "$4" = merge ]; then
    merge_tree "$ws" || { kept_tree "$ws"; return 0; }
  fi
  now=$(cleanup_plan "$root" "$ws" 0)
  case "$4" in
    keep) kept_tree "$ws"; return 0 ;;
    merge) if plan_at_risk "$now"; then kept_tree "$ws"; return 0; fi ;;
    *) if [ "$now" != "$plan" ] && [ "$5" != 1 ] && plan_at_risk "$now"; then
         ui_err "something was still written in $name while the team ended, so nothing was deleted"
         kept_tree "$ws"; return 0
       fi ;;
  esac
  own=$(git -C "$ws" symbolic-ref -q --short HEAD 2>/dev/null || true)
  [ "$4" != branch ] || now=$(printf '%s\n' "$now" | grep '^WORKTREE')
  cleanup_execute "$root" "$now"
  [ ! -d "$ws" ] || return 0
  if [ "$4" = branch ]; then ui_ok "removed $name; its work is on the branch $(printf '%s\n' "$plan" | awk -F '\t' '$1=="BRANCH"{print $2}')"
  elif [ -n "$own" ] && git -C "$root" show-ref -q --verify "refs/heads/$own"; then ui_ok "removed $name; its work is on the branch $own"
  else ui_ok "removed $name and its branch"; fi
}
kept_tree() {
  printf "  ${GRAY}kept %s, with its branch.${NC}\n    ${DIM}in that folder: %s restore goes on with it, %s stop finishes it${NC}\n" \
    ".worktrees/${1##*/}" "$INVOKE" "$INVOKE" >&2
}

# cleanup_execute <repo> <plan> — delete exactly what the plan lists, and nothing that it does
# not know to be ours.
cleanup_execute() {
  local repo="$1" plan="$2" kind path status said
  printf '%s\n' "$plan" | while IFS="$(printf '\t')" read -r kind path status; do
    case "$kind" in
      WORKTREE) said=$(git -C "$repo" worktree remove --force "$path" 2>&1) \
                  || ui_err "git could not remove $path: $(printf '%s\n' "$said" | tail -1)" ;;
      BRANCH)   git -C "$repo" branch -D "$path" >/dev/null 2>&1 || true ;;
      OUTDIR)   rm -rf "$path" && printf "  ${GRAY}cleared %s${NC}\n" "$path" >&2 ;;
    esac
  done
  # Tidy up after the worktree removals: prune stale admin entries and drop the
  # container dir when it is empty (rmdir refuses a non-empty one, which is the
  # behavior we want — a worktree we did not create must survive).
  git -C "$repo" worktree prune 2>/dev/null || true
  rmdir "$repo/.worktrees" 2>/dev/null || true
}

# cleanup_team <root> <workspace> <owned> <keep_out> <yes> — both in one, for a team that is gone
cleanup_team() {
  [ -n "$2" ] && [ -d "$2" ] || return 0
  finish_ask "$1" "$2" "$3" "$4" "$5" 1
  [ "$DECISION" = cancel ] || finish_do "$1" "$2" "$PLAN" "$DECISION" "$5"
}

# confirm_destructive <question> — y/N, defaulting to NO. Without a tty (a
# script, a hook, CI) it answers NO: an unattended run must never be the thing
# that deletes someone's work. `arkestra stop --yes` is the explicit opt-out.
confirm_destructive() {
  can_ask || return 1
  if [ "$HAS_GUM" = 1 ]; then
    # gum starts on the first button unless told otherwise, and Enter would delete
    gum confirm "$1" --affirmative="Delete" --negative="Keep" --default=false \
      --selected.background="7" --selected.foreground="0" && return 0
    return 1
  fi
  printf "  ${B}%s${NC} ${DIM}[y/N]${NC} " "$1" >&2
  local a; read -r a || true
  case "$a" in y|Y|yes) return 0 ;; *) return 1 ;; esac
}

# merge_tree <workspace> — bring the commits of a team's worktree into the branch that it was
# made from. All or nothing: if git cannot do it without a question, it is as before.
merge_tree() {
  local ws="$1" base from n at own="" busy said files msg
  base=$(tree_field "$ws" base)
  [ -n "$base" ] || { ui_err "it is not known from which branch $(tree_branch "$ws") was made, so merge it by hand"; return 1; }
  from=$(git -C "$ws" symbolic-ref -q --short HEAD 2>/dev/null) || { ui_err "the worktree is on no branch (a detached HEAD), so there is nothing that git could merge"; return 1; }
  git -C "$ws" show-ref -q --verify "refs/heads/$base" || { ui_err "the branch $base, from which $from was made, is gone"; return 1; }
  n=$(git -C "$ws" rev-list --count "$base..$from")
  if [ "$n" = 0 ]; then ui_ok "nothing to merge: $base has all commits of $from"; return 0; fi
  at=$(branch_home "$ws" "$base")
  if [ -d "$at" ]; then
    busy=$(team_in "$at")
    [ -z "$busy" ] || { ui_err "team $busy is at work where $base is open, and a merge would change its files: nothing merged"; return 1; }
    ! git -C "$at" rev-parse -q --verify MERGE_HEAD >/dev/null || { ui_err "in $(short_path "$at") another merge is not finished: nothing merged"; return 1; }
  else      # open nowhere: in a worktree that is only there for this
    at="$(main_checkout "$ws")/.worktrees/.merge-$$"; own=1
    git -C "$ws" worktree add -q -f "$at" "$base" >&2 || { ui_err "git could not open $base: nothing merged"; return 1; }
  fi
  # what git writes by itself is refused where commits have to follow a convention
  msg="chore(merge): $from into $base"; [ "${#msg}" -le 50 ] || msg="chore(merge): $from"
  if said=$(git -C "$at" merge --no-edit -m "$msg" "$from" 2>&1); then
    ui_ok "merged $(count_of "$n" commit) of $from into $base$([ -n "$own" ] || printf ', which is open in %s' "$(short_path "$at")")"
    [ -z "$(git -C "$at" remote 2>/dev/null)" ] || printf "    ${DIM}nothing was pushed${NC}\n" >&2
    n=0
  else
    files=$(git -C "$at" diff --name-only --diff-filter=U 2>/dev/null | some_of)
    if git -C "$at" rev-parse -q --verify MERGE_HEAD >/dev/null; then git -C "$at" merge --abort >/dev/null 2>&1 || true; fi
    if [ -n "$files" ]; then ui_err "$from and $base changed the same places, so nothing was merged: $files"
    else ui_err "git did not merge $from into $base:"; printf '%s\n' "$said" | head -6 | sed 's/^/    /' >&2; fi
    printf "    ${DIM}by hand, where %s is open: git merge %s${NC}\n" "$base" "$from" >&2
    n=1
  fi
  [ -z "$own" ] || git -C "$ws" worktree remove --force "$at" 2>/dev/null || true
  return "$n"
}

# `arkestra merge` — the same while the team is there. It goes on, on its own branch.
cmd_merge() {
  local out ws w n
  [ "$#" -eq 0 ] || die "merge — brings the commits of this team into the branch that its worktree was made from. It takes no names"
  out=$(team_out) || exit $?
  ws="${out%/.agent-out}"
  own_tree "$ws" || die "this team works in your own checkout, not in a worktree of its own, so there is nothing to merge"
  if in_lead; then
    w=$(writer_at_work "" "$out")
    [ -z "$w" ] || die "the $(role_name "$w") is still working on the files — nothing merged; merge when that result is there"
  fi
  n=$(changes_in "$ws")
  merge_tree "$ws" || exit 1
  tell_lead "$out" "The user has merged what is committed on $(git -C "$ws" symbolic-ref -q --short HEAD) into $(tree_field "$ws" base)."
  [ "$n" = 0 ] || printf "  ${YELLOW}!${NC} %s not committed, and so not in it\n" "$(count_of "$n" file)" >&2
}
