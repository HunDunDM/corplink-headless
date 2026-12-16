# Shared checks for the Homebrew-managed Apple container engine.
apple_container_brew_cli() {
    active_cli="$(command -v container)" || {
        echo 'The container CLI is missing from PATH. Add the Homebrew bin directory to your PATH.' >&2
        return 1
    }
    brew_prefix="$(run_runtime brew --prefix container)" || return 1
    brew_cli="$brew_prefix/bin/container"
    if ! [ "$active_cli" -ef "$brew_cli" ]; then
        echo 'The container on PATH differs from the Homebrew CLI. Update PATH or finish the .pkg migration.' >&2
        return 1
    fi
    printf '%s\n' "$brew_cli"
}

apple_container_brew_service_info() {
    service_info="$(run_runtime brew services info container --json)" || return 1
    service_file="$(printf '%s\n' "$service_info" | /usr/bin/plutil -extract 0.file raw -expect string -o - -)" || return 1
    case "$service_file" in
        /Library/LaunchDaemons/*)
            echo 'Homebrew has a system-wide container service. Manage it in the system-wide Homebrew service context.' >&2
            return 1
            ;;
    esac
    printf '%s\n' "$service_info"
}

apple_container_wait_for_engine() {
    for attempt in 1 2 3 4 5; do
        if engine_status="$(run_runtime "$1" system status --format json 2>/dev/null)"; then
            printf '%s\n' "$engine_status"
            return 0
        fi
        [ "$attempt" = 5 ] || sleep 1
    done
    echo 'Apple container did not become ready. Check brew services info container and the Homebrew service log.' >&2
    return 1
}
