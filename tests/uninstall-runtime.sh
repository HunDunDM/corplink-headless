#!/bin/sh
set -eu

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/corplink-uninstall-test.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
mkdir "$test_dir/scripts"

cat > "$test_dir/uname" <<'SH'
#!/bin/sh
printf '%s\n' "${test_platform:-Darwin}"
SH

cat > "$test_dir/brew" <<'SH'
#!/bin/sh
case "$*" in
    'list --cask docker-desktop') exit 0 ;;
    'list --formula container') [ "${apple_brew:-0}" = 1 ] ;;
    'list --formula --pinned')
        if [ -f "$HOME/pkg/pinned" ]; then echo container; fi
        ;;
    'pin --formula container') touch "$HOME/pkg/pinned" ;;
    'unpin --formula container') rm "$HOME/pkg/pinned" ;;
    '--prefix container') [ "${apple_brew:-0}" = 1 ] && printf '%s/pkg\n' "$HOME" ;;
    'services stop container') [ "${apple_brew:-0}" = 1 ] ;;
    'uninstall --formula container')
        [ "${apple_brew:-0}" = 1 ] && [ -f "$HOME/pkg/stopped" ] && [ ! -e "$HOME/pkg/pinned" ] &&
            [ "${brew_uninstall_error:-0}" = 0 ] && rm "$HOME/pkg/bin/container"
        ;;
    *) echo "Unexpected Homebrew mutation: $*" >&2; exit 90 ;;
esac
SH

cat > "$test_dir/docker" <<'SH'
#!/bin/sh
set -eu
if [ "$1" = --host ]; then
    [ "$2" = "unix://$HOME/.docker/run/docker.sock" ] || exit 90
    shift 2
    if [ "$1 $2" = 'info --format' ]; then
        printf 'Docker Desktop|local\n'
        exit 0
    fi
fi
case "$1 $2" in
    'info --format') printf '%s\n' "${selected_engine:-Docker Desktop|local}" ;;
    'container ls')
        [ "$*" = 'container ls --all --format {{.Names}}' ] || exit 90
        if [ "${inventory_error:-0}" = 1 ]; then exit 1; fi
        printf '%s' "${remaining_container:-}"
        ;;
    'image ls')
        [ "$3 $4 $5" = '--all --no-trunc --format' ] || exit 90
        printf '%s' "${remaining_image:-}"
        ;;
    *) exit 90 ;;
esac
SH

cat > "$test_dir/container" <<'SH'
#!/bin/sh
case "$*" in
    'list --all --quiet') printf '%s' "${remaining_container:-}" ;;
    'list --quiet') printf '%s' "${running_container:-}" ;;
    'image list --quiet') printf '%s' "${remaining_image:-}" ;;
    'volume list --quiet')
        [ "${volume_inventory_error:-0}" != 1 ] || exit 1
        printf '%s' "${remaining_volume:-}"
        ;;
    'system status --format json')
        [ "${apple_brew:-0}" = 1 ] || exit 64
        if [ -f "$HOME/pkg/stopped" ]; then
            case "${stop_result:-unregistered}" in
                running) echo '{"status":"running"}'; exit 0 ;;
                timeout) echo '{"status":"not running"}'; exit 1 ;;
                malformed) echo '{'; exit 1 ;;
                wrong_exit) echo '{"status":"unregistered"}'; exit 64 ;;
                unregistered) echo '{"status":"unregistered"}'; exit 1 ;;
                *) exit 90 ;;
            esac
        fi
        printf '{"status":"running","paths":{"installRoot":"%s/pkg","appRoot":"%s"}}\n' \
            "$HOME" "${pkg_app_root:-$HOME/Library/Application Support/com.apple.container}"
        ;;
    'system status')
        if [ -f "$HOME/pkg/stopped" ]; then
            case "${stop_result:-unregistered}" in
                timeout) echo 'apiserver is not running'; exit 1 ;;
                error) exit 64 ;;
                unregistered) echo 'apiserver is not running and not registered with launchd'; exit 1 ;;
                *) exit 90 ;;
            esac
        fi
        printf 'application data root: %s\n' "${pkg_app_root:-$HOME/Library/Application Support/com.apple.container}"
        printf 'application install root: %s/pkg\n' "$HOME"
        ;;
    'system stop') touch "$HOME/pkg/stopped" ;;
    *) exit 90 ;;
esac
SH

cat > "$test_dir/osascript" <<'SH'
#!/bin/sh
echo 'Unexpected Docker Desktop login item removal' >&2
exit 90
SH
chmod +x "$test_dir/uname" "$test_dir/brew" "$test_dir/docker" "$test_dir/container" "$test_dir/osascript"

uninstall() (
    cd "$test_dir"
    HOME="$test_dir" PATH="$test_dir:$PATH" sh "$repo_root/scripts/uninstall-runtime.sh" "$@"
)

remaining_container=stopped uninstall docker 0 > "$test_dir/result" 2> "$test_dir/commands"
grep -Fq 'other containers or images remain' "$test_dir/result"
grep -Fq 'container stop stopped' "$test_dir/result"
grep -Fq 'container rm stopped' "$test_dir/result"
if grep -Eq 'container (stop|rm) stopped' "$test_dir/commands"; then exit 1; fi
remaining_image=dangling uninstall docker 0 > "$test_dir/result"
grep -Fq 'other containers or images remain' "$test_dir/result"
grep -Fq 'image rm --no-prune dangling' "$test_dir/result"
remaining_container=buildx_buildkit_shared0 uninstall docker 0 > "$test_dir/result"
grep -Fq 'docker buildx rm BUILDER' "$test_dir/result"
test_platform=Linux remaining_image='ubuntu:24.04' uninstall docker 0 > "$test_dir/result" 2> "$test_dir/commands"
grep -Fxq '  docker image rm --no-prune ubuntu:24.04' "$test_dir/result"
if grep -Fq 'brew' "$test_dir/commands"; then exit 1; fi
selected_engine='OrbStack|other' remaining_image='alpine:latest' uninstall docker 0 > "$test_dir/result"
grep -Fxq '  docker image rm --no-prune alpine:latest' "$test_dir/result"
remaining_container="$(printf '%s\n' buildkit other-container)" remaining_image=other uninstall container 0 > "$test_dir/result" 2> "$test_dir/commands"
grep -Fq 'other containers, images, or volumes remain' "$test_dir/result"
grep -Fxq 'other' "$test_dir/result"
grep -Fxq '  container builder delete' "$test_dir/result"
if grep -Fq 'container builder stop' "$test_dir/result"; then exit 1; fi
grep -Fxq '  container stop other-container' "$test_dir/result"
grep -Fxq '  container delete other-container' "$test_dir/result"
grep -Fxq '  container image delete other' "$test_dir/result"
grep -Fxq 'run: container list --all --quiet' "$test_dir/commands"
grep -Fxq 'run: container image list --quiet' "$test_dir/commands"
grep -Fxq 'run: container volume list --quiet' "$test_dir/commands"
if grep -Eq '^run: container (builder|stop|delete|image delete)' "$test_dir/commands"; then exit 1; fi

remaining_container=buildkit running_container=buildkit uninstall container 0 > "$test_dir/result" 2> "$test_dir/commands"
grep -Fxq '  container builder stop' "$test_dir/result"
grep -Fxq '  container builder delete' "$test_dir/result"
if grep -Fq 'run: container builder' "$test_dir/commands"; then exit 1; fi

if selected_engine='Docker Desktop|remote' uninstall docker 0 > "$test_dir/result" 2>&1; then exit 1; fi
grep -Fq 'could not be matched to the local Docker Desktop socket' "$test_dir/result"
if inventory_error=1 uninstall docker 0 > "$test_dir/result" 2>&1; then exit 1; fi
grep -Fq 'inventory could not be verified' "$test_dir/result"

uninstall docker 1 > "$test_dir/result" 2>&1
grep -Fq 'project cleanup reported an error' "$test_dir/result"
echo 'Runtime uninstall preserves engines with remaining resources or unverified inventory.'

# Keep the vendor-uninstall fixture away from any real package or system path.
mkdir -p "$test_dir/pkg/bin"
pkg_data_dir="$test_dir/Library/Application Support/com.apple.container"
mkdir -p "$pkg_data_dir"
touch "$pkg_data_dir/user-data"
for script in uninstall-runtime apple-runtime; do
    sed -e 's|^        pkg_root=/usr/local$|        pkg_root="$HOME/pkg"|' -e 's|/usr/bin/plutil|plutil|g' \
        "$repo_root/scripts/$script.sh" > "$test_dir/scripts/$script.sh"
done
cp "$repo_root/tests/fixtures/plutil" "$test_dir/plutil"
chmod +x "$test_dir/plutil"
cp "$repo_root/scripts/runtime-command.sh" "$test_dir/scripts/runtime-command.sh"
cat > "$test_dir/pkgutil" <<'SH'
#!/bin/sh
[ "$*" = '--pkg-info com.apple.container-installer' ] && [ -f "$HOME/pkg/receipt" ]
SH
cat > "$test_dir/pkg/bin/uninstall-container.sh" <<'SH'
#!/bin/sh
set -eu
[ "$*" = -d ] && [ -f "$HOME/pkg/stopped" ] || exit 90
if [ "${pkg_uninstall_incomplete:-0}" = 0 ]; then
    rm "$HOME/pkg/receipt" "$HOME/pkg/bin/container"
    pkg_data_dir="$HOME/Library/Application Support/com.apple.container"
    rm "$pkg_data_dir/user-data"
    rmdir "$pkg_data_dir"
fi
SH
cat > "$test_dir/defaults" <<'SH'
#!/bin/sh
case "$*" in
    'read com.apple.container.defaults') test -f "$HOME/apple-defaults" ;;
    'delete com.apple.container.defaults') rm "$HOME/apple-defaults" ;;
    *) exit 90 ;;
esac
SH
cp "$test_dir/container" "$test_dir/pkg/bin/container"
chmod +x "$test_dir/pkgutil" "$test_dir/defaults" "$test_dir/pkg/bin/uninstall-container.sh"
touch "$test_dir/pkg/receipt"

uninstall_pkg() (
    cd "$test_dir"
    HOME="$test_dir" XDG_CONFIG_HOME="$test_dir/xdg" PATH="$test_dir:$PATH" \
        sh ./scripts/uninstall-runtime.sh container 0
)

mkdir "$test_dir/custom-data"
remaining_volume="$(printf '%s\n' app-data database-data)" uninstall_pkg > "$test_dir/result" 2> "$test_dir/commands"
grep -Fxq 'Remaining volumes' "$test_dir/result"
grep -Fxq '  container volume delete app-data' "$test_dir/result"
grep -Fxq '  container volume delete database-data' "$test_dir/result"
if grep -Eq '^run: container (volume delete|system stop)' "$test_dir/commands"; then exit 1; fi
test -f "$test_dir/pkg/receipt"
test -f "$pkg_data_dir/user-data"

if pkg_app_root="$test_dir/custom-data" uninstall_pkg > "$test_dir/result" 2>&1; then exit 1; fi
grep -Fq 'custom or unverifiable data directory' "$test_dir/result"
test ! -f "$test_dir/pkg/stopped"
test -f "$pkg_data_dir/user-data"

for result in timeout error; do
    if stop_result="$result" uninstall_pkg > "$test_dir/result" 2>&1; then exit 1; fi
    grep -Fq 'engine shutdown could not be verified' "$test_dir/result"
    test -f "$test_dir/pkg/receipt"
    test -f "$pkg_data_dir/user-data"
    rm "$test_dir/pkg/stopped"
done

if pkg_uninstall_incomplete=1 uninstall_pkg > "$test_dir/result" 2>&1; then exit 1; fi
grep -Fq '.pkg uninstall is incomplete' "$test_dir/result"
test -f "$test_dir/pkg/receipt"
rm "$test_dir/pkg/stopped"
uninstall_pkg
test ! -f "$test_dir/pkg/receipt"
test ! -x "$test_dir/pkg/bin/container"
test ! -e "$pkg_data_dir"
echo 'Runtime uninstall uses the official .pkg uninstaller and verifies package and user data removal.'

rm "$test_dir/pkg/stopped"
cp "$test_dir/container" "$test_dir/pkg/bin/container"
mkdir -p "$pkg_data_dir/content" "$pkg_data_dir/kernels" "$test_dir/.config/container" "$test_dir/xdg/container"
touch "$pkg_data_dir/content/builder-image" "$pkg_data_dir/kernels/default.kernel-arm64" \
    "$test_dir/.config/container/config.toml" "$test_dir/xdg/container/config.toml" "$test_dir/apple-defaults" \
    "$test_dir/pkg/pinned"
apple_brew=1 remaining_image=shared uninstall_pkg > "$test_dir/result" 2>&1
grep -Fq 'other containers, images, or volumes remain' "$test_dir/result"
test -f "$pkg_data_dir/content/builder-image"
test -f "$test_dir/pkg/pinned"
test ! -f "$test_dir/pkg/stopped"
if apple_brew=1 volume_inventory_error=1 uninstall_pkg > "$test_dir/result" 2>&1; then exit 1; fi
grep -Fq 'volume inventory could not be verified' "$test_dir/result"
test -f "$pkg_data_dir/content/builder-image"
test ! -f "$test_dir/pkg/stopped"
if apple_brew=1 pkg_app_root="$test_dir/custom-data" uninstall_pkg > "$test_dir/result" 2>&1; then exit 1; fi
grep -Fq 'custom or unverifiable data directory' "$test_dir/result"
test ! -f "$test_dir/pkg/stopped"

for result in running timeout malformed wrong_exit; do
    if apple_brew=1 stop_result="$result" uninstall_pkg > "$test_dir/result" 2>&1; then exit 1; fi
    grep -Fq 'engine shutdown could not be verified' "$test_dir/result"
    if grep -Eq 'run: brew (unpin|uninstall)' "$test_dir/result"; then exit 1; fi
    test -f "$test_dir/pkg/pinned"
    test -f "$test_dir/pkg/bin/container"
    test -f "$pkg_data_dir/content/builder-image"
    rm "$test_dir/pkg/stopped"
done

if apple_brew=1 brew_uninstall_error=1 uninstall_pkg > "$test_dir/result" 2>&1; then exit 1; fi
test -f "$test_dir/pkg/pinned"
test -f "$pkg_data_dir/content/builder-image"
rm "$test_dir/pkg/stopped"
apple_brew=1 uninstall_pkg
test ! -e "$test_dir/pkg/pinned"
test ! -x "$test_dir/pkg/bin/container"
test ! -e "$pkg_data_dir"
test ! -e "$test_dir/.config/container/config.toml"
test ! -e "$test_dir/xdg/container/config.toml"
test ! -e "$test_dir/apple-defaults"
echo 'Homebrew uninstall removes Apple container data and settings after verifying the inventory.'
