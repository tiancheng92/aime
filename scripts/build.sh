#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
source scripts/core-build.sh
aime_prepare_core
mkdir -p "$AIME_BUILD_ROOT/.build" "$AIME_BUILD_ROOT/dist"
output="$AIME_BUILD_ROOT/dist/AIME.app"
if [[ -n "${AIME_ENGINE_FROM:-}" ]]; then
    if [[ "$AIME_BUILD_ROOT" -ef "$PWD" || "$AIME_BUILD_ROOT/dist" -ef "$PWD/dist" || "$output" -ef "$AIME_ENGINE_FROM" ]]; then
        echo "复用引擎需要独立的 AIME_BUILD_ROOT，不能覆盖原应用。" >&2
        exit 2
    fi
    [[ "$AIME_ENGINE_FROM" == /*.app && -d "$AIME_ENGINE_FROM" ]] || {
        echo "AIME_ENGINE_FROM 必须是已有 .app 的绝对路径。" >&2
        exit 2
    }
    engine="$AIME_ENGINE_FROM/Contents"
    identity=$(scripts/sign.sh --identity)
    bundleID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' Resources/Info.plist)
    /usr/bin/codesign --verify --deep --strict \
        "-R=certificate leaf = H\"$identity\" and identifier \"$bundleID\"" "$AIME_ENGINE_FROM"
    for key in CFBundleIdentifier CFBundleVersion CFBundleShortVersionString; do
        expected=$(/usr/libexec/PlistBuddy -c "Print :$key" Resources/Info.plist)
        actual=$(/usr/libexec/PlistBuddy -c "Print :$key" "$engine/Info.plist")
        [[ "$actual" == "$expected" ]] || { echo "引擎来源的 $key 与当前项目不符。" >&2; exit 1; }
    done
fi
stage=$(mktemp -d "$AIME_BUILD_ROOT/dist/.bundle.XXXXXX")
app="$stage/AIME.app"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Helpers" "$app/Contents/Library/LaunchAgents"
cp Resources/io.github.tiancheng92.inputmethod.aime.select-at-login.plist "$app/Contents/Library/LaunchAgents/"
cp -R Resources/{en.lproj,zh-Hans.lproj,AIMEInput.tiff,AIME.icns,aime-focus.zsh,aime-focus.bash,aime-focus.fish,aime-completion.zsh,aime-terminal.zsh} "$app/Contents/Resources/"
catalog="$app/Contents/Resources/TerminalCatalog"
mkdir "$catalog"
cp Resources/TerminalCatalog/{commands.txt,alias-paths.txt,*-LICENSE.txt} "$catalog/"
ln -s "$PWD/Resources/TerminalCatalog" "$stage/TerminalCatalog"
xcrun swiftc -O -parse-as-library "${AIME_SWIFT_FLAGS[@]}" -D AIME_TERMINAL_PACK \
    Sources/TerminalCompletionRules.swift scripts/prepare-terminal.swift -o "$stage/prepare-terminal"
"$stage/prepare-terminal" "$catalog/terminal.bin"
xcrun clang -Os -target arm64-apple-macos27.0 Sources/aime-focus.c -o "$app/Contents/Helpers/aime-focus"
if [[ -n "${AIME_ENGINE_FROM:-}" ]]; then
    cp -R "$engine/Frameworks" "$app/Contents/"
    cp -R "$engine/Resources/"{Rime,Licenses,mlx.metallib} "$app/Contents/Resources/"
    cp Engine/Licenses/Rust.txt "$app/Contents/Resources/Licenses/"
else
    scripts/prepare-engine.sh "$app"
fi
cp LICENSE "$app/Contents/Resources/Licenses/AIME.txt"
# Use the same Rime build and schema IDs for packaged and custom fuzzy layouts.
rime="$app/Contents/Resources/Rime"
frameworks="$app/Contents/Frameworks"
for asset in "$rime"/{vime-800m-q8.safetensors,vime-vocab.json,vime-readings.json,vime-quotes.json} \
    "$frameworks"/{libvime.dylib,libmlx.dylib,libjaccl.dylib,mlx.metallib}; do
    [[ -s "$asset" ]] || { echo "缺少 VimeML 资源 $asset，请运行完整构建。" >&2; exit 1; }
done
for dictionary in ai_pinyin_wanxiang melt_eng radical_pinyin; do
    for asset in schema.yaml table.bin reverse.bin prism.bin; do
        [[ -s "$rime/build/$dictionary.$asset" ]] || { echo "缺少已编译的 $dictionary.$asset。" >&2; exit 1; }
    done
done
python3 -B scripts/prepare-typo-index.py "$rime"
python3 -B scripts/prepare-readings.py "$rime"
python3 -B scripts/prepare-prediction-words.py --pack "$rime"
rm -f "$rime/prediction-words.sqlite3"
xcrun swiftc -O -parse-as-library "${AIME_CORE_FLAGS[@]}" -I Engine/CRime -L "$frameworks" -lrime -lsqlite3 \
    -Xlinker -rpath -Xlinker "$frameworks" Sources/{FuzzySchema,CompiledLexicons,PinyinLexicon,PersonalIndexBridge,AbbreviationBridge,SpellingBridge,Shuangpin,ShuangpinBridge,AIConversion}.swift \
    scripts/{prepare-fuzzy,prepare-lexicons,prepare-domain-mixed}.swift -o "$stage/prepare-fuzzy"
"$stage/prepare-fuzzy" --lexicons "$rime"
bash scripts/pack-fuzzy.sh "$stage" "$AIME_BUILD_ROOT/.build"
# Optimize across Swift files on the per-key path, including the Rust bridge.
xcrun swiftc -O -whole-module-optimization "${AIME_CORE_FLAGS[@]}" \
    -I Engine/CRime -L "$app/Contents/Frameworks" -lrime -lsqlite3 \
    -Xlinker -rpath -Xlinker '@executable_path/../Frameworks' \
    Sources/*.swift -o "$app/Contents/MacOS/AIME"
xcrun swift scripts/publish-build.swift "$app" "$output"
