#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/core-build.sh
aime_prepare_core
app="$AIME_BUILD_ROOT/dist/AIME.app"
resources="$app/Contents/Resources/Rime"
frameworks="$app/Contents/Frameworks"
[[ -f "$resources/syllables.txt" ]] || { echo "未找到 $app 的资源，请先用相同配置运行 scripts/build.sh。" >&2; exit 1; }
checks=$(mktemp -d)
trap 'rm -rf "$checks"' EXIT
# App-level checks must use a bundle linked with the current header, even if
# Swift test processes would link successfully against a freshly built library.
python3 -B - "$app" <<'PYCORE'
from pathlib import Path
import plistlib
import re
import subprocess
import sys

app = Path(sys.argv[1])
subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True)
for target in (app, app / "Contents/Helpers/aime-focus"):
    signature = subprocess.run(["/usr/bin/codesign", "-dv", "--entitlements", "-", "--xml", target],
                               check=True, capture_output=True)
    if b"(runtime)" not in signature.stderr:
        sys.exit(f"{target.name} 未开启强化运行时。")
    expected = plistlib.loads(Path("Resources/AIME.entitlements").read_bytes()) if target == app else {}
    if (plistlib.loads(signature.stdout) if signature.stdout else {}) != expected:
        sys.exit(f"{target.name} 签名权限不符。")
print("应用和终端助手的强化运行时与签名权限检查通过。")

binary = app / "Contents/MacOS/AIME"
header = Path("Engine/CAimeCore/aime_core.h").read_text()
required = set(re.findall(r"\b(aime_\w+)\(", header))
symbols = subprocess.check_output(["xcrun", "nm", "-gjU", binary], text=True)
linked = set(re.findall(r"^_(aime_\w+)$", symbols, re.MULTILINE))
if not required or required != linked:
    sys.exit(f"应用与 Rust 接口不一致，请重新构建。缺少 {sorted(required-linked)}，多出 {sorted(linked-required)}")
if re.search(rb"AIME_[A-Z]+_BACKEND", binary.read_bytes()):
    sys.exit("应用仍含旧的运行时后端切换开关。")
print(f"Rust 静态链接检查通过，共 {len(linked)} 个接口。")
PYCORE
# A failed precondition should end the check at once; the runtime backtracer can take minutes to symbolicate.
export SWIFT_BACKTRACE=enable=no
cargo test --locked --manifest-path Engine/AimeCore/Cargo.toml --target-dir "$checks/cargo"
bash Tests/ModelDependenciesCheck.sh
bash Tests/BuildInstallCheck.sh
xcrun swiftc -typecheck scripts/install.swift
cat scripts/install.swift Tests/InstallRollbackCheck.swift | xcrun swift -D AIME_INSTALL_CHECK -
flags=(-I Engine/CRime -L "$frameworks" -lrime -Xlinker -rpath -Xlinker "$frameworks")
sources=()
for source in Sources/*.swift; do
    [[ "$source" == Sources/main.swift ]] || sources+=("$source")
done
check() {
    local name=$1
    local compile_flags=("${AIME_CORE_FLAGS[@]}")
    shift
    if [[ "$name" == PinyinEngineCheck ]]; then compile_flags+=(-D AIME_CORE_CHECK -D AIME_HINTS_AUDIT -D AIME_RERANK_AUDIT); fi
    if [[ "$name" == TrialCheck && "${AIME_CANDIDATE_AUDIT:-0}" == 1 ]]; then compile_flags+=(-D AIME_CANDIDATE_AUDIT); fi
    xcrun swiftc "${compile_flags[@]}" "${flags[@]}" "$@" "Tests/$name.swift" -o "$checks/$name"
    # MCPCheck launches dist/AIME.app relative to its working directory.
    # The shell integration fixtures resolve Tests/ from the repository root.
    if [[ "$name" == MCPCheck ]]; then
        (cd "$AIME_BUILD_ROOT" && "$checks/$name" "$resources")
    else
        "$checks/$name" "$resources"
    fi
}
check SettingsCheck Sources/Settings.swift
check CompositionBridgeCheck Sources/CompositionBridge.swift
check ModeSwitchHotKeyCheck Sources/Settings.swift Sources/ModeSwitchHotKey.swift
check GestureCheck Sources/Settings.swift Sources/ShortcutGestureRecognizer.swift Sources/CapsLockMapping.swift
check LoginSelectionCheck Sources/InputSourceSetup.swift
conversion=(Sources/AIConversion.swift Sources/PinyinLexicon.swift Sources/PersonalIndexBridge.swift Sources/AbbreviationBridge.swift Sources/Shuangpin.swift Sources/CompiledLexicons.swift Sources/SpellingBridge.swift Sources/ShuangpinBridge.swift)
check AICheck Sources/AISettings.swift Sources/AIActions.swift Sources/AIService.swift Sources/AITextProtection.swift Sources/UsageStatistics.swift "${conversion[@]}"
speech=(Sources/AISettings.swift Sources/AIHTTP.swift Sources/CloudASR.swift Sources/UsageStatistics.swift)
check CloudASRCheck "${speech[@]}"
check DictationCheck "${speech[@]}" Sources/DictationSession.swift Sources/ModernTranscription.swift Sources/DictationText.swift
if [[ "${AIME_CANDIDATE_AUDIT:-0}" == 1 ]]; then
    mkdir -p "$checks/Performance"
    check Performance/ContextReuse -O Sources/NeuralReranker.swift
    check Performance/DomainSwitch -O "${conversion[@]}"
    check Performance/ResourceUsage -O Tests/CoreParity/PersonalCorpus.swift Sources/UsageStatistics.swift "${conversion[@]}"
fi
# Keep the SQLite reference in the temporary checks directory, outside the signed app.
source Engine/lexicon-sources.conf
base=".build/engine/wanxiang-base-$wanxiang_version.zip"
echo "$wanxiang_base_sha256  $base" | shasum -a 256 -c --status || {
    echo "核对预测词频所需的 $base 缺失或校验失败，请先运行完整构建。" >&2
    exit 1
}
python3 -B - "$base" "$checks" <<'PYWORDS'
from pathlib import Path
import runpy, sys, zipfile

table = Path(sys.argv[2]) / "jichu.dict.yaml"
with zipfile.ZipFile(sys.argv[1]) as archive:
    runpy.run_path("scripts/prepare-wanxiang-dicts.py")["process_table"](archive, "jichu", table, set())
PYWORDS
python3 -B scripts/prepare-prediction-words.py "$checks/jichu.dict.yaml" "$checks/prediction-words.sqlite3"
python3 -B scripts/prepare-prediction-words.py --pack "$checks"
cmp "$checks/prediction-words.bin" "$resources/prediction-words.bin"
resources="$checks" check PredictionWeightsCheck -O Sources/NeuralReranker.swift Sources/ZhiyiDecoder.swift Sources/OfflineInput.swift
check ZhiyiDecoderCheck -O -D AIME_TOKENIZER_AUDIT -D AIME_NGRAM_AUDIT -D AIME_BEAM_AUDIT Tests/CoreParity/BeamCases.swift Tests/CoreParity/TokenizerCases.swift Tests/CoreParity/NGramCases.swift Sources/NeuralReranker.swift Sources/ZhiyiDecoder.swift Sources/OfflineInput.swift
check CompiledLexiconsCheck -O Sources/FuzzySchema.swift "${conversion[@]}"
check PinyinEngineCheck Sources/FuzzySchema.swift Sources/PinyinEngine.swift Sources/PinyinTypoCorrection.swift Sources/CoreBridge.swift Tests/CoreParity/TypoCases.swift Tests/CoreParity/SpellingCases.swift Tests/CoreParity/ShuangpinCases.swift Tests/CoreParity/HintCases.swift Tests/CoreParity/HintBatchCases.swift Tests/CoreParity/RerankCases.swift Sources/CandidateReranking.swift Sources/PinyinCorrectionHints.swift Sources/HintBridge.swift Sources/NeuralReranker.swift Sources/ZhiyiDecoder.swift Sources/InputExpansions.swift Sources/UsageStatistics.swift "${conversion[@]}"
check MCPCheck Sources/MCPServer.swift "${conversion[@]}"
check AppInputModeCheck "${sources[@]}"
check BrowserFocusCheck Sources/InputFocus.swift Sources/TerminalFocus.swift Sources/TerminalShell.swift
check TerminalFocusCheck Sources/TerminalFocus.swift
check TerminalLineReaderCheck Sources/TerminalFocus.swift Sources/TerminalLineReader.swift
python3 -B scripts/terminal-catalog/fig_test.py
test -s "$app/Contents/Resources/TerminalCatalog/terminal.bin"
mkdir -p "$checks/TerminalCatalog"
cp "$app/Contents/Resources/TerminalCatalog/"{terminal.bin,commands.txt} "$checks/TerminalCatalog/"
cp Resources/TerminalCatalog/{path-commands.txt,rules.json} "$checks/TerminalCatalog/"
check TerminalCompletionRulesCheck -O -D AIME_COMPLETION_AUDIT -D AIME_COMPLETION_BENCH Sources/TerminalCompletionRules.swift Tests/CoreParity/CompletionCases.swift
check TerminalCatalogCheck -O -D AIME_TERMINAL_AUDIT -D AIME_TERMINAL_BENCH Sources/TerminalCompletionRules.swift Tests/CoreParity/TerminalCases.swift
check TerminalLocalValuesCheck Sources/TerminalCompletionRules.swift Sources/TerminalLocalValues.swift
check TerminalCompletionCheck "${sources[@]}"
xcrun clang -Os -Wall -Wextra -Werror -target arm64-apple-macos27.0 Sources/aime-focus.c -o "$checks/aime-focus"
check TerminalShellCheck Sources/TerminalShell.swift
python3 -B Tests/TerminalShellCheck.py
python3 -B Tests/TerminalCompletionZshCheck.py
python3 -B Tests/TerminalBashCheck.py
AIME_FOCUS_HELPER="$checks/aime-focus" python3 -B Tests/TerminalFishCheck.py
check UsageStatisticsCheck Tests/MockInputEnvironment.swift Sources/UsageStatistics.swift Sources/EnglishInputCounter.swift Sources/CompositionTarget.swift Sources/InputSourceSetup.swift Sources/Settings.swift
check SettingsWindowCheck "${sources[@]}"
check TrialCheck Tests/MockInputEnvironment.swift "${sources[@]}"
check AIInteractionCheck -D AIME_ISOLATED_TERMINAL Tests/MockInputEnvironment.swift "${sources[@]}"
check DictationInteractionCheck Tests/MockInputEnvironment.swift "${sources[@]}"
if [[ "${1:-}" == --host ]]; then
    check HostCheck -parse-as-library Sources/Settings.swift "${conversion[@]}"
fi
