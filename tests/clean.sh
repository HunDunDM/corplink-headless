#!/bin/sh
set -eu

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/corplink-clean-test.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
cp "$repo_root/scripts/clean.sh" "$repo_root/scripts/runtime-command.sh" "$test_dir/"
cleanup_log="$test_dir/cleanup-log"
export cleanup_log

cat > "$test_dir/uname" <<'SH'
#!/bin/sh
printf '%s\n' "${platform:-Darwin}"
SH

cat > "$test_dir/docker" <<'SH'
#!/bin/sh
set -eu
case "$1 ${2:-}" in
    'info ') ;;
    *) exit 90 ;;
esac
SH

cat > "$test_dir/container" <<'SH'
#!/bin/sh
[ "$*" = 'system status' ] && [ "${apple_running:-1}" = 1 ]
SH

cat > "$test_dir/managed-resources.sh" <<'SH'
#!/bin/sh
set -eu
[ "$#" = 3 ] && [ "$1" = clean ] && [ "$3" = io.github.overvenus.corplink-headless.managed=true ] || exit 90
echo "$2 resources" >> "$cleanup_log"
if [ "$2" = docker ]; then exit "${docker_cleanup_status:-0}"; fi
exit "${apple_cleanup_status:-0}"
SH

cat > "$test_dir/apple-launch-agent.sh" <<'SH'
#!/bin/sh
[ "$*" = clean ] || exit 90
echo 'Apple startup entries' >> "$cleanup_log"
SH

chmod +x "$test_dir/uname" "$test_dir/docker" "$test_dir/container"

clean() {
    : > "$cleanup_log"
    DOCKER_CONTEXT= DOCKER_HOST= PATH="$test_dir:$PATH" sh "$test_dir/clean.sh" \
        io.github.overvenus.corplink-headless.managed=true
}

remote_clean() {
    : > "$cleanup_log"
    DOCKER_CONTEXT= DOCKER_HOST=ssh://elsewhere PATH="$test_dir:$PATH" sh "$test_dir/clean.sh" \
        io.github.overvenus.corplink-headless.managed=true
}

clean
both_engines="$(printf '%s\n' 'docker resources' 'container resources' 'Apple startup entries')"
test "$(cat "$cleanup_log")" = "$both_engines"

platform=Linux clean
test "$(cat "$cleanup_log")" = 'docker resources'

apple_running=0 clean
test "$(cat "$cleanup_log")" = "$(printf '%s\n' 'docker resources' 'Apple startup entries')"

remote_clean
test "$(cat "$cleanup_log")" = "$both_engines"

if apple_cleanup_status=1 clean; then exit 1; fi
test "$(cat "$cleanup_log")" = "$(printf '%s\n' 'docker resources' 'container resources')"

if docker_cleanup_status=1 clean; then exit 1; fi
test "$(cat "$cleanup_log")" = "$both_engines"

# Exercise the whole Make target. Only the selected runtime cleanup may
# reach the remote context. The local Docker Desktop installation must stay.
(
    cd "$test_dir"
    mkdir scripts
    cp "$repo_root/Makefile" .
    for script in check-config clean runtime-command managed-resources uninstall-runtime; do
        cp "$repo_root/scripts/$script.sh" scripts/
    done
    cp apple-launch-agent.sh scripts/
    printf '%s\n' COMPANY_CODE=fixture PROXY_PORT=8888 RUNTIME=docker GOPROXY=direct > config.env
    cat > brew <<'SH'
#!/bin/sh
echo "brew $*" >> operations
[ "$*" = 'list --cask docker-desktop' ]
SH
    cat > docker <<'SH'
#!/bin/sh
set -eu
[ "$DOCKER_CONTEXT" = remote ] || exit 90
case "$*" in
    'info') ;;
    'container ls --all --filter label=io.github.overvenus.corplink-headless.managed=true '*) echo 'owned old-name' ;;
    'container inspect --format {{.State.Running}} owned') echo true ;;
    'stop owned'|'rm owned'|'image rm --no-prune old:local') echo "$*" >> operations ;;
    'image ls --all --no-trunc --filter label=io.github.overvenus.corplink-headless.managed=true '*) echo old:local ;;
    'image inspect --format '*' old:local') echo 'sha256:owned|true' ;;
    'container ls --all --quiet --filter ancestor=sha256:owned') ;;
    'info --format '*) echo 'Linux|remote' ;;
    'container ls --all --format '*) echo unrelated ;;
    'image ls --all --no-trunc --format '*) ;;
    *) exit 90 ;;
esac
SH
    printf '#!/bin/sh\necho unexpected >> operations\nexit 90\n' > osascript
    chmod +x brew docker osascript
    env -i HOME="$test_dir" PATH="$test_dir:$PATH" DOCKER_CONTEXT=remote \
        cleanup_log="$cleanup_log" apple_running=0 make uninstall > result 2> commands
    grep -Fq 'selected Docker engine is different' result
    grep -Fxq '  docker container rm unrelated' result
    test "$(cat operations)" = "$(printf '%s\n' 'stop owned' 'rm owned' \
        'image rm --no-prune old:local' 'stop owned' 'rm owned' \
        'image rm --no-prune old:local' 'brew list --cask docker-desktop')"
)
