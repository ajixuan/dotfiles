#!/usr/bin/env bash
set -euo pipefail

IMAGE_NAME="skip-code"
DOCKERFILE="Dockerfile"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKDIR="/home/skip/project"
# shellcheck source=branch-lib.sh
source "$SCRIPT_DIR/branch-lib.sh"

usage() {
    echo "Usage: $0 [--bind] [--kube] [--azure] [--gitconfig] [--gh] [--memory] [--postgres] [--go] [--rust] [--opencode] [--claude] [--python] [--npm] [--crossplane] [--terraform] [--rebuild] <repo1>[@branch] [repo2[@branch]] ..."
    echo ""
    echo "Each argument must be a git repository. By default, a clone of the repo"
    echo "at HEAD is copied into a named docker volume and mounted at"
    echo "$WORKDIR/<basename>. On exit the container's commits are fetched back"
    echo "and its working files copied over the host checkout (the host's .git"
    echo "config, remotes and other branches are never overwritten)."
    echo ""
    echo "Branches: append @branch to run on a specific branch, e.g."
    echo "    $0 ~/repo@feature-a     # terminal 1"
    echo "    $0 ~/repo@feature-b     # terminal 2, at the same time"
    echo "  Each branch gets its own host checkout: the existing one if the"
    echo "  branch is already checked out (main checkout or a worktree), else a"
    echo "  git worktree at $SKIP_WORKTREE_ROOT/<repo>/<branch>."
    echo "  Missing branches are created from the repo's current HEAD (or track"
    echo "  origin/<branch> if that exists). Two sessions can't share a checkout:"
    echo "  with --bind, starting another agent on a checkout that's in use creates"
    echo "  a new branch <branch>-agent-N from that checkout's HEAD, in a worktree at"
    echo "  $SKIP_WORKTREE_ROOT/<repo>/<branch>-agent-N, and runs the new agent"
    echo "  there. Without --bind it's an error."
    echo "  On a parent dir of repos (~/repos@feat), every sub-repo uses that branch."
    echo ""
    echo "Options:"
    echo "  --bind       Bind-mount each repo directly into the container instead"
    echo "               of cloning into a volume. Edits inside the container"
    echo "               affect the host repo immediately; no extraction needed."
    echo "               Uses --userns=host so container UID matches host UID."
    echo "  --kube[=PATH]"
    echo "               Mount kubeconfig into the container. Defaults to"
    echo "               \$KUBECONFIG (first existing entry if colon-list) or"
    echo "               ~/.kube/infra-config. Pass --kube=/some/path to override."
    echo "  --azure      Mount Azure CLI credentials into the container"
    echo "  --gitconfig  Mount ~/.gitconfig into the container"
    echo "  --gh         Pass a GitHub token into the container as GH_TOKEN so gh"
    echo "               is authenticated. Uses \$GH_TOKEN if set, else 'gh auth token'."
    echo "  --memory     Persist per-project memory dirs across runs by"
    echo "               bind-mounting ~/.skip/projects/<slug>/memory/"
    echo "               from the host. Only memory is shared — settings,"
    echo "               sessions, agents, plugins stay containerized."
    echo "               Implies host userns (UID matching)."
    echo "  --postgres   Start the postgres sidecar (docker-compose.yml) and"
    echo "               attach the skip container to the skip-code-net network"
    echo "  --go         Mount Go toolchain (/usr/local/go) from the host"
    echo "  --rust       Mount Rust toolchain (~/.cargo, ~/.rustup) from the host"
    echo "  --opencode   Mount opencode CLI from the host (native binary or npm global)"
    echo "  --claude     Mount Claude Code CLI from the host (native binary or npm global)"
    echo "  --python     Share the host's uv cache (~/.cache/uv). uv, uvx and pytest"
    echo "               are always mounted from the host's PATH when present."
    echo "  --npm        Mount npm global tools (typescript, tsx, etc.) from the host's npm global install"
    echo "  --crossplane Mount the host's crossplane CLI binary (overrides the version baked into the image)"
    echo "  --terraform  Mount the host's terraform CLI binary"
    echo "  --keys       Load API keys from $KEYS_DIR (default: $HOME/ki)."
    echo "  --orouter    Decrypt ~/ki/openrouter_api_key.gpg and export OPENROUTER_API_KEY in the container"
    echo "               Each .gpg file is decrypted and loaded as an env var"
    echo "               named after the file (lowercase filename -> UPPERCASE env var)."
    echo "  --rebuild    Force rebuild of the skip-code image"
    exit 1
}

# Parse flags
MOUNT_KUBE=false
KUBE_PATH=""
MOUNT_AZURE=false
MOUNT_GITCONFIG=false
LOAD_GH=false
MOUNT_MEMORY=false
START_POSTGRES=false
REBUILD=false
BIND_MOUNT=false
MOUNT_GO=false
MOUNT_RUST=false
MOUNT_OPENCODE=false
MOUNT_CLAUDE=false
MOUNT_PYTHON=false
MOUNT_NPM=false
MOUNT_CROSSPLANE=false
MOUNT_TERRAFORM=false
LOAD_KEYS=false
LOAD_OROUTER=false
DIRS=()
for arg in "$@"; do
    case "$arg" in
        --bind)      BIND_MOUNT=true ;;
        --kube)      MOUNT_KUBE=true ;;
        --kube=*)    MOUNT_KUBE=true; KUBE_PATH="${arg#--kube=}" ;;
        --azure)     MOUNT_AZURE=true ;;
        --gitconfig) MOUNT_GITCONFIG=true ;;
        --gh)        LOAD_GH=true ;;
        --memory)    MOUNT_MEMORY=true ;;
        --postgres)  START_POSTGRES=true ;;
        --go)        MOUNT_GO=true ;;
        --rust)      MOUNT_RUST=true ;;
        --opencode)  MOUNT_OPENCODE=true ;;
        --claude)    MOUNT_CLAUDE=true ;;
        --python)    MOUNT_PYTHON=true ;;
        --npm)       MOUNT_NPM=true ;;
        --crossplane) MOUNT_CROSSPLANE=true ;;
        --terraform) MOUNT_TERRAFORM=true ;;
        --rebuild)   REBUILD=true ;;
        --keys)      LOAD_KEYS=true ;;
        --orouter)   LOAD_OROUTER=true ;;
        -h|--help) usage ;;
        *)           DIRS+=("$arg") ;;
    esac
done

# Build image if it doesn't exist or --rebuild was requested. The image's
# in-built skip user is UID 1000 (the node:22-slim base user, renamed).
# Default flow runs as that user; --bind runs as the host UID via
# --userns=host. /home/skip is world-writable so any UID can use it as
# $HOME without a rebuild.
if [[ "$REBUILD" == true ]] || ! docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
    if [[ "$REBUILD" == true ]]; then
        echo "Rebuilding image '$IMAGE_NAME'..."
    else
        echo "Image '$IMAGE_NAME' not found. Building..."
    fi
    docker build -t "$IMAGE_NAME" -f "$SCRIPT_DIR/$DOCKERFILE" "$SCRIPT_DIR"
else
    echo "Image '$IMAGE_NAME' already exists."
fi

# Bring up sidecar services defined in docker-compose.yml (postgres, etc.)
# and attach the skip container to the same network (skip-code-net) so it can
# reach them by service name. Opt-in via --postgres; compose state + named
# volumes persist across sessions on purpose (postgres data is reusable).
COMPOSE_FILE="$SCRIPT_DIR/docker-compose.yml"
COMPOSE_NETWORK="skip-code-net"
if [[ "$START_POSTGRES" == true ]]; then
    if [[ ! -f "$COMPOSE_FILE" ]]; then
        echo "Error: --postgres requested but $COMPOSE_FILE not found" >&2
        exit 1
    fi
    echo "Starting sidecar services from $COMPOSE_FILE..."
    docker compose -f "$COMPOSE_FILE" up -d --wait
fi

# Default to a fresh throwaway git repo if no directories given, so the
# worktree pipeline below has something to operate on.
if [[ ${#DIRS[@]} -lt 1 ]]; then
    tmpdir="$(mktemp -d /tmp/skip-scratch-XXXXXX)"
    git -C "$tmpdir" init -q
    git -C "$tmpdir" commit -q --allow-empty -m "init"
    echo "No directories specified. Using $tmpdir"
    DIRS=("$tmpdir")
fi

# Validate each argument is a git repository, or expand a parent directory
# into the git repos it contains one level down (e.g. ~/repos/codered/ ->
# ~/repos/codered/{repo1,repo2,...}). Anything that's neither is an error.
#
# A trailing @branch (repo@feature-x) is split off here and applies to the
# repo, or to every sub-repo when the path is a parent dir.
EXPANDED_DIRS=()
EXPANDED_BRANCHES=()
for arg in "${DIRS[@]}"; do
    skip_parse_repo_arg "$arg"
    dir="$SKIP_ARG_PATH"
    branch="$SKIP_ARG_BRANCH"
    if [[ ! -d "$dir" ]]; then
        echo "Error: '$dir' is not a directory" >&2
        exit 1
    fi
    if git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        EXPANDED_DIRS+=("$dir")
        EXPANDED_BRANCHES+=("$branch")
        continue
    fi
    children=()
    for child in "$dir"/*/; do
        [[ -d "$child" ]] || continue
        if git -C "$child" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
            children+=("${child%/}")
        fi
    done
    if [[ ${#children[@]} -eq 0 ]]; then
        echo "Error: '$dir' is not a git repository and contains no git repos" >&2
        exit 1
    fi
    echo "Expanding '$dir' into ${#children[@]} sub-repo(s):"
    for c in "${children[@]}"; do
        echo "  $c"
    done
    for c in "${children[@]}"; do
        EXPANDED_DIRS+=("$c")
        EXPANDED_BRANCHES+=("$branch")
    done
done

# Resolve each repo@branch to the host checkout that has that branch
# (creating a worktree if needed), so every session works in its own tree.
DIRS=()
SESSION_BRANCHES=()
for i in "${!EXPANDED_DIRS[@]}"; do
    dir="${EXPANDED_DIRS[$i]}"
    branch="${EXPANDED_BRANCHES[$i]}"
    if [[ -n "$branch" ]]; then
        checkout="$(skip_prepare_branch "$dir" "$branch")" || exit 1
        echo "  $(skip_repo_name "$checkout")@$branch -> $checkout"
        DIRS+=("$checkout")
        SESSION_BRANCHES+=("$branch")
    else
        DIRS+=("$dir")
    fi
done

# Checkouts already used by running skip containers (label set at docker run).
declare -A BUSY_BY=()
while IFS=$'\t' read -r running_name running_label; do
    [[ -z "$running_name" ]] && continue
    IFS=: read -r -a running_checkouts <<< "$running_label"
    for c in "${running_checkouts[@]}"; do
        [[ -n "$c" ]] && BUSY_BY["$c"]="$running_name"
    done
done < <(docker ps --filter label=skip.checkouts --format '{{.Names}}\t{{.Label "skip.checkouts"}}' 2>/dev/null || true)

# A checkout can only have one session. If it's taken:
#   --bind  -> give this agent its own worktree: new branch <branch>-agent-N
#              at $SKIP_WORKTREE_ROOT/<repo>/<branch>-agent-N; it's
#              still mounted as $WORKDIR/<repo> so memory etc. are shared
#   default -> refuse (two sessions copying back into one tree clobber
#              each other; use a different @branch)
# MOUNT_NAMES maps a checkout to the name it gets under $WORKDIR.
declare -A MOUNT_NAMES=()
SESSION_CHECKOUTS=()
for i in "${!DIRS[@]}"; do
    c="$(cd "${DIRS[$i]}" && git rev-parse --show-toplevel)"
    MOUNT_NAMES["$c"]="$(skip_repo_name "$c")"
    if [[ -n "${BUSY_BY[$c]:-}" ]]; then
        if [[ "$BIND_MOUNT" != true ]]; then
            echo "Error: $c is already in use by running container ${BUSY_BY[$c]}." >&2
            echo "       Use a different @branch, --bind (auto worktree), or stop that session first." >&2
            exit 1
        fi
        echo "  $c is in use by ${BUSY_BY[$c]}; creating a worktree for this agent..."
        new_wt="$(skip_new_agent_worktree "$c")" || exit 1
        echo "  $new_wt (branch $(git -C "$new_wt" branch --show-current), from $(git -C "$c" rev-parse --short HEAD))"
        c="$new_wt"
        DIRS[$i]="$c"
        MOUNT_NAMES["$c"]="$(skip_repo_name "$c")"
    fi
    SESSION_CHECKOUTS+=("$c")
done
CHECKOUTS_LABEL="$(IFS=:; printf '%s' "${SESSION_CHECKOUTS[*]}")"


# All volumes created this run. They're referenced by the exited container
# and can only be removed after `docker rm $CONTAINER_NAME`.
SESSION_VOLUMES=()
# Per-project metadata for cp command generation: "vol<TAB>src<TAB>base".
PROJECT_VOLUMES=()
# Bind-mounted projects (no extraction needed — host already sees changes):
# "src<TAB>base".
PROJECT_BINDS=()

# Credentials and project sources are copied into docker volumes rather
# than bind-mounted from the host. A bind-mount would require chowning the
# host path to the container UID (needs sudo, and host files end up owned
# by that UID), whereas a volume can be populated and chowned from inside a
# helper container running as root.
#
# With --bind, the container needs to write to host files as the host UID.
# Under a daemon with userns-remap enabled, container --user N would get
# remapped to a host subuid that doesn't own the bind-mounted files, so
# --userns=host opts this container out of remapping. Combined with
# --user $(id -u):$(id -g), the in-container UID matches the host UID
# exactly and bind mounts round-trip ownership cleanly.
#
# Caveat: image layers are stored on disk with UIDs remapped through the
# daemon's userns-remap (image UID 1000 lives on host disk as subuid
# 101000-ish). Under --userns=host, the container sees those files at
# their on-disk UID — i.e. not skip. Mirror /home/skip into a fresh
# volume and chown it to the host UID so the running container sees its
# home as skip-owned. The helper also runs with --userns=host so its
# chown writes real host-UID ownership rather than subuid-remapped UIDs.
USER_ARGS=()
USERNS_ARGS=()
HOME_MOUNT_ARGS=()
if [[ "$BIND_MOUNT" == true ]] || [[ "$MOUNT_MEMORY" == true ]]; then
    SKIP_UID="$(id -u)"
    SKIP_GID="$(id -g)"
    USER_ARGS=(--user "$SKIP_UID:$SKIP_GID")
    USERNS_ARGS=(--userns=host)

    HOME_VOLUME="$(docker volume create)"
    SESSION_VOLUMES+=("$HOME_VOLUME")
    docker run --rm --user 0 --userns=host --entrypoint sh \
        -v "$HOME_VOLUME:/dst" \
        "$IMAGE_NAME" \
        -c "cp -a /home/skip/. /dst/ && chown -R $SKIP_UID:$SKIP_GID /dst" \
        >/dev/null
    HOME_MOUNT_ARGS=(-v "$HOME_VOLUME:/home/skip")
else
    SKIP_UID="$(docker run --rm --entrypoint id "$IMAGE_NAME" -u)"
    SKIP_GID="$SKIP_UID"
fi

# The main container is NOT run with --rm, so after it exits the user can
# 'docker cp' project files straight out of it. Nothing is cleaned up
# automatically; the cleanup trap prints the extraction + teardown commands.
# Name it after the first repo (and branch) so `docker ps` shows which
# session is which when several run at once.
name_hint="$(skip_safe_name "$(skip_repo_name "${SESSION_CHECKOUTS[0]}")")"
if [[ ${#SESSION_BRANCHES[@]} -gt 0 ]]; then
    name_hint="$name_hint-$(skip_safe_name "${SESSION_BRANCHES[0]}")"
fi
CONTAINER_NAME="skip-code-${name_hint}-$(date +%s)-$RANDOM"

KEEP_CONTAINER=false
cleanup() {
    echo ""
    echo "Cleaning up session..."

    # Copy the container's repo out to a temp dir, then merge it into the
    # host checkout via skip_sync_back (fetch commits + fast-forward + copy
    # working files). Copying the clone straight over $src would replace the
    # host's .git config/remotes/HEAD with the clone's.
    for entry in "${PROJECT_VOLUMES[@]}"; do
        IFS=$'\t' read -r vol src base <<< "$entry"
        echo "  Copying $base work back to $src"
        out="$(mktemp -d)"
        if ! docker cp "$CONTAINER_NAME:$WORKDIR/$base/." "$out" 2>/dev/null; then
            echo "  Could not copy $base out of $CONTAINER_NAME (container kept)." >&2
            rm -rf "$out"
            KEEP_CONTAINER=true
            continue
        fi
        # Reclaim ownership from container UID
        sudo chown -R "$(id -u):$(id -g)" "$out" 2>/dev/null || true
        if skip_sync_back "$out" "$src" "$CONTAINER_NAME-$(skip_safe_name "$base")"; then
            rm -rf "$out"
        fi
    done

    if [[ "$KEEP_CONTAINER" == true ]]; then
        echo "  Keeping container $CONTAINER_NAME so the work can be recovered:"
        echo "    docker cp $CONTAINER_NAME:$WORKDIR/<repo>/. <dest>"
        echo "  Then: docker rm $CONTAINER_NAME"
        return
    fi

    echo "  Removing container $CONTAINER_NAME"
    docker rm "$CONTAINER_NAME" >/dev/null 2>&1 || true

    if [[ ${#SESSION_VOLUMES[@]} -gt 0 ]]; then
        echo "  Removing volumes: ${SESSION_VOLUMES[*]}"
        docker volume rm "${SESSION_VOLUMES[@]}" >/dev/null 2>&1 || true
    fi

    if [[ "$START_POSTGRES" == true ]]; then
        echo "  Stopping sidecar services"
        docker compose -f "$COMPOSE_FILE" down -v >/dev/null 2>&1 || true
    fi

    echo "Done."
}
trap cleanup EXIT

# Stream the source files into the helper via tar on stdin rather than
# bind-mounting the host dir.  Under docker userns-remap, container UID 0 maps
# to a host subuid that can't read $HOME-owned files even if they have 0600,
# so a bind-mount hits EACCES.  Reading happens on the host instead, where we
# own the files.
populate_volume_from_tar() {
    local volume="$1" extract_cmd="$2"
    # Inherit USERNS_ARGS so the chown inside the helper sees the same UID
    # namespace as the main container. Without this, --bind runs the main
    # container in host userns but the helper in the daemon's remapped
    # userns, and chown 1000:1000 in the helper produces files owned by
    # host subuid 101000 — which the main container then reads as foreign.
    docker run --rm -i --user 0 --entrypoint sh \
        "${USERNS_ARGS[@]}" \
        -v "$volume:/dst" \
        "$IMAGE_NAME" \
        -c "$extract_cmd && chown -R $SKIP_UID:$SKIP_UID /dst" \
        >/dev/null
}

# --- Project mounts ---
# Default: clone the repo into a throwaway staging dir, copy into a named
# docker volume via the populate helper, mount that volume at
# $WORKDIR/<basename>. Volume is PRESERVED after exit so work can be
# recovered (cleanup trap prints docker cp commands).
#
# With --bind: bind-mount the repo dir directly. Edits inside the container
# affect the host repo immediately. The container runs with --userns=host
# so the container UID matches the host UID.
MOUNT_ARGS=()
for dir in "${DIRS[@]}"; do
    abs_dir="$(cd "$dir" && pwd)"
    base="$(basename "$abs_dir")"
    top="$(git -C "$abs_dir" rev-parse --show-toplevel)"
    [[ -n "${MOUNT_NAMES[$top]:-}" ]] && base="${MOUNT_NAMES[$top]}"

    if [[ "$BIND_MOUNT" == true ]]; then
        PROJECT_BINDS+=("$abs_dir"$'\t'"$base")
        MOUNT_ARGS+=(-v "$abs_dir:$WORKDIR/$base")
        # A linked worktree's .git file points at the main repo's .git by
        # absolute host path; mount it at that same path so git works inside.
        common_git="$(skip_worktree_common_dir "$abs_dir")"
        if [[ -n "$common_git" ]]; then
            MOUNT_ARGS+=(-v "$common_git:$common_git")
            echo "  $common_git -> $common_git (worktree git dir)"
        fi
        continue
    fi

    stage="$(mktemp -d)"
    git clone --quiet "$abs_dir" "$stage/skip-volume"

    # Sanitize base for docker volume naming (alphanumeric, ., -, _ only)
    safe_base="$(printf '%s' "$base" | tr -c '[:alnum:]._-' '_')"
    vol_name="skip-proj-${safe_base}-$(date +%s)-$RANDOM"
    docker volume create "$vol_name" >/dev/null
    tar -C "$stage/skip-volume" -cf - . \
        | populate_volume_from_tar "$vol_name" "tar -xf - -C /dst"
    rm -rf "$stage"

    PROJECT_VOLUMES+=("$vol_name"$'\t'"$abs_dir"$'\t'"$base")
    MOUNT_ARGS+=(-v "$vol_name:$WORKDIR/$base")
done

echo "Running container with mounts:"
for entry in "${PROJECT_VOLUMES[@]}"; do
    IFS=$'\t' read -r vol src base <<< "$entry"
    echo "  $src -> $WORKDIR/$base (volume: $vol)"
done
for entry in "${PROJECT_BINDS[@]}"; do
    IFS=$'\t' read -r src base <<< "$entry"
    echo "  $src -> $WORKDIR/$base (bind)"
done

# --- Azure CLI + credentials (opt-in via --azure) ---
AZURE_MOUNT_ARGS=()
if [[ "$MOUNT_AZURE" == true ]]; then
    AZURE_DIR="${AZURE_CONFIG_DIR:-$HOME/.azure}"
    if [[ -d "$AZURE_DIR" ]]; then
        AZURE_VOLUME="$(docker volume create)"
        SESSION_VOLUMES+=("$AZURE_VOLUME")
        # Exclude volatile subdirs the az CLI writes to while running
        # (commands/, logs/, telemetry/). A concurrent `az` invocation
        # rotates files under commands/ mid-walk, tripping tar with EACCES
        # on a file that gets unlinked between readdir and open. These
        # dirs also aren't needed for auth inside the container.
        tar -C "$AZURE_DIR" \
            --exclude=./commands \
            --exclude=./logs \
            --exclude=./telemetry \
            --ignore-failed-read \
            -cf - . \
            | populate_volume_from_tar "$AZURE_VOLUME" \
                "tar -xf - -C /dst && chmod -R u+rwX,go-rwx /dst"
        AZURE_MOUNT_ARGS=(-v "$AZURE_VOLUME:/home/skip/.azure")
    else
        echo "Warning: Azure config dir '$AZURE_DIR' not found. Azure auth may fail." >&2
    fi
    # Mount the az binary from the host if available. The Debian/Ubuntu apt
    # install ships /usr/bin/az as a thin bash wrapper that invokes
    # `$bin_dir/../../opt/az/bin/python3 -Im azure.cli`. That relative path
    # only resolves to /opt/az when the wrapper itself sits in /usr/bin —
    # mounting it under /usr/local/bin lands on /usr/opt/az and breaks.
    # When the host install matches that layout, mount the wrapper at
    # /usr/bin/az and bind-mount /opt/az alongside so the bundled python +
    # azure.cli module are visible. Otherwise fall back to /usr/local/bin
    # (works for pip/single-file installs).
    if command -v az &>/dev/null; then
        real_az="$(readlink -f "$(command -v az)")"
        if [[ -d /opt/az ]] && grep -q '/opt/az/bin/python3' "$real_az" 2>/dev/null; then
            AZURE_MOUNT_ARGS+=(-v "$real_az:/usr/bin/az:ro" -v /opt/az:/opt/az:ro)
        else
            AZURE_MOUNT_ARGS+=(-v "$real_az:/usr/local/bin/az:ro")
        fi
    else
        echo "Warning: az not found on host PATH. Azure CLI binary mount skipped." >&2
    fi
fi

# --- Kubeconfig (opt-in via --kube[=PATH]) ---
# Source resolution priority:
#   1. --kube=PATH argument (explicit override)
#   2. $KUBECONFIG env var (first existing entry if colon-list)
#   3. ~/.kube/infra-config (default)
# The file lands at /home/skip/.kube/config inside the container so kubectl's
# default lookup finds it without needing a KUBECONFIG env var.
KUBE_MOUNT_ARGS=()
if [[ "$MOUNT_KUBE" == true ]]; then
    KUBECONFIG_SRC=""
    if [[ -n "$KUBE_PATH" ]]; then
        KUBECONFIG_SRC="$KUBE_PATH"
    elif [[ -n "${KUBECONFIG:-}" ]]; then
        IFS=':' read -ra kube_paths <<< "$KUBECONFIG"
        for p in "${kube_paths[@]}"; do
            if [[ -f "$p" ]]; then
                KUBECONFIG_SRC="$p"
                break
            fi
        done
    else
        KUBECONFIG_SRC="$HOME/.kube/infra-config"
    fi
    if [[ -f "$KUBECONFIG_SRC" ]]; then
        KUBE_VOLUME="$(docker volume create)"
        SESSION_VOLUMES+=("$KUBE_VOLUME")
        cat "$KUBECONFIG_SRC" \
            | populate_volume_from_tar "$KUBE_VOLUME" \
                "cat > /dst/config && chmod 600 /dst/config"
        KUBE_MOUNT_ARGS=(-v "$KUBE_VOLUME:/home/skip/.kube")
        echo "  $KUBECONFIG_SRC -> /home/skip/.kube/config"
    else
        echo "Warning: kubeconfig '$KUBECONFIG_SRC' not found. kubectl may not work." >&2
    fi
fi

# --- Gitconfig (opt-in via --gitconfig) ---
# Volumes become directories, not files, so we can't mount directly at
# /home/skip/.gitconfig. Instead, drop the file into a volume dir and
# point git at it via GIT_CONFIG_GLOBAL.
GITCONFIG_MOUNT_ARGS=()
GITCONFIG_ENV_ARGS=()
if [[ "$MOUNT_GITCONFIG" == true ]]; then
    GITCONFIG_SRC="$HOME/.gitconfig"
    if [[ -f "$GITCONFIG_SRC" ]]; then
        GITCONFIG_VOLUME="$(docker volume create)"
        SESSION_VOLUMES+=("$GITCONFIG_VOLUME")
        cat "$GITCONFIG_SRC" \
            | populate_volume_from_tar "$GITCONFIG_VOLUME" \
                "cat > /dst/gitconfig && chmod 644 /dst/gitconfig"
        GITCONFIG_MOUNT_ARGS=(-v "$GITCONFIG_VOLUME:/home/skip/.gitconfig.d")
        GITCONFIG_ENV_ARGS=(-e GIT_CONFIG_GLOBAL=/home/skip/.gitconfig.d/gitconfig)
    else
        echo "Warning: Gitconfig '$GITCONFIG_SRC' not found." >&2
    fi
fi

# --- Global skip config dir (settings, hooks, statusline) ---
# Populated into an anonymous volume rather than bind-mounted so the
# container can write to ~/.skip (memory, session state, etc.) without
# touching the host and without hitting userns-remap permission issues.
# Listed in SESSION_VOLUMES so the cleanup message includes it in the
# 'docker volume rm' line the user runs when tearing the session down.
SKIP_CONFIG_MOUNT_ARGS=()
SKIP_CONFIG_VOLUME="$(docker volume create)"
SESSION_VOLUMES+=("$SKIP_CONFIG_VOLUME")

SKIP_SETTINGS_DIR="$SCRIPT_DIR/skip"
if [[ -d "$SKIP_SETTINGS_DIR" ]] && [[ -n "$(ls -A "$SKIP_SETTINGS_DIR" 2>/dev/null)" ]]; then
    tar -C "$SKIP_SETTINGS_DIR" -cf - . \
        | populate_volume_from_tar "$SKIP_CONFIG_VOLUME" \
            "tar -xf - -C /dst"
fi

GLOBAL_DIR="$SCRIPT_DIR/global"
if [[ -d "$GLOBAL_DIR" ]] && [[ -n "$(ls -A "$GLOBAL_DIR" 2>/dev/null)" ]]; then
    tar -C "$GLOBAL_DIR" -cf - . \
        | populate_volume_from_tar "$SKIP_CONFIG_VOLUME" \
            "tar -xf - -C /dst"
fi

SKIP_CONFIG_MOUNT_ARGS=(-v "$SKIP_CONFIG_VOLUME:/home/skip/.skip")


# --- OpenCode global config dir ---
# Mounts the opencode config and plugins from the dotfiles into
# ~/.config/opencode so opencode can find them inside the container.
OPENCODE_CONFIG_MOUNT_ARGS=()
OPENCODE_CONFIG_VOLUME="$(docker volume create)"
SESSION_VOLUMES+=("$OPENCODE_CONFIG_VOLUME")

OPENCODE_DIR="$SCRIPT_DIR/opencode"
if [[ -d "$OPENCODE_DIR" ]] && [[ -n "$(ls -A "$OPENCODE_DIR" 2>/dev/null)" ]]; then
    tar -C "$OPENCODE_DIR" -chf - . \
        | populate_volume_from_tar "$OPENCODE_CONFIG_VOLUME" \
            "tar -xf - -C /dst"
fi

OPENCODE_CONFIG_MOUNT_ARGS=(-v "$OPENCODE_CONFIG_VOLUME:/home/skip/.config/opencode")

# --- Go toolchain (opt-in via --go) ---
# --- Go toolchain (opt-in via --go) ---
GO_MOUNT_ARGS=()
if [[ "$MOUNT_GO" == true ]]; then
    if [[ -d "/usr/local/go" ]]; then
        GO_MOUNT_ARGS=(-v /usr/local/go:/usr/local/go:ro)
    else
        echo "Warning: /usr/local/go not found on host. Go mount skipped." >&2
    fi
fi

# --- Rust toolchain (opt-in via --rust) ---
RUST_MOUNT_ARGS=()
if [[ "$MOUNT_RUST" == true ]]; then
    if [[ -d "$HOME/.cargo" ]]; then
        RUST_MOUNT_ARGS+=(-v "$HOME/.cargo:/home/skip/.cargo")
    else
        echo "Warning: $HOME/.cargo not found on host. Cargo mount skipped." >&2
    fi
    if [[ -d "$HOME/.rustup" ]]; then
        RUST_MOUNT_ARGS+=(-v "$HOME/.rustup:/home/skip/.rustup")
    fi
fi

# Resolve a host CLI to mounts that expose it inside the container. Two
# install shapes are supported:
#   1. Native ELF (official installer, e.g. ~/.local/share/claude/versions/X
#      or ~/.opencode/bin/opencode) — bind-mount the binary at
#      /usr/local/bin/<cmd>; no wrapper needed.
#   2. npm global install — mount the package directory at its real path so
#      node module resolution works, plus a tiny `node $real_bin` wrapper at
#      /usr/local/bin/<cmd>.
# Appends -v args to the named array. Prints a warning and leaves the array
# untouched if the CLI can't be found.
resolve_cli_mounts() {
    local cmd="$1" pkg_name="$2" out_var="$3"
    if ! command -v "$cmd" &>/dev/null; then
        echo "Warning: $cmd not found on host PATH. --$cmd flag ignored." >&2
        return
    fi
    local real_bin
    real_bin="$(readlink -f "$(command -v "$cmd")")"

    if [[ -x "$real_bin" ]] && LC_ALL=C head -c 4 "$real_bin" 2>/dev/null \
            | grep -q $'^\x7fELF'; then
        echo "  $real_bin -> /usr/local/bin/$cmd (ro)"
        eval "$out_var+=(-v \"\$real_bin:/usr/local/bin/$cmd:ro\")"
        return
    fi

    local npm_root pkg_dir
    npm_root="$(npm root -g 2>/dev/null || echo /usr/local/lib/node_modules)"
    pkg_dir="$npm_root/$pkg_name"
    if [[ ! -d "$pkg_dir" ]]; then
        echo "Warning: $cmd at $real_bin is not a native binary and $pkg_dir is missing. --$cmd flag ignored." >&2
        return
    fi
    echo "  $pkg_dir -> $pkg_dir (ro)"
    eval "$out_var+=(-v \"\$pkg_dir:\$pkg_dir:ro\")"

    local wrapper
    wrapper="$(mktemp)"
    cat > "$wrapper" << WRAP
#!/bin/sh
exec node "$real_bin" "\$@"
WRAP
    chmod +x "$wrapper"
    echo "  $real_bin -> /usr/local/bin/$cmd (wrapper)"
    eval "$out_var+=(-v \"\$wrapper:/usr/local/bin/$cmd:ro\")"
}

# --- OpenCode CLI (opt-in via --opencode) ---
OPENCODE_CLI_MOUNT_ARGS=()
if [[ "$MOUNT_OPENCODE" == true ]]; then
    resolve_cli_mounts opencode opencode-ai OPENCODE_CLI_MOUNT_ARGS
fi

# --- Claude Code CLI (opt-in via --claude) ---
# The official installer (claude.ai/install.sh) stores the binary at
# $HOME/.local/share/claude/versions/<ver> with $HOME/.local/bin/claude
# as a symlink to it. The binary self-checks that layout at startup —
# a plain bind-mount to /usr/local/bin/claude trips
# "claude command at .../.local/bin/claude missing or broken · run
# claude install to repair". Detect that layout and replicate it inside
# the container by populating a volume at /home/skip/.local with the
# active version + symlink, plus a tiny /usr/local/bin/claude shim that
# execs through the expected path.
CLAUDE_CLI_MOUNT_ARGS=()
if [[ "$MOUNT_CLAUDE" == true ]]; then
    if ! command -v claude &>/dev/null; then
        echo "Warning: claude not found on host PATH. --claude flag ignored." >&2
    else
        claude_real="$(readlink -f "$(command -v claude)")"
        claude_host_share="$HOME/.local/share/claude"
        if [[ -x "$claude_real" ]] && [[ "$claude_real" == "$claude_host_share"/versions/* ]]; then
            version_name="$(basename "$claude_real")"
            CLAUDE_VOLUME="$(docker volume create)"
            SESSION_VOLUMES+=("$CLAUDE_VOLUME")
            tar -C "$claude_host_share/versions" -cf - "$version_name" \
                | populate_volume_from_tar "$CLAUDE_VOLUME" \
                    "mkdir -p /dst/share/claude/versions /dst/bin && tar -xf - -C /dst/share/claude/versions && ln -sf /home/skip/.local/share/claude/versions/$version_name /dst/bin/claude"
            CLAUDE_CLI_MOUNT_ARGS+=(-v "$CLAUDE_VOLUME:/home/skip/.local")

            claude_wrapper="$(mktemp)"
            cat > "$claude_wrapper" << WRAP
#!/bin/sh
exec /home/skip/.local/bin/claude "\$@"
WRAP
            chmod +x "$claude_wrapper"
            CLAUDE_CLI_MOUNT_ARGS+=(-v "$claude_wrapper:/usr/local/bin/claude:ro")
            echo "  $claude_real -> /home/skip/.local/share/claude/versions/$version_name (volume)"
        else
            resolve_cli_mounts claude @anthropic-ai/claude-code CLAUDE_CLI_MOUNT_ARGS
        fi
    fi
fi

# --- Claude Code config dir (opt-in via --claude) ---
# Mounts the claude config from dotfiles into ~/.claude so settings,
# hooks, permissions, etc. are available inside the container.
CLAUDE_CONFIG_MOUNT_ARGS=()
if [[ "$MOUNT_CLAUDE" == true ]]; then
    CLAUDE_CONFIG_VOLUME="$(docker volume create)"
    SESSION_VOLUMES+=("$CLAUDE_CONFIG_VOLUME")

    CLAUDE_DIR="$SCRIPT_DIR/claude"
    if [[ -d "$CLAUDE_DIR" ]] && [[ -n "$(ls -A "$CLAUDE_DIR" 2>/dev/null)" ]]; then
        tar -C "$CLAUDE_DIR" -cf - . \
            | populate_volume_from_tar "$CLAUDE_CONFIG_VOLUME" \
                "tar -xf - -C /dst"
    fi

    CLAUDE_CONFIG_MOUNT_ARGS=(-v "$CLAUDE_CONFIG_VOLUME:/home/skip/.claude")
fi

# --- Bash config files ---
# Bind-mount .bashrc / .bash_aliases from the host read-only as .bashrc.home
# / .bash_alias.home so the image's own .bashrc (which sources them) stays
# intact. Named volumes can't have their subpaths mounted via
# `-v volume/file:target` (Docker parses the whole string as a volume name
# and rejects the `/`), and these files don't need writability inside the
# container. World-readable (644) perms mean even a userns-remapped
# container UID can read them.
BASH_CONFIG_MOUNT_ARGS=()
if [[ -f "$HOME/.bashrc" ]]; then
    BASH_CONFIG_MOUNT_ARGS+=(-v "$HOME/.bashrc:/home/skip/.bashrc.home:ro")
fi
if [[ -f "$HOME/.bash_aliases" ]]; then
    BASH_CONFIG_MOUNT_ARGS+=(-v "$HOME/.bash_aliases:/home/skip/.bash_alias.home:ro")
fi

# --- Python tooling: uv, uvx, pytest (auto-detected) ---
# Mount the host's uv/uvx and pytest whenever they're on the host PATH.
# The container already has python3 from apt. --python additionally
# shares the host's uv cache (read-write).
PYTHON_MOUNT_ARGS=()
for py_cmd in uv uvx; do
    if command -v "$py_cmd" &>/dev/null; then
        py_bin="$(readlink -f "$(command -v "$py_cmd")")"
        echo "  $py_bin -> /usr/local/bin/$py_cmd (ro)"
        PYTHON_MOUNT_ARGS+=(-v "$py_bin:/usr/local/bin/$py_cmd:ro")
    fi
done
if [[ "$MOUNT_PYTHON" == true ]]; then
    if ! command -v uv &>/dev/null; then
        echo "Warning: uv not found on host PATH. --python cache mount skipped." >&2
    elif [[ -d "$HOME/.cache/uv" ]]; then
        echo "  $HOME/.cache/uv -> /home/skip/.cache/uv"
        PYTHON_MOUNT_ARGS+=(-v "$HOME/.cache/uv:/home/skip/.cache/uv")
    fi
fi

# pytest is a script whose shebang points at a venv's python (uv tool /
# pipx install), so mount the venv and the interpreter it was built
# from at their host paths, then the script at /usr/local/bin/pytest.
# Venvs built on the host's system python are skipped: their
# bin/python links to a /usr/bin/python3.X the container doesn't have.
resolve_pytest_mounts() {
    local script interp venv real_interp py_root
    script="$(readlink -f "$(command -v pytest)")"
    interp="$(head -n1 "$script")"
    interp="${interp#\#!}"
    interp="${interp%% *}"
    venv="$(dirname "$(dirname "$interp")")"
    if [[ ! -f "$venv/pyvenv.cfg" ]]; then
        echo "Warning: pytest at $script isn't in a venv (shebang: $interp). Not mounted; use 'uv tool install pytest' or 'pipx install pytest' on the host." >&2
        return
    fi
    real_interp="$(readlink -f "$interp")"
    if [[ "$real_interp" == "$HOME/.local/share/uv/python/"* ]]; then
        # Mount all uv-managed pythons: venvs may link via the
        # cpython-3.X minor-version symlink dir, not the real one.
        py_root="$HOME/.local/share/uv/python"
    elif [[ "$real_interp" == /usr/* ]]; then
        echo "Warning: pytest venv $venv uses the host's system python ($real_interp). Not mounted; reinstall with 'uv tool install --python-preference only-managed pytest'." >&2
        return
    else
        # e.g. pyenv: ~/.pyenv/versions/3.12.1/bin/python3.12
        py_root="$(dirname "$(dirname "$real_interp")")"
    fi
    echo "  $venv -> $venv (ro)"
    echo "  $py_root -> $py_root (ro)"
    echo "  $script -> /usr/local/bin/pytest (ro)"
    PYTHON_MOUNT_ARGS+=(-v "$venv:$venv:ro" -v "$py_root:$py_root:ro" \
        -v "$script:/usr/local/bin/pytest:ro")
}
if command -v pytest &>/dev/null; then
    resolve_pytest_mounts
fi

# --- npm global tools (opt-in via --npm) ---
# Mount the host's npm globally-installed packages (typescript, tsx,
# etc.) so they are available in the container without baking them in.
# The node_modules are mounted at a non-conflicting path and binaries
# get wrapper scripts.
NPM_MOUNT_ARGS=()
NPM_ENV_ARGS=()
if [[ "$MOUNT_NPM" == true ]]; then
    host_npm_root="$(npm root -g 2>/dev/null || echo /usr/local/lib/node_modules)"
    if [[ -d "$host_npm_root" ]]; then
        mount_npm_root="/usr/local/lib/host-npm-global"
        echo "  $host_npm_root -> $mount_npm_root (ro)"
        NPM_MOUNT_ARGS+=(-v "$host_npm_root:$mount_npm_root:ro")
        NPM_ENV_ARGS=(-e NODE_PATH="$mount_npm_root")

        # `npm bin -g` was removed in npm v9; derive the bin dir from prefix.
        npm_prefix="$(npm prefix -g 2>/dev/null || true)"
        npm_bin_dir="${npm_prefix:+$npm_prefix/bin}"
        npm_bin_dir="${npm_bin_dir:-/usr/local/bin}"
        for bin_path in "$npm_bin_dir"/*; do
            [[ -f "$bin_path" || -L "$bin_path" ]] || continue
            name="$(basename "$bin_path")"
            [[ "$name" =~ ^(node|npm|npx|corepack|opencode|claude)$ ]] && continue

            real_bin="$(readlink -f "$bin_path")"
            # Skip anything not actually under the npm global root (node, nvm
            # shims, unrelated tools on PATH).
            [[ "$real_bin" == "$host_npm_root"/* ]] || continue
            suffix="${real_bin#"$host_npm_root"}"
            mounted_bin="$mount_npm_root$suffix"

            wrapper="$(mktemp)"
            cat > "$wrapper" << WRAP
#!/bin/sh
exec node "$mounted_bin" "\$@"
WRAP
            chmod +x "$wrapper"
            echo "  $name -> /usr/local/bin/$name (npm global wrapper)"
            NPM_MOUNT_ARGS+=(-v "$wrapper:/usr/local/bin/$name:ro")
        done
    else
        echo "Warning: npm global root not found at $host_npm_root. --npm flag ignored." >&2
    fi
fi

# --- Crossplane CLI (opt-in via --crossplane) ---
# Bind-mount the host's crossplane binary on top of the version baked
# into the image. Useful when the host has a newer release or a local
# build to test against. The upstream binary is statically linked, so a
# straight file bind-mount is sufficient.
CROSSPLANE_MOUNT_ARGS=()
if [[ "$MOUNT_CROSSPLANE" == true ]]; then
    if command -v crossplane &>/dev/null; then
        crossplane_bin="$(readlink -f "$(command -v crossplane)")"
        echo "  $crossplane_bin -> /usr/local/bin/crossplane (ro)"
        CROSSPLANE_MOUNT_ARGS+=(-v "$crossplane_bin:/usr/local/bin/crossplane:ro")
    else
        echo "Warning: crossplane not found on host PATH. --crossplane flag ignored." >&2
    fi
fi

# --- Terraform CLI (opt-in via --terraform) ---
# Bind-mount the host's terraform binary. The upstream binary is
# statically linked, so a straight file bind-mount is sufficient.
TERRAFORM_MOUNT_ARGS=()
if [[ "$MOUNT_TERRAFORM" == true ]]; then
    if command -v terraform &>/dev/null; then
        terraform_bin="$(readlink -f "$(command -v terraform)")"
        echo "  $terraform_bin -> /usr/local/bin/terraform (ro)"
        TERRAFORM_MOUNT_ARGS+=(-v "$terraform_bin:/usr/local/bin/terraform:ro")
    else
        echo "Warning: terraform not found on host PATH. --terraform flag ignored." >&2
    fi
fi

# Build PATH additions for Go and/or Rust. Fetch the container's default
# PATH so toolchain binaries are discoverable without hardcoding.
TOOLCHAIN_ENV_ARGS=()
TOOLCHAIN_PATH_PARTS=()
if [[ "$MOUNT_GO" == true ]] && [[ -d "/usr/local/go" ]]; then
    TOOLCHAIN_PATH_PARTS+=("/usr/local/go/bin")
fi
if [[ "$MOUNT_RUST" == true ]] && [[ -d "$HOME/.cargo" ]]; then
    TOOLCHAIN_PATH_PARTS+=("/home/skip/.cargo/bin")
    CARGO_HOME_ENV=(-e CARGO_HOME=/home/skip/.cargo)
fi
if [[ ${#TOOLCHAIN_PATH_PARTS[@]} -gt 0 ]]; then
    IFS=: toolchain_path="${TOOLCHAIN_PATH_PARTS[*]}"
    container_path="$(docker run --rm --entrypoint bash "$IMAGE_NAME" -c 'echo $PATH' 2>/dev/null)" \
        || container_path="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    TOOLCHAIN_ENV_ARGS=(-e "PATH=$toolchain_path:$container_path")
fi

# --- Per-project memory dirs (opt-in via --memory) ---
# Bind-mount only ~/.skip/projects/<slug>/memory/ from the host so
# memory persists across container runs while the rest of ~/.skip stays
# isolated in the volume above. The slug encodes the container's project
# path: /home/skip/project/<base> -> -home-skip-project-<base>.
# Requires host userns + UID matching (set above) so writes round-trip.
MEMORY_MOUNT_ARGS=()
if [[ "$MOUNT_MEMORY" == true ]]; then
    project_entries=()
    [[ ${#PROJECT_VOLUMES[@]} -gt 0 ]] && project_entries+=("${PROJECT_VOLUMES[@]}")
    [[ ${#PROJECT_BINDS[@]} -gt 0 ]] && project_entries+=("${PROJECT_BINDS[@]}")
    mem_parent_paths=()
    for entry in "${project_entries[@]}"; do
        # base is the last tab-separated field in both array formats
        base="${entry##*$'\t'}"
        slug="-home-skip-project-${base}"
        host_mem="$HOME/.skip/projects/$slug/memory"
        mkdir -p "$host_mem"
        MEMORY_MOUNT_ARGS+=(-v "$host_mem:/home/skip/.skip/projects/$slug/memory")
        mem_parent_paths+=("projects/$slug/memory")
    done
    # Pre-create the parent dirs inside SKIP_CONFIG_VOLUME with skip
    # ownership. Without this, Docker materializes the bind-mount target
    # by creating projects/ and projects/<slug>/ inside the volume as
    # root, and the container user can't traverse or write siblings.
    if [[ ${#mem_parent_paths[@]} -gt 0 ]]; then
        mkdir_args=()
        for p in "${mem_parent_paths[@]}"; do
            mkdir_args+=("/dst/$p")
        done
        docker run --rm --user 0 --entrypoint sh \
            "${USERNS_ARGS[@]}" \
            -v "$SKIP_CONFIG_VOLUME:/dst" \
            "$IMAGE_NAME" \
            -c "mkdir -p ${mkdir_args[*]} && chown -R $SKIP_UID:$SKIP_UID /dst/projects" \
            >/dev/null
    fi
fi

# Attach to the compose-managed network and inject PG* env vars so psql /
# standard postgres client libraries can reach the sidecar by service name.
# Gated on --postgres; without it, falls back to docker's default bridge
# network and no postgres env is set.
NETWORK_ARGS=()
POSTGRES_ENV_ARGS=()
if [[ "$START_POSTGRES" == true ]]; then
    NETWORK_ARGS=(--network "$COMPOSE_NETWORK")
    POSTGRES_ENV_ARGS=(
        -e PGHOST=postgres
        -e PGPORT=5432
        -e PGUSER=skip
        -e PGPASSWORD=skip
        -e PGDATABASE=skip
    )
fi

# --- GPG-encrypted API keys (opt-in via --keys) ---
KEY_ENV_ARGS=()
if [[ "$LOAD_KEYS" == true ]]; then
  KEYS_DIR="${KEYS_DIR:-$HOME/ki}"
  while IFS="=" read -r name value; do
    echo "  $name from $KEYS_DIR/${name,,}.gpg"
    KEY_ENV_ARGS+=(-e "$name=$value")
  done < <("$SCRIPT_DIR/load_keys.sh")
fi

OROUTER_ENV_ARGS=()
if [[ "$LOAD_OROUTER" == true ]]; then
  OROUTER_SCRIPT="$SCRIPT_DIR/load-openrouter-key.sh"
  if [[ -f "$OROUTER_SCRIPT" ]]; then
    source "$OROUTER_SCRIPT"
    OROUTER_ENV_ARGS=(-e "OPENROUTER_API_KEY=$OPENROUTER_API_KEY")
    echo "  OPENROUTER_API_KEY from ~/ki/openrouter_api_key.gpg"
  else
    echo "Warning: $OROUTER_SCRIPT not found. --orouter ignored." >&2
  fi
fi

# --- GitHub CLI auth (opt-in via --gh) ---
GH_ENV_ARGS=()
if [[ "$LOAD_GH" == true ]]; then
  if [[ -z "${GH_TOKEN:-}" ]] && command -v gh &>/dev/null; then
    GH_TOKEN="$(gh auth token 2>/dev/null || true)"
  fi
  if [[ -n "${GH_TOKEN:-}" ]]; then
    export GH_TOKEN
    GH_ENV_ARGS=(-e GH_TOKEN)
    echo "  GH_TOKEN from host gh auth"
  else
    echo "Warning: no GitHub token found (set GH_TOKEN or run 'gh auth login'). --gh ignored." >&2
  fi
fi

docker run -it \
    --name "$CONTAINER_NAME" \
    --label "skip.checkouts=$CHECKOUTS_LABEL" \
    --tmpfs /tmp:exec,nosuid,size=1g \
    --tmpfs /home/skip/.cache:exec,mode=1777 \
    --cap-drop=ALL \
    --security-opt=no-new-privileges \
    --memory=4g \
    --cpus=2 \
    --pids-limit=256 \
    -e ANTHROPIC_API_KEY="${ANTHROPIC_API_KEY:-}" \
    -e DEEPSEEK_API_KEY="${DEEPSEEK_API_KEY:-}" \
    -e CLAUDE_CODE_USE_FOUNDRY=1 \
    -e ANTHROPIC_FOUNDRY_RESOURCE=ia-foundry-coding-prod-eus2 \
    -e ANTHROPIC_DEFAULT_OPUS_MODEL=claude-opus-5-5 \
    -e AZURE_TOKEN_CREDENTIALS=dev \
    -e AZURE_CORE_ENCRYPT_TOKEN_CACHE=false \
    "${TOOLCHAIN_ENV_ARGS[@]}" \
    "${NPM_ENV_ARGS[@]}" \
    "${CARGO_HOME_ENV[@]}" \
    "${USER_ARGS[@]}" \
    "${USERNS_ARGS[@]}" \
    "${HOME_MOUNT_ARGS[@]}" \
    "${POSTGRES_ENV_ARGS[@]}" \
    "${KEY_ENV_ARGS[@]}" \
    "${OROUTER_ENV_ARGS[@]}" \
    "${GH_ENV_ARGS[@]}" \
    "${GITCONFIG_ENV_ARGS[@]}" \
    "${NETWORK_ARGS[@]}" \
    "${AZURE_MOUNT_ARGS[@]}" \
    "${KUBE_MOUNT_ARGS[@]}" \
    "${GITCONFIG_MOUNT_ARGS[@]}" \
    "${SKIP_CONFIG_MOUNT_ARGS[@]}" \
    "${OPENCODE_CONFIG_MOUNT_ARGS[@]}" \
    "${MEMORY_MOUNT_ARGS[@]}" \
    "${GO_MOUNT_ARGS[@]}" \
    "${RUST_MOUNT_ARGS[@]}" \
    "${OPENCODE_CLI_MOUNT_ARGS[@]}" \
    "${CLAUDE_CLI_MOUNT_ARGS[@]}" \
    "${CLAUDE_CONFIG_MOUNT_ARGS[@]}" \
    "${BASH_CONFIG_MOUNT_ARGS[@]}" \
    "${PYTHON_MOUNT_ARGS[@]}" \
    "${NPM_MOUNT_ARGS[@]}" \
    "${CROSSPLANE_MOUNT_ARGS[@]}" \
    "${TERRAFORM_MOUNT_ARGS[@]}" \
    "${MOUNT_ARGS[@]}" \
    "$IMAGE_NAME"
