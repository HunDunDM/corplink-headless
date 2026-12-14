#!/bin/sh
set -eu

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
            if brew list --cask "$cask" >/dev/null 2>&1; then
                return 0
            fi
        done
        if brew list --formula colima >/dev/null 2>&1; then
            return 0
        fi
    fi
    return 1
}

docker_desktop_startup_hint() {
    echo 'In Docker Desktop > Settings > General, enable "Start Docker Desktop when you sign in to your computer".'
}

case "$1:$(uname -s)" in
    docker:Darwin)
        if command -v docker >/dev/null 2>&1; then
            if ! engine_os="$(docker info --format '{{with .OperatingSystem}}{{.}}{{end}}' 2>/dev/null)" || [ -z "$engine_os" ]; then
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
        brew install --cask docker-desktop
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
        if ! docker info >/dev/null 2>&1; then
            echo 'Start the Docker engine and ensure the Docker CLI can connect to it.' >&2
            exit 1
        fi
        ;;
    container:Darwin)
        if command -v container >/dev/null 2>&1; then
            echo 'Apple container is already installed.'
        else
            require_brew
            if ! brew list --formula container >/dev/null 2>&1; then
                brew install --formula container
            fi
            if ! command -v container >/dev/null 2>&1; then
                echo 'The container CLI is missing from PATH. Add the Homebrew bin directory to your PATH and run make install again.' >&2
                exit 1
            fi
        fi
        echo 'See Apple container on macOS in README.md for login startup and first-time Linux kernel setup.'
        ;;
    container:*)
        echo 'Apple container requires Apple silicon and macOS 26 or later.' >&2
        exit 1
        ;;
    *) exit 2 ;;
esac
