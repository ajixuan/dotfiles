# shellcheck shell=bash
# Helpers for running skip containers on different branches of the same repo
# at the same time. Sourced by run-ai.sh; kept separate so the git logic can
# be tested without docker.
#
# Model: every branch gets its own checkout on the host (the main checkout if
# it's already on that branch, otherwise a git worktree under
# $SKIP_WORKTREE_ROOT). Each container clones/binds its own checkout, so
# sessions never share a working tree, and copy-back only ever touches that
# branch's checkout.

SKIP_WORKTREE_ROOT="${SKIP_WORKTREE_ROOT:-$HOME/.skip/worktrees}"
SKIP_RECOVER_ROOT="${SKIP_RECOVER_ROOT:-$HOME/.skip/recovered}"

skip_safe_name() {
    printf '%s' "$1" | tr -c '[:alnum:]._-' '_'
}

# Split "path@branch" into SKIP_ARG_PATH / SKIP_ARG_BRANCH. Splits on the last
# '@', and only when the whole argument isn't itself an existing path (so
# directories with '@' in their name still work). No '@' -> empty branch.
skip_parse_repo_arg() {
    local arg="$1"
    SKIP_ARG_PATH="$arg"
    SKIP_ARG_BRANCH=""
    if [[ "$arg" == *@* && ! -e "$arg" ]]; then
        SKIP_ARG_PATH="${arg%@*}"
        SKIP_ARG_BRANCH="${arg##*@}"
        SKIP_ARG_PATH="${SKIP_ARG_PATH:-.}"
    fi
}

# Name of the repo <dir> belongs to: the main checkout's directory name, even
# when <dir> is a linked worktree whose own directory is named after a branch.
# Used as the project's name inside the container ($WORKDIR/<name>, memory
# slug), so every worktree of a repo looks the same from inside.
skip_repo_name() {
    basename "$(dirname "$(cd "$1" && cd "$(git rev-parse --git-common-dir)" && pwd)")"
}

# Print the checkout directory that has <branch> checked out for <repo>,
# creating a worktree (and the branch, if needed) when there isn't one.
#   - branch already checked out somewhere (main checkout or any worktree)
#     -> reuse that directory
#   - local branch exists            -> new worktree on it
#   - origin/<branch> exists         -> new worktree tracking it
#   - otherwise                      -> new branch from the repo's HEAD
# New worktrees go to $SKIP_WORKTREE_ROOT/<repo>/<branch> ('/' in branch
# names becomes '_').
skip_prepare_branch() {
    local repo="$1" branch="$2"
    local top base existing wt

    top="$(git -C "$repo" rev-parse --show-toplevel)" || return 1
    base="$(skip_repo_name "$top")"

    if ! git check-ref-format --branch "$branch" >/dev/null 2>&1; then
        echo "Error: '$branch' is not a valid branch name" >&2
        return 1
    fi

    existing="$(git -C "$top" worktree list --porcelain | awk -v ref="refs/heads/$branch" '
        /^worktree / { wt = substr($0, 10) }
        $0 == "branch " ref { print wt; exit }')"
    if [[ -n "$existing" ]]; then
        printf '%s\n' "$existing"
        return 0
    fi

    wt="$SKIP_WORKTREE_ROOT/$(skip_safe_name "$base")/$(skip_safe_name "$branch")"
    mkdir -p "$(dirname "$wt")"
    git -C "$top" worktree prune
    if git -C "$top" show-ref --verify --quiet "refs/heads/$branch"; then
        git -C "$top" worktree add --quiet "$wt" "$branch" >&2 || return 1
    elif git -C "$top" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
        git -C "$top" worktree add --quiet --track -b "$branch" "$wt" "origin/$branch" >&2 || return 1
    else
        echo "  Creating new branch '$branch' from $(git -C "$top" rev-parse --abbrev-ref HEAD) in $base" >&2
        git -C "$top" worktree add --quiet -b "$branch" "$wt" HEAD >&2 || return 1
    fi
    printf '%s\n' "$wt"
}

# Make a fresh worktree for another agent when <checkout> is already in use:
# a new branch <branch>-agent-N started from <checkout>'s HEAD (committed
# state only; uncommitted edits in <checkout> are not carried over), checked
# out at $SKIP_WORKTREE_ROOT/<repo>/<branch>-agent-N -- the same
# layout skip_prepare_branch uses. N is the lowest number >= 2 whose branch
# and directory are both free. Prints the new path.
skip_new_agent_worktree() {
    local checkout="$1"
    local repo cur n wt br
    repo="$(skip_repo_name "$checkout")"
    cur="$(git -C "$checkout" symbolic-ref --quiet --short HEAD || echo detached)"
    # an agent worktree spawning another: main-agent-2 -> main-agent-3, not
    # main-agent-2-agent-2
    cur="${cur%-agent-[0-9]*}"
    n=2
    while :; do
        br="$cur-agent-$n"
        wt="$SKIP_WORKTREE_ROOT/$(skip_safe_name "$repo")/$(skip_safe_name "$br")"
        if [[ ! -e "$wt" ]] && ! git -C "$checkout" show-ref --verify --quiet "refs/heads/$br"; then
            break
        fi
        n=$((n + 1))
    done
    mkdir -p "$(dirname "$wt")"
    git -C "$checkout" worktree add --quiet -b "$br" "$wt" HEAD >&2 || return 1
    printf '%s\n' "$wt"
}

# Bring a container's copy of a repo (already copied out to <tmp>) back into
# the host checkout <dest> without touching dest's .git config, remotes, or
# other branches:
#   1. fetch the container's branches into refs/skip/<label>/* (always kept,
#      so commits are never lost even if step 2 can't run)
#   2. fast-forward dest's checked-out branch to the container's HEAD when the
#      container was on the same branch
#   3. copy the container's working files (minus .git) over dest, which
#      carries uncommitted edits across
# If the histories diverged, steps 2-3 are skipped and <tmp> is moved to
# $SKIP_RECOVER_ROOT/<label> for a manual merge. Returns 1 in that case.
skip_sync_back() {
    local tmp="$1" dest="$2" label="$3"
    local src_branch dest_branch src_head dest_head keep

    src_branch="$(git -C "$tmp" symbolic-ref --quiet --short HEAD || true)"
    src_head="$(git -C "$tmp" rev-parse HEAD)"
    dest_branch="$(git -C "$dest" symbolic-ref --quiet --short HEAD || true)"
    dest_head="$(git -C "$dest" rev-parse HEAD)"

    git -C "$dest" fetch --quiet --no-tags "$tmp" "+refs/heads/*:refs/skip/$label/*"

    keep=""
    if [[ "$src_head" != "$dest_head" ]]; then
        if [[ -z "$src_branch" || "$src_branch" != "$dest_branch" ]]; then
            keep="container ended on '${src_branch:-detached HEAD}', host checkout is on '${dest_branch:-detached HEAD}'"
        elif git -C "$dest" merge-base --is-ancestor "$dest_head" "$src_head"; then
            if ! git -C "$dest" merge --quiet --ff-only "$src_head" >/dev/null 2>&1; then
                keep="fast-forward of '$dest_branch' blocked (local changes in $dest?)"
            fi
        else
            keep="'$dest_branch' moved on the host while the container ran (diverged)"
        fi
    fi

    if [[ -n "$keep" ]]; then
        local rescue="$SKIP_RECOVER_ROOT/$label"
        mkdir -p "$(dirname "$rescue")"
        rm -rf "$rescue"
        mv "$tmp" "$rescue"
        echo "  NOT copied back: $keep." >&2
        echo "    Container commits: git -C '$dest' log refs/skip/$label/${src_branch:-<branch>}" >&2
        echo "    Full container copy (incl. uncommitted files): $rescue" >&2
        return 1
    fi

    tar -C "$tmp" --exclude=./.git -cf - . | tar -C "$dest" -xf -

    # The synced branch is now in dest itself; keep refs only for any other
    # branches the session created, and point them out.
    [[ -n "$src_branch" ]] && git -C "$dest" update-ref -d "refs/skip/$label/$src_branch"
    local extra
    extra="$(git -C "$dest" for-each-ref --format='%(refname)' "refs/skip/$label/")"
    if [[ -n "$extra" ]]; then
        echo "  Other branches from this session (not checked out anywhere):" >&2
        printf '    %s\n' $extra >&2
    fi
    return 0
}

# For --bind: a linked worktree's .git is a file pointing at the main repo's
# .git/worktrees/<name> by absolute host path. Print that common git dir so
# it can be mounted at the same path inside the container. Prints nothing for
# a normal checkout (its .git dir is inside the bind mount already).
skip_worktree_common_dir() {
    local dir="$1"
    [[ -f "$dir/.git" ]] || return 0
    (cd "$dir" && cd "$(git rev-parse --git-common-dir)" && pwd)
}
