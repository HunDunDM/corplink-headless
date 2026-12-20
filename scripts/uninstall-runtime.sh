#!/bin/sh
set -eu

. "$(dirname "$0")/runtime-command.sh"

cleanup_status=$2

show_removal_commands() {
    resources=$1
    shift
    while IFS= read -r resource; do
        [ -n "$resource" ] || continue
        printf '  '
        print_runtime_command "$@" "$resource"
    done <<EOF
$resources
EOF
}

show_cleanup_hint() {
    printf 'Run only the commands for resources you no longer need, then retry make uninstall RUNTIME=%s.\n' "$1"
}

desktop_docker() {
    run_runtime docker --host "unix://$HOME/.docker/run/docker.sock" "$@"
}

remove_desktop_login_item() {
    if ! run_runtime osascript >/dev/null <<'APPLESCRIPT'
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
    if run_runtime docker desktop stop --help >/dev/null 2>&1; then
        run_runtime docker desktop stop
        return
    fi

    # A standalone Docker CLI can use Desktop without its CLI plugin.
    run_runtime osascript -e 'if application id "com.docker.docker" is running then tell application id "com.docker.docker" to quit'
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
                run_runtime /usr/bin/plutil -replace "$key" -bool NO "$settings_file"
            fi
        done
    done
}

remove_apple_user_settings() {
    config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
    case "$config_home" in
        /*) ;;
        *) config_home="$HOME/.config" ;;
    esac
    for config_file in "$HOME/.config/container/config.toml" "$config_home/container/config.toml"; do
        if [ -f "$config_file" ] || [ -L "$config_file" ]; then
            run_runtime rm -f "$config_file"
        fi
    done
    if run_runtime defaults read com.apple.container.defaults >/dev/null 2>&1; then
        run_runtime defaults delete com.apple.container.defaults
    fi
}

case "$1" in
    container)
        . "$(dirname "$0")/apple-runtime.sh"
        if ! containers="$(run_runtime container list --all --quiet)" || ! images="$(run_runtime container image list --quiet)"; then
            echo 'Kept Apple container installed because its container and image inventory could not be verified.' >&2
            exit 1
        fi
        if ! volumes="$(run_runtime container volume list --quiet)"; then
            echo 'Kept Apple container installed because its volume inventory could not be verified.' >&2
            exit 1
        fi
        if [ -n "$containers$images$volumes" ]; then
            echo 'Kept Apple container installed with its startup settings because other containers, images, or volumes remain.'
            if [ -n "$containers" ]; then
                printf 'Remaining containers\n%s\n' "$containers"
                printf 'Stop running containers before deleting them\n'
                while IFS= read -r id; do
                    case "$id" in
                        '') continue ;;
                        buildkit)
                            if running="$(run_runtime container list --quiet)"; then
                                if printf '%s\n' "$running" | grep -Fxq buildkit; then
                                    printf '  container builder stop\n'
                                fi
                            else
                                echo 'Could not check whether BuildKit is running.' >&2
                            fi
                            printf '  container builder delete\n'
                            ;;
                        *)
                            printf '  '
                            print_runtime_command container stop "$id"
                            printf '  '
                            print_runtime_command container delete "$id"
                            ;;
                    esac
                done <<EOF
$containers
EOF
            fi
            if [ -n "$images" ]; then
                printf 'Remaining images\n%s\nRemove images after deleting the containers that use them\n' "$images"
                show_removal_commands "$images" container image delete
            fi
            if [ -n "$volumes" ]; then
                printf 'Remaining volumes\n%s\nRemove volumes after deleting the containers that use them\n' "$volumes"
                show_removal_commands "$volumes" container volume delete
            fi
            show_cleanup_hint container
            exit 0
        fi
        if [ "$cleanup_status" != 0 ]; then
            echo 'Kept Apple container installed because project cleanup reported an error.' >&2
            exit 0
        fi

        if engine_status="$(run_runtime container system status --format json 2>/dev/null)"; then
            status_format=json
            install_root="$(printf '%s\n' "$engine_status" | /usr/bin/plutil -extract paths.installRoot raw -expect string -o - - 2>/dev/null)" ||
                install_root="$(printf '%s\n' "$engine_status" | /usr/bin/plutil -extract installRoot raw -expect string -o - -)"
        else
            # Older .pkg releases print the engine installation root in plain text.
            status_format=text
            engine_status="$(run_runtime container system status)"
            install_root="$(printf '%s\n' "$engine_status" | sed -n 's/^application install root: //p')"
        fi
        case "$install_root" in
            /*) ;;
            *) echo 'Kept Apple container installed because its engine did not report an absolute installation directory.' >&2; exit 1 ;;
        esac

        installation=''
        if command -v brew >/dev/null 2>&1 && run_runtime brew list --formula container >/dev/null 2>&1; then
            formula_prefix="$(run_runtime brew --prefix container)"
            if [ "$install_root/bin/container" -ef "$formula_prefix/bin/container" ]; then
                installation=brew
            fi
        fi
        pkg_receipt=com.apple.container-installer
        pkg_root=/usr/local
        pkg_uninstaller="$pkg_root/bin/uninstall-container.sh"
        if [ -z "$installation" ] && [ "$install_root" -ef "$pkg_root" ] && run_runtime pkgutil --pkg-info "$pkg_receipt" >/dev/null 2>&1; then
            if [ ! -x "$pkg_uninstaller" ]; then
                echo 'Kept Apple container installed because the official .pkg uninstaller is missing.' >&2
                exit 1
            fi
            installation=pkg
        fi
        if [ -z "$installation" ]; then
            echo 'Kept Apple container installed because the running engine could not be matched to Homebrew or the official .pkg.' >&2
            exit 1
        fi
        if [ "$status_format" = json ]; then
            app_root="$(printf '%s\n' "$engine_status" | /usr/bin/plutil -extract paths.appRoot raw -expect string -o - - 2>/dev/null)" ||
                app_root="$(printf '%s\n' "$engine_status" | /usr/bin/plutil -extract appRoot raw -expect string -o - -)"
        else
            app_root="$(printf '%s\n' "$engine_status" | sed -n 's/^application data root: //p')"
        fi
        data_root="$HOME/Library/Application Support/com.apple.container"
        if [ -L "$data_root" ] || [ ! -d "$data_root" ] || ! [ "$app_root" -ef "$data_root" ]; then
            echo 'Kept Apple container installed because the running engine uses a custom or unverifiable data directory.' >&2
            exit 1
        fi
        # The regular container listing omits resources managed by these plugins.
        if [ -d "$install_root/libexec/container/plugins/machine-apiserver" ]; then
            if ! machines="$(run_runtime container machine list --quiet)"; then
                echo 'Kept Apple container installed because its machine inventory could not be verified.' >&2
                exit 1
            fi
            if [ -n "$machines" ]; then
                echo 'Kept Apple container installed with its startup settings because container machines remain.'
                printf 'Remaining machines\n%s\n' "$machines"
                show_removal_commands "$machines" container machine delete
                show_cleanup_hint container
                exit 0
            fi
        fi
        if [ -d "$install_root/libexec/container/plugins/cluster" ]; then
            if ! clusters="$(run_runtime container cluster list --quiet)"; then
                echo 'Kept Apple container installed because its cluster inventory could not be verified.' >&2
                exit 1
            fi
            if [ -n "$clusters" ]; then
                echo 'Kept Apple container installed with its startup settings because container clusters remain.'
                printf 'Remaining clusters\n%s\n' "$clusters"
                show_removal_commands "$clusters" container cluster delete --name
                show_cleanup_hint container
                exit 0
            fi
        fi

        if [ "$installation" = brew ]; then
            run_runtime brew services stop container
        fi
        run_runtime container system stop
        if ! apple_container_require_stopped container "$status_format"; then
            echo 'Kept Apple container installed because engine shutdown could not be verified.' >&2
            exit 1
        fi
        case "$installation" in
            brew)
                pinned_formulae="$(run_runtime brew list --formula --pinned)"
                was_pinned=false
                if printf '%s\n' "$pinned_formulae" | grep -Fxq container; then
                    run_runtime brew unpin --formula container
                    was_pinned=true
                fi
                if ! run_runtime brew uninstall --formula container; then
                    if [ "$was_pinned" = true ]; then
                        run_runtime brew pin --formula container
                    fi
                    exit 1
                fi
                run_runtime rm -rf "$data_root"
                ;;
            pkg)
                run_runtime "$pkg_uninstaller" -d
                if run_runtime pkgutil --pkg-info "$pkg_receipt" >/dev/null 2>&1 || [ -x "$pkg_root/bin/container" ]; then
                    echo 'Apple container .pkg uninstall is incomplete. Check the uninstaller output and administrator permissions.' >&2
                    exit 1
                fi
                ;;
        esac
        if [ -e "$data_root" ] || [ -L "$data_root" ]; then
            echo 'Apple container data cleanup is incomplete. Check permissions on the default application directory.' >&2
            exit 1
        fi
        remove_apple_user_settings
        ;;
    docker)
        set -- docker
        engine='Docker'
        if [ "$(uname -s)" = Darwin ] && command -v brew >/dev/null 2>&1 && run_runtime brew list --cask docker-desktop >/dev/null 2>&1; then
            identity_format='{{.OperatingSystem}}|{{.ID}}'
            if ! selected_engine="$(run_runtime docker info --format "$identity_format")"; then
                echo 'Kept Docker Desktop installed because the selected Docker engine could not be identified.' >&2
                exit 1
            fi
            case "$selected_engine" in
                'Docker Desktop'*\|?*)
                    if ! desktop_engine="$(desktop_docker info --format "$identity_format")" || [ "$desktop_engine" != "$selected_engine" ]; then
                        echo 'Kept Docker Desktop installed because the selected engine could not be matched to the local Docker Desktop socket.' >&2
                        exit 1
                    fi
                    engine='Docker Desktop'
                    set -- docker --host "unix://$HOME/.docker/run/docker.sock"
                    ;;
                ?*\|?*) echo 'Kept Docker Desktop installed because the selected Docker engine is different.' ;;
                *) echo 'Kept Docker Desktop installed because the selected Docker engine could not be identified.' >&2; exit 1 ;;
            esac
        fi
        if ! containers="$(run_runtime "$@" container ls --all --format '{{.Names}}')" ||
            ! images="$(run_runtime "$@" image ls --all --no-trunc --format '{{if eq .Tag "<none>"}}{{.ID}}{{else}}{{.Repository}}:{{.Tag}}{{end}}')"; then
            printf 'Kept %s installed because its container and image inventory could not be verified.\n' "$engine" >&2
            exit 1
        fi
        if [ -n "$containers$images" ]; then
            printf 'Kept %s installed with its startup settings because other containers or images remain.\n' "$engine"
            if [ -n "$containers" ]; then
                printf 'Remaining containers\n%s\nStop running containers before deleting them\n' "$containers"
                show_removal_commands "$containers" "$@" container stop
                show_removal_commands "$containers" "$@" container rm
                case "$containers" in
                    *buildx_buildkit_*)
                        echo 'For a Buildx-managed container, find the builder with docker buildx ls and remove it with docker buildx rm BUILDER.'
                        ;;
                esac
            fi
            if [ -n "$images" ]; then
                printf 'Remaining images\n%s\nRemove images after deleting the containers that use them\n' "$images"
                show_removal_commands "$images" "$@" image rm --no-prune
            fi
            show_cleanup_hint docker
            exit 0
        fi
        if [ "$engine" != 'Docker Desktop' ]; then exit 0; fi
        if [ "$cleanup_status" != 0 ]; then
            echo 'Kept Docker Desktop installed because project cleanup reported an error.' >&2
            exit 0
        fi

        remove_desktop_login_item
        stop_desktop
        disable_desktop_autostart
        run_runtime brew uninstall --cask docker-desktop
        ;;
    *) exit 2 ;;
esac
