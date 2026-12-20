# Also embedded in the proxy LaunchAgent, which runs outside the checkout.
apple_managed_label() {
    labels="$(printf '%s\n' "$1" | /usr/bin/plutil -extract 0.configuration.labels xml1 -expect dictionary -o - -)" || return 1
    printf '%s\n' "$labels" | /usr/bin/xmllint --xpath "string(/plist/dict/key[.=\"$2\"]/following-sibling::*[1][self::string])" -
}
