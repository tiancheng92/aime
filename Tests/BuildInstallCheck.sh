#!/bin/bash
# Exercise the shell handoff without registering an input source or touching
# the login keychain. The Swift rollback test covers the installation itself.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/project with spaces/scripts"
cd "$tmp/project with spaces"
cp "$root/scripts/install.sh" scripts/
cat >scripts/build.sh <<'STUB'
#!/bin/bash
set -eu
[[ "$AIME_BUILD_ROOT" == "$PWD" && -z "$AIME_ENGINE_FROM" ]]
echo build >>steps
exit "${BUILD_RC:-0}"
STUB
cat >scripts/sign.sh <<'STUB'
#!/bin/bash
set -eu
if [[ "$1" != --identity ]]; then
    [[ -s "$1/Contents/Info.plist" ]]
    exit "${SIGN_RC:-0}"
fi
[[ "$*" == --identity ]]
echo identity >>steps
echo local-test
STUB
cat >xcrun <<'STUB'
#!/bin/bash
set -eu
case "$*" in
    "swift scripts/install.swift --install local-test") echo install >>steps ;;
    "swift scripts/install.swift --repair-source local-test") echo repair >>steps ;;
    *) exit 1 ;;
esac
STUB
chmod +x scripts/*.sh xcrun

# Exercise the real versioning and directory exchange with a mock signer.
/usr/bin/xcrun swiftc "$root/scripts/publish-build.swift" -o publish
mkdir Resources
cat >Resources/Info.plist <<'PLIST'
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>io.github.tiancheng92.inputmethod.aime</string>
  <key>CFBundleShortVersionString</key><string>1.2.9</string>
  <key>CFBundleVersion</key><string>99</string>
</dict></plist>
PLIST
publish() {
    local dir="$PWD/$1" stage
    mkdir -p "$dir"
    stage=$(mktemp -d "$dir/.bundle.XXXXXX")
    mkdir -p "$stage/AIME.app/Contents"
    ./publish "$stage/AIME.app" "$dir/AIME.app"
}
version() {
    local info="$1/AIME.app/Contents/Info.plist"
    cmp Resources/Info.plist "$info"
    [[ "$(plutil -extract CFBundleShortVersionString raw "$info")" == "$2" ]]
    [[ "$(plutil -extract CFBundleVersion raw "$info")" == "$3" ]]
}
publish dist
version dist 1.2.10 100
if SIGN_RC=1 publish dist 2>/dev/null; then exit 1; fi
version dist 1.2.10 100
publish isolated/dist
version isolated/dist 1.2.10 100
publish dist
version dist 1.2.11 101
echo '正式构建递增版本，签名失败和隔离构建保持原版本。'

export PATH="$PWD:/usr/bin:/bin" AIME_ENGINE_FROM=/stale.app AIME_BUILD_ROOT="$tmp/benchmark"
script="$PWD/scripts/install.sh"
run() {
    : >steps
    local status=0
    (cd "$tmp"; "$script" "${@:3}") || status=$?
    [[ "$status" == "$1" && "$(cat steps)" == "$2" ]]
}
run 0 $'build\nidentity\ninstall' --build
run 0 $'identity\ninstall'
run 0 $'identity\nrepair' --repair-source
run 2 '' --repair-source --build 2>/dev/null
BUILD_RC=37 run 37 build --build
run 2 '' --build unexpected 2>/dev/null
echo '一键安装检查通过，构建失败时未进入安装流程。'
