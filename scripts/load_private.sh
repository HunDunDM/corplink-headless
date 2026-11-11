#!/usr/bin/env sh

# Sourced by startup.sh so private runtime.env exports reach supervisord.
# These are trusted local files and hooks run as the container's root user.
corplink_load_private() {
    CORPLINK_PRIVATE_DIR="${CORPLINK_PRIVATE_DIR:-/opt/Corplink/private/image}"
    export CORPLINK_PRIVATE_DIR
    [ -d "$CORPLINK_PRIVATE_DIR" ] || return 0

    if [ -d "$CORPLINK_PRIVATE_DIR/rootfs" ]; then
        # Copy children rather than rootfs/. to preserve the permissions of /.
        for corplink_private_entry in \
            "$CORPLINK_PRIVATE_DIR/rootfs/"* \
            "$CORPLINK_PRIVATE_DIR/rootfs/".[!.]* \
            "$CORPLINK_PRIVATE_DIR/rootfs/"..?*; do
            if [ -e "$corplink_private_entry" ] || [ -L "$corplink_private_entry" ]; then
                cp -a -- "$corplink_private_entry" /
            fi
        done
    fi

    if [ -f "$CORPLINK_PRIVATE_DIR/runtime.env" ]; then
        set -a
        . "$CORPLINK_PRIVATE_DIR/runtime.env"
        set +a
    fi

    for corplink_private_hook in "$CORPLINK_PRIVATE_DIR/init.d/"*.sh; do
        [ -f "$corplink_private_hook" ] || continue
        if [ ! -x "$corplink_private_hook" ]; then
            printf 'Private init hook is not executable: %s\n' "${corplink_private_hook##*/}" >&2
            return 1
        fi
        printf 'Applying private init hook: %s\n' "${corplink_private_hook##*/}"
        if ! "$corplink_private_hook"; then
            printf 'Private init hook failed: %s\n' "${corplink_private_hook##*/}" >&2
            return 1
        fi
    done
}

corplink_load_private
