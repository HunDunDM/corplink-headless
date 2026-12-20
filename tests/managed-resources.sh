#!/bin/sh
set -eu

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/corplink-resources-test.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
resource_log="$test_dir/removed"
export resource_log

cat > "$test_dir/docker" <<'SH'
#!/bin/sh
set -eu

case "$1 ${2:-}" in
    'info ') ;;
    'container ls')
        case "$*" in
            'container ls --all --quiet --filter ancestor=sha256:project')
                if [ "${image_in_use:-0}" = 1 ]; then echo unrelated-container; fi ;;
            'container ls --all --quiet --filter ancestor=sha256:'*) ;;
            *)
                if [ "${existing_container:-0}" = 1 ]; then echo 'container-id corplink'; fi
                if [ "${other_resources:-0}" = 1 ]; then echo 'another-id another-container'; fi ;;
        esac
        ;;
    'container inspect')
        case "$4" in
            '{{.Image}}') echo "${old_image:-sha256:project}" ;;
            '{{.Config.Hostname}}') echo ubuntu ;;
            '{{.State.Running}}') echo "${container_running:-true}" ;;
            *'.Config.Env'*)
                echo 'COMPANY_CODE=examplecorp'
                if [ "${old_mfa_present:-0}" = 1 ]; then
                    printf 'MFA_METHOD=%s\n' "${old_mfa:-}"
                fi
                ;;
            *'.HostConfig.PortBindings'*) echo '127.0.0.1|8888' ;;
            *) exit 1 ;;
        esac
        ;;
    'image ls')
        [ "${forbid_images:-0}" = 0 ] || exit 90
        printf '%s\n' 'corplink-headless:local' 'user-alias:manual' 'legacy:local' 'shared:local' 'sha256:dangling'
        if [ "${other_resources:-0}" = 1 ]; then echo 'another-image:local'; fi
        ;;
    'image inspect')
        if [ "$4" = '{{.Id}}' ]; then
            echo sha256:project
            exit 0
        fi
        case "$5" in
            corplink-headless:local|user-alias:manual) echo 'sha256:project|true' ;;
            legacy:local) echo 'sha256:legacy|true' ;;
            shared:local) echo 'sha256:shared|false' ;;
            sha256:dangling) echo 'sha256:dangling|true' ;;
            another-image:local) echo 'sha256:another|true' ;;
            *) exit 1 ;;
        esac
        ;;
    'image rm')
        test "$3" = --no-prune
        printf '%s\n' "$4" >> "$resource_log"
        ;;
    'start container-id') echo started >> "$resource_log" ;;
    'stop container-id') echo stopped >> "$resource_log" ;;
    'rm container-id') echo removed-container >> "$resource_log" ;;
    'stop another-id') echo stopped-another >> "$resource_log" ;;
    'rm another-id') echo removed-another >> "$resource_log" ;;
    'update --restart=always'|'update --restart=no') printf '%s\n' "$2" >> "$resource_log" ;;
    *) echo "Unexpected Docker command: $*" >&2; exit 1 ;;
esac
SH
chmod +x "$test_dir/docker"

destroy() {
    PATH="$test_dir:$PATH" forbid_images=1 sh "$repo_root/scripts/managed-resources.sh" destroy docker corplink \
        io.github.overvenus.corplink-headless.managed=true
}

: > "$resource_log"
other_resources=1 destroy
test ! -s "$resource_log"
existing_container=1 other_resources=1 destroy
test "$(cat "$resource_log")" = "$(printf '%s\n' stopped removed-container)"

echo 'Destroy removes only the named container and skips image cleanup.'

clean() {
    PATH="$test_dir:$PATH" sh "$repo_root/scripts/managed-resources.sh" clean docker \
        io.github.overvenus.corplink-headless.managed=true
}

: > "$resource_log"
existing_container=1 other_resources=1 clean
test "$(cat "$resource_log")" = "$(printf '%s\n' stopped removed-container stopped-another removed-another corplink-headless:local user-alias:manual legacy:local sha256:dangling another-image:local)"

: > "$resource_log"
image_in_use=1 clean 2> "$test_dir/errors"
grep -Fq 'corplink-headless:local is in use by another container' "$test_dir/errors"
test "$(cat "$resource_log")" = "$(printf '%s\n' legacy:local sha256:dangling)"

echo 'Clean removes managed aliases and old builds but preserves images in use.'

start() {
    PATH="$test_dir:$PATH" existing_container=1 container_running="${container_running:-false}" DEVICE_HOSTNAME=ubuntu PROXY_BIND=127.0.0.1 \
        old_mfa_present="${old_mfa_present:-0}" old_mfa="${old_mfa:-}" \
        company_code="$1" proxy_port="$2" old_image="$3" \
        sh "$repo_root/scripts/managed-resources.sh" start docker corplink \
        io.github.overvenus.corplink-headless.managed=true corplink-headless:local
}

: > "$resource_log"
container_running=true start changed 9999 sha256:older > "$test_dir/result" 2> "$test_dir/commands"
grep -Fq 'Container corplink is already running' "$test_dir/result"
if grep -Eq 'run: docker (image|exec|start|update)' "$test_dir/commands"; then exit 1; fi
test ! -s "$resource_log"
start examplecorp 8888 sha256:project
test "$(cat "$resource_log")" = "$(printf '%s\n' started --restart=always)"

: > "$resource_log"
if start changed 8888 sha256:project 2> "$test_dir/errors"; then exit 1; fi
grep -Fq 'different company code' "$test_dir/errors"
grep -Fq 'Check COMPANY_CODE in config.env' "$test_dir/errors"
grep -Fq 'To keep the saved login, restore the original settings or image' "$test_dir/errors"
grep -Fq 'make destroy, then make start' "$test_dir/errors"
grep -Fq 'This clears the saved login state' "$test_dir/errors"
grep -Fq 'Use the same RUNTIME and any other Make variable overrides' "$test_dir/errors"
if start examplecorp 9999 sha256:project 2> "$test_dir/errors"; then exit 1; fi
grep -Fq 'different proxy address or port' "$test_dir/errors"
grep -Fq 'Check PROXY_PORT in config.env' "$test_dir/errors"
if start examplecorp 8888 sha256:older 2> "$test_dir/errors"; then exit 1; fi
grep -Fq 'different image' "$test_dir/errors"
test ! -s "$resource_log"

if old_mfa_present=1 old_mfa=otp MFA_METHOD=mobile start examplecorp 8888 sha256:project 2> "$test_dir/errors"; then exit 1; fi
grep -Fq 'different verification method' "$test_dir/errors"
if old_mfa_present=1 old_mfa=mobile MFA_METHOD=mobile start examplecorp 8888 sha256:project; then :; else exit 1; fi

echo 'Local resource startup preserves containers with stale configuration.'

# Existing containers support unattended start and restart at the Make entry point.
: > "$resource_log"
mkdir "$test_dir/scripts"
cp "$repo_root/Makefile" "$test_dir/"
for script in check-config managed-resources runtime-command; do
    cp "$repo_root/scripts/$script.sh" "$test_dir/scripts/"
done
printf '%s\n' COMPANY_CODE=examplecorp PROXY_PORT=8888 RUNTIME=docker GOPROXY=direct \
    CONTAINER_NAME=corplink > "$test_dir/config.env"
unattended() (
    cd "$test_dir"
    env -i PATH="$test_dir:$PATH" HOME="$test_dir" resource_log="$resource_log" existing_container=1 \
        container_running="$1" old_image="${3:-sha256:project}" make "$2" </dev/null > result 2> commands
)
unattended true start
grep -Fq 'Container corplink is already running' "$test_dir/result"
test ! -s "$resource_log"
if unattended true restart sha256:older; then exit 1; fi
grep -Fq 'different image' "$test_dir/commands"
test ! -s "$resource_log"
unattended true restart
test "$(cat "$resource_log")" = "$(printf '%s\n' --restart=no stopped started --restart=always)"
: > "$resource_log"
unattended false restart
test "$(cat "$resource_log")" = "$(printf '%s\n' --restart=no started --restart=always)"
if grep -Fq 'docker exec' "$test_dir/commands"; then exit 1; fi

stop() {
    PATH="$test_dir:$PATH" existing_container=1 container_running="$1" \
        sh "$repo_root/scripts/managed-resources.sh" stop docker corplink \
        io.github.overvenus.corplink-headless.managed=true
}

: > "$resource_log"
stop true
test "$(cat "$resource_log")" = "$(printf '%s\n' --restart=no stopped)"

: > "$resource_log"
stop false
test "$(cat "$resource_log")" = --restart=no
echo 'Docker stop persists across daemon restarts.'
