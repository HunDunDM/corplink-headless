#!/bin/sh
set -eu

force=${1:-0}

if [ "$(uname -s)" != Darwin ] || [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" != 1 ]; then
    echo 'Apple container requires a Mac with Apple silicon.' >&2
    exit 1
fi

macos_version="$(sw_vers -productVersion)"
if [ "${macos_version%%.*}" -lt 26 ]; then
    echo 'Apple container requires macOS 26 or later.' >&2
    exit 1
fi

if command -v container >/dev/null 2>&1; then
    if sh ./scripts/apple-launch-agent.sh runtime-registered; then
        sh ./scripts/apple-launch-agent.sh runtime-enable
        echo 'Apple container is already installed and configured to start at login.'
    elif [ "$force" = 1 ]; then
        sh ./scripts/apple-launch-agent.sh runtime-enable
        echo 'Apple container is configured to start at login.'
    else
        echo 'Apple container is already installed. Run make install FORCE=1 to configure login startup.'
    fi
    exit 0
fi

installer_dir="$(mktemp -d "${TMPDIR:-/tmp}/corplink-container.XXXXXX")"
trap 'rm -rf "$installer_dir"' EXIT

release_info="$installer_dir/release.json"
package="$installer_dir/container.pkg"
curl -fsSL --retry 3 -o "$release_info" https://api.github.com/repos/apple/container/releases/latest
release_tag="$(/usr/bin/plutil -extract tag_name raw -expect string -o - "$release_info")"
case "$release_tag" in
    ''|*[!0-9.v]*) echo 'Could not identify the Apple container release.' >&2; exit 1 ;;
esac
package_name="container-${release_tag#v}-installer-signed.pkg"
curl -fsSL --retry 3 -o "$package" "https://github.com/apple/container/releases/download/$release_tag/$package_name"
/usr/sbin/pkgutil --check-signature "$package"
sudo /usr/sbin/installer -pkg "$package" -target /

if ! container system start --enable-kernel-install; then
    echo 'To finish Apple container setup, run container system start --enable-kernel-install.' >&2
    exit 1
fi
sh ./scripts/apple-launch-agent.sh runtime-enable
