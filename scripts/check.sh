#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="$PWD/dist/AIME.app"
resources="$app/Contents/Resources/Rime"
frameworks="$app/Contents/Frameworks"
[[ -f "$resources/syllables.txt" ]] || { echo '请先运行 scripts/build.sh。' >&2; exit 1; }
mkdir -p .build/checks
# A failed precondition should end the check at once; the runtime backtracer can take minutes to symbolicate.
export SWIFT_BACKTRACE=enable=no
bash Tests/ModelDependenciesCheck.sh
xcrun swiftc -typecheck scripts/install.swift
cat scripts/install.swift Tests/InstallRollbackCheck.swift | xcrun swift -D AIME_INSTALL_CHECK -
flags=(-swift-version 6 -target arm64-apple-macos27.0 -I Engine/CRime -L "$frameworks"
       -lrime -Xlinker -rpath -Xlinker "$frameworks")
sources=()
for source in Sources/*.swift; do
    [[ "$source" == Sources/main.swift ]] || sources+=("$source")
done
check() {
    local name=$1
    shift
    xcrun swiftc "${flags[@]}" "$@" "Tests/$name.swift" -o ".build/checks/$name"
    ".build/checks/$name" "$resources"
}
check SettingsCheck Sources/Settings.swift
check ModeSwitchHotKeyCheck Sources/Settings.swift Sources/ModeSwitchHotKey.swift
check GestureCheck Sources/Settings.swift Sources/ShortcutGestureRecognizer.swift Sources/CapsLockMapping.swift
check LoginSelectionCheck Sources/InputSourceSetup.swift
conversion=(Sources/AIConversion.swift Sources/PinyinLexicon.swift Sources/Shuangpin.swift)
check AICheck Sources/AISettings.swift Sources/AIActions.swift Sources/AIService.swift Sources/AITextProtection.swift Sources/UsageStatistics.swift "${conversion[@]}"
speech=(Sources/AISettings.swift Sources/AIHTTP.swift Sources/CloudASR.swift Sources/UsageStatistics.swift)
check CloudASRCheck "${speech[@]}"
check DictationCheck "${speech[@]}" Sources/DictationSession.swift Sources/ModernTranscription.swift Sources/DictationText.swift
check ZhiyiDecoderCheck -O Sources/NeuralReranker.swift Sources/ZhiyiDecoder.swift Sources/OfflineInput.swift
check PinyinEngineCheck Sources/PinyinEngine.swift Sources/PinyinTypoCorrection.swift Sources/PinyinCorrectionHints.swift Sources/NeuralReranker.swift Sources/ZhiyiDecoder.swift Sources/InputExpansions.swift Sources/UsageStatistics.swift "${conversion[@]}"
check MCPCheck Sources/MCPServer.swift "${conversion[@]}"
check AppInputModeCheck "${sources[@]}"
check BrowserFocusCheck Sources/InputFocus.swift Sources/TerminalFocus.swift Sources/TerminalShell.swift
check TerminalFocusCheck Sources/TerminalFocus.swift
check TerminalLineReaderCheck Sources/TerminalFocus.swift Sources/TerminalLineReader.swift
python3 -B scripts/terminal-catalog/fig_test.py
cp -R Resources/TerminalCatalog .build/checks/
check TerminalCompletionRulesCheck Sources/TerminalCompletionRules.swift
check TerminalCatalogCheck Sources/TerminalCompletionRules.swift
check TerminalLocalValuesCheck Sources/TerminalCompletionRules.swift Sources/TerminalLocalValues.swift
check TerminalCompletionCheck "${sources[@]}"
xcrun clang -Os -Wall -Wextra -Werror -target arm64-apple-macos27.0 Sources/aime-focus.c -o .build/checks/aime-focus
check TerminalShellCheck Sources/TerminalShell.swift
python3 -B Tests/TerminalShellCheck.py
python3 -B Tests/TerminalCompletionZshCheck.py
python3 -B Tests/TerminalBashCheck.py
python3 -B Tests/TerminalFishCheck.py
check UsageStatisticsCheck Tests/MockInputEnvironment.swift Sources/UsageStatistics.swift Sources/EnglishInputCounter.swift Sources/CompositionTarget.swift Sources/InputSourceSetup.swift Sources/Settings.swift
check SettingsWindowCheck "${sources[@]}"
check TrialCheck Tests/MockInputEnvironment.swift "${sources[@]}"
check AIInteractionCheck Tests/MockInputEnvironment.swift "${sources[@]}"
check DictationInteractionCheck Tests/MockInputEnvironment.swift "${sources[@]}"
if [[ "${1:-}" == --host ]]; then
    check HostCheck -parse-as-library Sources/Settings.swift "${conversion[@]}"
fi
