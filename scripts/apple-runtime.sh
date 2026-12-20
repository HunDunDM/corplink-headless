# Shared checks for the Apple container engine.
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

# Older engines report these directories at the top level.
apple_container_path() {
    printf '%s\n' "$1" | /usr/bin/plutil -extract "paths.$2" raw -expect string -o - - 2>/dev/null ||
        printf '%s\n' "$1" | /usr/bin/plutil -extract "$2" raw -expect string -o - -
}

apple_container_service_flag() {
    printf '%s\n' "$service_info" | /usr/bin/plutil -extract "0.$1" raw -expect bool -o - -
}

# Set service_info, registered and loaded from one Homebrew snapshot.
apple_container_read_service() {
    service_info="$(run_runtime brew services info container --json)" || return 1
    service_file="$(printf '%s\n' "$service_info" | /usr/bin/plutil -extract 0.file raw -expect string -o - -)" || return 1
    case "$service_file" in
        /Library/LaunchDaemons/*)
            echo 'Homebrew has a system-wide container service. Manage it in the system-wide Homebrew service context.' >&2
            return 1
            ;;
    esac
    registered="$(apple_container_service_flag registered)" || return 1
    loaded="$(apple_container_service_flag loaded)" || return 1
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

# Only an unregistered API server is known to be stopped. A failed health
# check also exits with 1, but reports "not running" even on a timeout.
apple_container_engine_snapshot() {
    status_code=0
    snapshot="$(run_runtime "$1" system status --format json)" || status_code=$?
    state="$(printf '%s\n' "$snapshot" | /usr/bin/plutil -extract status raw -expect string -o - - 2>/dev/null)" || state=''
    case "$status_code:$state" in
        0:running) printf '%s\n' "$snapshot" ;;
        1:unregistered) return 0 ;;
        *) echo 'Cannot verify Apple container engine state. Check container system status and retry.' >&2; return 1 ;;
    esac
}

apple_container_require_stopped() {
    if [ "${2:-json}" = text ]; then
        # Pre-1.0 releases distinguish a missing launchd registration from
        # an unresponsive API server only in the full text of this message.
        status_code=0
        snapshot="$(run_runtime "$1" system status)" || status_code=$?
        if [ "$status_code" = 1 ] && [ "$snapshot" = 'apiserver is not running and not registered with launchd' ]; then
            return 0
        fi
        echo 'Cannot confirm that the Apple container API server is unregistered.' >&2
        return 1
    fi
    current="$(apple_container_engine_snapshot "$1")" || return 1
    if [ -n "$current" ]; then
        echo 'Apple container is still running. Check its status and retry.' >&2
        return 1
    fi
}
