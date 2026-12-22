import AppKit
import Carbon
import CoreMedia
import ScreenCaptureKit
import Synchronization
import WebKit

// Only the two fixture PIDs are included in the stream. No screenshots are
// saved. Do not fall back to recording the desktop if either PID is missing.
private struct Frame {
    let time: Double
    let luma: [UInt8]
}

private final class Frames: NSObject, SCStreamOutput, @unchecked Sendable {
    static let width = 580, height = 210
    private let values = Mutex<[Frame]>([])

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let image = sample.imageBuffer,
              CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetWidth(image) == Self.width, CVPixelBufferGetHeight(image) == Self.height,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let pixels = CVPixelBufferGetBaseAddress(image) else { return }
        var bytes = [UInt8](repeating: 0, count: Self.width * Self.height)
        for y in 0..<Self.height {
            let row = pixels.advanced(by: y * CVPixelBufferGetBytesPerRow(image)).assumingMemoryBound(to: UInt8.self)
            for x in 0..<Self.width { bytes[y * Self.width + x] = row[x * 4 + 1] }
        }
        let frame = Frame(time: sample.presentationTimeStamp.seconds, luma: bytes)
        values.withLock {
            if $0.count >= 64 { $0.removeFirst(32) }
            $0.append(frame)
        }
    }

    func next() -> [Frame] {
        values.withLock { frames in
            let result = frames
            if let last = frames.last { frames = [last] }
            return result
        }
    }
}

private struct ProbeError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private final class ProbeWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

@main @MainActor
private enum FrameProbe {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.appearance = NSAppearance(named: .aqua)
        Task { @MainActor in
            do {
                if CommandLine.arguments[1] == "--renderer" { try await render() }
                else { try await run() }
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("FrameProbe: \(error)\n".utf8))
                exit(1)
            }
        }
        app.run()
    }

    private static func render() async throws {
        let args = CommandLine.arguments
        let resources = URL(fileURLWithPath: args[2])
        // Foundation can ignore the script's TMPDIR on macOS. Never share a test lexicon across runs.
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: home) }
        let db = home.appendingPathComponent("settings.sqlite3")
        let engine = PinyinEngine(resources: resources, userDirectory: home.appendingPathComponent("Rime"),
                                  databaseURL: db, backgroundLearning: true)
        let ai = AISettings(databaseURL: db)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let controller = PinyinComposition(engine: engine, settings: ShortcutSettings(databaseURL: db),
                                           aiSettings: ai, service: AIService(settings: ai), actionPasteboard: board)
        let client = WarmClient()
        client.caret = CGRect(x: Double(args[3])!, y: Double(args[4])!, width: 1, height: 30)
        client.onMark = { value in FileHandle.standardOutput.write(Data("m\(value)\n".utf8)) }
        let target = CompositionTarget.system(client)
        func send(_ key: Int, _ char: String) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                        windowNumber: 0, context: nil, characters: char, charactersIgnoringModifiers: char,
                                        isARepeat: false, keyCode: UInt16(key))!
            _ = controller.handle(event, client: target)
        }
        // Keep an innocuous window around so SCShareableContent can resolve
        // the renderer's PID before the strip is ordered on screen.
        let marker = NSPanel(contentRect: NSRect(x: client.caret.minX, y: client.caret.minY, width: 2, height: 2),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        marker.ignoresMouseEvents = true
        marker.orderFrontRegardless()
        defer { marker.orderOut(nil) }
        #if AIME_PREPARE_PANEL
        controller.preparePanel()
        #endif
        await OfflineInput.shared.warmUp(resources: resources)
        FileHandle.standardOutput.write(Data("ready\n".utf8))
        while let line = await Task.detached(operation: { readLine() }).value {
            switch line {
            case "n": send(kVK_ANSI_N, "n")
            case "i": send(kVK_ANSI_I, "i")
            case "back": send(kVK_Delete, "\u{7f}")
            case "esc": send(kVK_Escape, "\u{1b}")
            default: return
            }
            FileHandle.standardOutput.write(Data("d\(client.text)\n".utf8))
        }
    }

    private static func read(_ pipe: Pipe) async throws -> String {
        try await Task.detached {
            var row = Data()
            while row.count < 64 {
                guard let byte = try pipe.fileHandleForReading.read(upToCount: 1)?.first else {
                    throw ProbeError("renderer disconnected")
                }
                if byte == 10 { return String(decoding: row, as: UTF8.self) }
                row.append(byte)
            }
            throw ProbeError("unexpected renderer output")
        }.value
    }

    /// Optional live mode. Do not select an input source, enable permissions,
    /// send system-wide events, or continue typing if the test field loses focus.
    private static func post(_ key: String, to editor: NSView, in window: NSWindow) throws {
        guard NSApp.isActive, window.isKeyWindow, let view = window.firstResponder as? NSView,
              view === editor || view.isDescendant(of: editor),
              let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let prop = TISGetInputSourceProperty(current, kTISPropertyInputSourceID),
              Unmanaged<CFString>.fromOpaque(prop).takeUnretainedValue() as String == "io.github.tiancheng92.inputmethod.aime.main",
              let code = ["n": kVK_ANSI_N, "i": kVK_ANSI_I, "back": kVK_Delete, "esc": kVK_Escape][key]
        else { throw ProbeError("test field or selected AIME input source changed") }
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down) else {
                throw ProbeError("cannot synthesize test event")
            }
            event.flags = []
            event.postToPid(getpid())
        }
    }

    private static func run() async throws {
        guard CGPreflightScreenCaptureAccess(), let screen = NSScreen.screens.first else {
            throw ProbeError("requires an unlocked desktop and existing screen capture permission")
        }
        let width = Frames.width, height = Frames.height
        let rect = CGRect(x: floor(screen.frame.midX) - 290, y: floor(screen.frame.midY) - 105,
                          width: CGFloat(width), height: CGFloat(height))
        let live = CommandLine.arguments.contains("--installed")
        let win = ProbeWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        win.backgroundColor = .white
        win.ignoresMouseEvents = true
        win.hasShadow = false
        win.orderFrontRegardless()
        defer { win.orderOut(nil) }
        let request = Pipe(), result = Pipe(), child = Process()
        let rendererPID: pid_t
        let previous = NSWorkspace.shared.frontmostApplication
        defer {
            if live, NSApp.isActive { previous?.activate(options: []) }
            if child.isRunning { try? request.fileHandleForWriting.close(); child.waitUntilExit() }
        }
        if live {
            let installed = NSRunningApplication.runningApplications(withBundleIdentifier: "io.github.tiancheng92.inputmethod.aime")
            guard installed.count == 1, let active = installed.first else {
                throw ProbeError("expected exactly one running AIME input method")
            }
            rendererPID = active.processIdentifier
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
        } else {
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["--renderer", CommandLine.arguments[1], String(Double(rect.minX + 44)), String(Double(rect.maxY - 72))]
            child.standardInput = request
            child.standardOutput = result
            try child.run()
            guard try await read(result) == "ready" else { throw ProbeError("renderer startup") }
            rendererPID = child.processIdentifier
        }
        let available = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        let apps = available.applications.filter { $0.processID == rendererPID || $0.processID == getpid() }
        guard let display = available.displays.first(where: { $0.displayID == CGMainDisplayID() }),
              Set(apps.map(\.processID)).count == 2 else { throw ProbeError("fixture applications unavailable") }
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.sourceRect = CGRect(x: rect.minX, y: screen.frame.maxY - rect.maxY, width: CGFloat(width), height: CGFloat(height))
        config.showsCursor = false
        config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        let filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        let frames = Frames()
        try stream.addStreamOutput(frames, type: .screen, sampleHandlerQueue: DispatchQueue(label: "aime.fixture"))
        try await stream.startCapture()
        do {
            for kind in ["native", "web"] {
                let text = NSTextView(frame: CGRect(x: 40, y: 141, width: 310, height: 45))
                text.font = .systemFont(ofSize: 24)
                text.textColor = .black
                text.backgroundColor = .white
                let config = WKWebViewConfiguration()
                config.websiteDataStore = .nonPersistent()
                let web = WKWebView(frame: text.frame, configuration: config)
                if kind == "web" {
                    win.contentView?.subviews = [web]
                    web.loadHTMLString("<style>*{margin:0;border:0;color:black;background:white;font:24px system-ui}</style><textarea id='t'></textarea>", baseURL: nil)
                    for _ in 0..<250 where web.isLoading { try await Task.sleep(for: .milliseconds(20)) }
                    guard !web.isLoading else { throw ProbeError("web fixture timed out") }
                    if live {
                        win.makeFirstResponder(web)
                        _ = try await web.evaluateJavaScript("document.getElementById('t').focus()")
                    }
                } else {
                    win.contentView?.subviews = [text]
                    if live { win.makeFirstResponder(text) }
                }
                try await Task.sleep(for: .milliseconds(350))
                let rounds = Int(ProcessInfo.processInfo.environment["AIME_FRAME_ROUNDS"] ?? "") ?? 8
                for i in 0..<max(1, min(100, rounds)) {
                    for (key, expected) in [("n", "n"), ("i", "ni"), ("back", "n"), ("esc", "")] {
                        let initial = frames.next().last
                        let start = CACurrentMediaTime()
                        var marked: Double?
                        if live {
                            try post(key, to: kind == "web" ? web : text, in: win)
                        } else {
                            request.fileHandleForWriting.write(Data((key + "\n").utf8))
                            var msg = try await read(result)
                            marked = CACurrentMediaTime()
                            guard msg == "m" + expected || msg == "d" + expected else {
                                throw ProbeError("unexpected preedit: \(msg)")
                            }
                            if kind == "web" {
                                _ = try await web.evaluateJavaScript("document.getElementById('t').value='\(expected)'")
                            } else {
                                text.setMarkedText(expected, selectedRange: NSRange(location: expected.count, length: 0),
                                                   replacementRange: NSRange(location: 0, length: text.string.utf16.count))
                            }
                            if msg.first == "m" { msg = try await read(result) }
                            guard msg == "d" + expected else { throw ProbeError("unexpected result: \(msg)") }
                        }
                        try await Task.sleep(for: .milliseconds(key == "esc" ? 230 : 175))
                        let samples = frames.next().filter { $0.time >= start && $0.time - start < 0.22 }
                        if live {
                            let value: String?
                            if kind == "web" { value = try await web.evaluateJavaScript("document.getElementById('t').value") as? String }
                            else { value = text.string }
                            guard value == expected else { throw ProbeError("unexpected live preedit, check Chinese mode") }
                        }
                        guard key != "esc" else { continue }
                        guard let initial, let last = samples.last else { throw ProbeError("missing display frames") }
                        let line = onset(initial, last, samples, region: 16..<67, surface: false)
                        let chars = onset(initial, last, samples, region: 78..<192, surface: false)
                        let fill = key == "n" ? onset(initial, last, samples, region: 78..<192, surface: true) : nil
                        func ms(_ time: Double?) -> String { time.map { String(format: "%.3f", ($0 - start) * 1000) } ?? "-" }
                        print(kind, i, key, ms(marked), ms(line), ms(chars), ms(fill), samples.count)
                    }
                }
            }
        } catch { try? await stream.stopCapture(); throw error }
        try await stream.stopCapture()
    }

    // Compare only pixels that actually changed. Use high contrast for glyphs,
    // and the lower-contrast surface independently for a strip opening.
    private static func onset(_ first: Frame, _ last: Frame, _ frames: [Frame], region: Range<Int>, surface: Bool) -> Double? {
        let range = (region.lowerBound * Frames.width)..<(region.upperBound * Frames.width)
        let indices = range.filter { i in
            let delta = abs(Int(last.luma[i]) - Int(first.luma[i]))
            return surface ? (15...85).contains(delta) : delta >= 115
        }
        guard indices.count >= (surface ? 80 : 6) else { return nil }
        let goal = indices.reduce(0) { $0 + abs(Int(last.luma[$1]) - Int(first.luma[$1])) }
        for frame in frames {
            let remaining = indices.reduce(0) { $0 + abs(Int(last.luma[$1]) - Int(frame.luma[$1])) }
            if Double(remaining) <= Double(goal) * (surface ? 0.15 : 0.80) { return frame.time }
        }
        return nil
    }
}
