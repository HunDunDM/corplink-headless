#!/bin/sh
set -eu

cleanup_status=$2

engine_is_empty() {
    if [ -n "$2$3" ]; then
        printf 'Kept %s installed with its startup settings because other containers or images remain.\n' "$1"
        return 1
    fi
    if [ "$cleanup_status" != 0 ]; then
        printf 'Kept %s installed because project cleanup reported an error.\n' "$1" >&2
        return 1
    fi
    return 0
}

desktop_docker() {
    docker --host "unix://$HOME/.docker/run/docker.sock" "$@"
}

remove_desktop_login_item() {
    if ! osascript >/dev/null <<'APPLESCRIPT'
tell application "System Events"
    repeat with dockerItem in (every login item whose path ends with "/Docker.app")
        delete dockerItem
    end repeat
end tell
APPLESCRIPT
    then
        echo 'Could not remove the Docker Desktop login item. Check Login Items in macOS System Settings.' >&2
        return 1
    fi
}

stop_desktop() {
    if docker desktop stop --help >/dev/null 2>&1; then
        docker desktop stop
        return
    fi

    # A standalone Docker CLI can use Desktop without its CLI plugin.
    osascript -e 'if application id "com.docker.docker" is running then tell application id "com.docker.docker" to quit'
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
        if ! desktop_docker info >/dev/null 2>&1; then return 0; fi
        sleep 1
    done
    echo 'Kept Docker Desktop installed because its engine is still running.' >&2
    return 1
}

disable_desktop_autostart() {
    settings_dir="$HOME/Library/Group Containers/group.com.docker"
    for settings_file in "$settings_dir/settings-store.json" "$settings_dir/settings.json"; do
        [ -f "$settings_file" ] || continue
        /usr/bin/plutil -convert json -o /dev/null "$settings_file"
        for key in AutoStart autoStart; do
            if /usr/bin/plutil -extract "$key" raw -expect bool -o - "$settings_file" >/dev/null 2>&1; then
                /usr/bin/plutil -replace "$key" -bool NO "$settings_file"
            fi
        done
    done
}

case "$1" in
    container)
        if ! containers="$(container list --all --quiet)" || ! images="$(container image list --quiet)"; then
            echo 'Kept Apple container installed because its container and image inventory could not be verified.' >&2
            exit 1
        fi
        if ! engine_is_empty 'Apple container' "$containers" "$images"; then exit 0; fi

        if ! command -v brew >/dev/null 2>&1 || ! brew list --formula container >/dev/null 2>&1; then
            sh ./scripts/apple-launch-agent.sh runtime-remove
            echo 'The legacy Apple container login task was removed. Engine uninstall applies to the Homebrew formula.'
            exit 0
        fi
        formula_prefix="$(brew --prefix container)"
        if ! [ "$(command -v container)" -ef "$formula_prefix/bin/container" ]; then
            echo 'Kept Apple container installed because the selected CLI differs from the Homebrew formula.' >&2
            exit 1
        fi
        # The regular container listing omits resources managed by these plugins.
        if [ -d "$formula_prefix/libexec/container/plugins/machine-apiserver" ]; then
            if ! machines="$(container machine list --quiet)"; then
                echo 'Kept Apple container installed because its machine inventory could not be verified.' >&2
                exit 1
            fi
            if [ -n "$machines" ]; then
                echo 'Kept Apple container installed with its startup settings because container machines remain.'
                exit 0
            fi
        fi
        if [ -d "$formula_prefix/libexec/container/plugins/cluster" ]; then
            if ! clusters="$(container cluster list --quiet)"; then
                echo 'Kept Apple container installed because its cluster inventory could not be verified.' >&2
                exit 1
            fi
            if [ -n "$clusters" ]; then
                echo 'Kept Apple container installed with its startup settings because container clusters remain.'
                exit 0
            fi
        fi

        sh ./scripts/apple-launch-agent.sh runtime-remove
        brew services stop container
        container system stop
        if container system status >/dev/null 2>&1; then
            echo 'Kept Apple container installed because its engine is still running.' >&2
            exit 1
        fi
        brew uninstall --formula container
        ;;
    docker)
        if ! command -v brew >/dev/null 2>&1 || ! brew list --cask docker-desktop >/dev/null 2>&1; then exit 0; fi
        identity_format='{{.OperatingSystem}}|{{.ID}}'
        if ! selected_engine="$(docker info --format "$identity_format")"; then
            echo 'Kept Docker Desktop installed because the selected Docker engine could not be identified.' >&2
            exit 1
        fi
        case "$selected_engine" in
            'Docker Desktop'*\|?*) ;;
            ?*\|?*) echo 'Kept Docker Desktop installed because the selected Docker engine is different.'; exit 0 ;;
            *) echo 'Kept Docker Desktop installed because the selected Docker engine could not be identified.' >&2; exit 1 ;;
        esac
        if ! desktop_engine="$(desktop_docker info --format "$identity_format")" || [ "$desktop_engine" != "$selected_engine" ]; then
            echo 'Kept Docker Desktop installed because the selected engine could not be matched to the local Docker Desktop socket.' >&2
            exit 1
        fi
        if ! containers="$(desktop_docker container ls --all --quiet)" || ! images="$(desktop_docker image ls --all --quiet)"; then
            echo 'Kept Docker Desktop installed because its container and image inventory could not be verified.' >&2
            exit 1
        fi
        if ! engine_is_empty 'Docker Desktop' "$containers" "$images"; then exit 0; fi

        remove_desktop_login_item
        stop_desktop
        disable_desktop_autostart
        brew uninstall --cask docker-desktop
        ;;
    *) exit 2 ;;
esac
