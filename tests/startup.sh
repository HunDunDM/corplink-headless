#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/ip" <<'SH'
#!/bin/sh
case "$*" in
    '-4 route show default') echo 'default via 192.0.2.1 dev eth1 metric 50' ;;
    '-4 -o addr show dev eth1 scope global') echo '2: eth1 inet 192.0.2.2/24 scope global eth1' ;;
    *) exit 1 ;;
esac
SH
cat >"$tmp/iptables" <<'SH'
#!/bin/sh
case "$3" in
    -L|-C) test "$EXISTING" = yes ;;
    *) echo "$*" ;;
esac
SH
cat >"$tmp/supervisord" <<'SH'
#!/bin/sh
echo "supervisord $* ($CORPLINK_PHYSICAL_DEFAULT)"
SH
chmod +x "$tmp"/*

# Compare all mutations, including their order. No global flush or extra jump.
for existing in no yes; do
    CONTAINER=1 EXISTING="$existing" PATH="$tmp:$PATH" sh scripts/startup.sh >"$tmp/actual"
    action=-N
    if [ "$existing" = yes ]; then action=-F; fi
    {
        echo "-t nat $action CORPLINK_DNS"
        for proto in udp tcp; do
            echo "-t nat -A CORPLINK_DNS -o eth1 -p $proto --dport 53 -j DNAT --to-destination 192.0.2.2:1053"
        done
        if [ "$existing" = no ]; then echo '-t nat -A OUTPUT -j CORPLINK_DNS'; fi
        echo "-t filter $action CORPLINK_DNS"
        for proto in udp tcp; do
            echo "-t filter -A CORPLINK_DNS -p $proto --dport 1053 ! -i lo -j REJECT"
        done
        if [ "$existing" = no ]; then echo '-t filter -I INPUT 1 -j CORPLINK_DNS'; fi
        echo 'supervisord -n -c /etc/supervisor/supervisord.conf (default via 192.0.2.1 dev eth1 metric 50)'
    } >"$tmp/expected"
    diff -u "$tmp/expected" "$tmp/actual"
done
echo 'DNS firewall installation and restart: OK'
