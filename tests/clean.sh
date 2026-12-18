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
    'context inspect') printf '%s\n' "${docker_endpoint:-unix:///docker.sock}" ;;
    'info ') [ "$DOCKER_HOST" = unix:///docker.sock ] ;;
    *) exit 90 ;;
esac
SH

cat > "$test_dir/container" <<'SH'
#!/bin/sh
[ "$*" = 'system status' ] && [ "${apple_running:-1}" = 1 ]
SH

cat > "$test_dir/local-resources.sh" <<'SH'
#!/bin/sh
set -eu
[ "$#" = 3 ] && [ "$1" = clean ] && [ "$3" = io.github.overvenus.corplink-headless.managed=true ] || exit 90
echo "$2 resources" >> "$cleanup_log"
if [ "$2" = docker ]; then exit "${docker_cleanup_status:-0}"; fi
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

clean
both_engines="$(printf '%s\n' 'docker resources' 'container resources' 'Apple startup entries')"
test "$(cat "$cleanup_log")" = "$both_engines"

platform=Linux clean
test "$(cat "$cleanup_log")" = 'docker resources'

apple_running=0 clean
test "$(cat "$cleanup_log")" = "$(printf '%s\n' 'docker resources' 'Apple startup entries')"

docker_endpoint=ssh://elsewhere clean
test "$(cat "$cleanup_log")" = "$(printf '%s\n' 'container resources' 'Apple startup entries')"

if docker_cleanup_status=1 clean; then exit 1; fi
test "$(cat "$cleanup_log")" = "$both_engines"
