import AppKit
import Carbon
import InputMethodKit

// The simulated IMK client is the only text source, even in a trusted process.
func AXIsProcessTrusted() -> Bool { false }

final class WarmClient: NSObject, IMKTextInput {
    private(set) var text = ""
    private var selection = NSRange(location: 0, length: 0)
    private var marked = NSRange(location: NSNotFound, length: 0)
    var caret = NSRect.zero
    #if AIME_FRAME_PROBE
    var onMark: ((String) -> Void)?
    #endif

    private func replace(_ string: Any?, _ range: NSRange) -> NSRange {
        let value = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        let target = range.location != NSNotFound ? range : (marked.location != NSNotFound ? marked : selection)
        text = (text as NSString).replacingCharacters(in: target, with: value)
        return NSRange(location: target.location, length: value.utf16.count)
    }

    func insertText(_ string: Any!, replacementRange: NSRange) {
        selection = NSRange(location: NSMaxRange(replace(string, replacementRange)), length: 0)
        marked = NSRange(location: NSNotFound, length: 0)
    }

    func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) {
        let inserted = replace(string, replacementRange)
        #if AIME_FRAME_PROBE
        onMark?(text)
        #endif
        marked = inserted.length == 0 ? NSRange(location: NSNotFound, length: 0) : inserted
        selection = NSRange(location: inserted.location + selectionRange.location, length: selectionRange.length)
    }

    func selectedRange() -> NSRange { selection }
    func markedRange() -> NSRange { marked }
    func length() -> Int { text.utf16.count }
    func string(from range: NSRange, actualRange: NSRangePointer!) -> String! {
        guard range.location >= 0, range.location <= length() else { return nil }
        let actual = NSRange(location: range.location, length: min(range.length, length() - range.location))
        actualRange?.pointee = actual
        return (text as NSString).substring(with: actual)
    }
    func attributedSubstring(from range: NSRange) -> NSAttributedString! {
        guard let value = string(from: range, actualRange: nil) else { return nil }
        return NSAttributedString(string: value)
    }
    func attributes(forCharacterIndex index: Int, lineHeightRectangle rect: UnsafeMutablePointer<NSRect>!) -> [AnyHashable: Any]! {
        rect?.pointee = caret
        return [:]
    }
    func characterIndex(for point: NSPoint, tracking mappingMode: IMKLocationToOffsetMappingMode,
                        inMarkedRange: UnsafeMutablePointer<ObjCBool>!) -> Int { 0 }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer!) -> NSRect { caret }
    func validAttributesForMarkedText() -> [Any]! { [] }
    func overrideKeyboard(withKeyboardNamed name: String!) {}
    func selectMode(_ modeIdentifier: String!) {}
    func supportsUnicode() -> Bool { true }
    func bundleIdentifier() -> String! { "" }
    func windowLevel() -> CGWindowLevel { 0 }
    func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { true }
    func uniqueClientIdentifierString() -> String! { "core-warm" }
}

#if !AIME_FRAME_PROBE
@main @MainActor
private enum CoreWarm {
    static func main() throws {
        precondition(CommandLine.arguments.count == 2 && CommandLine.arguments[1].hasPrefix("/"),
                     "Usage: CoreWarm /absolute/path/to/Resources/Rime")
        let resources = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let files = FileManager.default
        for file in ["build/ai_pinyin_wanxiang.table.bin", "vime-800m-q8.safetensors", "vime-readings.json",
                     "pinyin-readings.sqlite3", "syllables.txt", "typo-words.tsv"] {
            precondition(files.isReadableFile(atPath: resources.appendingPathComponent(file).path), file)
        }
        let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: home) }
        guard setenv("HOME", home.path, 1) == 0, setenv("CFFIXED_USER_HOME", home.path, 1) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        try run(resources: resources, home: home)
    }

    private static func run(resources: URL, home: URL) throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        guard let screen = NSScreen.screens.first else { throw CocoaError(.featureUnsupported) }
        let database = home.appendingPathComponent("settings.sqlite3").standardizedFileURL
        let ai = AISettings(databaseURL: database)
        let engine = PinyinEngine(resources: resources, userDirectory: home.appendingPathComponent("Rime"),
                                  databaseURL: database)
        guard engine.settingsDatabaseURL == database, engine.offlineResources != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let composition = PinyinComposition(engine: engine, settings: ShortcutSettings(databaseURL: database),
                                            aiSettings: ai, service: AIService(settings: ai), actionPasteboard: board)
        let client = WarmClient()
        client.caret = NSRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY, width: 1, height: 20)
        let target = CompositionTarget.system(client)
        let letters = [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F,
                       kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L,
                       kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
                       kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
                       kVK_ANSI_Y, kVK_ANSI_Z]
        func send(_ text: String, _ code: Int, _ modifiers: NSEvent.ModifierFlags = []) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                        windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                                        isARepeat: false, keyCode: UInt16(code))!
            let handled = composition.handle(event, client: target)
            precondition(handled)
        }

        let inputs = ["nihaoshijie", "womenxiazhousan", "Swift", "zongguo"]
        var samples = [UInt64]()
        var menus = [[String]]()
        var states = [(text: String, selection: NSRange, marked: NSRange, annotations: [String?])]()
        samples.reserveCapacity(760)
        states.reserveCapacity(760)
        func round(measuring: Bool) {
            for word in inputs {
                for letter in word {
                    autoreleasepool {
                        let lower = String(letter).lowercased().utf8.first!
                        let start = DispatchTime.now().uptimeNanoseconds
                        send(String(letter), letters[Int(lower - 97)], letter.isUppercase ? .shift : [])
                        if measuring {
                            samples.append(DispatchTime.now().uptimeNanoseconds - start)
                            states.append((client.text, client.selectedRange(), client.markedRange(), engine.candidateAnnotations))
                        } else {
                            // Capture the same rows the host uses, outside the timed pass.
                            menus.append(composition.words)
                        }
                    }
                }
                precondition(client.text == word)
                if !measuring {
                    precondition(NSApp.windows.contains { $0 is CandidateWindow && $0.isVisible },
                                 "Expected a real AppKit candidate window")
                }
                send("\u{1b}", kVK_Escape)
                precondition(client.text.isEmpty && client.markedRange().location == NSNotFound)
                CATransaction.flush()
            }
        }

        var ready = false
        Task { @MainActor in
            await OfflineInput.shared.warmUp(resources: resources)
            ready = true
        }
        while !ready { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        for _ in 0..<2 { round(measuring: false) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        // Process CPU includes Esc and layer submission. Key latencies stop when handle returns.
        let startCPU = clock()
        for _ in 0..<20 { autoreleasepool { round(measuring: true) } }
        let cpu = Double(clock() - startCPU) * 1_000_000 / Double(CLOCKS_PER_SEC)
        let n = samples.count
        precondition(n == 760 && states.count == n)
        #if AIME_CORE_CHECK
        TypoAudit.verify()
        #endif
        let sorted = samples.sorted()
        func percentile(_ p: Int) -> Double { Double(sorted[(n * p - 1) / 100]) / 1_000 }
        let metrics: [String: Any] = [
            "scene": "warm", "n": n, "cpu_us": cpu / Double(n), "cpu_total_ms": cpu / 1_000,
            "p50_us": percentile(50), "p95_us": percentile(95), "p99_us": percentile(99),
            "max_us": Double(sorted[n - 1]) / 1_000, "samples_ns": samples,
            "over_50ms": samples.filter { $0 > 50_000_000 }.count,
            "over_100ms": samples.filter { $0 > 100_000_000 }.count
        ]
        precondition(menus.count == 76 && menus.contains { !$0.isEmpty })
        let checks: [[String: Any]] = menus.map { ["menu": $0] } + states.map { state in
            ["text": state.text, "selection": [state.selection.location, state.selection.length],
             "marked": [state.marked.location, state.marked.length], "annotations": state.annotations]
        }
        let output = try JSONSerialization.data(withJSONObject: ["checks": checks, "metrics": [metrics]],
                                                options: [.sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: output, as: UTF8.self))
    }
}
#endif
