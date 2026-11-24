#!/bin/sh
set -eu

version=1.0.4
case "$1" in
    amd64) arch=x86_64; checksum=b22f955c6f8546c98e50292920f5bd9ea9054e35a4b5b4aab51f6e554ae03691 ;;
    arm64) arch=arm64; checksum=a95efd13e624490471218d14e97b1c79f45bbcb2348461a71377b7effbfced50 ;;
    *) echo "Unsupported 3proxy architecture: $1" >&2; exit 1 ;;
esac

tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT
url="https://github.com/3proxy/3proxy/releases/download/$version/3proxy-$version.$arch.deb"
curl -fsSL --retry 3 --max-time 90 -o "$tmp_dir/3proxy.deb" "$url"
printf '%s  %s\n' "$checksum" "$tmp_dir/3proxy.deb" | sha256sum -c -
dpkg-deb -x "$tmp_dir/3proxy.deb" "$tmp_dir/root"
install -m 0755 "$tmp_dir/root/bin/3proxy" "$2"
