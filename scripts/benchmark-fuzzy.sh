#!/bin/bash
# Isolate the resource change by using one optimized driver with both bundles.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -lt 2 ]]; then
    echo 'Usage: scripts/benchmark-fuzzy.sh /before/AIME.app /after/AIME.app [--verify | --rounds N]' >&2
    exit 2
fi
before="$1"
after="$2"
shift 2
for app in "$before" "$after"; do
    [[ "$app" = /*.app && -d "$app/Contents/Resources/Rime" ]] || exit 2
    /usr/bin/codesign --verify --deep --strict -R='identifier "io.github.tiancheng92.inputmethod.aime"' "$app"
done
old="$before/Contents/Resources/Rime"
new="$after/Contents/Resources/Rime"
if [[ ! -s "$old/fuzzy-version-wanxiang" || ! -d "$new/Fuzzy" ]]; then
    echo "请分别传入旧版和全量预编译模糊音方案的新版。" >&2
    exit 2
fi
source scripts/core-build.sh
AIME_BUILD_ROOT="$PWD/.build/core-bench/compare-fuzzy"
aime_prepare_core
driver="$AIME_BUILD_ROOT/startup"
fw="$after/Contents/Frameworks"
xcrun swiftc -O -parse-as-library "${AIME_CORE_FLAGS[@]}" -I Engine/CRime \
    -L "$fw" -lrime -lsqlite3 -Xlinker -rpath -Xlinker "$fw" \
    Sources/{PinyinEngine,FuzzySchema,CompiledLexicons,SpellingBridge,ShuangpinBridge,PinyinLexicon,Shuangpin,AIConversion,PersonalIndexBridge,AbbreviationBridge}.swift \
    Sources/{PinyinTypoCorrection,CoreBridge,PinyinCorrectionHints,HintBridge,CandidateReranking,NeuralReranker,ZhiyiDecoder,InputExpansions,UsageStatistics}.swift \
    Tests/Performance/FuzzyStartup.swift -o "$driver"
exec python3 -B Tests/Performance/compare_fuzzy.py "$driver" "$old" "$driver" "$new" "$AIME_BUILD_ROOT" "$@"
