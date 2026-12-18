#!/bin/sh
set -eu

. "$(dirname "$0")/runtime-command.sh"

if [ "$1" = docker ]; then
    echo 'To upgrade Docker Desktop, open the app and choose "Check for updates".'
    exit 0
fi

if [ "$1:$(uname -s)" != container:Darwin ]; then
    echo 'make upgrade requires Homebrew-managed Apple container on macOS.' >&2
    exit 1
fi

if [ "${2:-}" != locked ]; then
    lock_dir="$HOME/Library/Caches"
    mkdir -p "$lock_dir"
    exec lockf -k -t 0 "$lock_dir/io.github.overvenus.corplink-headless.apple-upgrade.lock" sh "$0" "$1" locked
fi

. "$(dirname "$0")/apple-runtime.sh"

if ! command -v brew >/dev/null 2>&1 || ! run_runtime brew list --formula container >/dev/null 2>&1; then
    echo 'make upgrade requires a Homebrew installation of Apple container. See Apple container on macOS in README.md.' >&2
    exit 1
fi
brew_container="$(apple_container_brew_cli)"

# With no formula arguments, brew outdated exits successfully even when updates are available.
outdated_formulae="$(run_runtime brew outdated --formula --quiet)"
service_info="$(apple_container_brew_service_info)"
registered="$(printf '%s\n' "$service_info" | /usr/bin/plutil -extract 0.registered raw -expect bool -o - -)"
loaded="$(printf '%s\n' "$service_info" | /usr/bin/plutil -extract 0.loaded raw -expect bool -o - -)"

# Only an unregistered API server is known to be stopped. A failed health
# check also exits with 1, but reports "not running" even on a timeout.
engine_snapshot() {
    status_code=0
    snapshot="$(run_runtime "$brew_container" system status --format json)" || status_code=$?
    state="$(printf '%s\n' "$snapshot" | /usr/bin/plutil -extract status raw -expect string -o - - 2>/dev/null)" || state=''
    case "$status_code:$state" in
        0:running) printf '%s\n' "$snapshot" ;;
        1:unregistered) return 0 ;;
        *) echo 'Cannot verify Apple container engine state. Check container system status before upgrading.' >&2; return 1 ;;
    esac
}

require_stopped() {
    current="$(engine_snapshot)" || return 1
    if [ -n "$current" ]; then
        echo 'Apple container is still running. Check its status before upgrading.' >&2
        return 1
    fi
}

resume_method=''
if [ "$loaded" = true ]; then
    resume_method=run
    if [ "$registered" = true ]; then
        resume_method=start
    fi
fi
engine_status="$(engine_snapshot)"
if [ -n "$engine_status" ]; then
    install_root="$(printf '%s\n' "$engine_status" | /usr/bin/plutil -extract paths.installRoot raw -expect string -o - - 2>/dev/null)" ||
        install_root="$(printf '%s\n' "$engine_status" | /usr/bin/plutil -extract installRoot raw -expect string -o - -)"
    if ! [ "$install_root/bin/container" -ef "$brew_container" ]; then
        echo 'The running Apple container engine does not match the Homebrew installation.' >&2
        exit 1
    fi
    if [ -z "$resume_method" ]; then
        resume_method=manual
        app_root="$(printf '%s\n' "$engine_status" | /usr/bin/plutil -extract paths.appRoot raw -expect string -o - - 2>/dev/null)" ||
            app_root="$(printf '%s\n' "$engine_status" | /usr/bin/plutil -extract appRoot raw -expect string -o - -)"
        case "$app_root" in
            /*) ;;
            *) echo 'Apple container did not report an absolute data directory.' >&2; exit 1 ;;
        esac
        log_root="$(printf '%s\n' "$engine_status" | /usr/bin/plutil -extract paths.logRoot raw -expect string -o - - 2>/dev/null)" ||
            log_root="$(printf '%s\n' "$engine_status" | /usr/bin/plutil -extract logRoot raw -expect string -o - - 2>/dev/null)" ||
            log_root=''
    fi
elif [ "$loaded" = true ]; then
    echo 'Homebrew has loaded Apple container but its API server is unregistered. Check brew services info container.' >&2
    exit 1
fi

resume_engine() {
    case "$resume_method" in
        start|run) run_runtime brew services "$resume_method" container || return 1 ;;
        manual)
            set -- system start --disable-kernel-install --app-root "$app_root"
            if [ -n "$log_root" ]; then set -- "$@" --log-root "$log_root"; fi
            run_runtime "$brew_container" "$@" || return 1
            ;;
        '') return 0 ;;
    esac
    apple_container_wait_for_engine "$brew_container" >/dev/null
}

upgrade_brew_formula() (
    pinned_formulae="$(run_runtime brew list --formula --pinned)"
    restore_pin=false
    finish_upgrade() {
        upgrade_status=$?
        trap - EXIT
        if [ "$restore_pin" = true ] && ! run_runtime brew pin --formula container; then
            echo 'Could not restore the Homebrew pin for Apple container.' >&2
            upgrade_status=1
        fi
        if ! resume_engine; then
            echo 'Could not restore the Apple container engine to its previous running state.' >&2
            upgrade_status=1
        fi
        exit "$upgrade_status"
    }
    trap finish_upgrade EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [ "$loaded" = true ]; then
        run_runtime brew services stop container
    fi
    if [ -n "$resume_method" ]; then
        run_runtime "$brew_container" system stop
    fi
    require_stopped

    if printf '%s\n' "$pinned_formulae" | grep -Fxq container; then
        restore_pin=true
        run_runtime brew unpin --formula container
    fi
    run_runtime env HOMEBREW_NO_AUTO_UPDATE=1 brew upgrade --formula container
)

upgrade_default_kernel() (
    if [ -z "$resume_method" ]; then
        # Installing the kernel requires a running API server, even with the engine stopped at entry.
        stop_temporary_engine() {
            kernel_status=$?
            trap - EXIT
            if ! run_runtime "$brew_container" system stop || ! require_stopped; then
                echo 'Could not stop the Apple container engine after updating the kernel.' >&2
                kernel_status=1
            fi
            exit "$kernel_status"
        }
        require_stopped
        run_runtime "$brew_container" system start --disable-kernel-install
        trap stop_temporary_engine EXIT
        trap 'exit 129' HUP
        trap 'exit 130' INT
        trap 'exit 143' TERM
    fi

    apple_container_wait_for_engine "$brew_container" >/dev/null
    run_runtime "$brew_container" system kernel set --recommended --force
)

if printf '%s\n' "$outdated_formulae" | grep -Fxq container; then
    upgrade_brew_formula
else
    echo 'Apple container is already up to date. Updating its recommended Linux kernel.'
fi
upgrade_default_kernel
