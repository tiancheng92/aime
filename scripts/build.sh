#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p .build dist
stage=$(mktemp -d "$PWD/.build/bundle.XXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/AIME.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Helpers" "$app/Contents/Library/LaunchAgents"
cp Resources/Info.plist "$app/Contents/"
cp Resources/io.github.tiancheng92.inputmethod.aime.select-at-login.plist "$app/Contents/Library/LaunchAgents/"
cp -R Resources/{en.lproj,zh-Hans.lproj,AIMEInput.tiff,AIME.icns,aime-focus.zsh,aime-focus.bash,aime-focus.fish,aime-completion.zsh,aime-terminal.zsh,TerminalCatalog} "$app/Contents/Resources/"
xcrun clang -Os -target arm64-apple-macos27.0 Sources/aime-focus.c -o "$app/Contents/Helpers/aime-focus"
scripts/prepare-engine.sh "$app"
xcrun swiftc -O -swift-version 6 -target arm64-apple-macos27.0 \
    -I Engine/CRime -L "$app/Contents/Frameworks" -lrime -lsqlite3 \
    -Xlinker -rpath -Xlinker '@executable_path/../Frameworks' \
    Sources/*.swift -o "$app/Contents/MacOS/AIME"
scripts/sign.sh "$app"
output='dist/AIME.app'
if [[ -L "$output" ]]; then
    echo "构建目标是符号链接：$output" >&2
    exit 1
fi
if [[ -e "$output" ]]; then
    previousID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$output/Contents/Info.plist")
    if [[ "$previousID" != io.github.tiancheng92.inputmethod.aime ]]; then
        echo "输出位置已有其他应用：$output" >&2
        exit 1
    fi
    mv "$output" "$stage/previous.app"
fi
if ! mv "$app" "$output"; then
    [[ ! -d "$stage/previous.app" ]] || mv "$stage/previous.app" "$output"
    exit 1
fi
echo "已构建 $output"
