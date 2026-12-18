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

valid_goproxy() {
    printf '%s\n' "$1" | awk '
        NR == 1 {
            n = split($0, proxies, /[,|]/)
            for (i = 1; i <= n; i++) {
                if (proxies[i] !~ /^(direct|off)$/ &&
                    proxies[i] !~ /^(https?:\/\/[^[:space:]#]+|file:\/\/\/[^[:space:]#]+)$/) exit 1
            }
        }
        END { if (NR != 1 || n == 0) exit 1 }
    '
}

# Read plain assignments as data before Make sees the file. Keep comments and
# other plain assignments when replacing the four guided settings.
config_fields() {
    awk -v mode="$1" -v code="$company_code" -v port="$proxy_port" \
        -v runtime="$runtime" -v proxy="$goproxy" '
        BEGIN {
            values["COMPANY_CODE"] = code
            values["PROXY_PORT"] = port
            values["RUNTIME"] = runtime
            values["GOPROXY"] = proxy
        }
        function invalid() {
            if (mode == "read") print "invalid"
            else print "# Ignored invalid line: " $0 " [ignored]"
        }
        {
            if ($0 ~ /\\[[:space:]]*$/) { invalid(); next }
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
            if (value ~ /[$\\]/) { invalid(); next }

            if (key in values) {
                if (mode == "read") {
                    if (seen[key]++) invalid()
                    print key "=" value
                } else if (!seen[key]++) print key "=" values[key]
            } else if (mode == "write") print
        }
        END {
            if (mode == "write") {
                if (!seen["COMPANY_CODE"]) print "COMPANY_CODE=" code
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

company_code=''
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
            PROXY_PORT) proxy_port=$value ;;
            RUNTIME) runtime=$value ;;
            GOPROXY) goproxy=$value ;;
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
    exit 0
fi

if [ "$syntax_valid" = true ] && valid_company_code "$company_code" &&
    valid_port "$proxy_port" && valid_runtime "$runtime" && valid_goproxy "$goproxy"; then
    exit 0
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

while ! valid_goproxy "$goproxy"; do
    printf '%s\n' '  1) https://proxy.golang.org,direct' '  2) https://goproxy.cn,direct'
    prompt 'Go module proxy [1]: '
    case "$answer" in
        ''|1) goproxy=https://proxy.golang.org,direct ;;
        2) goproxy=https://goproxy.cn,direct ;;
        *) echo 'Choose 1 or 2.' >&2 ;;
    esac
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
elif ! ln "$staged_config" "$config_file"; then
    echo 'Could not create config.env. Check whether it already exists and run make config again.' >&2
    exit 1
fi
echo 'Saved config.env.'
