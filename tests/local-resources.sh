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

case "$1 $2" in
    'container ls')
        case "$*" in
            'container ls --all --quiet --filter ancestor=sha256:project')
                if [ "${image_in_use:-0}" = 1 ]; then echo unrelated-container; fi ;;
            'container ls --all --quiet --filter ancestor=sha256:another') ;;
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
            *'.Config.Env'*) echo 'COMPANY_CODE=examplecorp' ;;
            *'.HostConfig.PortBindings'*) echo '127.0.0.1|8888' ;;
            *) exit 1 ;;
        esac
        ;;
    'image ls')
        printf '%s\n' 'corplink-headless:local' 'user-alias:manual' 'legacy:local' 'shared:local'
        if [ "${other_resources:-0}" = 1 ]; then echo 'another-image:local'; fi
        ;;
    'image inspect')
        if [ "$4" = '{{.Id}}' ]; then
            echo sha256:project
            exit 0
        fi
        case "$5" in
            corplink-headless:local|user-alias:manual)
                if [ "${legacy_default:-0}" = 1 ]; then
                    echo 'sha256:project|true|'
                else
                    echo 'sha256:project|true|docker.io/library/corplink-headless:local'
                fi ;;
            legacy:local) echo 'sha256:legacy|true|' ;;
            shared:local) echo 'sha256:shared|false|' ;;
            another-image:local) echo 'sha256:another|true|another-image:local' ;;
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
    PATH="$test_dir:$PATH" sh "$repo_root/scripts/local-resources.sh" destroy docker corplink \
        io.github.overvenus.corplink-headless.managed=true legacy:local
}

: > "$resource_log"
destroy
test "$(cat "$resource_log")" = corplink-headless:local

: > "$resource_log"
if image_in_use=1 destroy 2> "$test_dir/errors"; then
    echo 'Expected cleanup to report the image still in use.' >&2
    exit 1
fi
grep -Fq 'corplink-headless:local is in use by another container' "$test_dir/errors"
test ! -s "$resource_log"

echo 'Local resource cleanup preserves user aliases and images in use.'

clean() {
    PATH="$test_dir:$PATH" sh "$repo_root/scripts/local-resources.sh" clean docker \
        io.github.overvenus.corplink-headless.managed=true
}

: > "$resource_log"
existing_container=1 other_resources=1 clean
test "$(cat "$resource_log")" = "$(printf '%s\n' stopped removed-container stopped-another removed-another corplink-headless:local another-image:local)"

: > "$resource_log"
legacy_default=1 clean
test "$(cat "$resource_log")" = corplink-headless:local

: > "$resource_log"
image_in_use=1 clean 2> "$test_dir/errors"
grep -Fq 'corplink-headless:local is in use by another container' "$test_dir/errors"
test ! -s "$resource_log"

echo 'Clean finds project resources across names and preserves aliases and images in use.'

start() {
    PATH="$test_dir:$PATH" existing_container=1 DEVICE_HOSTNAME=ubuntu PROXY_BIND=127.0.0.1 \
        company_code="$1" proxy_port="$2" old_image="$3" \
        sh "$repo_root/scripts/local-resources.sh" start docker corplink \
        io.github.overvenus.corplink-headless.managed=true corplink-headless:local
}

: > "$resource_log"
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

echo 'Local resource startup preserves containers with stale configuration.'

stop() {
    PATH="$test_dir:$PATH" existing_container=1 container_running="$1" \
        sh "$repo_root/scripts/local-resources.sh" stop docker corplink \
        io.github.overvenus.corplink-headless.managed=true corplink-headless:local
}

: > "$resource_log"
stop true
test "$(cat "$resource_log")" = "$(printf '%s\n' --restart=no stopped)"

: > "$resource_log"
stop false
test "$(cat "$resource_log")" = --restart=no
echo 'Docker stop persists across daemon restarts.'
