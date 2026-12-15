#!/bin/bash
# Isolate each Rust module and its real input driver against one signed resource set.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/core-build.sh
suite=typo
case "${1:-}" in
    --typo|--spelling|--shuangpin|--hints|--personal|--personal-typing|--abbr|--rerank|--tokenizer|--ngram|--beam|--terminal|--completion|--preedit)
        suite=${1#--}
        shift ;;
esac
mode=${1:-both}
case "$mode" in --run-only|--build-only|both) ;; *) echo "未知的基准选项 $mode" >&2; exit 2 ;; esac
[[ $# -le 1 ]] || exit 2
app=$(cd "${AIME_BENCH_APP:-dist/AIME.app}" && pwd -P)
fw="$app/Contents/Frameworks"
res="$app/Contents/Resources/Rime"
codesign --verify --deep --strict -R='identifier "io.github.tiancheng92.inputmethod.aime"' "$app"
test -s "$res/typo-words.tsv"
AIME_BUILD_ROOT="$PWD/.build/core-bench/modules"
out=$(aime_build_root "$AIME_BUILD_ROOT")/$suite
mkdir -p "$out"
inputs() {
    printf '%s\n' "$app" "$suite"
    codesign -dvvv "$app" 2>&1 | grep '^CDHash='
    shasum -a 256 Sources/*.swift Engine/AimeCore/{Cargo.toml,Cargo.lock,src/*.rs} Engine/CAimeCore/* Engine/CRime/* \
        scripts/{core-build,benchmark-core}.sh Tests/CoreParity/*.swift Tests/Performance/Core*.swift
}
manifest() {
    inputs
    (cd "$out/bin" && find . -type f -print | LC_ALL=C sort | while IFS= read -r file; do
        shasum -a 256 "$file"
    done)
}
driver() {
    local name=$1
    shift
    xcrun swiftc "${flags[@]}" "$@" -o "$out/bin/$name"
}
compile() {
    aime_prepare_core
    mkdir -p "$out/bin"
    local -a flags lexicon common typing decoder
    flags=(-O -parse-as-library -D AIME_CORE_CHECK "${AIME_CORE_FLAGS[@]}" -lsqlite3 -I Engine/CRime
           -L "$fw" -lrime -Xlinker -rpath -Xlinker "$fw")
    lexicon=(Sources/{PinyinLexicon,PersonalIndexBridge,AbbreviationBridge,CompiledLexicons,SpellingBridge,ShuangpinBridge,AIConversion,Shuangpin}.swift)
    common=("${lexicon[@]}" Sources/{PinyinTypoCorrection,CoreBridge}.swift)
    decoder=(Sources/{NeuralReranker,ZhiyiDecoder}.swift)
    typing=("${common[@]}" "${decoder[@]}" Sources/{PinyinEngine,PinyinCorrectionHints,OfflineInput,InputExpansions,UsageStatistics,FuzzySchema,HintBridge,CandidateReranking}.swift)
    case "$suite" in
        preedit)
            driver probe -whole-module-optimization Sources/CompositionBridge.swift Tests/Performance/CorePreedit.swift ;;
        typo)
            driver probe "${common[@]}" Tests/CoreParity/TypoCases.swift Tests/Performance/CoreTypo.swift
            driver typing "${typing[@]}" Tests/CoreParity/TypoCases.swift Tests/Performance/CoreTyping.swift ;;
        spelling)
            driver probe "${common[@]}" Tests/Performance/CoreSpelling.swift
            driver audit -D AIME_SPELLING_AUDIT "${common[@]}" Tests/CoreParity/SpellingCases.swift Tests/Performance/CoreSpelling.swift ;;
        shuangpin)
            driver probe "${common[@]}" Tests/Performance/CoreShuangpin.swift
            driver audit -D AIME_SHUANGPIN_AUDIT "${common[@]}" Tests/CoreParity/ShuangpinCases.swift Tests/Performance/CoreShuangpin.swift
            driver typing "${typing[@]}" Tests/Performance/CoreShuangpinTyping.swift ;;
        hints)
            driver audit -D AIME_HINTS_AUDIT "${common[@]}" Sources/{PinyinCorrectionHints,HintBridge}.swift Tests/CoreParity/HintCases.swift Tests/Performance/CoreHints.swift
            driver probe -D AIME_HINTS_BENCH "${common[@]}" Sources/{PinyinCorrectionHints,HintBridge}.swift Tests/Performance/CoreHints.swift
            driver typing "${typing[@]}" Tests/Performance/CoreHintsTyping.swift ;;
        personal)
            driver probe "${lexicon[@]}" Tests/CoreParity/PersonalCorpus.swift Tests/Performance/CorePersonal.swift ;;
        personal-typing)
            driver probe -D AIME_PERSONAL_TYPING "${typing[@]}" Tests/CoreParity/PersonalCorpus.swift Tests/Performance/CoreTyping.swift ;;
        abbr)
            driver probe -D AIME_ABBR_BENCH "${typing[@]}" Tests/CoreParity/PersonalCorpus.swift Tests/Performance/CoreAbbreviation.swift ;;
        rerank)
            driver audit -D AIME_RERANK_AUDIT Sources/CandidateReranking.swift Tests/CoreParity/RerankCases.swift Tests/Performance/CoreRerank.swift
            driver probe Sources/CandidateReranking.swift Tests/Performance/CoreRerank.swift
            driver typing "${typing[@]}" Tests/Performance/CoreRerankTyping.swift ;;
        tokenizer|ngram)
            local name=Tokenizer symbol=TOKENIZER
            if [[ "$suite" == ngram ]]; then name=NGram; symbol=NGRAM; fi
            driver audit -D "AIME_${symbol}_AUDIT" -D "AIME_${symbol}_BENCH" Sources/NeuralReranker.swift "Tests/CoreParity/${name}Cases.swift"
            driver probe Sources/NeuralReranker.swift "Tests/Performance/Core${name}.swift"
            driver scoring -D "AIME_${symbol}_BENCH" Sources/NeuralReranker.swift Tests/Performance/CoreTokenizerScoring.swift ;;
        beam)
            driver audit -D AIME_BEAM_AUDIT -D AIME_BEAM_BENCH "${decoder[@]}" Tests/CoreParity/BeamCases.swift Tests/Performance/CoreBeam.swift
            driver probe "${decoder[@]}" Tests/Performance/CoreBeam.swift
            driver scoring "${decoder[@]}" Sources/OfflineInput.swift Tests/Performance/CoreDecoder.swift ;;
        terminal|completion)
            local name=Terminal
            if [[ "$suite" == completion ]]; then name=Completion; fi
            mkdir -p "$out/bin/TerminalCatalog"
            cp "$app/Contents/Resources/TerminalCatalog/"{terminal.bin,commands.txt} "$out/bin/TerminalCatalog/"
            driver probe Sources/TerminalCompletionRules.swift "Tests/Performance/Core${name}.swift" ;;
    esac
}
if [[ "$mode" != --run-only ]]; then
    before=$(inputs)
    compile
    [[ "$before" == "$(inputs)" ]] || { echo '构建期间基准输入发生变化，请重新构建。' >&2; exit 1; }
    manifest > "$out/manifest.sha256"
    if [[ "$mode" == --build-only ]]; then exit 0; fi
fi
manifest | cmp -s - "$out/manifest.sha256" || { echo '请用当前源码和应用重新构建基准。' >&2; exit 1; }
exec python3 -B Tests/Performance/compare_core.py "$out" "$res" "${AIME_BENCH_ROUNDS:-1}"
