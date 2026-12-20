#!/bin/sh
set -eu

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/corplink-build-test.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT

cat > "$test_dir/docker" <<'SH'
#!/bin/sh
set -eu
case "$1 ${2:-}" in
    'build --build-arg')
        echo "${BUILD_MESSAGE:-ERROR: BuildKit is enabled but the buildx component is missing or broken.}" >&2
        exit "${BUILD_STATUS:-1}" ;;
    'buildx version')
        [ "${BUILDX_AVAILABLE:-0}" = 1 ] || exit 1
        echo 'github.com/docker/buildx v0.20.0' ;;
    'info --format') echo "${ENGINE_INFO:-Docker Engine|27.0}" ;;
    'context show') echo "${DOCKER_CONTEXT_NAME:-default}" ;;
    *) echo "Unexpected Docker command: $*" >&2; exit 1 ;;
esac
SH
chmod +x "$test_dir/docker"

build_diagnostic() {
    ENGINE_INFO="$1" DOCKER_CONTEXT_NAME="$2" BUILDX_AVAILABLE="${3:-0}" PATH="$test_dir:$PATH" \
        build_goproxy=direct TMPDIR="$test_dir" \
        sh "$repo_root/scripts/managed-resources.sh" build docker corplink \
        io.github.overvenus.corplink-headless.managed=true corplink-headless:local \
        >"$test_dir/result" 2>"$test_dir/errors"
}

# Always replay stderr once, preserve the build status and clean up the log.
for expected in 0 23; do
    status=0
    BUILD_STATUS=$expected BUILD_MESSAGE='compiler output' build_diagnostic Linux default || status=$?
    test "$status" = "$expected"
    test "$(grep -Fxc 'compiler output' "$test_dir/errors")" = 1
    if grep -Eq 'run: docker (buildx|context|info)' "$test_dir/errors"; then exit 1; fi
    set -- "$test_dir"/corplink-docker-build.*
    test ! -e "$1"
done

if build_diagnostic 'Kiri|1.0' kiri; then exit 1; fi
grep -Fq 'no usable Buildx plugin' "$test_dir/errors"
grep -Fq 'For Kiri' "$test_dir/errors"
grep -Fq 'ln -sfn /Applications/Kiri.app/Contents/Resources/bin/cli-plugins/docker-buildx' "$test_dir/errors"

if build_diagnostic 'Docker Desktop|4.0' default; then exit 1; fi
grep -Fq 'For Docker Desktop' "$test_dir/errors"

if build_diagnostic 'Linux|27.0' remote; then exit 1; fi
grep -Fq 'Install docker-buildx in the Docker CLI plugin directory' "$test_dir/errors"
grep -Fq 'does not need to be installed on a remote Docker server' "$test_dir/errors"

if build_diagnostic 'Colima|0.9' colima; then exit 1; fi
grep -Fq 'brew install docker-buildx' "$test_dir/errors"
grep -Fq 'brew --prefix)/lib/docker/cli-plugins/docker-buildx' "$test_dir/errors"

if build_diagnostic 'Linux|27.0' remote 1; then exit 1; fi
grep -Fq 'Docker server BuildKit compatibility issue' "$test_dir/errors"
if grep -Fq 'no usable Buildx plugin' "$test_dir/errors"; then exit 1; fi

echo 'Docker build failures provide engine-specific Buildx guidance.'
