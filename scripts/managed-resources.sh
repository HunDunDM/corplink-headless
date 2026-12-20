#!/bin/sh
set -eu

. "$(dirname "$0")/runtime-command.sh"

action=$1
runtime=$2
case "$action" in
    clean|uninstall) managed_label=$3 ;;
    start|restart|build) name=$3; managed_label=$4; configured_image=$5; shift 5 ;;
    stop|destroy) name=$3; managed_label=$4 ;;
    *) exit 2 ;;
esac
managed_key=${managed_label%%=*}

apple_value() {
    printf '%s\n' "$1" | /usr/bin/plutil -extract "$2" raw -o - -
}

apple_xml() {
    printf '%s\n' "$1" | /usr/bin/plutil -extract "$2" xml1 -o - -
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

check_mfa_method() {
    old_method=$1
    old_present=$2
    expected_method=${MFA_METHOD:-otp}
    [ "$old_present" = true ] || old_method=otp
    [ "$old_method" = "$expected_method" ] ||
        start_mismatch 'verification method' 'MFA_METHOD in config.env'
}

check_docker_container() {
    old_image="$(run_runtime docker container inspect --format '{{.Image}}' "$1")"
    new_image="$(run_runtime docker image inspect --format '{{.Id}}' "$configured_image")"
    [ "$old_image" = "$new_image" ] || start_mismatch 'image' 'IMAGE and whether make build replaced its local image'
    old_hostname="$(run_runtime docker container inspect --format '{{.Config.Hostname}}' "$1")"
    [ "$old_hostname" = "$DEVICE_HOSTNAME" ] || start_mismatch 'device hostname' 'the DEVICE_HOSTNAME setting'
    old_env="$(run_runtime docker container inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$1")"
    printf '%s\n' "$old_env" | grep -Fxq -- "COMPANY_CODE=$company_code" || start_mismatch 'company code' 'COMPANY_CODE in config.env'
    old_mfa=''
    old_mfa_present=false
    if printf '%s\n' "$old_env" | grep -Eq '^MFA_METHOD='; then
        old_mfa_present=true
        old_mfa="$(printf '%s\n' "$old_env" | sed -n 's/^MFA_METHOD=//p')"
    fi
    check_mfa_method "$old_mfa" "$old_mfa_present"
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
    old_mfa=''
    old_mfa_present=false
    if printf '%s\n' "$old_env" | grep -Fq -- 'MFA_METHOD='; then
        old_mfa_present=true
        old_mfa="$(printf '%s\n' "$old_env" | /usr/bin/xmllint --xpath 'string(/plist/array/string[starts-with(.,"MFA_METHOD=")][last()])' - | sed 's/^MFA_METHOD=//')"
    fi
    check_mfa_method "$old_mfa" "$old_mfa_present"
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

docker_build_suggestion() {
    build_log=$1
    buildx_available=$2
    engine_info=$3
    context_name=$4
    if ! grep -Eiq 'buildx|buildkit|legacy builder' "$build_log"; then
        return 0
    fi

    engine_text=$(printf '%s %s' "$engine_info" "$context_name" | tr '[:upper:]' '[:lower:]')
    echo "Docker build failed on context $context_name (${engine_info:-unknown engine})." >&2
    if [ "$buildx_available" = true ]; then
        echo 'The local Docker CLI has Buildx, so this may be a Docker server BuildKit compatibility issue.' >&2
        echo 'Check the selected Docker context and the server version, then retry make build.' >&2
        return 0
    fi

    echo 'The local Docker CLI has no usable Buildx plugin.' >&2
    case "$engine_text" in
        *kiri*)
            echo 'For Kiri, link its bundled plugin with:' >&2
            echo '  mkdir -p ~/.docker/cli-plugins && ln -sfn /Applications/Kiri.app/Contents/Resources/bin/cli-plugins/docker-buildx ~/.docker/cli-plugins/docker-buildx' >&2
            echo 'Then retry make build.' >&2 ;;
        *docker\ desktop*)
            echo 'For Docker Desktop, update or repair Docker Desktop and ensure Docker CLI integration is enabled.' >&2 ;;
        *orbstack*)
            echo 'OrbStack normally installs Buildx with its Docker CLI. Update or restart OrbStack and retry make build.' >&2 ;;
        *colima*)
            echo 'For Colima, install and link the Homebrew plugin with:' >&2
            echo '  brew install docker-buildx && mkdir -p ~/.docker/cli-plugins && ln -sfn "$(brew --prefix)/lib/docker/cli-plugins/docker-buildx" ~/.docker/cli-plugins/docker-buildx' >&2
            echo 'Then retry make build.' >&2 ;;
        *rancher*|*rancher\ desktop*)
            echo 'For Rancher Desktop, enable Docker CLI integration in its settings, then retry make build.' >&2 ;;
        *)
            echo 'Install docker-buildx in the Docker CLI plugin directory, then retry make build.' >&2
            echo 'Buildx is a local CLI plugin. It normally does not need to be installed on a remote Docker server.' >&2 ;;
    esac
}

docker_build() {
    build_log=$(mktemp "${TMPDIR:-/tmp}/corplink-docker-build.XXXXXX")
    if run_runtime docker build "$@" 2>"$build_log"; then
        cat "$build_log" >&2
        rm -f "$build_log"
        return 0
    else
        build_status=$?
    fi
    cat "$build_log" >&2
    if run_runtime docker buildx version >/dev/null 2>&1; then
        buildx_available=true
    else
        buildx_available=false
    fi
    engine_info=$(run_runtime docker info --format '{{.OperatingSystem}}|{{.ServerVersion}}' 2>/dev/null || true)
    context_name=$(run_runtime docker context show 2>/dev/null || printf '%s' unknown)
    docker_build_suggestion "$build_log" "$buildx_available" "$engine_info" "$context_name"
    rm -f "$build_log"
    return "$build_status"
}

build_image() {
    case "$runtime" in
        docker) docker_build --build-arg GOPROXY="$build_goproxy" --label "$managed_label" -t "$configured_image" . ;;
        container) run_runtime container build --arch arm64 --build-arg GOPROXY="$build_goproxy" --label "$managed_label" -t "$configured_image" . ;;
    esac
}

stop_apple_builder() {
    if printf '%s\n' "$1" | grep -Fxq buildkit; then
        run_runtime container builder stop
    fi
}

stop_docker_container() {
    run_runtime docker update --restart=no "$1" >/dev/null
    if [ "$2" = true ]; then
        run_runtime docker stop "$1"
    fi
}

case "$action:$runtime" in
    build:*) build_image; exit ;;
    start:docker|restart:docker)
        all="$(docker_containers)"
        id="$(printf '%s\n' "$all" | awk -v name="$name" '(":" $2) == (":" name) { print $1 }')"
        if [ -n "$id" ]; then
            running="$(run_runtime docker container inspect --format '{{.State.Running}}' "$id")"
            if [ "$action" = start ] && [ "$running" = true ]; then
                echo "Container $name is already running."
                exit 0
            fi
            check_docker_container "$id"
            if [ "$action" = restart ]; then
                stop_docker_container "$id" "$running"
            fi
            run_runtime docker start "$id"
            run_runtime docker update --restart=always "$id" >/dev/null
            exit
        fi
        if run_runtime docker container inspect "$name" >/dev/null 2>&1; then
            echo "Container $name exists outside this project's management. Choose another CONTAINER_NAME or rename the existing container manually." >&2
            exit 1
        fi
        ;;
    start:container|restart:container)
        all="$(apple_containers)"
        if printf '%s\n' "$all" | grep -Fxq -- "$name"; then
            details="$(run_runtime container inspect "$name")"
            if ! apple_managed "$details" 0.configuration.labels; then
                echo "Container $name is outside this project's management." >&2
                exit 1
            fi
            running="$(run_runtime container list --quiet)"
            if [ "$action" = start ] && printf '%s\n' "$running" | grep -Fxq -- "$name"; then
                echo "Container $name is already running."
                exit 0
            fi
            check_apple_container "$details"
            stop_apple_builder "$running"
            if [ "$action" = restart ]; then
                sh ./scripts/apple-launch-agent.sh proxy-remove "$name"
                if printf '%s\n' "$running" | grep -Fxq -- "$name"; then
                    run_runtime container stop "$name"
                fi
            fi
            exec sh ./scripts/apple-launch-agent.sh proxy-enable "$name" "$managed_label"
        fi
        ;;
    stop:*|destroy:*|clean:*|uninstall:*) ;;
    *) exit 2 ;;
esac

if [ "$action" = start ] || [ "$action" = restart ]; then
    if ! [ -t 0 ] || ! [ -t 1 ]; then
        echo 'Run make start from an interactive terminal to create the container and sign in.' >&2
        exit 1
    fi
    build_status=0
    if ! run_runtime "$runtime" image inspect "$configured_image" >/dev/null 2>&1; then
        build_image || build_status=$?
    fi
    if [ "$runtime" = container ]; then
        running="$(run_runtime container list --quiet)"
        stop_apple_builder "$running"
    fi
    [ "$build_status" = 0 ] || exit "$build_status"

    case "$runtime" in
        docker) run_runtime docker run --pull=never -d "$@" ;;
        container)
            run_runtime container create "$@"
            if ! sh ./scripts/apple-launch-agent.sh proxy-enable "$name" "$managed_label"; then
                echo 'Container created but first sign-in did not start. Fix the error, then run make destroy and make start.' >&2
                exit 1
            fi
            ;;
    esac
    if ! run_runtime "$runtime" exec -it "$name" /opt/Corplink/corplink-headless -wait-for-vpn; then
        echo 'To retry sign-in, run make destroy, then make start. This clears the saved login.' >&2
        exit 1
    fi
    exit 0
fi

cleanup_apple_containers() {
    case "$action" in
        stop|destroy) sh ./scripts/apple-launch-agent.sh proxy-remove "$name" ;;
    esac
    if ! command -v container >/dev/null 2>&1; then
        case "$action" in
            stop|destroy)
                echo "Cannot $action $name. Add the Apple container CLI to PATH and retry make $action." >&2
                exit 1 ;;
        esac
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
        is_running="$(run_runtime docker container inspect --format '{{.State.Running}}' "$id")"
        if [ "$action" = stop ]; then
            stop_docker_container "$id" "$is_running"
        else
            if [ "$is_running" = true ]; then
                run_runtime docker stop "$id"
            fi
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
    remaining="$(apple_containers)" || return 1
    referenced_digests="$(while IFS= read -r id; do
        [ -n "$id" ] || continue
        details="$(run_runtime container inspect "$id")" || exit 1
        apple_value "$details" 0.configuration.image.descriptor.digest || exit 1
    done <<EOF
$remaining
EOF
    )" || return 1
    # Parse the inventory once and finish validation before deleting any image.
    candidates="$(printf '%s\n' "$images" | jq -sr --arg key "$managed_key" \
        --arg referenced "$referenced_digests" -f "$(dirname "$0")/apple-images.jq")" || return 1
    while read -r disposition image; do
        [ -n "$image" ] || continue
        if [ "$disposition" = delete ]; then
            run_runtime container image delete "$image" || removal_failed=1
        else
            echo "Image $image is in use by another container." >&2
            [ "$action" = clean ] || removal_failed=1
        fi
    done <<EOF
$candidates
EOF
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
