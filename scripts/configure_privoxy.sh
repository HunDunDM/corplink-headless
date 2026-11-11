#!/usr/bin/env sh
# Apply HTTP request-header privacy rules without changing routing or user rules.
set -eu

privoxy_config_dir="${1:-/etc/privoxy}"
test -f "$privoxy_config_dir/config"

cat > "$privoxy_config_dir/proxy-privacy.action" <<'EOF'
{ +change-x-forwarded-for{block} +client-header-filter{remove-proxy-identifiers} }
/
EOF
cat > "$privoxy_config_dir/proxy-privacy.filter" <<'EOF'
CLIENT-HEADER-FILTER: remove-proxy-identifiers Remove forwarding and proxy identity headers
s@^(Forwarded|X-Forwarded-[^:]+|X-Real-IP|Via|Client-IP|True-Client-IP|X-Client-IP|X-Cluster-Client-IP|X-Proxy-ID|X-BlueCoat-Via|Proxy-Connection)[ \t]*:.*$@@i
EOF
chmod 0644 "$privoxy_config_dir/proxy-privacy.action" "$privoxy_config_dir/proxy-privacy.filter"

# Load our rules last, including after any private configuration overlay.
sed -i '/^[[:space:]]*actionsfile[[:space:]][[:space:]]*proxy-privacy\.action\([[:space:]#].*\)\?$/d; /^[[:space:]]*filterfile[[:space:]][[:space:]]*proxy-privacy\.filter\([[:space:]#].*\)\?$/d' "$privoxy_config_dir/config"
printf '%s\n%s\n' 'actionsfile proxy-privacy.action' 'filterfile proxy-privacy.filter' >> "$privoxy_config_dir/config"
