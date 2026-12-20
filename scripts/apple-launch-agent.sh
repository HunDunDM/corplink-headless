#!/bin/sh
set -eu

. "$(dirname "$0")/runtime-command.sh"

action=$1
name=${2:-}
managed_label=${3:-}
managed_key=${managed_label%%=*}
label_prefix=io.github.overvenus.corplink-headless
agents_dir="$HOME/Library/LaunchAgents"
domain="gui/$(id -u)"

case "$action" in
    runtime-remove) label="$label_prefix.ac" ;; # Cleanup for installations from older checkouts.
    proxy-enable|proxy-remove)
        case "$name" in
            ''|*[!a-zA-Z0-9_.-]*|[_.-]*) echo 'Invalid Apple container name.' >&2; exit 1 ;;
        esac
        label="$label_prefix.proxy.$name"
        ;;
    *) exit 2 ;;
esac

plist="$agents_dir/$label.plist"
job="$domain/$label"

unload_agent() {
    if run_runtime /bin/launchctl print "$job" >/dev/null 2>&1; then
        run_runtime /bin/launchctl bootout "$job"
    fi
}

if [ "$action" != proxy-enable ]; then
    unload_agent
    run_runtime rm -f "$plist"
    exit
fi

cli="$(command -v container)"
case "$cli" in
    /*) ;;
    *) echo 'Apple container must be available through an absolute PATH entry.' >&2; exit 1 ;;
esac
saved_cli=''
if [ -f "$plist" ]; then
    saved_cli="$(/usr/bin/plutil -extract ProgramArguments.4 raw -expect string -o - "$plist" 2>/dev/null)" || saved_cli=''
fi

if [ "$saved_cli" != "$cli" ]; then
    mkdir -p "$agents_dir"
    stage_dir="$(mktemp -d "$agents_dir/.corplink-agent.XXXXXX")"
    trap 'rm -f "$stage_dir/job.plist"; rmdir "$stage_dir"' EXIT
    staged="$stage_dir/job.plist"
    /usr/bin/plutil -create xml1 "$staged"
    /usr/bin/plutil -insert Label -string "$label" "$staged"
    /usr/bin/plutil -insert RunAtLoad -bool YES "$staged"
    /usr/bin/plutil -insert ProgramArguments -json '[]' "$staged"

    # Exit successfully when ownership is gone. Any real container exit is retried.
    program='cli=$1
name=$2
key=$3
while :; do
    if ! "$cli" system status >/dev/null 2>&1; then
        /bin/sleep 5
        continue
    fi
    all=$("$cli" list --all --quiet) || exit 1
    printf "%s\n" "$all" | /usr/bin/grep -Fxq -- "$name" || exit 0
    details=$("$cli" inspect "$name") || exit 1
    labels=$(printf "%s\n" "$details" | /usr/bin/plutil -extract 0.configuration.labels xml1 -o - -) || exit 1
    owned=$(printf "%s\n" "$labels" | /usr/bin/xmllint --xpath "string(/plist/dict/key[.=\"$key\"]/following-sibling::*[1][self::string])" -) || exit 1
    [ "$owned" = true ] || exit 0
    running=$("$cli" list --quiet) || exit 1
    if printf "%s\n" "$running" | /usr/bin/grep -Fxq -- "$name"; then
        /bin/sleep 5
        continue
    fi
    "$cli" start --attach "$name"
    exit 1
done'
    /usr/bin/plutil -insert KeepAlive -json '{"SuccessfulExit":false}' "$staged"
    /usr/bin/plutil -insert ThrottleInterval -integer 10 "$staged"
    set -- /bin/sh -c "$program" corplink-proxy "$cli" "$name" "$managed_key"

    arg_index=0
    for arg do
        /usr/bin/plutil -insert "ProgramArguments.$arg_index" -string "$arg" "$staged"
        arg_index=$((arg_index + 1))
    done
    /usr/bin/plutil -lint "$staged" >/dev/null
    unload_agent
    run_runtime mv "$staged" "$plist"
fi

if ! run_runtime /bin/launchctl print "$job" >/dev/null 2>&1; then
    run_runtime /bin/launchctl bootstrap "$domain" "$plist"
fi

run_runtime /bin/launchctl kickstart "$job"
for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    running="$(run_runtime container list --quiet)"
    if printf '%s\n' "$running" | grep -Fxq -- "$name"; then
        exit 0
    fi
    sleep 2
done
echo "Container $name did not start. Check launchctl print $job." >&2
exit 1
