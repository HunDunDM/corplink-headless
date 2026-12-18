#!/bin/sh
set -eu

platform=$(uname -s)
config_file=config.env
interactive=false
if [ -t 0 ] && [ -t 1 ]; then interactive=true; fi

valid_company_code() {
    case "$1" in
        ''|example|*[[:space:]]*|*'#'*|*'$'*|*'\'*|*'"'*|*"'"*) return 1 ;;
    esac
}

valid_port() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$1" -ge 1 ] 2>/dev/null && [ "$1" -le 65535 ] 2>/dev/null
}

valid_runtime() {
    case "$1" in
        auto|docker) return 0 ;;
        container) [ "$platform" = Darwin ] ;;
        *) return 1 ;;
    esac
}

valid_mfa_method() {
    case "$1" in
        otp|mobile|email|push) return 0 ;;
        *) return 1 ;;
    esac
}

valid_goproxy() {
    # Build arguments are visible to the builder. Reject URL userinfo in
    # every proxy, while allowing @ in a path or query.
    printf '%s\n' "$1" | awk '
        NR == 1 {
            n = split($0, proxies, /[,|]/)
            for (i = 1; i <= n; i++) {
                if (proxies[i] !~ /^(direct|off)$/ &&
                    proxies[i] !~ /^https?:\/\/[^[:space:]#@\/?]+([\/?][^[:space:]#]*)?$/ &&
                    proxies[i] !~ /^file:\/\/\/[^[:space:]#]+$/) exit 1
            }
        }
        END { if (NR != 1 || n == 0) exit 1 }
    '
}

valid_bind() {
    # The port mapping needs brackets around IPv6 literals.
    printf '%s\n' "$1" | awk '
        function ipv4(s, parts, i) {
            if (split(s, parts, /[.]/) != 4) return 0
            for (i = 1; i <= 4; i++)
                if (parts[i] !~ /^(0|[1-9][0-9]*)$/ || parts[i] > 255) return 0
            return 1
        }
        function groups(s, parts, n, i) {
            if (s == "") return 0
            n = split(s, parts, ":")
            for (i = 1; i <= n; i++)
                if (parts[i] !~ /^[[:xdigit:]]+$/ || length(parts[i]) > 4) return 99
            return n
        }
        /^\[.*\]$/ {
            ip = substr($0, 2, length($0)-2)
            if (ip ~ /[.]/) {
                tail = ip
                sub(/^.*:/, "", tail)
                if (!ipv4(tail)) exit 1
                sub(/[^:]+$/, "0:0", ip)
            }
            n = split(ip, halves, "::")
            ok = (n == 1 && groups(ip) == 8) ||
                 (n == 2 && groups(halves[1]) + groups(halves[2]) < 8)
            next
        }
        { ok = ipv4($0) }
        END { if (NR != 1 || !ok) exit 1 }
    '
}

check_optional() {
    case "$1" in
        PROXY_BIND) if valid_bind "$2"; then return; fi ;;
        IMAGE)
            case "$2" in
                ''|[-.]*|*[!a-zA-Z0-9_./:@-]*) ;;
                *) return 0 ;;
            esac ;;
        CONTAINER_NAME|DEVICE_HOSTNAME)
            case "$2" in
                ''|[_.-]*|*[!a-zA-Z0-9_.-]*) ;;
                *) return 0 ;;
            esac ;;
    esac
    echo "Invalid $1. Supply a non-empty value in the documented format or omit the setting." >&2
    exit 1
}

# Preserve comments and validated optional settings when repairing guided values.
config_fields() {
    awk -v mode="$1" -v code="$company_code" -v port="$proxy_port" \
        -v runtime="$runtime" -v proxy="$goproxy" -v mfa="$mfa_method" '
        BEGIN {
            values["COMPANY_CODE"] = code
            values["MFA_METHOD"] = mfa
            values["PROXY_PORT"] = port
            values["RUNTIME"] = runtime
            values["GOPROXY"] = proxy
        }
        function invalid() {
            if (mode == "read") print "invalid"
            else print "# Ignored invalid line: " $0 " [ignored]"
        }
        {
            if ($0 ~ /^[[:space:]]*(#|$)/) {
                if (mode == "write") print
                next
            }
            if ($0 !~ /^ *[A-Za-z_][A-Za-z_0-9]* *=/) { invalid(); next }
            key = $0
            sub(/ *=.*/, "", key)
            sub(/^ */, "", key)
            value = $0
            sub(/^[^=]*=[ \t]*/, "", value)
            sub(/#.*/, "", value)
            sub(/[[:space:]]+$/, "", value)
            if (value == "") {
                print "Empty config.env setting: " key ". Set a value or remove the line." > "/dev/stderr"
                exit 1
            }
            if (!(key in values)) {
                if (key !~ /^(IMAGE|CONTAINER_NAME|DEVICE_HOSTNAME|PROXY_BIND)$/ || seen[key]++) {
                    print "Unknown or duplicate config.env setting: " key > "/dev/stderr"
                    exit 1
                }
                if (mode == "read") print key "=" value
                else print
                next
            }
            if (value ~ /[$\\]/) { invalid(); next }

            if (mode == "read") {
                if (seen[key]++) invalid()
                print key "=" value
            } else if (!seen[key]++) print key "=" values[key]
        }
        END {
            if (mode == "write") {
                if (!seen["COMPANY_CODE"]) print "COMPANY_CODE=" code
                if (!seen["MFA_METHOD"]) print "MFA_METHOD=" mfa
                if (!seen["RUNTIME"]) print "RUNTIME=" runtime
                if (!seen["PROXY_PORT"]) print "PROXY_PORT=" port
                if (!seen["GOPROXY"]) print "GOPROXY=" proxy
            }
        }
    ' "$2"
}

prompt() {
    printf '%s' "$1"
    if ! IFS= read -r answer; then
        echo 'Configuration cancelled.' >&2
        exit 1
    fi
}

run_configured() {
    shift 2
    if [ "$#" -gt 0 ]; then exec "$@"; fi
    exit 0
}

# Check environment and Make command-line overrides as well as saved settings.
check_nonempty() {
    case "$2" in
        *[![:space:]]*) return 0 ;;
        *) echo "Empty setting: $1. Set a value or omit the setting." >&2; exit 1 ;;
    esac
}
if [ "${COMPANY_CODE+x}" ]; then check_nonempty COMPANY_CODE "$COMPANY_CODE"; fi
if [ "${MFA_METHOD+x}" ] && ! valid_mfa_method "$MFA_METHOD"; then
    echo 'Invalid MFA_METHOD. Choose otp, mobile, email or push.' >&2
    exit 1
fi
if [ "${PROXY_PORT+x}" ] && ! valid_port "$PROXY_PORT"; then
    echo 'Invalid PROXY_PORT. Enter a port from 1 to 65535.' >&2
    exit 1
fi
if [ "${RUNTIME+x}" ]; then check_nonempty RUNTIME "$RUNTIME"; fi
if [ "${GOPROXY+x}" ] && ! valid_goproxy "$GOPROXY"; then
    echo 'Invalid GOPROXY. Use proxy URLs without credentials, direct or off.' >&2
    exit 1
fi
if [ "${PROXY_BIND+x}" ]; then check_optional PROXY_BIND "$PROXY_BIND"; fi
if [ "${IMAGE+x}" ]; then check_optional IMAGE "$IMAGE"; fi
if [ "${CONTAINER_NAME+x}" ]; then check_optional CONTAINER_NAME "$CONTAINER_NAME"; fi
if [ "${DEVICE_HOSTNAME+x}" ]; then check_optional DEVICE_HOSTNAME "$DEVICE_HOSTNAME"; fi

company_code=''
mfa_method=''
proxy_port=''
runtime=''
goproxy=''
runtime_override=''
if [ "$2" = 'command line' ]; then
    runtime_override=${RUNTIME:-}
    if ! valid_runtime "$runtime_override"; then
        echo 'Choose a supported RUNTIME in make config or on the command line.' >&2
        exit 1
    fi
fi

source_file=config.env.example
syntax_valid=true
if [ -f "$config_file" ]; then
    source_file=$config_file
    original_checksum=$(cksum < "$config_file")
    fields=$(config_fields read "$config_file")
    while IFS= read -r field; do
        value=${field#*=}
        case "${field%%=*}" in
            COMPANY_CODE) company_code=$value ;;
            MFA_METHOD) mfa_method=$value ;;
            PROXY_PORT) proxy_port=$value ;;
            RUNTIME) runtime=$value ;;
            GOPROXY) goproxy=$value ;;
            PROXY_BIND|IMAGE|CONTAINER_NAME|DEVICE_HOSTNAME)
                check_optional "${field%%=*}" "$value"
                export "$field" ;;
            invalid) syntax_valid=false ;;
        esac
    done <<EOF
$fields
EOF
elif [ -e "$config_file" ] || [ -L "$config_file" ]; then
    echo 'config.env must be a regular file.' >&2
    exit 1
elif [ "$1" = build ] && [ "$interactive" = false ]; then
    # CI can build a fresh checkout with Make variable overrides.
    run_configured "$@"
fi

if [ -n "$goproxy" ] && ! valid_goproxy "$goproxy"; then
    echo 'Invalid GOPROXY in config.env. Use proxy URLs without credentials, direct or off.' >&2
    goproxy=''
fi
if [ -n "$mfa_method" ] && ! valid_mfa_method "$mfa_method"; then
    echo 'Invalid MFA_METHOD in config.env. Choose otp, mobile, email or push.' >&2
fi
if [ "$syntax_valid" = true ] && valid_company_code "$company_code" &&
    valid_port "$proxy_port" && valid_runtime "$runtime" && [ -n "$goproxy" ]; then
    # Older configs use OTP until an interactive make config fills in the setting.
    if [ -z "$mfa_method" ] && { [ "$#" -gt 2 ] || [ "$interactive" = false ]; }; then
        mfa_method=otp
    fi
    if valid_mfa_method "$mfa_method"; then
        export COMPANY_CODE="$company_code" MFA_METHOD="$mfa_method" PROXY_PORT="$proxy_port" RUNTIME="$runtime" GOPROXY="$goproxy"
        run_configured "$@"
    fi
fi
if [ "$interactive" = false ]; then
    echo 'Configuration is missing or invalid. Run make config in an interactive terminal.' >&2
    exit 1
fi
if [ -L "$config_file" ]; then
    echo 'Edit the file linked by config.env before running make config again.' >&2
    exit 1
fi

while ! valid_company_code "$company_code"; do
    prompt 'Feilian company code: '
    company_code=$answer
    if ! valid_company_code "$company_code"; then
        echo 'Enter a non-empty company code using a plain config.env value.' >&2
    fi
done

while ! valid_port "$proxy_port"; do
    prompt 'Proxy port [8888]: '
    proxy_port=${answer:-8888}
    if ! valid_port "$proxy_port"; then echo 'Enter a port from 1 to 65535.' >&2; fi
done

if ! valid_runtime "$runtime" && [ -n "$runtime_override" ]; then
    printf 'This command uses RUNTIME=%s. Choose the default for future commands.\n' "$runtime_override"
fi
while ! valid_runtime "$runtime"; do
    if [ "$platform" = Darwin ]; then
        prompt 'Runtime: auto (Apple container), container, docker [auto]: '
    else
        prompt 'Runtime: auto (Docker), docker [auto]: '
    fi
    runtime=${answer:-auto}
    if ! valid_runtime "$runtime"; then echo 'Choose a runtime from the list.' >&2; fi
done

while [ -z "$goproxy" ]; do
    printf '%s\n' '  1) https://proxy.golang.org,direct' '  2) https://goproxy.cn,direct'
    prompt 'Go module proxy [1]: '
    case "$answer" in
        ''|1) goproxy=https://proxy.golang.org,direct ;;
        2) goproxy=https://goproxy.cn,direct ;;
        *) echo 'Choose 1 or 2.' >&2 ;;
    esac
done

while ! valid_mfa_method "$mfa_method"; do
    prompt 'VPN verification method: otp (Feilian app code), mobile (SMS), email, push [otp]: '
    mfa_method=${answer:-otp}
    if ! valid_mfa_method "$mfa_method"; then echo 'Choose otp, mobile, email or push.' >&2; fi
done

staged_config=$(mktemp ./.config.env.XXXXXX)
trap 'rm -f "$staged_config"' EXIT
config_fields write "$source_file" > "$staged_config"
if [ "$source_file" = "$config_file" ]; then
    if [ -L "$config_file" ] || ! [ -f "$config_file" ] ||
        [ "$(cksum < "$config_file")" != "$original_checksum" ]; then
        echo 'config.env changed during setup. Run make config again.' >&2
        exit 1
    fi
    mv "$staged_config" "$config_file"
elif ln "$staged_config" "$config_file"; then
    rm -f "$staged_config"
else
    echo 'Could not create config.env. Check whether it already exists and run make config again.' >&2
    exit 1
fi
echo 'Saved config.env.'
export COMPANY_CODE="$company_code" MFA_METHOD="$mfa_method" PROXY_PORT="$proxy_port" RUNTIME="$runtime" GOPROXY="$goproxy"
run_configured "$@"
