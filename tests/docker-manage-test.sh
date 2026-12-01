#!/bin/bash
set -euo pipefail

# Run on the host: Docker is mocked, so no images or containers are needed.
repository_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
launcher="$repository_dir/docker/docker-manage.sh"
compose_file="$repository_dir/docker/compose.yml"
temporary_dir="$(mktemp -d)"
trap 'rm -rf -- "$temporary_dir"' EXIT
export DOCKER_TEST_LOG="$temporary_dir/calls"
export PATH="$temporary_dir:$PATH"

cat > "$temporary_dir/docker" <<'MOCK'
#!/bin/bash
set -euo pipefail
# Log per-run project names (random suffixes) separately, then normalise them.
args=()
for arg in "$@"; do
    if [[ "$arg" =~ ^docker-template-run-[0-9a-f]{12}$ ]]; then
        printf '%s\n' "$arg" >> "$DOCKER_TEST_LOG.projects"
        arg=docker-template-run-RANDOM
    elif [[ "$arg" =~ ^reference=docker-template-run-[0-9a-f]{12}-\*$ ]]; then
        arg='reference=docker-template-run-RANDOM-*'
    elif [[ "$arg" =~ ^label=com.docker.compose.project=docker-template-run-[0-9a-f]{12}$ ]]; then
        arg=label=com.docker.compose.project=docker-template-run-RANDOM
    elif [[ "$arg" =~ ^until=. ]]; then
        arg=until=TIME
    fi
    args+=("$arg")
done
printf '%q ' "${args[@]}" >> "$DOCKER_TEST_LOG"
printf '\n' >> "$DOCKER_TEST_LOG"
if [ "$1" = image ] && [ "$2" = prune ]; then exit "${PRUNE_STATUS:-0}"; fi
if [ "$1" = images ]; then printf '%s' "${RUN_IMAGES:-}"; exit "${IMAGES_STATUS:-0}"; fi
if [ "$1" = system ]; then echo 2026-01-01T00:00:00.0+00:00; exit "${TIME_STATUS:-0}"; fi
if [ "$1" = ps ] && [ "$2" = -aq ]; then
    # Report a container for runs listed as still active.
    for project in ${ACTIVE_RUNS:-}; do
        [ "$4" != "label=com.docker.compose.project=$project" ] || echo cid
    done
    exit "${ACTIVE_STATUS:-0}"
fi
if [ "$1" = ps ]; then printf '%s' "${CONTAINER_PROJECTS:-}"; exit 0; fi
if [ "$1" = network ]; then printf '%s' "${NETWORK_PROJECTS:-}"; exit "${NETWORK_STATUS:-0}"; fi
if [ "$1" = volume ]; then printf '%s' "${VOLUME_PROJECTS:-}"; exit 0; fi
if [ "$1" = rmi ]; then exit "${RMI_STATUS:-0}"; fi
[ "$1" = compose ] && [ "$2" = -f ] || exit 99
shift 3
if [ "$1" = -p ]; then
    [ "$3" != down ] || printf '%s\n' "$2" >> "$DOCKER_TEST_LOG.removed"
    shift 2
    [ "$1" != down ] || exit "${RUN_DOWN_STATUS:-0}"
fi
case "$1" in
    build)
        if [ -n "${BUILD_SLEEP:-}" ]; then
            echo "$$" > "$DOCKER_TEST_LOG.run-pid"
            exec sleep "$BUILD_SLEEP"
        fi
        exit "${BUILD_STATUS:-0}"
        ;;
    run)
        if [ -n "${RUN_SLEEP:-}" ]; then
            echo "$$" > "$DOCKER_TEST_LOG.run-pid"
            exec sleep "$RUN_SLEEP"
        fi
        exit "${RUN_STATUS:-0}"
        ;;
    config) printf '%s' "${CONFIG_OUTPUT-$'name: docker-template\nservices:\n  s:\n    name: not-this\n    build:\n      labels:\n        dev.docker-manage.project: docker-template\n'}" ;;
    up) exit "${UP_STATUS:-0}" ;;
    exec)
        if [ "${2:-}" = -T ]; then
            printf '%s' "${OTHER_SHELLS:-}"
            exit "${PS_STATUS:-0}"
        fi
        exit "${SHELL_STATUS:-0}"
        ;;
    stop) exit "${STOP_STATUS:-0}" ;;
    down) exit "${DOWN_STATUS:-0}" ;;
    *) exit 98 ;;
esac
MOCK
chmod +x "$temporary_dir/docker"

fail() { echo "FAIL: $*" >&2; exit 1; }
run_launcher() {
    : > "$DOCKER_TEST_LOG"
    : > "$DOCKER_TEST_LOG.projects"
    : > "$DOCKER_TEST_LOG.removed"
    status=0
    (cd "$temporary_dir" && "$launcher" "$@") > "$temporary_dir/output" 2>&1 || status=$?
    calls=()
    while IFS= read -r line; do calls+=("$line"); done < "$DOCKER_TEST_LOG"
}
expect_output() { grep -qxF -- "$1" "$temporary_dir/output" || fail "Missing output: $1"; }
expect_status() { [ "$status" -eq "$1" ] || fail "Expected status $1, got $status"; }
expect_count() { [ "${#calls[@]}" -eq "$1" ] || fail "Expected $1 Docker calls, got ${#calls[@]}"; }
expect_raw_call() {
    local index="$1" expected
    shift
    [ "$index" -lt "${#calls[@]}" ] || fail "Missing Docker call $index; got ${#calls[@]} calls"
    printf -v expected '%q ' "$@"
    [ "${calls[index]}" = "$expected" ] || fail "Unexpected Docker call: ${calls[index]} (expected $expected)"
}
expect_call() { local index="$1"; shift; expect_raw_call "$index" compose -f "$compose_file" "$@"; }
run_project=(-p docker-template-run-RANDOM)
# A one-shot command reads the project name, runs in its own project, and
# removes that project and superseded images afterwards.
expect_one_shot() {
    local last=$((${#calls[@]} - 1))
    expect_call 0 config
    expect_raw_call 1 system info --format '{{.SystemTime}}'
    expect_call "$((last - 2))" "${run_project[@]}" down --volumes --remove-orphans
    expect_raw_call "$((last - 1))" images --format '{{.Repository}}:{{.Tag}}' --filter 'reference=docker-template-run-RANDOM-*'
    expect_raw_call "$last" image prune -f --filter label=dev.docker-manage.project=docker-template --filter until=TIME
    [ "$(sort -u "$DOCKER_TEST_LOG.projects" | wc -l)" -eq 1 ] || fail 'Per-run project name changed within a run'
}

# Resolve Compose independently of cwd and preserve selector boundaries.
run_launcher test
expect_status 0
expect_count 6
expect_call 2 "${run_project[@]}" run --rm --build dev-test
expect_one_shot
run_launcher test 'TESTOPTS=title with spaces' 'quote"and$literal'
expect_status 0
expect_count 6
expect_call 2 "${run_project[@]}" run --rm --build dev-test make test 'TESTOPTS=title with spaces' 'quote"and$literal'
expect_one_shot
run_launcher build
expect_status 0
expect_count 6
expect_call 2 "${run_project[@]}" run --rm --build dev-compile
expect_one_shot
run_launcher build 'target with spaces'
expect_status 0
expect_count 6
expect_call 2 "${run_project[@]}" run --rm --build dev-compile /bin/bash -c 'exec make -j "$(nproc)" -k "$@"' -- 'target with spaces'
expect_one_shot

# Successive runs use different project names.
run_launcher test
first_project="$(cat "$DOCKER_TEST_LOG.projects")"
run_launcher test
[ "$first_project" != "$(cat "$DOCKER_TEST_LOG.projects")" ] || fail 'Per-run project name reused'

for action in build test sh; do
    case "$action" in build) service=dev-compile ;; *) service="dev-$action" ;; esac
    run_launcher -b "$action"
    expect_status 0
    # Retain --build so adapted projects can build dependency services too.
    if [ "$action" = sh ]; then
        expect_count 5
        expect_call 0 build --no-cache "$service"
        expect_call 1 up -d --build "$service"
    else
        # The no-cache build uses the same per-run project as the run.
        expect_count 7
        expect_call 2 "${run_project[@]}" build --no-cache "$service"
        expect_call 3 "${run_project[@]}" run --rm --build "$service"
        expect_one_shot
    fi
    BUILD_STATUS=42 run_launcher -b "$action"
    expect_status 42
    if [ "$action" = sh ]; then
        expect_count 1
        expect_call 0 build --no-cache "$service"
    else
        expect_count 6
        expect_call 2 "${run_project[@]}" build --no-cache "$service"
        expect_one_shot
    fi
done

# Per-run cleanup happens after failures and never hides the command status.
RUN_STATUS=43 run_launcher test
expect_status 43
expect_count 6
expect_one_shot
RUN_DOWN_STATUS=49 run_launcher test
expect_status 49
expect_count 5
grep -qE '^Could not remove Compose project docker-template-run-[0-9a-f]{12}\.$' "$temporary_dir/output" ||
    fail 'Missing per-run project cleanup failure report'
PRUNE_STATUS=50 run_launcher build
expect_status 50
expect_count 6
expect_output 'Could not prune superseded images (label=dev.docker-manage.project=docker-template).'
RUN_STATUS=43 RUN_DOWN_STATUS=49 PRUNE_STATUS=50 run_launcher test
expect_status 43
expect_count 5
# Images built for the run without an explicit tag are removed with it.
RUN_IMAGES=$'docker-template-run-0123456789ab-db:latest\nb:latest\n' run_launcher test
expect_status 0
expect_count 7
expect_raw_call 5 rmi docker-template-run-0123456789ab-db:latest b:latest
RUN_IMAGES=abc123 RMI_STATUS=51 run_launcher test
expect_status 51
for config in '' $'name: docker-template\n'; do
    CONFIG_OUTPUT="$config" run_launcher test
    expect_status 1
    expect_count 1
    expect_output 'Could not read the Compose project name and dev.docker-manage.project build label.'
done
# Quoted YAML values (such as numeric names) are unquoted.
CONFIG_OUTPUT=$'name: "2024"\nservices:\n  s:\n    build:\n      labels:\n        dev.docker-manage.project: \'2024\'\n' run_launcher test
expect_status 0
grep -qE '^2024-run-[0-9a-f]{12}$' "$DOCKER_TEST_LOG.removed" || fail 'Quoted project name not unquoted'
expect_raw_call 5 image prune -f --filter label=dev.docker-manage.project=2024 --filter until=TIME
# COMPOSE_PROJECT_NAME renames projects but not the image label.
CONFIG_OUTPUT=$'name: wt2\nservices:\n  s:\n    build:\n      labels:\n        dev.docker-manage.project: docker-template\n' run_launcher test
expect_status 0
grep -qE '^wt2-run-[0-9a-f]{12}$' "$DOCKER_TEST_LOG.removed" || fail 'Per-run project ignores the configured name'
expect_raw_call 5 image prune -f --filter label=dev.docker-manage.project=docker-template --filter until=TIME

# TERM stops the running command, and the run is still cleaned up. INT uses
# the same path but cannot be tested here: background jobs ignore SIGINT.
# Cover both the run and a -b no-cache build.
for phase in run build; do
    : > "$DOCKER_TEST_LOG"
    : > "$DOCKER_TEST_LOG.projects"
    : > "$DOCKER_TEST_LOG.removed"
    rm -f "$DOCKER_TEST_LOG.run-pid"
    if [ "$phase" = run ]; then
        (cd "$temporary_dir" && RUN_SLEEP=30 exec "$launcher" test) > "$temporary_dir/output" 2>&1 &
    else
        (cd "$temporary_dir" && BUILD_SLEEP=30 exec "$launcher" -b test) > "$temporary_dir/output" 2>&1 &
    fi
    launcher_pid=$!
    for _ in $(seq 100); do
        [ -s "$DOCKER_TEST_LOG.run-pid" ] && break
        sleep 0.05
    done
    [ -s "$DOCKER_TEST_LOG.run-pid" ] || fail "Mock command did not start"
    kill -s TERM "$launcher_pid"
    # The launcher must act on TERM at once, not after the command finishes.
    for _ in $(seq 100); do
        kill -0 "$launcher_pid" 2> /dev/null || break
        sleep 0.05
    done
    if kill -0 "$launcher_pid" 2> /dev/null; then
        kill -s KILL "$(cat "$DOCKER_TEST_LOG.run-pid")" 2> /dev/null || true
        fail "Launcher did not stop promptly on TERM during $phase"
    fi
    status=0
    wait "$launcher_pid" || status=$?
    calls=()
    while IFS= read -r line; do calls+=("$line"); done < "$DOCKER_TEST_LOG"
    expect_status 143
    # The signal must reach docker itself, not only a wrapper around it.
    ! kill -0 "$(cat "$DOCKER_TEST_LOG.run-pid")" 2> /dev/null || fail 'Running command survived TERM'
    expect_count 6
    expect_one_shot
done

UP_STATUS=44 run_launcher sh
expect_status 44
expect_count 1

# Cleanup runs after failed shells and never hides their original status.
SHELL_STATUS=45 run_launcher sh 'argument with spaces'
expect_status 45
expect_count 4
expect_call 0 up -d --build dev-sh
expect_call 1 exec dev-sh /usr/local/bin/entrypoint.sh /bin/bash 'argument with spaces'
expect_call 2 exec -T dev-sh ps -eo tty,comm
expect_call 3 stop dev-sh
STOP_STATUS=46 run_launcher sh
expect_status 46
SHELL_STATUS=45 STOP_STATUS=46 run_launcher sh
expect_status 45
PS_STATUS=47 run_launcher sh
expect_status 47
expect_count 3
# Count distinct terminals once each; ignore non-terminal and non-bash processes.
OTHER_SHELLS=$'pts/1 bash\npts/1 bash\n? sleep\n' run_launcher sh
expect_status 0
expect_count 3
expect_output '1 shells still running.'
OTHER_SHELLS=$'TT COMMAND\n? bash\npts/0 sleep\n' run_launcher sh
expect_status 0
expect_count 4
expect_call 3 stop dev-sh

# down stops the development stack and removes leftover per-run projects,
# including network- or volume-only ones, but not runs still in progress.
CONTAINER_PROJECTS=$'docker-template\ndocker-template-run-0123456789ab\nother-run-0123456789ab\n' \
NETWORK_PROJECTS=$'docker-template-run-aaaaaaaaaaaa\ndocker-template-run-x\ndocker-template-run-0123456789ab\n' \
VOLUME_PROJECTS=$'docker-template-run-bbbbbbbbbbbb\ndocker-template-run-cccccccccccc\n' \
ACTIVE_RUNS=docker-template-run-cccccccccccc run_launcher down
expect_status 0
expect_count 17
expect_call 0 down --remove-orphans
expect_call 1 config
[ "$(sort "$DOCKER_TEST_LOG.removed" | tr '\n' ' ')" = 'docker-template-run-0123456789ab docker-template-run-aaaaaaaaaaaa docker-template-run-bbbbbbbbbbbb ' ] ||
    fail "Unexpected leftover removal: $(tr '\n' ' ' < "$DOCKER_TEST_LOG.removed")"
expect_raw_call 16 image prune -f --filter label=dev.docker-manage.project=docker-template --filter until=TIME
run_launcher down
expect_status 0
expect_count 7
DOWN_STATUS=48 run_launcher down
expect_status 48
expect_count 7
# down still stops the stack when the config cannot be read.
CONFIG_OUTPUT='' run_launcher down
expect_status 1
expect_count 2
expect_call 0 down --remove-orphans
# Never remove a project whose activity cannot be checked; report failures.
VOLUME_PROJECTS=docker-template-run-bbbbbbbbbbbb ACTIVE_STATUS=52 run_launcher down
expect_status 52
[ ! -s "$DOCKER_TEST_LOG.removed" ] || fail 'Removed a project whose activity was unknown'
NETWORK_STATUS=53 run_launcher down
expect_status 53
for invalid in '' unknown -x -b; do
    run_launcher "$invalid"
    expect_status 1
    expect_count 0
    expect_output "Usage: $launcher [-b] build|test|sh|down [arguments...]"
done

cmp "$launcher" "$repository_dir/skills/update-docker-manage/examples/docker-manage.sh" || fail 'Launcher example differs'
echo 'Docker launcher regression checks passed.'
