#!/bin/bash
# Measure the current Rust build. Optionally check an earlier run's saved outputs.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/core-build.sh
mode=${2:-both}
case "$mode" in --build-only|--run-only|--soak|both) ;; *) echo 'Usage: scripts/benchmark-integration.sh [AIME.app [--build-only|--run-only|--soak]]' >&2; exit 2 ;; esac
app=$(cd "${1:-dist/AIME.app}" && pwd -P)
AIME_BUILD_ROOT="$PWD/.build/core-bench/integration/rust"
out=$(aime_build_root "$AIME_BUILD_ROOT")
mkdir -p "$out"
codesign --verify --deep --strict -R='identifier "io.github.tiancheng92.inputmethod.aime"' "$app"
test -f "$app/Contents/Resources/Rime/typo-words.tsv"
test -s "$app/Contents/Resources/TerminalCatalog/terminal.bin"
inputs() {
    printf '%s\n' "$app"
    codesign -dvvv "$app" 2>&1 | grep '^CDHash='
    shasum -a 256 Sources/*.swift Engine/AimeCore/{Cargo.toml,Cargo.lock,src/*.rs} Engine/CAimeCore/* Engine/CRime/* \
        Tests/CoreParity/TypoCases.swift Tests/Performance/Core{Typing,Warm,Decoder,RerankTyping,Soak}.swift \
        scripts/{core-build,benchmark-integration}.sh
}
manifest() {
    inputs
    shasum -a 256 "$out"/{typing,warm,decoder,rank,soak}
}
compile() {
    aime_prepare_core
    local fw="$app/Contents/Frameworks" f
    local -a flags core sources
    flags=(-O -parse-as-library "${AIME_CORE_FLAGS[@]}" -lsqlite3 -I Engine/CRime
           -L "$fw" -lrime -Xlinker -rpath -Xlinker "$fw")
    core=(Sources/{PinyinLexicon,AIConversion,Shuangpin,PinyinTypoCorrection,PinyinEngine,PinyinCorrectionHints,NeuralReranker,ZhiyiDecoder,OfflineInput,InputExpansions,UsageStatistics}.swift
          Sources/{CoreBridge,PersonalIndexBridge,AbbreviationBridge,CompiledLexicons,SpellingBridge,ShuangpinBridge,FuzzySchema,HintBridge,CandidateReranking}.swift)
    xcrun swiftc "${flags[@]}" "${core[@]}" Tests/Performance/CoreSoak.swift -o "$out/soak"
    xcrun swiftc "${flags[@]}" -D AIME_INTEGRATION "${core[@]}" Tests/CoreParity/TypoCases.swift Tests/Performance/CoreTyping.swift -o "$out/typing"
    xcrun swiftc "${flags[@]}" -D AIME_CORE_CHECK "${core[@]}" Tests/Performance/CoreRerankTyping.swift -o "$out/rank"
    xcrun swiftc "${flags[@]}" Sources/{NeuralReranker,ZhiyiDecoder,OfflineInput}.swift Tests/Performance/CoreDecoder.swift -o "$out/decoder"

    # Keep real layout work without taking clicks or raising a visible panel.
    sed -e 's/ignoresMouseEvents = false/ignoresMouseEvents = true/g' -e '/^        super.init(contentRect: .*nonactivatingPanel/ {
        n
        a\
        alphaValue = 0; ignoresMouseEvents = true
    }' Sources/CandidateWindow.swift > "$out/CandidateWindow.swift"
    [[ $(grep -c 'alphaValue = 0; ignoresMouseEvents = true' "$out/CandidateWindow.swift") == 1 ]]
    sources=("$out/CandidateWindow.swift")
    for f in Sources/*.swift; do
        case "$f" in */main.swift|*/CandidateWindow.swift) continue ;; esac
        sources+=("$f")
    done
    xcrun swiftc "${flags[@]}" "${sources[@]}" Tests/Performance/CoreWarm.swift -o "$out/warm"
}
if [[ "$mode" == both || "$mode" == --build-only ]]; then
    before=$(inputs)
    compile
    [[ $(inputs) == "$before" ]] || { echo '测试期间源码或应用发生变化。' >&2; exit 1; }
    manifest > "$out/manifest.sha256"
    if [[ "$mode" == --build-only ]]; then exit 0; fi
fi
manifest | cmp -s - "$out/manifest.sha256" || { echo '请用当前应用和源码重新构建测试。' >&2; exit 1; }
exec python3 -B Tests/Performance/compare_integration.py "$out" "$app" "$mode"
