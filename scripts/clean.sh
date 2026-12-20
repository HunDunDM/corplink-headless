#!/bin/sh
set -eu

script_dir=$(dirname "$0")
. "$script_dir/runtime-command.sh"

managed_label=$1
cleanup_status=0

clean_docker() (
    command -v docker >/dev/null 2>&1 || return 0

    # Discover the local socket before cleaning and keep using that endpoint.
    if [ -z "${DOCKER_CONTEXT:-}" ] && [ -n "${DOCKER_HOST:-}" ]; then
        endpoint=$DOCKER_HOST
    elif ! endpoint="$(run_runtime docker context inspect --format '{{(index .Endpoints "docker").Host}}')"; then
        echo 'Could not determine the Docker endpoint. Skipping Docker cleanup.' >&2
        return 0
    fi
    case "$endpoint" in
        unix://*) ;;
        *) echo 'The selected Docker context has no local Unix socket. Skipping Docker cleanup.' >&2; return 0 ;;
    esac
    unset DOCKER_CONTEXT
    export DOCKER_HOST="$endpoint"

    if ! run_runtime docker info >/dev/null 2>&1; then
        echo 'Docker is unavailable. Start its engine and rerun make clean to remove its resources.' >&2
        return 0
    fi
    sh "$script_dir/local-resources.sh" clean docker "$managed_label"
)

clean_apple_container() {
    if ! command -v container >/dev/null 2>&1; then
        for cli_dir in /opt/homebrew/bin /usr/local/bin; do
            [ -x "$cli_dir/container" ] || continue
            export PATH="$cli_dir:$PATH"
            break
        done
    fi
    command -v container >/dev/null 2>&1 || return 0

    if ! run_runtime container system status >/dev/null 2>&1; then
        echo 'Apple container is unavailable. Start its engine and rerun make clean to remove its resources.' >&2
        return 0
    fi
    sh "$script_dir/local-resources.sh" clean container "$managed_label"
}

clean_docker || cleanup_status=1

if [ "$(uname -s)" = Darwin ]; then
    clean_apple_container || cleanup_status=1
    sh "$script_dir/apple-launch-agent.sh" clean || cleanup_status=1
fi

exit "$cleanup_status"
