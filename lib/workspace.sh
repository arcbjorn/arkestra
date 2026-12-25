# shellcheck shell=bash
# =====================================================================
# WORKSPACE: where the team works
# =====================================================================
# All workers of a team share ONE folder: the current checkout, on this or on another branch,
# or a worktree of the team's own. That one is .worktrees/<team> in the main checkout, on the
# branch agents/<team>. What git keeps about a worktree is deleted along with it, so our note
# about it is kept there too, in the file "arkestra":
#   branch   agents/<team>
#   base     the branch it was made from; empty if there was none (a detached HEAD)
#   start    the commit it was made from

# main_checkout <repo> — the checkout that all worktrees of a repository belong to. A team's
# worktree has to be there: inside another worktree it would be deleted along with that one.
# Git lists it first, but for a submodule that is a folder in .git, and a bare one has none.
main_checkout() {
  local first; first=$(git -C "$1" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
  if [ -n "$first" ] && [ "$(git -C "$first" rev-parse --show-toplevel 2>/dev/null || true)" = "$first" ]
  then printf '%s\n' "$first"; else printf '%s\n' "$1"; fi
}

# tree_top <folder> — the folder if git knows it as a checkout of its own. A worktree whose .git
# file is gone looks like a plain folder of the main checkout, and git would answer for that.
tree_top() { [ "$(git -C "$1" rev-parse --show-toplevel 2>/dev/null || true)" = "$(canonical_dir "$1")" ]; }
tree_note() { printf '%s/arkestra' "$(git -C "$1" rev-parse --absolute-git-dir 2>/dev/null)"; }
tree_field() {  # workspace  branch|base|start
  if tree_top "$1"; then sed -n "s/^$2=//p" "$(tree_note "$1")" 2>/dev/null || true; fi
}

# own_tree <folder> — is it a worktree that arkestra made? (agents-<number>: before there were notes)
own_tree() {
  case "$1" in */.worktrees/*) : ;; *) return 1 ;; esac
  [ -d "$1" ] || return 1
  case "${1##*/}" in agents-*) return 0 ;; esac
  ! tree_top "$1" || [ -f "$(tree_note "$1")" ]
}
tree_branch() {
  local b; b=$(tree_field "$1" branch)
  printf '%s\n' "${b:-agents/${1##*/agents-}}"
}

# own_trees <repo> — all of them, one per line
own_trees() {
  local root d last=""
  for root in "$(main_checkout "$1")" "$1"; do
    [ "$root" != "$last" ] || continue
    last="$root"
    for d in "$root"/.worktrees/*; do
      if [ -e "$d/.git" ] && own_tree "$d"; then printf '%s\n' "$d"; fi
    done
  done
}

# open_branches <repo> — each branch that is open in a checkout, a tab, and that folder. Git lets
# a branch be open only once.   branch_home <repo> <branch> — that folder for one of them
open_branches() {
  git -C "$1" worktree list --porcelain 2>/dev/null \
    | awk '/^worktree /{p=substr($0,10)} sub(/^branch refs\/heads\//, "") {print $0 "\t" p}'
}
branch_home() { open_branches "$1" | awk -F '\t' -v b="$2" '$1==b && !n++ {print $2}'; }

changes_in() { git -C "$1" status --porcelain --untracked-files=normal 2>/dev/null | grep -c . || true; }

# pick_workspace <repo> — ask where the team should work. Echoes what was chosen, for
# make_workspace: "here", "new", "branch <name>", or a folder. Nothing is made or switched
# yet, as the launch can still be cancelled.
pick_workspace() {
  local repo="$1" cur label opts b home homes busy pick n d
  cur=$(git -C "$repo" symbolic-ref -q --short HEAD 2>/dev/null || true)
  label="${cur:-detached $(git -C "$repo" rev-parse --short HEAD 2>/dev/null || echo HEAD)}"
  ui_title "workspace" "all workers share one tree"
  d=$(left_trees "$repo")
  [ -z "$d" ] || printf "  ${YELLOW}!${NC} left by teams that no longer run: ${B}%s${NC}\n    ${DIM}to go on with one: %s restore, in that folder · to finish it: %s stop${NC}\n" \
    "$(printf '%s\n' "$d" | sed 's|.*/|.worktrees/|' | some_of)" "$INVOKE" "$INVOKE" >&2

  opts=$(printf '● %s  (current)\n' "$label")
  homes=" $(open_branches "$repo" | cut -f 1 | tr '\n' ' ')"      # once, as there may be hundreds of branches
  for b in $(git -C "$repo" for-each-ref --format='%(refname:short)' refs/heads 2>/dev/null); do
    [ "$b" != "$cur" ] || continue
    home=""
    case "$homes" in *" $b "*) home=$(branch_home "$repo" "$b") ;; esac
    if [ -n "$home" ] && [ -d "$home" ]; then
      # one of a team's own is not offered, nor one where a team is at work
      if own_tree "$home" || [ -n "$(team_in "$home")" ]; then continue; fi
      opts="$opts
○ $b  (open in $(short_path "$home"))"
    else opts="$opts
○ $b"; fi
  done
  n=$(changes_in "$repo")
  b="+ new worktree off $label"
  [ "$n" = 0 ] || b="$b  (without what is not committed here: $(count_of "$n" file))"
  opts=$(printf '%s\n%s' "$opts" "$b")

  # Two teams in one checkout would share .agent-out, so the first lead's tasks would go
  # to the second team's workers, and picking a branch would switch it under a team at work.
  busy=$(team_in "$repo")
  if [ -n "$busy" ]; then
    printf "  ${YELLOW}!${NC} team ${B}%s${NC} works in this checkout, so this one needs a tree of its own\n    ${DIM}(if something of it was closed: %s restore)${NC}\n" "$busy" "$INVOKE" >&2
    opts="$b"
  elif [ -s "$repo/.agent-out/PANES.md" ]; then
    printf "  ${YELLOW}!${NC} the last team here has left its files. To go on with it instead: ${B}%s restore${NC}\n" "$INVOKE" >&2
  fi
  pick=$(ui_choose "where should the team work?" "$opts")
  [ -n "$pick" ] || [ -z "$busy" ] || die "no worktree picked — nothing launched ($INVOKE stop ends '$busy')"
  case "$pick" in
    ""|*"(current)") echo here ;;                             # default = current
    "+ new worktree"*) echo new ;;
    *) b="${pick#○ }"; b="${b%% *}"                           # from the list, or typed
       git -C "$repo" show-ref -q --verify "refs/heads/$b" || die "there is no branch '$b' — nothing launched"
       home=$(branch_home "$repo" "$b")
       if [ -d "$home" ] && [ "$home" != "$repo" ]; then printf '%s\n' "$home"
       elif [ "$b" = "$cur" ]; then echo here; else printf 'branch %s\n' "$b"; fi ;;
  esac
}

# make_workspace <choice> <repo> <team> — now do it. Sets WORK, the folder where the team works,
# and WORK_ROOT, the checkout that it belongs to.
WORK="" WORK_ROOT="" FRESH=""
make_workspace() {
  WORK="$2" WORK_ROOT="$2"
  case "$1" in
    here) : ;;
    new)  WORK=$(new_tree "$2" "$3") || exit $?
          WORK_ROOT=$(main_checkout "$2"); FRESH="$WORK" ;;
    branch\ *)
      # a worktree whose folder is gone does not count as the place where it is open
      git -C "$2" checkout -q --ignore-other-worktrees "${1#branch }" >&2 || die "checkout '${1#branch }' failed"
      ui_ok "checked out ${1#branch }" ;;
    *)    WORK="$1" WORK_ROOT="$1"; ui_ok "the team works in $(short_path "$1")" ;;
  esac
}
# drop_fresh — the launch did not get to its end: then a worktree made for it goes again
drop_fresh() {
  [ -n "$FRESH" ] && [ -z "$(team_in "$FRESH")" ] || return 0
  cleanup_team "$WORK_ROOT" "$FRESH" 1 0 0 </dev/null >/dev/null 2>&1 || true
}

# new_tree <repo> <team> — make a worktree for the team, off what is checked out in <repo>, and
# echo its folder. A team without a name of its own has a number: that one becomes team-<number>.
new_tree() {
  local repo="$1" root base start name slug n=1 ws
  root=$(main_checkout "$repo"); ignore_scratch "$root"
  base=$(git -C "$repo" symbolic-ref -q --short HEAD 2>/dev/null || true)
  start=$(git -C "$repo" rev-parse -q --verify HEAD 2>/dev/null) || die "a worktree starts from a commit, and there is none yet — nothing launched"
  slug=$(printf '%s' "$2" | LC_ALL=C tr -c 'A-Za-z0-9._\n-' '-' | sed -E 's/[.][.]+/./g; s/--+/-/g; s/^[.-]+//; s/([.]lock|[.-])+$//')
  case "$slug" in *[!0-9]*) : ;; *) slug="team${slug:+-$slug}" ;; esac
  name="$slug"
  while [ -e "$root/.worktrees/$name" ] || git -C "$repo" show-ref -q --verify "refs/heads/agents/$name"; do
    n=$((n+1)); name="$slug-$n"
  done
  ws="$root/.worktrees/$name"
  # -f: also if git still lists one there whose folder was deleted by hand
  git -C "$repo" worktree add -q -f -b "agents/$name" "$ws" "$start" >&2 || die "git could not make the worktree — nothing launched"
  printf 'branch=%s\nbase=%s\nstart=%s\n' "agents/$name" "$base" "$start" > "$(tree_note "$ws")"
  ui_ok "worktree .worktrees/$name on the branch agents/$name, made from ${base:-$(git -C "$ws" rev-parse --short HEAD)}"
  n=$(changes_in "$repo")
  [ "$n" = 0 ] || printf "    ${DIM}not in there: %s not committed in %s${NC}\n" "$(count_of "$n" file)" "$(short_path "$repo")" >&2
  bring_along "$repo" "$ws"
  [ "$root" = "$repo" ] || bring_along "$root" "$ws"
  if [ ! -f "$repo/.worktreeinclude" ] && [ ! -f "$root/.worktreeinclude" ]; then
    n=$(git -C "$root" check-ignore .env .env.local 2>/dev/null | while IFS= read -r slug; do [ ! -f "$root/$slug" ] || echo "$slug"; done)
    # shellcheck disable=SC2086
    [ -z "$n" ] || printf "    ${DIM}git ignores %s, so it is not in there. To have such files copied, name them in .worktreeinclude${NC}\n" "$(echo $n | sed 's/ / and /')" >&2
  fi
  [ ! -f "$ws/.gitmodules" ] || printf "    ${DIM}its submodules are empty. If the team needs them, there: git submodule update --init${NC}\n" >&2
  printf '%s\n' "$ws"
}

# bring_along <checkout> <worktree> — a new worktree has only what git knows. The files that git
# ignores and .worktreeinclude names, with patterns as in .gitignore, are copied into it. Claude
# Code does the same with the same file.
bring_along() {
  local from="$1" ws="$2" list n f
  [ -f "$from/.worktreeinclude" ] || return 0
  list=$(mktemp "${TMPDIR:-/tmp}/arkestra.XXXXXX") || return 0
  ( cd "$from" && git ls-files -z --others --ignored --exclude-from=.worktreeinclude -- . ':(exclude).worktrees' ':(exclude).agent-out' 2>/dev/null \
      | git check-ignore -z --stdin 2>/dev/null ) \
    | while IFS= read -r -d '' f; do
        case "$f" in */) continue ;; esac          # a repository of its own
        [ -e "$ws/$f" ] || printf './%s\0' "$f"    # ./ as a name may begin with a dash
      done > "$list" || true
  n=$(tr -dc '\0' < "$list" | wc -c | tr -d ' ')
  if [ "$n" -gt 0 ]; then
    if ( cd "$from" && COPYFILE_DISABLE=1 tar -cf - --null -T "$list" ) | ( cd "$ws" && tar -xpf - )
    then ui_ok "copied what .worktreeinclude names: $(count_of "$n" file)"
    else ui_err "not everything that .worktreeinclude names could be copied"; fi
  fi
  rm -f "$list"
}

# go_to_team <command> — status, log, add and so on are about the team of the folder they run in.
# In one without a team they are about the one that has a worktree of its own in this repository.
# Not for a lead: it only ever means its own team.
go_to_team() {
  local top d some="" up="" pick opts="" n
  case "$1" in status|log|wait|dispatch|model|map|add|remove|restore|merge) : ;; *) return 0 ;; esac
  if in_lead; then return 0; fi
  top=$(git rev-parse --show-toplevel 2>/dev/null) || return 0
  [ ! -s "$top/.agent-out/PANES.md" ] || return 0
  while IFS= read -r d; do
    [ -s "$d/.agent-out/PANES.md" ] || continue
    some=$(printf '%s\n%s' "$some" "$d")
    if [ -n "$(team_in "$d")" ]; then up=$(printf '%s\n%s' "$up" "$d"); opts=$(printf '%s\n%s' "$opts" ".worktrees/${d##*/}")
    else opts=$(printf '%s\n%s' "$opts" ".worktrees/${d##*/}  (not running)"); fi
  done <<EOF
$(own_trees "$top")
EOF
  some="${some#?}" up="${up#?}" opts="${opts#?}"
  [ -n "$some" ] || return 0
  # what is left of a team that was stopped does not get in the way of one that runs
  if [ "$1" != restore ] && [ "$(printf '%s\n' "$up" | grep -c .)" = 1 ]; then some="$up"; fi
  n=$(printf '%s\n' "$some" | grep -c .)
  if [ "$n" -gt 1 ]; then
    can_ask || die "$n teams have a worktree of their own here. Go to the folder of the one you mean: $(printf '%s\n' "$opts" | awk '{printf "%s%s", s, $1; s=", "}')"
    pick=$(ui_choose "which team?" "$opts"); pick="${pick%% *}"
    [ -n "$pick" ] || die "no team chosen"
    some=$(printf '%s\n' "$some" | grep "/$pick\$" || true)
    [ -d "$some" ] || die "there is no team in '$pick'"
  fi
  cd "$some" || return 0
  printf "  ${GRAY}the team in %s:${NC}\n" ".worktrees/${some##*/}" >&2
}

# team_in <workspace> — the name of the team that is running there now, if there is one
team_in() {
  local ws="$1" name=""
  if [ -f "$ws/.agent-out/REX" ]; then
    # in a subshell: this may be another Rex server than the one chosen for the launch
    name=$( { rex_load_team "$ws/.agent-out" && rex_label "$REX_SES"; } 2>/dev/null ) || name=""
  fi
  [ -n "$name" ] || name=$(tmux list-sessions -F '#{session_name}:#{@arkestra_workspace}' 2>/dev/null \
    | awk -v w="$ws" '{i=index($0, ":")} substr($0, i+1)==w {print substr($0, 1, i-1); exit}' || true)
  printf '%s' "$name"
}

# ignore_scratch <repo> — keep arkestra's folders out of git. Noted in the repo's own
# exclude file, which its worktrees share, and not in .gitignore: that one belongs to
# the project, and a change to it would end up in somebody's commit.
ignore_scratch() {
  local f p
  f=$(cd "$1" && git rev-parse --git-path info/exclude 2>/dev/null) || return 0
  case "$f" in /*) : ;; *) f="$1/$f" ;; esac
  mkdir -p "$(dirname "$f")"
  for p in .agent-out/ .worktrees/; do
    if grep -qxF "$p" "$f" 2>/dev/null; then continue; fi
    [ -z "$(tail -c 1 "$f" 2>/dev/null)" ] || echo >> "$f"      # a last line without an end
    echo "$p" >> "$f"
  done
}
