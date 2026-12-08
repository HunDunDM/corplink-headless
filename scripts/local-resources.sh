#!/bin/sh
set -eu

action=$1
runtime=$2
name=$3
managed_label=$4
managed_key=${managed_label%%=*}
shift 4

apple_value() {
    printf '%s\n' "$1" | /usr/bin/plutil -extract "$2" raw -o - -
}

apple_managed() {
    label_xml="$(printf '%s\n' "$1" | /usr/bin/plutil -extract "$2" xml1 -o - - 2>/dev/null)" || return 1
    value="$(printf '%s\n' "$label_xml" | /usr/bin/xmllint --xpath "string(/plist/dict/key[.=\"$managed_key\"]/following-sibling::*[1][self::string])" -)" || return 1
    [ "$value" = true ]
}

docker_containers() {
    docker container ls --all --filter "label=$managed_label" --format '{{.ID}} {{.Names}}' --no-trunc
}

apple_containers() {
    container list --all --quiet
}

case "$runtime" in
    docker|container) ;;
    *) exit 2 ;;
esac

case "$action:$runtime" in
    start:docker)
        all="$(docker_containers)"
        id="$(printf '%s\n' "$all" | awk -v name="$name" '$2 == name { print $1 }')"
        if [ -n "$id" ]; then
            exec docker start "$id"
        fi
        exec docker run -d "$@"
        ;;
    start:container)
        all="$(apple_containers)"
        if printf '%s\n' "$all" | grep -Fxq -- "$name"; then
            details="$(container inspect "$name")"
            if ! apple_managed "$details" 0.configuration.labels; then
                echo "Container $name is outside this project's management." >&2
                exit 1
            fi
        else
            container create "$@"
        fi
        exec sh ./scripts/apple-launch-agent.sh proxy-enable "$name" "$managed_label"
        ;;
    stop:*|destroy:*|uninstall:*) ;;
    *) exit 2 ;;
esac

if [ "$runtime" = container ]; then
    sh ./scripts/apple-launch-agent.sh proxy-remove "$name" "$managed_label"
    if [ "$action" = uninstall ]; then
        # The current name may differ from earlier project instances.
        for plist in "$HOME/Library/LaunchAgents/io.github.overvenus.corplink-headless.proxy."*.plist; do
            [ -f "$plist" ] || continue
            old_name=${plist##*/io.github.overvenus.corplink-headless.proxy.}
            sh ./scripts/apple-launch-agent.sh proxy-remove "${old_name%.plist}" "$managed_label"
        done
        sh ./scripts/apple-launch-agent.sh runtime-remove "$name" "$managed_label"
    fi
    if ! command -v container >/dev/null 2>&1; then
        echo 'Apple container CLI is unavailable. LaunchAgent cleanup is complete.'
        exit 0
    fi
    if ! container system status >/dev/null 2>&1; then
        echo 'Apple container services are unavailable. Run container system start to finish resource cleanup.' >&2
        exit 1
    fi
    all="$(apple_containers)"
    running="$(container list --quiet)"
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        [ "$action" = uninstall ] || [ "$id" = "$name" ] || continue
        details="$(container inspect "$id")"
        apple_managed "$details" 0.configuration.labels || continue
        if printf '%s\n' "$running" | grep -Fxq -- "$id"; then
            container stop "$id"
        fi
        if [ "$action" != stop ]; then
            container delete "$id"
        fi
    done <<EOF
$all
EOF
else
    all="$(docker_containers)"
    while read -r id actual_name; do
        [ -n "$id" ] || continue
        [ "$action" = uninstall ] || [ "$actual_name" = "$name" ] || continue
        is_running="$(docker container inspect --format '{{.State.Running}}' "$id")"
        if [ "$is_running" = true ]; then
            docker stop "$id"
        fi
        if [ "$action" != stop ]; then
            docker rm "$id"
        fi
    done <<EOF
$all
EOF
fi

[ "$action" != stop ] || exit 0

removal_failed=0
if [ "$runtime" = docker ]; then
    images="$(docker image ls --all --no-trunc --filter "label=$managed_label" \
        --format '{{if eq .Tag "<none>"}}{{.ID}}{{else}}{{.Repository}}:{{.Tag}}{{end}}')"
    while IFS= read -r image; do
        [ -n "$image" ] || continue
        owned="$(docker image inspect --format "{{index .Config.Labels \"$managed_key\"}}" "$image")"
        [ "$owned" = true ] || continue
        docker image rm "$image" || removal_failed=1
    done <<EOF
$images
EOF
else
    images="$(container image list --format json)"
    remaining="$(apple_containers)"
    referenced_digests="$(while IFS= read -r id; do
        [ -n "$id" ] || continue
        details="$(container inspect "$id")" || exit 1
        apple_value "$details" 0.configuration.image.descriptor.digest || exit 1
    done <<EOF
$remaining
EOF
    )"
    index=0
    while image="$(apple_value "$images" "$index.configuration.name" 2>/dev/null)"; do
        variant=0
        while variant_digest="$(apple_value "$images" "$index.variants.$variant.digest" 2>/dev/null)"; do
            if apple_managed "$images" "$index.variants.$variant.config.config.Labels"; then
                image_digest="$(apple_value "$images" "$index.configuration.descriptor.digest")"
                if printf '%s\n' "$referenced_digests" | grep -Fxq -e "$image_digest" -e "$variant_digest"; then
                    echo "Image $image is in use by another container." >&2
                    removal_failed=1
                else
                    container image delete "$image" || removal_failed=1
                fi
                break
            fi
            variant=$((variant + 1))
        done
        index=$((index + 1))
    done
fi
if [ "$runtime" = container ] && [ "$action" = uninstall ] && [ "$removal_failed" = 0 ]; then
    echo 'Apple container can be uninstalled manually with /usr/local/bin/uninstall-container.sh -k for the official package.'
fi
exit "$removal_failed"
