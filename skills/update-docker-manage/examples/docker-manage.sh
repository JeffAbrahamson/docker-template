#!/bin/bash
set -euo pipefail

# Resolve Compose relative to this script, regardless of the caller's cwd.
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
docker_compose() {
    docker compose -f "$script_dir/compose.yml" "$@"
}
# Read the project name (honouring COMPOSE_PROJECT_NAME) and the image label
# that scopes pruning to this repository. compose.yml sets the label from
# name: through a YAML anchor.
label_key="dev.docker-manage.project"
read_compose_config() {
    local config
    config="$(docker_compose config)" || return
    # Strip YAML quoting, which config keeps for values such as "2024".
    local unquote='s/^"\(.*\)"$/\1/;s/^'"'"'\(.*\)'"'"'$/\1/'
    compose_project="$(sed -n 's/^name: //p' <<< "$config" | sed "$unquote")"
    image_label="$(sed -n '/^ *dev\.docker-manage\.project: /{s/^[^:]*: //p;q;}' <<< "$config" | sed "$unquote")"
    if [ -z "$compose_project" ] || [ -z "$image_label" ]; then
        echo "Could not read the Compose project name and $label_key build label." >&2
        return 1
    fi
}
# The daemon's clock, for comparing with image creation times.
daemon_now() {
    docker system info --format '{{.SystemTime}}'
}

BUILD_NOCACHE=""
usage() {
    echo "Usage: $0 [-b] build|test|sh|down [arguments...]"
    echo "  -b  Rebuild the selected service without Docker cache"
}
while getopts ":b" opt; do
    case "$opt" in
        b) BUILD_NOCACHE=1 ;;
        *) usage >&2; exit 1 ;;
    esac
done
shift $((OPTIND - 1))
action="${1:-}"
if [ "$#" -gt 0 ]; then shift; fi

maybe_build_nocache() {
    if [ -n "$BUILD_NOCACHE" ]; then
        docker_compose build --no-cache "$1"
    fi
}

# Remove one per-run project: containers, networks, volumes, and images
# built for it without an explicit tag (Compose names those <project>-<service>).
# Remove those images by name, so IDs shared with other tags survive. Avoid
# `down --rmi local`: with --remove-orphans, Compose 5.8 also removes
# explicitly tagged images.
remove_run_project() {
    local status=0 images
    docker_compose -p "$1" down --volumes --remove-orphans || status=$?
    if [ "$status" -eq 0 ]; then
        images="$(docker images --format '{{.Repository}}:{{.Tag}}' --filter "reference=$1-*")" || status=$?
        if [ "$status" -eq 0 ] && [ -n "$images" ]; then
            # shellcheck disable=SC2086 # image names are space-free
            docker rmi $images > /dev/null || status=$?
        fi
    fi
    if [ "$status" -ne 0 ]; then
        echo "Could not remove Compose project $1." >&2
    fi
    return "$status"
}
# Remove this repository's superseded (dangling) images; extra filters, such
# as until=, narrow the selection. Keep tagged images and the build cache.
prune_superseded_images() {
    docker image prune -f --filter "label=$label_key=$image_label" "$@" > /dev/null || {
        local status=$?
        echo "Could not prune superseded images (label=$label_key=$image_label)." >&2
        return "$status"
    }
}

cleanup_run() {
    local status=$? cleanup_status=0
    # Let cleanup finish even if the user presses Ctrl-C again.
    trap '' INT TERM
    trap - EXIT
    remove_run_project "$run_project" || cleanup_status=$?
    # Only images older than this run: a concurrent run may have just built
    # an image that this run's rebuild left dangling before its container.
    prune_superseded_images --filter "until=$run_started" || cleanup_status=$?
    if [ -n "$run_signal" ]; then
        # Re-raise, so callers such as shell loops see the signal.
        trap - "$run_signal"
        kill -s "$run_signal" "$$"
    fi
    if [ "$status" -eq 0 ]; then status=$cleanup_status; fi
    exit "$status"
}
# Stop the running command, wait for it, then exit (and clean up). Send TERM
# even for INT: background commands start with SIGINT ignored. Use $!, which
# is set as soon as the command is forked.
stop_run() {
    trap '' INT TERM
    run_signal="$1"
    local pid="${!:-}"
    if [ -n "$pid" ]; then
        kill -s TERM "$pid" 2> /dev/null || true
        wait "$pid" || true
    fi
    exit "$2"
}

# One-shot commands run in their own Compose project, removed on exit. The
# random suffix keeps concurrent runs apart, even across containers sharing
# a Docker daemon.
# Run a docker command in the background and wait, so signal traps run at
# once. Background docker itself, not a shell function, so $! is its PID.
# Keep stdin, which background commands would otherwise lose.
wait_for() {
    "$@" <&0 &
    wait "$!"
}

run_disposable() {
    read_compose_config || exit 1
    run_project="${compose_project}-run-$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
    run_started="$(daemon_now)"
    run_signal=""
    trap cleanup_run EXIT
    trap 'stop_run INT 130' INT
    trap 'stop_run TERM 143' TERM
    local compose=(docker compose -f "$script_dir/compose.yml" -p "$run_project")
    if [ -n "$BUILD_NOCACHE" ]; then
        wait_for "${compose[@]}" build --no-cache "$1"
    fi
    wait_for "${compose[@]}" run --rm --build "$@"
}

# Per-run projects of this repository with resources but no active
# container. ls -a misses projects reduced to networks or volumes. A run is
# not caught between creating its network and its first container: Compose
# pulls and builds before creating either, so that window is very short.
leftover_run_projects() {
    local listing project active status=0
    listing="$(docker ps -a --format '{{.Label "com.docker.compose.project"}}')" || return
    listing+=$'\n'"$(docker network ls --format '{{.Label "com.docker.compose.project"}}')" || return
    listing+=$'\n'"$(docker volume ls --format '{{.Label "com.docker.compose.project"}}')" || return
    while IFS= read -r project; do
        [[ "$project" =~ ^"$compose_project"-run-[0-9a-f]{12}$ ]] || continue
        # Skip runs in progress: another terminal or CI job may own them.
        active="$(docker ps -aq --filter "label=com.docker.compose.project=$project" \
            --filter status=created --filter status=running \
            --filter status=restarting --filter status=paused)" || {
            status=$?
            echo "Could not check whether $project is in use; leaving it." >&2
            continue
        }
        if [ -z "$active" ]; then printf '%s\n' "$project"; fi
    done < <(sort -u <<< "$listing")
    return "$status"
}

case "$action" in
    build)
        if [ "$#" -eq 0 ]; then
            run_disposable dev-compile
        else
            # Adapt this runner when changing the project's build system.
            run_disposable dev-compile /bin/bash -c \
                'exec make -j "$(nproc)" -k "$@"' -- "$@"
        fi
        ;;
    test)
        if [ "$#" -eq 0 ]; then
            run_disposable dev-test
        else
            # Adapt this runner when changing the project's test system.
            run_disposable dev-test make test "$@"
        fi
        ;;
    sh)
        maybe_build_nocache dev-sh
        docker_compose up -d --build dev-sh
        shell_status=0
        docker_compose exec dev-sh /usr/local/bin/entrypoint.sh /bin/bash "$@" || shell_status=$?

        # Count interactive bash terminals, excluding the sleep process.
        # Cleanup must also run when the shell returns a nonzero status.
        cleanup_status=0
        num_shells=$(docker_compose exec -T dev-sh ps -eo tty,comm |
            awk '$1 ~ /^pts\// && $2=="bash" {print $1}' | sort -u | wc -l) || cleanup_status=$?
        if [ "$cleanup_status" -ne 0 ]; then
            echo "Could not check remaining shells; leaving dev-sh running." >&2
        elif [ "$num_shells" -ne 0 ]; then
            echo "${num_shells} shells still running."
        else
            docker_compose stop dev-sh || cleanup_status=$?
            if [ "$cleanup_status" -ne 0 ]; then
                echo "Could not stop dev-sh." >&2
            fi
        fi
        if [ "$shell_status" -eq 0 ]; then shell_status=$cleanup_status; fi
        exit "$shell_status"
        ;;
    down)
        status=0
        # --remove-orphans also stops services since removed from compose.yml.
        docker_compose down --remove-orphans || status=$?
        # Also remove per-run projects left by killed runs or failed cleanups.
        if read_compose_config; then
            # Only images already dangling now; see cleanup_run.
            now="$(daemon_now)" || status=$?
            leftovers="$(leftover_run_projects)" || status=$?
            while IFS= read -r project; do
                if [ -n "$project" ]; then remove_run_project "$project" || status=$?; fi
            done <<< "$leftovers"
            if [ -n "$now" ]; then
                prune_superseded_images --filter "until=$now" || status=$?
            fi
        else
            status=1
        fi
        exit "$status"
        ;;
    *)
        usage >&2
        if [ -n "$action" ]; then
            echo "Unrecognised action: $action" >&2
        fi
        exit 1
        ;;
esac
