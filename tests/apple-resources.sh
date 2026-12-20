#!/bin/sh
set -eu

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/corplink-apple-resources.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
cd "$test_dir"
mkdir scripts
cp "$repo_root/scripts/runtime-command.sh" "$repo_root/scripts/apple-images.jq" scripts/
cat > scripts/apple-launch-agent.sh <<'SH'
#!/bin/sh
echo "$*" >> actions
SH

# Use the platform parsers on macOS. Simulate only the required lookups on Linux.
if [ "$(uname -s)" = Darwin ]; then
    cp "$repo_root/scripts/managed-resources.sh" "$repo_root/scripts/apple-label.sh" scripts/
else
    for script in managed-resources apple-label; do
        sed 's|/usr/bin/plutil|plutil|g; s|/usr/bin/xmllint|xmllint|g' \
            "$repo_root/scripts/$script.sh" > "scripts/$script.sh"
    done
    cp "$repo_root/tests/fixtures/plutil" plutil
    cat > xmllint <<'SH'
#!/bin/sh
case "$2" in
    *COMPANY_CODE=*) sed -n '/^COMPANY_CODE=/p' | tail -1 ;;
    *MFA_METHOD=*) sed -n '/^MFA_METHOD=/p' | tail -1 ;;
    *) cat ;;
esac
SH
    chmod +x plutil xmllint
fi

cat > container <<'SH'
#!/bin/sh
set -eu
case "$*" in
    'system status') ;;
    'list --all --quiet'|'list --quiet')
        for id in ubuntu.one ubuntu.two unrelated; do
            if [ "$*" = 'list --quiet' ] && [ "$id" = "${stopped:-}" ]; then continue; fi
            if [ ! -e "deleted-$id" ]; then echo "$id"; fi
        done ;;
    'inspect ubuntu.'*)
        case "${broken_inspect:-}" in
            json) echo 'invalid'; exit 0 ;;
            labels) echo '[{"configuration":{"labels":"invalid"}}]'; exit 0 ;;
        esac
        echo '[{"configuration":{
        "labels":{"io.github.overvenus.corplink-headless.managed":"true"},
        "image":{"descriptor":{"digest":"old"}},
        "initProcess":{"environment":["COMPANY_CODE=fixture","OTHER_MFA_METHOD=push"'"${extra_env:-}"']},
        "publishedPorts":[{"containerPort":8888,"proto":"tcp","hostAddress":"127.0.0.1","hostPort":8888}]
    }}]' ;;
    'image inspect old:local') echo '[{"configuration":{"descriptor":{"digest":"old"}}}]' ;;
    'inspect unrelated') echo '[{"configuration":{"labels":{},"image":{"descriptor":{"digest":"shared"}}}}]' ;;
    'start --attach '*|'stop '*|'image delete '*) echo "$*" >> actions ;;
    'delete '*) echo "$*" >> actions; touch "deleted-$2" ;;
    'image list --format json') echo images >> queries; cat images.json ;;
    *) exit 90 ;;
esac
SH
chmod +x container
export PATH="$test_dir:$PATH" HOME="$test_dir"
label=io.github.overvenus.corplink-headless.managed=true

# Exercise the embedded program without registering a real launchd job.
if [ "$(uname -s)" = Darwin ]; then
    sed 's|/bin/launchctl|./launchctl|g' "$repo_root/scripts/apple-launch-agent.sh" > scripts/test-agent.sh
    printf '#!/bin/sh\n[ "$1" != print ]\n' > launchctl
    chmod +x launchctl
    sh scripts/test-agent.sh proxy-enable ubuntu.one "$label"
    plist="$HOME/Library/LaunchAgents/io.github.overvenus.corplink-headless.proxy.ubuntu.one.plist"
    program="$(/usr/bin/plutil -extract ProgramArguments.2 raw -expect string -o - "$plist")"
    # An unmanaged container exits successfully. An attached process exiting requests a retry.
    stopped=unrelated /bin/sh -c "$program" test "$test_dir/container" unrelated "${label%%=*}"
    test ! -e actions
    status=0
    stopped=ubuntu.one /bin/sh -c "$program" test "$test_dir/container" ubuntu.one "${label%%=*}" || status=$?
    test "$status" = 1
    test "$(cat actions)" = 'start --attach ubuntu.one'
    rm actions
fi

# Removing a stale LaunchAgent alone does not stop or delete the container.
mkdir no-cli
ln -s /bin/sh no-cli/sh
ln -s "$(command -v dirname)" no-cli/dirname
for action in stop destroy; do
    if PATH="$test_dir/no-cli" sh scripts/managed-resources.sh "$action" container ubuntu.one "$label" 2> errors; then exit 1; fi
    grep -Fq "retry make $action" errors
    test "$(cat actions)" = 'proxy-remove ubuntu.one'
    rm actions
done
# A parsing error must fail before changing either the job or the container.
for action in stop destroy clean uninstall; do
    case "$action" in
        stop|destroy) set -- ubuntu.one "$label" ;;
        *) set -- "$label" ;;
    esac
    for broken in json labels; do
        if broken_inspect=$broken sh scripts/managed-resources.sh "$action" container "$@" 2> errors; then exit 1; fi
        grep -Fq 'Cannot verify the management label for container ubuntu.one' errors
        test ! -e actions
    done
done
sh scripts/managed-resources.sh stop container unrelated "$label"
test ! -e actions
sh scripts/managed-resources.sh stop container missing "$label"
test "$(cat actions)" = 'proxy-remove missing'
rm actions
sh scripts/managed-resources.sh start container ubuntu.one "$label" changed:local > result
grep -Fq 'Container ubuntu.one is already running' result
test ! -e actions
restart() {
    company_code="$1" proxy_port=8888 PROXY_BIND=127.0.0.1 \
        sh scripts/managed-resources.sh restart container ubuntu.one "$label" old:local </dev/null
}
if restart changed 2> errors; then exit 1; fi
grep -Fq 'different company code' errors
test ! -e actions
if extra_env=',"MFA_METHOD="' restart fixture 2> errors; then exit 1; fi
grep -Fq 'different verification method' errors
test ! -e actions
extra_env=',"MFA_METHOD=otp","MFA_METHOD=push"' MFA_METHOD=push restart fixture
test "$(cat actions)" = "$(printf '%s\n' 'proxy-remove ubuntu.one' 'stop ubuntu.one' "proxy-enable ubuntu.one $label")"
: > actions
stopped=ubuntu.one company_code=fixture proxy_port=8888 PROXY_BIND=127.0.0.1 \
    sh scripts/managed-resources.sh start container ubuntu.one "$label" old:local </dev/null
test "$(cat actions)" = "proxy-enable ubuntu.one $label"
: > actions
sh scripts/managed-resources.sh destroy container ubuntu.one "$label"
test "$(cat actions)" = "$(printf '%s\n' 'proxy-remove ubuntu.one' 'stop ubuntu.one' 'delete ubuntu.one')"
test ! -e queries

python3 - <<'PY'
import json
key = "io.github.overvenus.corplink-headless.managed"
def variant(digest, managed=True):
    labels = {key: "true"} if managed else {}
    return {"digest": digest, "config": {"config": {"Labels": labels}}}

def image(name, *variants):
    return {"configuration": {"name": name, "descriptor": {"digest": name}}, "variants": variants}

images = [image("mixed", variant("a"), variant("b", False)),
          image("in-use", variant("c"), variant("shared")),
          image("shared", variant("d")), image("empty"),
          image("legacy", variant("old")), image("alias", variant("old")),
          image("registry.example:5000/team/vpn:v1", variant("a"), variant("c"))]
with open("images.json", "w") as f:
    json.dump(images, f)

# A late parse failure must protect even the earlier, valid candidates.
broken = image("broken", variant("a"), variant("b"))
del broken["variants"][1]["digest"]
with open("broken.json", "w") as f:
    json.dump(images + [broken], f)
PY

: > actions
sh scripts/managed-resources.sh clean container "$label" 2> errors
grep -Fq 'Image in-use is in use' errors
grep -Fq 'Image shared is in use' errors
test "$(cat actions)" = "$(printf '%s\n' 'proxy-remove ubuntu.two' 'stop ubuntu.two' 'delete ubuntu.two' \
    'image delete legacy' 'image delete alias' 'image delete registry.example:5000/team/vpn:v1')"
test "$(cat queries)" = images

# Without a remaining container both descriptor and variant references are free.
: > actions
touch deleted-unrelated
sh scripts/managed-resources.sh clean container "$label"
test "$(cat actions)" = "$(printf '%s\n' 'image delete in-use' 'image delete shared' \
    'image delete legacy' 'image delete alias' 'image delete registry.example:5000/team/vpn:v1')"

# An unreadable second digest cannot authorize removing the entire reference.
: > actions
mv broken.json images.json
if sh scripts/managed-resources.sh clean container "$label" 2> errors; then exit 1; fi
test ! -s actions

for invalid in '' '{}' '[] []' '[{"configuration":{"name":"bad"}}]'; do
    printf '%s\n' "$invalid" > images.json
    if sh scripts/managed-resources.sh clean container "$label" 2> errors; then exit 1; fi
    test ! -s actions
done
echo '[]' > images.json
sh scripts/managed-resources.sh clean container "$label"
test ! -s actions
