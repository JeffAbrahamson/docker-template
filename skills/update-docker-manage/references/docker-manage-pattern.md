# docker-manage.sh pattern

Start with [the example script](../examples/docker-manage.sh). It resolves
`compose.yml` from `BASH_SOURCE[0]` and wraps `docker compose -f ...` in a
function. Apply the same wrapper to every action, including no-cache builds
and cleanup; callers should not need to `cd docker` first.

Use strict shell options, safe action parsing, usage on invalid input, and
`"$@"` for forwarded arguments. `-b` before the action performs
`build --no-cache <service>`; normal commands use `--build` with cache.
The example retains `--build` after `-b` because the selected service may
have dependencies whose images also need building. Omit that second phase
only when the project has no buildable dependencies, or builds them explicitly.

## One-shot commands

Use `run --rm --build` for a build, test, or lint command. A service can define
the default command; supplied arguments after the service replace that
command, so forward selectors explicitly through the runner:

```bash
test)
    maybe_build_nocache dev-test
    if [ "$#" -eq 0 ]; then
        docker_compose run --rm --build dev-test
    else
        docker_compose run --rm --build dev-test pytest "$@"
    fi
    ;;
```

The example wraps this in `run_disposable`, which runs the command in a
per-run Compose project (`<name>-run-<random>`). It reads the project name and
the `dev.docker-manage.project` image label from `docker compose config`, so
`COMPOSE_PROJECT_NAME` renames projects without breaking pruning. Its `EXIT`
trap runs `down --volumes --remove-orphans` on that project, removes images
built for it without an explicit tag by name (`reference=<run-project>-*`;
names, not IDs, so IDs shared with other tags survive), and prunes this
repository's dangling images created before the run started (`until=`, taken
from the daemon's clock with `docker system info`), so it cannot delete an
image a concurrent run has just built. YAML quotes in the rendered name and
label (for example `"2024"`) are stripped. It keeps the command's
status and reports each cleanup failure. Do not substitute `down --rmi local`:
with `--remove-orphans`, Compose 5.8 also removed explicitly tagged images.
`-b` builds in the same per-run project.

The command, and the `-b` no-cache build, run in the background with `<&0`
(keeping stdin) and the script `wait`s, so INT/TERM traps fire immediately.
Background `docker` directly, not a shell function, and signal `$!`, which is
set as soon as it forks. Send TERM (background commands ignore SIGINT) and
wait. Ignore further INT/TERM during cleanup, then re-raise the original
signal so callers such as shell loops see it. Use `run_disposable` for every
one-shot target (`jstest`, `webpack`, lint, ...), not just `test`. Keep tagged
images and the build cache.

Keep the no-argument path using the service's configured command. Adapt the
explicit runner on the argument path alongside that command when changing
build/test systems. discovery_ingest does this and explicitly constructs its
Ruby runner when test filenames are passed.

A persistent app uses `up`; a job that uses `up` must select its exit status
with `--exit-code-from <service>` and handle dependency shutdown. For editor
output use `run -T` and `pipefail` if piping to `cat`/`tee`. Preserve the real
command failure, and make build paths resolvable by the editor.

## Shared shells

The example starts `dev-sh` with `up -d --build` and attaches with `exec`.
Invoke the UID/GID entrypoint explicitly because exec bypasses the image's
entrypoint. Capture a failed shell status so strict mode does not skip cleanup.
After exit, count distinct terminals running interactive bash with
`exec -T ... ps -eo tty,comm`; install `procps` in images that use this check.
Stop only the shell service when none remain, and return the shell status.
If the terminal check fails, leave the service running rather than stopping
other sessions. Report cleanup failures; return a cleanup failure when the
shell succeeded, and retain the original shell failure otherwise.

This is a convenience check, not a lock against concurrent shell creation.
Do not call project-wide `down` after every shared shell or command. Provide
`down` as an explicit action; do not delete named data volumes by default.
The example's `down` also removes leftover `<name>-run-*` projects, found
through containers, networks and volumes (`compose ls` misses projects without
containers). It skips projects with a created, running, restarting or paused
container: those belong to runs in progress. If that check fails, it leaves
the project and reports failure. Compose pulls and builds before creating a
run's network, so the gap before its first container exists is very short.
`down` stops the development stack first, even when the config cannot be
read, and prunes only images already dangling when it starts.

## Shell shorthand

The repository's `bash/docker-manage-rc.sh` defines `dm` and action completion.
It looks for `docker/docker-manage.sh` relative to the current directory, so
invoke `dm` from the repository root. Preserve argument boundaries:

```bash
dm() {
    local file="docker/docker-manage.sh"
    if [ ! -e "$file" ]; then
        echo "$file does not exist." >&2
        return 1
    elif [ ! -r "$file" ]; then
        echo "$file is not readable." >&2
        return 1
    elif [ ! -x "$file" ]; then
        echo "$file is not executable." >&2
        return 1
    fi
    (cd docker && ./docker-manage.sh "$@")
}
```

## Failure handling

Strict mode does not replace deliberate status handling. Capture status before
cleanup; enable `pipefail` for logging pipelines. If a full gate runs multiple
suites after failures, accumulate failures and return nonzero with an aggregate
verdict. Bounded retries are appropriate only for demonstrated infrastructure
failures, never arbitrary test failures.
