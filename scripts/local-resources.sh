#!/bin/sh
set -eu

. "$(dirname "$0")/runtime-command.sh"

action=$1
runtime=$2
case "$action" in
    clean|uninstall) managed_label=$3 ;;
    *)
        name=$3
        managed_label=$4
        if [ "$action" = start ]; then
            configured_image=$5
            shift 5
        fi
        ;;
esac
managed_key=${managed_label%%=*}

apple_value() {
    printf '%s\n' "$1" | /usr/bin/plutil -extract "$2" raw -o - -
}

apple_xml() {
    printf '%s\n' "$1" | /usr/bin/plutil -extract "$2" xml1 -o - -
}

apple_array_size() {
    printf '%s\n' "$1" | /usr/bin/plutil -extract "$2" raw -expect array -o - -
}

apple_managed() {
    label_xml="$(apple_xml "$1" "$2" 2>/dev/null)" || return 1
    owned="$(printf '%s\n' "$label_xml" | /usr/bin/xmllint --xpath "string(/plist/dict/key[.=\"$managed_key\"]/following-sibling::*[1][self::string])" -)" || return 1
    [ "$owned" = true ]
}

docker_containers() {
    run_runtime docker container ls --all --filter "label=$managed_label" --format '{{.ID}} {{.Names}}' --no-trunc
}

apple_containers() {
    run_runtime container list --all --quiet
}

start_mismatch() {
    echo "Container $name has a different $1. Check $2." >&2
    echo 'To keep the saved login, restore the original settings or image and run make start again.' >&2
    echo 'To apply the new settings, run make destroy, then make start. This clears the saved login state.' >&2
    echo 'Use the same RUNTIME and any other Make variable overrides for both commands.' >&2
    exit 1
}

check_proxy_binding() {
    expected_address=${PROXY_BIND#\[}
    expected_address=${expected_address%\]}
    if [ "$1" != "$expected_address" ] || ! [ "$2" -eq "$proxy_port" ] 2>/dev/null; then
        start_mismatch 'proxy address or port' 'PROXY_PORT in config.env and the PROXY_BIND setting'
    fi
}

check_docker_container() {
    old_image="$(run_runtime docker container inspect --format '{{.Image}}' "$1")"
    new_image="$(run_runtime docker image inspect --format '{{.Id}}' "$configured_image")"
    [ "$old_image" = "$new_image" ] || start_mismatch 'image' 'IMAGE and whether make build replaced its local image'
    old_hostname="$(run_runtime docker container inspect --format '{{.Config.Hostname}}' "$1")"
    [ "$old_hostname" = "$DEVICE_HOSTNAME" ] || start_mismatch 'device hostname' 'the DEVICE_HOSTNAME setting'
    old_env="$(run_runtime docker container inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$1")"
    printf '%s\n' "$old_env" | grep -Fxq -- "COMPANY_CODE=$company_code" || start_mismatch 'company code' 'COMPANY_CODE in config.env'
    binding="$(run_runtime docker container inspect --format '{{range index .HostConfig.PortBindings "8888/tcp"}}{{.HostIp}}|{{println .HostPort}}{{end}}' "$1")"
    check_proxy_binding "${binding%%|*}" "${binding#*|}"
}

check_apple_container() {
    old_image="$(apple_value "$1" 0.configuration.image.descriptor.digest)"
    image_details="$(run_runtime container image inspect "$configured_image")"
    new_image="$(apple_value "$image_details" 0.configuration.descriptor.digest)"
    [ "$old_image" = "$new_image" ] || start_mismatch 'image' 'IMAGE and whether make build replaced its local image'
    old_env="$(apple_xml "$1" 0.configuration.initProcess.environment)"
    old_company="$(printf '%s\n' "$old_env" | /usr/bin/xmllint --xpath 'string(/plist/array/string[starts-with(.,"COMPANY_CODE=")][last()])' -)"
    [ "$old_company" = "COMPANY_CODE=$company_code" ] || start_mismatch 'company code' 'COMPANY_CODE in config.env'
    port_key=0.configuration.publishedPorts.0
    port="$(apple_value "$1" "$port_key.containerPort" 2>/dev/null)" || start_mismatch 'proxy address or port' 'PROXY_PORT in config.env and the PROXY_BIND setting'
    proto="$(apple_value "$1" "$port_key.proto")"
    [ "$port" = 8888 ] && [ "$proto" = tcp ] || start_mismatch 'proxy address or port' 'PROXY_PORT in config.env and the PROXY_BIND setting'
    address="$(apple_value "$1" "$port_key.hostAddress")"
    host_port="$(apple_value "$1" "$port_key.hostPort")"
    check_proxy_binding "$address" "$host_port"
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
            check_docker_container "$id"
            run_runtime docker start "$id"
            run_runtime docker update --restart=always "$id" >/dev/null
            exit
        fi
        if run_runtime docker container inspect "$name" >/dev/null 2>&1; then
            echo "Container $name exists outside this project's management. Choose another CONTAINER_NAME or rename the existing container manually." >&2
            exit 1
        fi
        log_runtime_command docker run --pull=never -d "$@"
        exec docker run --pull=never -d "$@"
        ;;
    start:container)
        all="$(apple_containers)"
        if printf '%s\n' "$all" | grep -Fxq -- "$name"; then
            details="$(run_runtime container inspect "$name")"
            if ! apple_managed "$details" 0.configuration.labels; then
                echo "Container $name is outside this project's management." >&2
                exit 1
            fi
            check_apple_container "$details"
        else
            run_runtime container create "$@"
        fi
        exec sh ./scripts/apple-launch-agent.sh proxy-enable "$name" "$managed_label"
        ;;
    stop:*|destroy:*|clean:*|uninstall:*) ;;
    *) exit 2 ;;
esac

cleanup_apple_containers() {
    case "$action" in
        stop|destroy) sh ./scripts/apple-launch-agent.sh proxy-remove "$name" ;;
    esac
    if ! command -v container >/dev/null 2>&1; then
        echo 'Apple container CLI is unavailable. Skipping resource cleanup and engine uninstall.'
        exit 0
    fi
    if ! run_runtime container system status >/dev/null 2>&1; then
        echo 'Apple container services are unavailable. Start your Apple container engine and retry resource cleanup.' >&2
        exit 1
    fi
    all="$(apple_containers)"
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        case "$action" in
            clean|uninstall) ;;
            *) [ "$id" = "$name" ] || continue ;;
        esac
        details="$(run_runtime container inspect "$id")"
        apple_managed "$details" 0.configuration.labels || continue
        case "$action" in
            clean|uninstall) sh ./scripts/apple-launch-agent.sh proxy-remove "$id" ;;
        esac
        running="$(run_runtime container list --quiet)"
        if printf '%s\n' "$running" | grep -Fxq -- "$id"; then
            run_runtime container stop "$id"
        fi
        if [ "$action" != stop ]; then
            run_runtime container delete "$id"
        fi
    done <<EOF
$all
EOF
}

cleanup_docker_containers() {
    all="$(docker_containers)"
    while read -r id actual_name; do
        [ -n "$id" ] || continue
        case "$action" in
            clean|uninstall) ;;
            *) [ "$actual_name" = "$name" ] || continue ;;
        esac
        if [ "$action" = stop ]; then
            run_runtime docker update --restart=no "$id" >/dev/null
        fi
        is_running="$(run_runtime docker container inspect --format '{{.State.Running}}' "$id")"
        if [ "$is_running" = true ]; then
            run_runtime docker stop "$id"
        fi
        if [ "$action" != stop ]; then
            run_runtime docker rm "$id"
        fi
    done <<EOF
$all
EOF
}

cleanup_docker_images() {
    removal_failed=0
    images="$(run_runtime docker image ls --all --no-trunc --filter "label=$managed_label" \
        --format '{{if eq .Tag "<none>"}}{{.ID}}{{else}}{{.Repository}}:{{.Tag}}{{end}}')" || return 1
    while IFS= read -r image; do
        [ -n "$image" ] || continue
        details="$(run_runtime docker image inspect --format "{{.Id}}|{{index .Config.Labels \"$managed_key\"}}" "$image")" || return 1
        image_id=${details%%|*}
        [ "${details#*|}" = true ] || continue
        dependent="$(run_runtime docker container ls --all --quiet --filter "ancestor=$image_id")" || return 1
        if [ -n "$dependent" ]; then
            echo "Image $image is in use by another container." >&2
            [ "$action" = clean ] || removal_failed=1
        else
            run_runtime docker image rm --no-prune "$image" || removal_failed=1
        fi
    done <<EOF
$images
EOF
    return "$removal_failed"
}

cleanup_apple_images() {
    removal_failed=0
    images="$(run_runtime container image list --format json)" || return 1
    # plutil needs a key path to count the top-level array. A failed lookup
    # must not be mistaken for the end of the inventory or its variants.
    images="{\"images\":$images}"
    image_count="$(apple_array_size "$images" images)" || return 1
    remaining="$(apple_containers)" || return 1
    referenced_digests="$(while IFS= read -r id; do
        [ -n "$id" ] || continue
        details="$(run_runtime container inspect "$id")" || exit 1
        apple_value "$details" 0.configuration.image.descriptor.digest || exit 1
    done <<EOF
$remaining
EOF
    )" || return 1
    index=0
    while [ "$index" -lt "$image_count" ]; do
        image_index=images.$index
        index=$((index + 1))
        image="$(apple_value "$images" "$image_index.configuration.name")" || return 1
        variant=0
        digests="$(apple_value "$images" "$image_index.configuration.descriptor.digest")" || return 1
        # Deleting a reference removes all its variants. Every variant must be managed.
        variant_count="$(apple_array_size "$images" "$image_index.variants")" || return 1
        while [ "$variant" -lt "$variant_count" ]; do
            labels="$image_index.variants.$variant.config.config.Labels"
            apple_managed "$images" "$labels" || continue 2
            variant_digest="$(apple_value "$images" "$image_index.variants.$variant.digest")" || return 1
            digests="$(printf '%s\n%s' "$digests" "$variant_digest")"
            variant=$((variant + 1))
        done
        [ "$variant" -gt 0 ] || continue
        if printf '%s\n' "$referenced_digests" | grep -Fxq -e "$digests"; then
            echo "Image $image is in use by another container." >&2
            [ "$action" = clean ] || removal_failed=1
        else
            run_runtime container image delete "$image" || removal_failed=1
        fi
    done
    return "$removal_failed"
}

if [ "$action:$runtime" = uninstall:container ] && ! command -v container >/dev/null 2>&1 && [ -x /usr/local/bin/container ]; then
    export PATH="/usr/local/bin:$PATH"
fi

case "$runtime" in
    docker) cleanup_docker_containers ;;
    container) cleanup_apple_containers ;;
esac

case "$action" in
    stop|destroy) exit 0 ;;
esac

cleanup_status=0
case "$runtime" in
    docker) cleanup_docker_images || cleanup_status=1 ;;
    container) cleanup_apple_images || cleanup_status=1 ;;
esac

if [ "$action" = uninstall ] && { [ "$runtime" = docker ] || [ "$(uname -s)" = Darwin ]; }; then
    sh ./scripts/uninstall-runtime.sh "$runtime" "$cleanup_status" || exit 1
fi
exit "$cleanup_status"
