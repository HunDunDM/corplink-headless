#!/bin/sh
set -eu

. "$(dirname "$0")/runtime-command.sh"

require_brew() {
    if ! command -v brew >/dev/null 2>&1; then
        echo 'Homebrew is required. Install it from https://brew.sh/ and run make install again.' >&2
        exit 1
    fi
}

docker_provider_installed() {
    for app in Docker OrbStack 'Rancher Desktop'; do
        if [ -d "/Applications/$app.app" ] || [ -d "$HOME/Applications/$app.app" ]; then
            return 0
        fi
    done

    for cli in colima orbctl rdctl; do
        if command -v "$cli" >/dev/null 2>&1; then
            return 0
        fi
    done

    if command -v brew >/dev/null 2>&1; then
        for cask in docker-desktop orbstack rancher; do
            if run_runtime brew list --cask "$cask" >/dev/null 2>&1; then
                return 0
            fi
        done
        if run_runtime brew list --formula colima >/dev/null 2>&1; then
            return 0
        fi
    fi
    return 1
}

docker_desktop_startup_hint() {
    echo 'In Docker Desktop > Settings > General, enable "Start Docker Desktop when you sign in to your computer".'
}

check_apple_dns_ports() {
    if ! tcp_sockets="$(run_runtime netstat -anv -p tcp)" || ! udp_sockets="$(run_runtime netstat -anv -p udp)"; then
        echo 'Could not check local TCP and UDP ports 53, 1053, and 2053 for Apple container.' >&2
        return 1
    fi

    # vmnet relies on mDNSResponder on port 53. The API server binds the other ports on IPv4 loopback.
    conflicts="$(printf '%s\n' "$tcp_sockets" "$udp_sockets" | awk '
        ($1 ~ /^tcp/ && $6 == "LISTEN") || $1 ~ /^udp/ {
            owner = ($1 ~ /^tcp/) ? $11 : $10
            if ($4 ~ /[.]53$/ && owner !~ /^mDNSResponder:[0-9]+$/) print $1, $4, owner
            if ($1 ~ /^(tcp|udp)(4|46)$/ && $4 ~ /^(\*|0[.]0[.]0[.]0|127[.]0[.]0[.]1)[.](1053|2053)$/ &&
                owner !~ /^container-apiser(ver)?:[0-9]+$/) print $1, $4, owner
        }
    ')"
    if [ -n "$conflicts" ]; then
        echo 'Apple container needs DNS ports 53, 1053, and 2053. Conflicting listeners:' >&2
        printf '%s\n' "$conflicts" >&2
        echo 'Stop the conflicting DNS listener or move it to another port, then run make install again.' >&2
        return 1
    fi
}

apple_container_service_status() {
    service_info="$(run_runtime brew services info container --json)" || return 1
    registered="$(printf '%s\n' "$service_info" | /usr/bin/plutil -extract 0.registered raw -expect bool -o - -)" || return 1
    loaded="$(printf '%s\n' "$service_info" | /usr/bin/plutil -extract 0.loaded raw -expect bool -o - -)" || return 1
    service_file="$(printf '%s\n' "$service_info" | /usr/bin/plutil -extract 0.file raw -expect string -o - -)" || return 1

    case "$service_file" in
        /Library/LaunchDaemons/*)
            echo 'Homebrew has a system-wide container service. Disable it before registering a per-user login service.' >&2
            return 1
            ;;
    esac

    case "$registered:$loaded" in
        true:true)
            if engine_status="$(run_runtime container system status --format json 2>/dev/null)"; then
                printf '%s\n' "$engine_status"
                return 0
            fi
            starting="$(printf '%s\n' "$service_info" | /usr/bin/plutil -extract 0.running raw -expect bool -o - -)" || return 1
            if [ "$starting" = false ]; then
                run_runtime brew services restart container >&2 || return 1
            fi
            ;;
        false:true)
            # Convert a transient `brew services run` job to a login service.
            run_runtime brew services stop container >&2 || return 1
            run_runtime brew services start container >&2 || return 1
            ;;
        *) run_runtime brew services start container >&2 || return 1 ;;
    esac

    for attempt in 1 2 3 4 5; do
        if engine_status="$(run_runtime container system status --format json 2>/dev/null)"; then
            printf '%s\n' "$engine_status"
            return 0
        fi
        [ "$attempt" = 5 ] || sleep 1
    done
    echo 'Apple container did not become ready. Check brew services info container and the Homebrew service log.' >&2
    return 1
}

case "$1:$(uname -s)" in
    docker:Darwin)
        if command -v docker >/dev/null 2>&1; then
            if ! engine_os="$(run_runtime docker info --format '{{with .OperatingSystem}}{{.}}{{end}}' 2>/dev/null)" || [ -z "$engine_os" ]; then
                echo 'Docker CLI is installed, but docker info did not return engine information.' >&2
                echo 'Start your existing engine, or install Docker Desktop manually with brew install --cask docker-desktop.' >&2
                docker_desktop_startup_hint >&2
                exit 1
            fi

            printf 'Docker engine is reachable (%s). Run make start RUNTIME=docker to set up Corplink on this engine.\n' "$engine_os"
            case "$engine_os" in
                'Docker Desktop'*) docker_desktop_startup_hint ;;
                *) echo 'Enable automatic startup through the settings or service manager of the engine you are using.' ;;
            esac
            exit 0
        fi

        if docker_provider_installed; then
            echo 'A Docker provider is installed, but the docker CLI is missing from PATH.' >&2
            echo 'Enable the Docker CLI integration in your provider or install the CLI, then run make install again.' >&2
            exit 1
        fi

        require_brew
        run_runtime brew install --cask docker-desktop
        echo 'Open Docker Desktop and complete any first-run setup.'
        if ! command -v docker >/dev/null 2>&1; then
            echo 'Docker CLI is missing from PATH. Check the CLI tools location in Docker Desktop Settings > Advanced, then open a new terminal.' >&2
        fi
        docker_desktop_startup_hint
        ;;
    docker:*)
        if ! command -v docker >/dev/null 2>&1; then
            echo 'Docker is required. Install Docker Engine for your platform and run make install again.' >&2
            exit 1
        fi
        echo 'Docker CLI is already installed.'
        if ! run_runtime docker info >/dev/null 2>&1; then
            echo 'Start the Docker engine and ensure the Docker CLI can connect to it.' >&2
            exit 1
        fi
        ;;
    container:Darwin)
        check_apple_dns_ports
        if command -v brew >/dev/null 2>&1 && run_runtime brew list --formula container >/dev/null 2>&1; then
            echo 'Apple container is already installed through Homebrew.'
        elif command -v container >/dev/null 2>&1 || [ -x /usr/local/bin/container ]; then
            echo 'Found an existing Apple container installation. See README.md for switching to Homebrew and enabling login startup.'
            exit 0
        else
            require_brew
            run_runtime brew install --formula container
        fi

        if ! container_cli="$(command -v container)"; then
            echo 'The container CLI is missing from PATH. Add the Homebrew bin directory to your PATH and run make install again.' >&2
            exit 1
        fi
        brew_container="$(run_runtime brew --prefix container)/bin/container"
        if ! [ "$container_cli" -ef "$brew_container" ]; then
            echo 'The container on PATH differs from the Homebrew CLI. Update PATH or finish the .pkg migration before enabling login startup.' >&2
            exit 1
        fi

        engine_status="$(apple_container_service_status)"
        # Older releases report appRoot at the top level.
        app_root="$(printf '%s\n' "$engine_status" | /usr/bin/plutil -extract paths.appRoot raw -expect string -o - - 2>/dev/null)" ||
            app_root="$(printf '%s\n' "$engine_status" | /usr/bin/plutil -extract appRoot raw -expect string -o - -)"
        case "$app_root" in
            /*) ;;
            *) echo 'Apple container did not report an absolute data directory.' >&2; exit 1 ;;
        esac
        # Apple stores the default ARM64 kernel as a link in the engine data directory.
        if [ ! -f "$app_root/kernels/default.kernel-arm64" ]; then
            run_runtime container system kernel set --recommended --force
        fi
        sh ./scripts/apple-launch-agent.sh runtime-remove
        ;;
    container:*)
        echo 'Apple container requires Apple silicon and macOS 26 or later.' >&2
        exit 1
        ;;
    *) exit 2 ;;
esac
