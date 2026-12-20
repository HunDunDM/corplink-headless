#!/bin/sh
set -eu

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/corplink-upgrade-test.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
mkdir -p "$test_dir/bin" "$test_dir/scripts" "$test_dir/data/kernels"
touch "$test_dir/data/kernels/default.kernel-arm64"
cp "$repo_root/scripts/runtime-command.sh" "$test_dir/scripts/"
for script in apple-runtime install-runtime upgrade-runtime; do
    sed 's|/usr/bin/plutil|plutil|g' "$repo_root/scripts/$script.sh" > "$test_dir/scripts/$script.sh"
done

cat > "$test_dir/bin/uname" <<'SH'
#!/bin/sh
echo Darwin
SH
cat > "$test_dir/bin/lockf" <<'SH'
#!/bin/sh
set -eu
[ "$1 $2 $3" = '-k -t 0' ] || exit 90
shift 4
exec "$@"
SH
cat > "$test_dir/bin/netstat" <<'SH'
#!/bin/sh
exit 0
SH
cp "$repo_root/tests/fixtures/plutil" "$test_dir/bin/plutil"
cat > "$test_dir/bin/brew" <<'SH'
#!/bin/sh
set -eu
case "$*" in
    'list --formula container') ;;
    '--prefix container') printf '%s\n' "$HOME" ;;
    'list --formula --pinned')
        if [ -f "$HOME/pinned" ]; then echo container; fi
        ;;
    'pin --formula container') touch "$HOME/pinned" ;;
    'unpin --formula container') rm "$HOME/pinned" ;;
    'outdated --formula --quiet')
        echo unrelated
        if [ "${update_available:-1}" = 1 ]; then echo container; fi
        ;;
    'services info container --json')
        printf '[{"file":"%s","registered":%s,"loaded":%s}]\n' \
            "${service_file:-/Users/test/Library/LaunchAgents/sh.brew.container.plist}" "${registered:-true}" "${loaded:-true}"
        ;;
    'services start container'|'services run container') touch "$HOME/running" ;;
    'services stop container') ;;
    'upgrade --formula container')
        [ "${HOMEBREW_NO_AUTO_UPDATE:-}" = 1 ] || exit 90
        [ ! -e "$HOME/pinned" ] && [ ! -e "$HOME/running" ] || exit 90
        fixed_status=${upgrade_status:-0}
        printf 'brew %s\n' "$*" >> "$HOME/mutations"
        # Target only the upgrade subshell waiting for this fake brew.
        if [ "${interrupt_upgrade:-0}" = 1 ]; then kill -TERM "$PPID"; fi
        exit "$fixed_status"
        ;;
    *) exit 90 ;;
esac
case "$1" in
    pin|unpin) printf 'brew %s\n' "$*" >> "$HOME/mutations" ;;
    services)
        if [ "$2" != info ]; then printf 'brew %s\n' "$*" >> "$HOME/mutations"; fi
        ;;
esac
exit 0
SH
cat > "$test_dir/bin/container" <<'SH'
#!/bin/sh
set -eu
case "$*" in
    'system status'*)
        if [ "${status_error:-0}" = 1 ]; then echo '{"status":"not running"}'; exit 1; fi
        if [ "${status_error:-0}" = 2 ]; then exit 64; fi
        if [ ! -f "$HOME/running" ]; then echo '{"status":"unregistered"}'; exit 1; fi
        if [ "${legacy_paths:-0}" = 1 ]; then
            printf '{"status":"running","installRoot":"%s","appRoot":"%s/data","logRoot":"%s/log dir"}\n' "$HOME" "$HOME" "$HOME"
        else
            printf '{"status":"running","paths":{"installRoot":"%s","appRoot":"%s/data"}}\n' "$HOME" "$HOME"
        fi
        ;;
    'system stop')
        echo 'container system stop' >> "$HOME/mutations"
        rm -f "$HOME/running"
        ;;
    "system start --disable-kernel-install --app-root $HOME/data --log-root $HOME/log dir")
        test "$7" = "$HOME/log dir"
        echo 'container system start with log root' >> "$HOME/mutations"
        touch "$HOME/running"
        ;;
    'system start --disable-kernel-install'|"system start --disable-kernel-install --app-root $HOME/data")
        echo 'container system start' >> "$HOME/mutations"
        if [ "${start_error:-0}" = 1 ]; then exit 25; fi
        touch "$HOME/running"
        ;;
    'system kernel set --recommended --force')
        test -f "$HOME/running"
        echo "container $*" >> "$HOME/mutations"
        exit "${kernel_upgrade_status:-0}"
        ;;
    *) exit 90 ;;
esac
SH
chmod +x "$test_dir/bin/"*

runtime_command() (
    cd "$test_dir"
    HOME="$test_dir" PATH="$test_dir/bin:$PATH" sh "./scripts/$1-runtime.sh" "${2:-container}"
)

runtime_command upgrade docker > "$test_dir/result" 2> "$test_dir/commands"
grep -Fq 'open the app and choose "Check for updates"' "$test_dir/result"
test ! -s "$test_dir/commands"
test ! -e "$test_dir/mutations"

touch "$test_dir/running"
for status_error in 1 2; do
    if status_error=$status_error registered=false loaded=false runtime_command upgrade; then exit 1; fi
    test ! -e "$test_dir/mutations"
    test -f "$test_dir/running"
done
unset status_error
if service_file=/Library/LaunchDaemons/sh.brew.container.plist runtime_command upgrade; then exit 1; fi
test ! -e "$test_dir/mutations"
runtime_command install
runtime_command install
test "$(cat "$test_dir/mutations")" = 'brew pin --formula container'
test -f "$test_dir/pinned"

: > "$test_dir/mutations"
update_available=0 runtime_command upgrade
kernel_update='container system kernel set --recommended --force'
test "$(cat "$test_dir/mutations")" = "$kernel_update"
test -f "$test_dir/running"
test -f "$test_dir/pinned"

: > "$test_dir/mutations"
expected="$(printf '%s\n' 'brew services stop container' 'container system stop' \
    'brew unpin --formula container' 'brew upgrade --formula container' 'brew pin --formula container' \
    'brew services start container')"
runtime_command upgrade
test "$(cat "$test_dir/mutations")" = "$(printf '%s\n' "$expected" "$kernel_update")"
test -f "$test_dir/running"
test -f "$test_dir/pinned"

: > "$test_dir/mutations"
status=0
upgrade_status=23 runtime_command upgrade || status=$?
test "$status" -eq 23
test "$(cat "$test_dir/mutations")" = "$expected"
test -f "$test_dir/running"
test -f "$test_dir/pinned"

: > "$test_dir/mutations"
status=0
interrupt_upgrade=1 runtime_command upgrade || status=$?
test "$status" -eq 143
test "$(cat "$test_dir/mutations")" = "$expected"
test -f "$test_dir/running"
test -f "$test_dir/pinned"

: > "$test_dir/mutations"
rm "$test_dir/pinned" "$test_dir/running"
if runtime_command upgrade; then exit 1; fi
test ! -s "$test_dir/mutations"
if start_error=1 update_available=0 registered=false loaded=false runtime_command upgrade; then exit 1; fi
test "$(cat "$test_dir/mutations")" = 'container system start'
: > "$test_dir/mutations"
registered=false loaded=false runtime_command upgrade
test "$(cat "$test_dir/mutations")" = "$(printf '%s\n' \
    'brew upgrade --formula container' 'container system start' "$kernel_update" 'container system stop')"
test ! -e "$test_dir/running"
test ! -e "$test_dir/pinned"

: > "$test_dir/mutations"
status=0
update_available=0 registered=false loaded=false kernel_upgrade_status=24 runtime_command upgrade || status=$?
test "$status" -eq 24
test "$(cat "$test_dir/mutations")" = "$(printf '%s\n' 'container system start' "$kernel_update" 'container system stop')"
test ! -e "$test_dir/running"
test ! -e "$test_dir/pinned"

: > "$test_dir/mutations"
touch "$test_dir/running"
registered=false runtime_command upgrade
test "$(cat "$test_dir/mutations")" = "$(printf '%s\n' 'brew services stop container' \
    'container system stop' 'brew upgrade --formula container' 'brew services run container' "$kernel_update")"

: > "$test_dir/mutations"
registered=false loaded=false runtime_command upgrade
test "$(cat "$test_dir/mutations")" = "$(printf '%s\n' 'container system stop' \
    'brew upgrade --formula container' 'container system start' "$kernel_update")"
test -f "$test_dir/running"
test ! -e "$test_dir/pinned"

# Older releases put all paths at the top level. Restore the optional log root too.
: > "$test_dir/mutations"
legacy_paths=1 registered=false loaded=false runtime_command upgrade
test "$(cat "$test_dir/mutations")" = "$(printf '%s\n' 'container system stop' \
    'brew upgrade --formula container' 'container system start with log root' "$kernel_update")"

echo 'Apple install pins the formula and upgrades restore the previous pin and service states.'
