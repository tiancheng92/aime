import AppKit
import Carbon

/// The terminal owns its scrollback. Only the line editor can supply an
/// editable range, and only the prompt that supplied it may replace it.
@MainActor
final class TerminalEdits {
    static let shared = TerminalEdits()

    struct Anchor: Equatable {
        let host: pid_t
        let peer: TerminalShell.Peer
        let revision: UInt64
    }

    struct Timeout: LocalizedError {
        var errorDescription: String? { "终端未及时确认操作，请检查当前输入。" }
    }

    private struct Request {
        let id: UInt32
        let anchor: Anchor
        let writing: Bool
        let reply: CheckedContinuation<TerminalEditLine?, Error>
    }

    private let directory: URL
    private let foreground: () -> (pid_t, String)?
    private var socket: TerminalShell?
    private var key: (bundle: String, time: TimeInterval)?
    private(set) var inputGeneration: UInt64 = 0
    private(set) var current: Anchor?
    private var request: Request?
    private var sequence: UInt32 = 0
    private var timeout: Task<Void, Never>?
    private var clickMonitor: Any?

    init(directory: URL = TerminalShell.defaultDirectory, foreground: @escaping () -> (pid_t, String)? = {
        guard let front = NSWorkspace.shared.frontmostApplication, let bundle = front.bundleIdentifier else { return nil }
        return (front.processIdentifier, bundle)
    }) {
        self.directory = directory
        self.foreground = foreground
    }

    // The shell can report focus after prediction has started, even with Tab completion off.
    static var terminalFocused: Bool {
        if AppInputModeSession.terminalFocused { return true }
        guard let prompt = shared.current else { return false }
        return prompt.host == shared.foreground()?.0
    }

    static func forClient(_ client: CompositionTarget) -> TerminalEdits? {
        guard case .system(let host) = client else { return nil }
        if terminalFocused { return shared }
        // Both terminal preferences may be off. Probe outside the key callback,
        // without querying a URL or terminal text.
        guard AXIsProcessTrusted(), let (pid, _) = shared.foreground() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        switch InputFocus.read(app, request: .init(terminal: true)).terminal {
        case .terminal: return shared
        case .windowOnly(let cells):
            return TerminalFocus.probeGrid(host, cells: cells, allowUnconfirmedPTY: true) == true ? shared : nil
        default: return nil
        }
    }

    func setEnabled(_ enabled: Bool) {
        invalidate()
        if enabled && socket == nil {
            socket = TerminalShell(directory: directory, channel: .edit) { [weak self] peer, message in
                let time = ProcessInfo.processInfo.systemUptime
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let message, message.hasPrefix("EDIT\t") {
                        guard !TemporaryPrivacyMode.enabled, !IsSecureEventInputEnabled(),
                              let (pid, bundle) = self.foreground()
                        else { self.invalidate(); return }
                        self.edited(peer, frame: message, at: time, host: pid, bundle: bundle)
                    } else {
                        self.receive(message, from: peer)
                    }
                }
            }
        }
        socket?.setEnabled(enabled)
    }

    func shutdown() {
        invalidate()
        socket?.shutdown()
    }

    /// Keep only the disposition and time of a host key, never its contents.
    /// A prompt opening in another tab is not evidence of keyboard focus.
    func noteInput(in bundle: String?, at time: TimeInterval) {
        guard let bundle else { invalidate(); return }
        inputGeneration &+= 1
        key = (bundle, time)
        current = nil
        failRequest()
    }

    func invalidate() {
        inputGeneration &+= 1
        key = nil
        current = nil
        failRequest()
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor); self.clickMonitor = nil }
    }

    // An action key can reach IMK before ZLE has redrawn the preceding key.
    // Wait only for that key, never for input in a new pane or application.
    func awaitRedraw() async {
        guard let key, current == nil, ProcessInfo.processInfo.systemUptime - key.time < 0.35 else { return }
        let generation = inputGeneration
        for _ in 0..<8 {
            guard !Task.isCancelled, generation == inputGeneration, current == nil else { return }
            try? await Task.sleep(for: .milliseconds(8))
        }
    }

    func edited(_ peer: TerminalShell.Peer, frame: String, at time: TimeInterval, host: pid_t, bundle: String) {
        guard peer.hosts.contains(host), frame.hasPrefix("EDIT\t"),
              let revision = UInt64(frame.dropFirst(5)), revision > 0 else { return }
        if let current {
            guard current.peer == peer, current.host == host, revision > current.revision else {
                invalidate()
                return
            }
        } else {
            guard let key, key.bundle == bundle, time >= key.time, time - key.time < 0.35 else { return }
        }
        key = nil
        failRequest()
        current = Anchor(host: host, peer: peer, revision: revision)
        #if !AIME_ISOLATED_TERMINAL
        if clickMonitor == nil {
            // Some split panes share both the IMK proxy and the AX window.
            clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
                MainActor.assumeIsolated { self?.invalidate() }
            }
        }
        #endif
    }

    private func failRequest(_ message: String = "终端输入已变化，请重新触发。") {
        guard let pending = request else { return }
        request = nil
        timeout?.cancel()
        timeout = nil
        pending.reply.resume(throwing: ShortcutSettingsError(message))
    }

    private func receive(_ frame: String?, from peer: TerminalShell.Peer) {
        guard current?.peer == peer else { return }
        guard let frame, frame != "OUT" else { invalidate(); return }
        guard let pending = request, pending.anchor == current else { return }
        let parts = frame.components(separatedBy: "\t")
        let id = String(pending.id)
        if parts == ["DENY", id] {
            failRequest("终端无法安全读取或替换当前输入。请确认光标位置，避开敏感内容和多行命令。")
            return
        }
        guard parts.count >= 3, parts[2] == id, let revision = UInt64(parts[1]) else { return }
        let line: TerminalEditLine?
        if pending.writing {
            guard parts.count == 3, parts[0] == "DONE", revision == pending.anchor.revision &+ 1 else {
                invalidate()
                return
            }
            current = Anchor(host: pending.anchor.host, peer: peer, revision: revision)
            line = nil
        } else {
            guard parts.count == 5, parts[0] == "TEXT", revision == pending.anchor.revision,
                  let value = TerminalEditLine(left: parts[3], right: parts[4]) else {
                failRequest("无法安全处理这行终端输入，请检查内容和长度。")
                return
            }
            line = value
        }
        request = nil
        timeout?.cancel()
        timeout = nil
        pending.reply.resume(returning: line)
    }

    private func exchange(_ anchor: Anchor, write: String? = nil) async throws -> TerminalEditLine? {
        try Task.checkCancellation()
        guard current == anchor, foreground()?.0 == anchor.host, let socket,
              !TemporaryPrivacyMode.enabled, !IsSecureEventInputEnabled() else {
            throw ShortcutSettingsError("终端输入已变化，请重新触发。")
        }
        failRequest()
        sequence = sequence == .max ? 1 : sequence + 1
        let id = sequence
        let header = "\(anchor.revision)\t\(id)"
        let expires = Int64(Date().timeIntervalSince1970 * 1000) + 450
        let frame = write.map { "WRITE\t\(header)\t\($0)\t\(expires)" } ?? "READ\t\(header)"
        guard frame.utf8.count < 2048 else { throw ShortcutSettingsError("终端输入过长。") }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reply in
                request = Request(id: id, anchor: anchor, writing: write != nil, reply: reply)
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                    guard let self, let pending = request, pending.id == id else { return }
                    request = nil
                    timeout = nil
                    invalidate()
                    pending.reply.resume(throwing: Timeout())
                }
                socket.reply(frame, to: anchor.peer)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.request?.id == id { self?.failRequest() }
            }
        }
    }

    func read(_ anchor: Anchor) async throws -> TerminalEditLine {
        guard let line = try await exchange(anchor), current == anchor else { throw CancellationError() }
        return line
    }

    func replace(_ input: PolishSource, with value: String, on line: TerminalEditLine,
                 at anchor: Anchor) async throws -> (Anchor, TerminalEditLine) {
        let change = try line.replacing(input, with: value)
        _ = try await exchange(anchor, write: "\(change.start)\t\(change.count)\t\(value)")
        guard let current, current.peer == anchor.peer, current.revision == anchor.revision &+ 1 else {
            throw CancellationError()
        }
        return (current, change.line)
    }
}
