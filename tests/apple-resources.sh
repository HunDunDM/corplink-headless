#!/bin/sh
set -eu

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/corplink-apple-resources.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
cd "$test_dir"
mkdir scripts
cp "$repo_root/scripts/runtime-command.sh" scripts/
cat > scripts/apple-launch-agent.sh <<'SH'
#!/bin/sh
echo "$*" >> actions
SH

# Use the platform parsers on macOS. Simulate only the required lookups on Linux.
if [ "$(uname -s)" = Darwin ]; then
    cp "$repo_root/scripts/local-resources.sh" scripts/
else
    sed 's|/usr/bin/plutil|plutil|g; s|/usr/bin/xmllint|xmllint|g' \
        "$repo_root/scripts/local-resources.sh" > scripts/local-resources.sh
    cat > plutil <<'PY'
#!/usr/bin/env python3
import json, sys
value = json.load(sys.stdin)
for key in sys.argv[2].split("."):
    value = value[int(key)] if isinstance(value, list) else value[key]
if sys.argv[3] == "xml1":
    print(value.get("io.github.overvenus.corplink-headless.managed", ""))
elif isinstance(value, list):
    print(len(value))
else:
    print(value)
PY
    printf '#!/bin/sh\ncat\n' > xmllint
    chmod +x plutil xmllint
fi

cat > container <<'SH'
#!/bin/sh
set -eu
case "$*" in
    'system status') ;;
    'list --all --quiet'|'list --quiet')
        for id in ubuntu.one ubuntu.two unrelated; do
            if [ ! -e "deleted-$id" ]; then echo "$id"; fi
        done ;;
    'inspect ubuntu.'*) echo '[{"configuration":{"labels":{"io.github.overvenus.corplink-headless.managed":"true"}}}]' ;;
    'inspect unrelated') echo '[{"configuration":{"labels":{},"image":{"descriptor":{"digest":"shared"}}}}]' ;;
    'stop '*|'image delete '*) echo "$*" >> actions ;;
    'delete '*) echo "$*" >> actions; touch "deleted-$2" ;;
    'image list --format json') echo images >> queries; cat images.json ;;
    *) exit 90 ;;
esac
SH
chmod +x container
export PATH="$test_dir:$PATH" HOME="$test_dir"
label=io.github.overvenus.corplink-headless.managed=true
sh scripts/local-resources.sh destroy container ubuntu.one "$label"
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

with open("images.json", "w") as f:
    json.dump([image("mixed", variant("a"), variant("b", False)),
               image("in-use", variant("c"), variant("shared")),
               image("empty"), image("legacy", variant("old")),
               image("alias", variant("old"))], f)
PY

: > actions
sh scripts/local-resources.sh clean container "$label" 2> errors
grep -Fq 'Image in-use is in use' errors
test "$(cat actions)" = "$(printf '%s\n' 'proxy-remove ubuntu.two' 'stop ubuntu.two' 'delete ubuntu.two' \
    'image delete legacy' 'image delete alias')"

# An unreadable second digest cannot authorize removing the entire reference.
: > actions
sed 's/"digest": "shared"/"missing": "shared"/' images.json > broken.json
mv broken.json images.json
if sh scripts/local-resources.sh clean container "$label" 2> errors; then exit 1; fi
test ! -s actions
