#!/usr/bin/env bash
# Exercise the real startup/loader scripts in disposable, networkless containers.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_base="${PRIVATE_TEST_BASE_IMAGE:-overvenus/corplink:latest}"
test_dir="$(mktemp -d)"
test_tag="corplink-private-test:$$"
test_empty_tag="corplink-private-empty-test:$$"
cleanup() {
    docker image rm "$test_tag" "$test_empty_tag" >/dev/null 2>&1 || true
    rm -rf "$test_dir"
}
trap cleanup EXIT

mkdir -p "$test_dir/scripts" "$test_dir/private/image/init.d" \
    "$test_dir/private/image/rootfs/tmp"
cp "$repo_root/.dockerignore" "$test_dir/.dockerignore"
cp "$repo_root/scripts/startup.sh" "$repo_root/scripts/load_private.sh" "$test_dir/scripts/"
cp "$repo_root/scripts/configure_privoxy.sh" "$test_dir/scripts/"
touch "$test_dir/private/.gitkeep"
printf '%s\n' 'gitdir: ../.git/modules/private' > "$test_dir/private/.git"
printf '%s\n' 'must stay outside the image' > "$test_dir/private/research.md"
printf '%s\n' 'overlay-loaded' > "$test_dir/private/image/rootfs/tmp/private-overlay"
printf '%s\n' 'hidden-overlay-loaded' > "$test_dir/private/image/rootfs/.private-runtime-test"
chmod 0700 "$test_dir/private/image/rootfs"
cat > "$test_dir/private/image/runtime.env" <<'EOF'
PRIVATE_TEST_VALUE='test-secret-do-not-print'
EOF
cp "$repo_root/examples/private-image/init.d/20-privoxy-check.sh" \
    "$test_dir/private/image/init.d/"
cat > "$test_dir/private/image/init.d/15-order.sh" <<'EOF'
#!/bin/sh
set -eu
test "$(cat /tmp/private-overlay)" = overlay-loaded
test "$PRIVATE_TEST_VALUE" = test-secret-do-not-print
umask 077
printf '%s\n' "$PRIVATE_TEST_VALUE" > /tmp/private-hook-value
printf '%s\n' first >> /tmp/private-hook-order
EOF
cat > "$test_dir/private/image/init.d/25-order.sh" <<'EOF'
#!/bin/sh
set -eu
printf '%s\n' second >> /tmp/private-hook-order
EOF
chmod 0755 "$test_dir/private/image/init.d/"*.sh

# Use the installed runtime as a fixture, without rebuilding Go or downloading
# packages. Test the actual optional stages from the real Dockerfile with fake
# private values and the real ignore rules.
cat > "$test_dir/Dockerfile" <<'EOF'
ARG INCLUDE_PRIVATE=0
ARG TEST_BASE
FROM ${TEST_BASE} AS runtime
COPY scripts/startup.sh /startup.sh
COPY scripts/load_private.sh /opt/Corplink/load_private.sh
COPY scripts/configure_privoxy.sh /opt/Corplink/configure_privoxy.sh
RUN mkdir -p /opt/Corplink/private && chmod 0700 /opt/Corplink/private
EOF
sed -n '/^# Optional private bundle/,$p' "$repo_root/Dockerfile" >> "$test_dir/Dockerfile"

# Build with private fixtures present but without opting in. The final image
# must contain no private bundle or metadata.
if ! docker build --build-arg "TEST_BASE=$test_base" -t "$test_empty_tag" "$test_dir" \
    > "$test_dir/default-build.log" 2>&1; then
    cat "$test_dir/default-build.log" >&2
    exit 1
fi
docker run --rm --network none --entrypoint /bin/sh "$test_empty_tag" -ec '
    . /opt/Corplink/load_private.sh
    test -z "$(ls -A /opt/Corplink/private)"
    test ! -e /tmp/private-overlay
'

if ! docker build --build-arg "TEST_BASE=$test_base" --build-arg INCLUDE_PRIVATE=1 -t "$test_tag" "$test_dir" \
    > "$test_dir/build.log" 2>&1; then
    cat "$test_dir/build.log" >&2
    exit 1
fi

docker run --rm --network none --entrypoint /bin/sh "$test_tag" -ec '
    test ! -e /opt/Corplink/private/research.md
    test ! -e /opt/Corplink/private/.git
    test "$(stat -c %a /opt/Corplink/private)" = 700
    original_root_mode=$(stat -c %a /)
    . /opt/Corplink/load_private.sh
    test "$(stat -c %a /)" = "$original_root_mode"
    test "$(cat /.private-runtime-test)" = hidden-overlay-loaded
    test "$(cat /tmp/private-hook-order)" = "$(printf "first\nsecond")"
    /bin/sh -c '\''test "$PRIVATE_TEST_VALUE" = test-secret-do-not-print'\''
    . /opt/Corplink/load_private.sh
    test "$(cat /tmp/private-hook-order)" = "$(printf "first\nsecond\nfirst\nsecond")"
    test "$(stat -c %a /tmp/private-hook-value)" = 600
    test "$(cat /tmp/private-hook-value)" = test-secret-do-not-print
'

# Both a failed hook and a non-executable hook must stop the real entrypoint
# before it invokes iptables or supervisord. Never grant NET_ADMIN to test runs.
for failure in nonzero not-executable; do
    docker run --rm --network none --entrypoint /bin/sh \
        -e "PRIVATE_TEST_FAILURE=$failure" "$test_tag" -ec '
        mkdir -p /tmp/test-bin
        printf "#!/bin/sh\ntouch /tmp/network-was-touched\n" > /tmp/test-bin/iptables
        chmod +x /tmp/test-bin/iptables
        hook=/opt/Corplink/private/image/init.d/99-failure.sh
        printf "#!/bin/sh\nexit 17\n" > "$hook"
        if [ "$PRIVATE_TEST_FAILURE" = nonzero ]; then chmod +x "$hook"; else chmod 0644 "$hook"; fi
        set +e
        CONTAINER=1 PATH="/tmp/test-bin:$PATH" /startup.sh > /tmp/startup.log 2>&1
        status=$?
        set -e
        test "$status" -ne 0
        test ! -e /tmp/network-was-touched
        if grep -q test-secret-do-not-print /tmp/startup.log; then
            printf "%s\n" "Private environment value leaked into startup log" >&2
            exit 1
        fi
    '
done

# The actual entrypoint must apply public privacy rules after any private
# configuration overlay. Stop at the first network command to avoid services.
for runtime_tag in "$test_empty_tag" "$test_tag"; do
    docker run --rm --network none --entrypoint /bin/sh "$runtime_tag" -ec '
        if [ -d /opt/Corplink/private/image ]; then
            mkdir -p /opt/Corplink/private/image/rootfs/etc/privoxy
            cp /etc/privoxy/config /opt/Corplink/private/image/rootfs/etc/privoxy/config
        fi
        mkdir -p /tmp/test-bin
        printf "#!/bin/sh\nexit 29\n" > /tmp/test-bin/iptables
        chmod +x /tmp/test-bin/iptables
        for attempt in 1 2; do
            set +e
            CONTAINER=1 PATH="/tmp/test-bin:$PATH" /startup.sh
            status=$?
            set -e
            test "$status" -eq 29
            test "$(grep -c "^actionsfile proxy-privacy.action$" /etc/privoxy/config)" -eq 1
            test "$(grep -c "^filterfile proxy-privacy.filter$" /etc/privoxy/config)" -eq 1
        done
    '
done

rm -rf "$test_dir/private/image"
if ! docker build --build-arg "TEST_BASE=$test_base" --build-arg INCLUDE_PRIVATE=1 -t "$test_empty_tag" "$test_dir" \
    > "$test_dir/empty-build.log" 2>&1; then
    cat "$test_dir/empty-build.log" >&2
    exit 1
fi
docker run --rm --network none --entrypoint /bin/sh "$test_empty_tag" -ec '
    . /opt/Corplink/load_private.sh
    test ! -d /opt/Corplink/private/image
    test ! -e /tmp/private-overlay
    test ! -e /opt/Corplink/private/research.md
'
printf '%s\n' 'Private runtime integration checks passed.'
