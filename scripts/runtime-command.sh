# Keep command logs visible when callers capture command output or suppress errors.
exec 3>&2

print_runtime_command() (
    separator=''
    for argument do
        case "$argument" in
            COMPANY_CODE=*) argument='COMPANY_CODE=<redacted>' ;;
            GOPROXY=direct|GOPROXY=off|GOPROXY=https://proxy.golang.org,direct|GOPROXY=https://goproxy.cn,direct) ;;
            GOPROXY=*) argument='GOPROXY=<redacted>' ;;
        esac
        case "$argument" in
            ''|*[!a-zA-Z0-9_@%+=:,./-]*)
                quoted="$(printf '%s' "$argument" | sed "s/'/'\\\\''/g")"
                printf "%s'%s'" "$separator" "$quoted"
                ;;
            *) printf '%s%s' "$separator" "$argument" ;;
        esac
        separator=' '
    done
    printf '\n'
)

log_runtime_command() {
    {
        printf 'run: '
        print_runtime_command "$@"
    } >&3
}

run_runtime() {
    log_runtime_command "$@"
    "$@"
}
