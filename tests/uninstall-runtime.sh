#!/bin/sh
set -eu

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/corplink-uninstall-test.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
mkdir "$test_dir/scripts"

cat > "$test_dir/brew" <<'SH'
#!/bin/sh
[ "$*" = 'list --cask docker-desktop' ] || {
    echo "Unexpected Homebrew mutation: $*" >&2
    exit 90
}
SH

cat > "$test_dir/docker" <<'SH'
#!/bin/sh
set -eu
if [ "$1" = --host ]; then
    [ "$2" = "unix://$HOME/.docker/run/docker.sock" ] || exit 90
    shift 2
    case "$1 $2" in
        'info --format') printf 'Docker Desktop|local\n' ;;
        'container ls')
            [ "$*" = 'container ls --all --quiet' ] || exit 90
            if [ "${inventory_error:-0}" = 1 ]; then exit 1; fi
            printf '%s' "${remaining_container:-}"
            ;;
        'image ls')
            [ "$*" = 'image ls --all --quiet' ] || exit 90
            printf '%s' "${remaining_image:-}"
            ;;
        *) exit 90 ;;
    esac
else
    [ "$1 $2" = 'info --format' ] || exit 90
    printf '%s\n' "${selected_engine:-Docker Desktop|local}"
fi
SH

cat > "$test_dir/container" <<'SH'
#!/bin/sh
case "$*" in
    'list --all --quiet') printf '%s' "${remaining_container:-}" ;;
    'image list --quiet') printf '%s' "${remaining_image:-}" ;;
    *) exit 90 ;;
esac
SH

cat > "$test_dir/scripts/apple-launch-agent.sh" <<'SH'
#!/bin/sh
echo 'Unexpected Apple login item removal' >&2
exit 90
SH

cat > "$test_dir/osascript" <<'SH'
#!/bin/sh
echo 'Unexpected Docker Desktop login item removal' >&2
exit 90
SH
chmod +x "$test_dir/brew" "$test_dir/docker" "$test_dir/container" "$test_dir/osascript"

uninstall() (
    cd "$test_dir"
    HOME="$test_dir" PATH="$test_dir:$PATH" sh "$repo_root/scripts/uninstall-runtime.sh" "$@"
)

remaining_container=stopped uninstall docker 0 > "$test_dir/result"
grep -Fq 'other containers or images remain' "$test_dir/result"
remaining_image=dangling uninstall docker 0 > "$test_dir/result"
grep -Fq 'other containers or images remain' "$test_dir/result"
remaining_image=other uninstall container 0 > "$test_dir/result"
grep -Fq 'other containers or images remain' "$test_dir/result"

if selected_engine='Docker Desktop|remote' uninstall docker 0 > "$test_dir/result" 2>&1; then exit 1; fi
grep -Fq 'could not be matched to the local Docker Desktop socket' "$test_dir/result"
if inventory_error=1 uninstall docker 0 > "$test_dir/result" 2>&1; then exit 1; fi
grep -Fq 'inventory could not be verified' "$test_dir/result"

uninstall docker 1 > "$test_dir/result" 2>&1
grep -Fq 'project cleanup reported an error' "$test_dir/result"
echo 'Runtime uninstall preserves engines with remaining resources or unverified inventory.'
