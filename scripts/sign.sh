#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
name='AI Pinyin Local Code Signing'
keychain="$HOME/Library/Keychains/login.keychain-db"
app=${1:-'dist/AIME.app'}

identity() {
    security find-identity -p codesigning "$keychain" |
        awk -F'"' -v cn="$name" '$2 == cn { split($1, a, " "); print a[2] }' | sort -u
}
fingerprint=$(identity)
if [[ "$app" == --identity ]]; then
    [[ "$fingerprint" =~ ^[0-9A-Fa-f]{40}$ ]] || { echo "找不到唯一的 AIME 签名身份。" >&2; exit 1; }
    echo "$fingerprint"
    exit
fi
bundleID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")
[[ "$bundleID" == io.github.tiancheng92.inputmethod.aime ]] || { echo "输入法标识不符：$app" >&2; exit 1; }
if [[ -z "$fingerprint" ]]; then
    if security find-certificate -c "$name" "$keychain" >/dev/null 2>&1; then
        echo '钥匙串已有同名证书，但缺少可用的私钥。请先核对钥匙串。' >&2
        exit 1
    fi
    umask 077
    tmp=$(mktemp -d)
    trap 'for f in "$tmp"/*; do [[ ! -f "$f" ]] || unlink "$f"; done; rmdir "$tmp"' EXIT
    /usr/bin/openssl rand -hex 32 > "$tmp/password"
    /usr/bin/openssl rand -hex 32 > "$tmp/export-password"
    /usr/bin/openssl req -x509 -newkey rsa:3072 -sha256 -days 3650 \
        -subj "/CN=$name" -addext 'basicConstraints=critical,CA:FALSE' \
        -addext 'keyUsage=critical,digitalSignature' -addext 'extendedKeyUsage=critical,codeSigning' \
        -passout "file:$tmp/password" -keyout "$tmp/private.pem" -out "$tmp/cert.pem" 2>"$tmp/req.log" || { cat "$tmp/req.log" >&2; exit 1; }
    /usr/bin/openssl pkcs12 -export -name "$name" -inkey "$tmp/private.pem" -in "$tmp/cert.pem" \
        -passin "file:$tmp/password" -passout "file:$tmp/export-password" -out "$tmp/identity.p12"
    security import "$tmp/identity.p12" -k "$keychain" -x -P "$(cat "$tmp/export-password")" -T /usr/bin/codesign
    fingerprint=$(identity)
fi
[[ "$fingerprint" =~ ^[0-9A-Fa-f]{40}$ ]] || { echo 'AIME 签名身份缺失或不唯一。' >&2; exit 1; }

sign() { /usr/bin/codesign --force --sign "$fingerprint" --keychain "$keychain" --timestamp=none --options runtime "$@"; }
if [[ -d "$app/Contents/Frameworks" ]]; then
    while IFS= read -r -d '' lib; do sign "$lib"; done < <(find "$app/Contents/Frameworks" -type f -name '*.dylib' -print0)
fi
if [[ -f "$app/Contents/Helpers/aime-focus" ]]; then
    sign "$app/Contents/Helpers/aime-focus"
fi
sign --entitlements Resources/AIME.entitlements "$app"
/usr/bin/codesign --verify --deep --strict "$app"
