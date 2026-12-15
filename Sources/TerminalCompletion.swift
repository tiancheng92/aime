import AppKit
import Carbon
import OSLog

/// One prompt per socket. ZLE offsets count Unicode scalars, not UTF-16 units.
enum TerminalCompletionFrame: Equatable, Sendable {
    struct Edit: Equatable, Sendable {
        enum PathOffer: String, Sendable {
            case contextual = "PATHS", files = "FILES", directories = "DIRS", bare = "BARE"
            var fallback: String? {
                switch self {
                case .files: return "files"
                case .directories: return "directories"
                default: return nil
                }
            }
        }
        enum Kind: String, Sendable {
            case legacy = "LINE", edit = "EDIT", open = "OPEN", filter = "FILTER"
        }
        let kind: Kind
        let revision: UInt64
        let directory: String
        let before: String
        let after: String
        let alternateKey: Bool
        let pathOffer: PathOffer?
        let offersArguments: Bool

        // Determined on the socket queue once per revision. Repeated key
        // observations and panel redraws need no further suffix scans.
        let selectable: Bool

        func request() -> TerminalCompletionRules.Request {
            .init(beforeCursor: before, afterCursor: after,
                  offerPaths: pathOffer != nil && selectable, fallback: pathOffer?.fallback)
        }

        func reply(for item: TerminalCompletionRules.Item, local: TerminalCompletionRules.LocalValues,
                   optionPage: Bool = false) -> String? {
            guard selectable else { return nil }
            let suffix: String
            if optionPage {
                guard after.isEmpty, item.value.hasPrefix("-"),
                      TerminalCompletionRules.optionMenu(beforeCursor: before).hasSuggestion(item)
                else { return nil }
                suffix = item.value
            } else {
                guard let tail = TerminalCompletionRules.suffix(for: item, beforeCursor: before,
                                                               afterCursor: after, local: local) else { return nil }
                suffix = tail
            }
            guard TerminalCompletionRules.validSuffix(suffix) else { return nil }
            let position = before.unicodeScalars.count
            return "APPLY\t\(revision)\t\(position)\t\(position)\t\(suffix)"
        }
    }

    case line(Edit), files(UInt64, [String]), arguments(UInt64, [TerminalCompletionRules.Item])
    case hide(UInt64), next(UInt64), previous(UInt64), page(UInt64), accept(UInt64)

    init?(_ raw: String) {
        guard raw.utf8.count <= 2048 else { return nil }
        // Tabs always delimit whole graphemes. Split on their UTF-8 byte and
        // bound invalid frames at one field beyond the largest ARGS packet.
        let fields = raw.utf8.split(separator: 9, maxSplits: 130, omittingEmptySubsequences: false)
            .map { raw[$0.startIndex..<$0.endIndex] }
        guard fields.count >= 2, let revision = UInt64(fields[1]), revision > 0 else { return nil }
        switch (fields[0], fields.count) {
        case ("HIDE", 2): self = .hide(revision)
        case ("NEXT", 2): self = .next(revision)
        case ("PREV", 2): self = .previous(revision)
        case ("PAGE", 2): self = .page(revision)
        case ("ACCEPT", 2): self = .accept(revision)
        case ("ARGS", 2...130):
            guard fields.count.isMultiple(of: 2) else { return nil }
            var rows = [TerminalCompletionRules.Item]()
            rows.reserveCapacity((fields.count - 2) / 2)
            for i in stride(from: 2, to: fields.count, by: 2) {
                let word = fields[i], detail = fields[i + 1]
                guard !word.isEmpty, word.utf8.count <= 128, word != "-", word != "--",
                      word.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                          (48...57).contains($0) || "-_.+=".utf8.contains($0) }),
                      detail.count <= 96, detail.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
                rows.append(.init(value: String(word), detail: String(detail)))
            }
            self = .arguments(revision, rows)
        case ("FILES", 2...66):
            let names = fields.dropFirst(2)
            guard names.allSatisfy({ name in
                let leaf = name.hasSuffix("/") ? name.dropLast() : name
                return !leaf.isEmpty && leaf != "." && leaf != ".." && !leaf.contains("/") &&
                    leaf.rangeOfCharacter(from: .controlCharacters) == nil
            }) else { return nil }
            self = .files(revision, names.map(String.init))
        case (_, 5), ("LINE", 6), ("OPEN", 6...7), ("FILTER", 6...7):
            guard let kind = Edit.Kind(rawValue: String(fields[0])) else { return nil }
            let offer = fields.count >= 6 ? Edit.PathOffer(rawValue: String(fields[5])) : nil
            guard fields.count == 5 || (kind == .legacy ? fields[5] == "SEMICOLON" : offer != nil),
                  fields.count < 7 || fields[6] == "ZSH" else { return nil }
            let line = fields[4].unicodeScalars
            guard let offset = Int(fields[2]), offset >= 0, offset <= fields[4].utf8.count,
                  let cut = line.index(line.startIndex, offsetBy: offset, limitedBy: line.endIndex),
                  fields[3].hasPrefix("/"), fields[3].rangeOfCharacter(from: .controlCharacters) == nil,
                  fields[4].rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            let before = String(line[..<cut]), after = String(line[cut...])
            let selectable = after.isEmpty || (kind != .legacy &&
                TerminalCompletionRules.canInsert(beforeCursor: before, afterCursor: after))
            self = .line(Edit(kind: kind, revision: revision, directory: String(fields[3]),
                              before: before, after: after,
                              alternateKey: fields.count == 6 && kind == .legacy,
                              pathOffer: offer, offersArguments: fields.count == 7, selectable: selectable))
        default: return nil
        }
    }
}

@MainActor
final class TerminalCompletion {
    typealias Rules = TerminalCompletionRules
    // Navigation still validates the active field on each action. Only a new
    // edit or its delayed cursor correction needs geometry from the client.
    struct Placement {
        let isCurrent: () -> Bool
        let measure: () -> (NSRect, Int)
    }
    static let shared = TerminalCompletion()
    private var settings = PinyinLexicon.TerminalCompletionSettings()
    private var panel: TerminalCompletionPanel?
    private var service: TerminalShell?
    private var placement: Placement?
    private var menuAnchor: (caret: NSRect, level: Int)?
    private var host: pid_t?
    private var peer: TerminalShell.Peer?
    private var edit: TerminalCompletionFrame.Edit?
    var isEditing: Bool {
        guard peer != nil, let edit, edit.selectable else { return false }
        return menuAnchor != nil || edit.kind == .open || edit.kind == .filter
    }
    private enum PathMenu { case inactive, requested, visible, options }
    private var pathMenu = PathMenu.inactive
    private enum ArgumentRequest { case open(Rules.Request), filter }
    private var awaitingArguments: ArgumentRequest?
    private var arguments = [Rules.Item]()
    private var otherChoices = Rules.Menu(items: [])
    private var otherIndex = 0
    private var choices = Rules.Menu(items: [])
    private var local = Rules.LocalValues()
    private var localSnapshot: TerminalLocalValues.Snapshot?

    // Measure explicit Tab only, starting on the socket queue. The log never
    // contains a command, directory, candidate, host name or typed character.
    private static let timing = Logger(subsystem: "io.github.tiancheng92.inputmethod.aime", category: "terminal-tab")
    private var opened: TimeInterval?
    private func trace(_ stage: String, finished: Bool = false) {
        guard let start = opened else { return }
        let elapsed = Int((now - start) * 1_000_000)
        Self.timing.debug("Tab \(stage, privacy: .public) \(elapsed, privacy: .public) us")
        if finished { opened = nil }
    }
    private var index = 0
    private var generation: UInt64 = 0
    private var started: TimeInterval = 0
    private var lastInput: TimeInterval = 0
    private var pending: Task<Void, Never>?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private let directory: URL

    init(directory: URL = TerminalShell.defaultDirectory) { self.directory = directory }

    func configure(_ options: PinyinLexicon.TerminalCompletionSettings) {
        guard settings != options else { return }
        cancel()
        settings = options
        guard options.enabled else {
            service?.setEnabled(false)
            return
        }
        if service == nil {
            let socket = TerminalShell(directory: directory) { [weak self] peer, raw in
                let time = ProcessInfo.processInfo.systemUptime
                let frame = raw.flatMap(TerminalCompletionFrame.init)
                DispatchQueue.main.async { self?.receive(peer, frame, at: time) }
            }
            service = socket
        }
        service?.setEnabled(true, automatic: options.trigger == .automatic)
    }

    func shutdown() {
        service?.shutdown()
        configure(.init())
    }

    // Keep the menu for the active edit. Idle time and pointer activity alone
    // do not end the edit. Focus loss and invalidation still cancel it.
    func cancel(animated: Bool = false) {
        guard host != nil || peer != nil || pending != nil || panel?.isVisible == true else { return }
        if let peer, let edit, edit.kind != .legacy {
            service?.reply("CLOSE\t\(edit.revision)", to: peer)
        }
        trace("closed", finished: true)
        localSnapshot = nil
        generation &+= 1
        pending?.cancel()
        pending = nil
        if panel?.isVisible == true { panel?.dismiss(animated: animated) }
        host = nil
        placement = nil
        menuAnchor = nil
        peer = nil
        edit = nil
        pathMenu = .inactive
        awaitingArguments = nil
        arguments = []
        otherChoices = Rules.Menu(items: [])
        otherIndex = 0
        choices = Rules.Menu(items: [])
        local = .init()
        index = 0
    }

    // Observe only the disposition of a key. Never build a command by logging
    // keystrokes, or consume navigation/Tab/Enter on behalf of a terminal.
    func observe(_ event: NSEvent, pid: pid_t, placement: Placement) {
        guard settings.enabled else { return }
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        // In manual mode only ZLE can start a menu. A second Tab or arrow
        // may reach IMK before the first OPEN has run on the main queue.
        if settings.trigger == .tab, pid == host, peer == nil, mods.isEmpty,
           ![kVK_Escape, kVK_PageUp, kVK_PageDown].contains(Int(event.keyCode)) {
            self.placement = placement
            return
        }
        if peer != nil, pid == host, let edit {
            if edit.kind != .legacy, mods.isEmpty, edit.selectable,
               panel?.isPresenting == true || edit.kind == .filter || edit.kind == .open {
                // Keep selection while the shell processes navigation and
                // filtering. It owns these keys and may bypass IMK entirely.
                self.placement = placement
                // A later IMK key can overtake an earlier ZLE frame on the
                // main queue. Keep the session cutoff fixed until cancellation.
                lastInput = now
                return
            }
            // Terminals may handle Ctrl-X locally and only deliver the second
            // key to IMK. ZLE distinguishes a chord from ordinary punctuation:
            // NEXT / ACCEPT keep this revision, LINE / HIDE supersede it.
            if edit.kind == .legacy && mods == .control && event.keyCode == kVK_ANSI_X { return }
            let accept = edit.alternateKey ? kVK_ANSI_Semicolon : kVK_ANSI_Period
            if edit.kind == .legacy && mods.isEmpty && (event.keyCode == kVK_ANSI_Comma || event.keyCode == accept) {
                lastInput = now
                self.placement = placement
                return
            }
        }
        cancel()
        guard mods.isEmpty, ![kVK_Escape, kVK_Return, kVK_ANSI_KeypadEnter, kVK_PageUp, kVK_PageDown]
            .contains(Int(event.keyCode)) else { return }
        begin(pid: pid, placement: placement)
    }

    private func begin(pid: pid_t, placement: Placement) {
        host = pid
        started = now
        lastInput = started
        self.placement = placement
        guard settings.trigger == .automatic else { return }
        let ticket = generation
        // Some AX clients cache their visible text for half a second. Debounce
        // after the last key and never issue AX requests in an IMK callback.
        pending = Task { [weak self] in
            for delay in [560, 240] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard self?.generation == ticket else { return }
                let menu = await Task.detached(priority: .userInitiated) { () -> Rules.Menu in
                    guard let line = TerminalLineReader.read(pid: pid) else { return Rules.Menu(items: []) }
                    return Rules.Request(beforeCursor: line.beforeCursor, afterCursor: line.afterCursor).menu()
                }.value
                guard let self, generation == ticket, peer == nil, !Task.isCancelled else { return }
                choices = menu
                if !choices.isEmpty {
                    guard let placement = self.placement, placement.isCurrent() else { cancel(); return }
                    let anchor = placement.measure()
                    guard generation == ticket, peer == nil, !Task.isCancelled else { return }
                    display(at: anchor)
                    return
                }
            }
        }
    }

    private func receive(_ sender: TerminalShell.Peer, _ frame: TerminalCompletionFrame?, at time: TimeInterval) {
        guard settings.enabled else { return }
        func close(_ revision: UInt64) { service?.reply("CLOSE\t\(revision)", to: sender) }

        // A terminal may send Tab directly to its PTY, including after a long
        // pause. Revalidate the active IMK client without relying on a key log.
        if case .line(let line) = frame, line.kind == .open, host == nil,
           let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier, sender.hosts.contains(pid),
           let current = InputController.terminalPlacement(for: pid) {
            host = pid
            placement = current
            started = time
            lastInput = time
        }
        guard let host, sender.hosts.contains(host), time >= started else {
            if case .line(let line) = frame, line.kind == .open || line.kind == .filter { close(line.revision) }
            return
        }
        switch frame {
        case .line(let line):
            // OPEN is an explicit Tab in ZLE. Ordinary edits may only follow
            // recent input in this host, never another pane's selection.
            guard peer == nil || peer == sender, (edit?.revision ?? 0) < line.revision,
                  !IsSecureEventInputEnabled() else {
                if line.kind != .legacy { close(line.revision) }
                return
            }
            pending?.cancel()
            let explicit = line.kind == .open
            let filtering = line.kind == .filter && peer == sender && edit != nil
            guard explicit || filtering || (settings.trigger == .automatic && time - lastInput < 1),
                  !explicit || line.selectable else {
                if line.kind == .filter || explicit { close(line.revision) }
                return
            }
            trace("superseded", finished: true)
            if !filtering { localSnapshot = nil }
            if explicit {
                opened = time
                trace("received")
            }
            peer = sender
            edit = line
            menuAnchor = nil
            pathMenu = .inactive
            otherChoices = Rules.Menu(items: [])
            otherIndex = 0
            index = 0
            choices = Rules.Menu(items: [])
            local = .init()
            // Keep the visible window in place while replacing its rows.
            // Selection stays disarmed until SHOW for this exact revision.
            if !filtering, panel?.isPresenting == true { panel?.dismiss() }
            arguments = []
            awaitingArguments = nil
            // Only the active terminal may run a completer. Ordinary typing
            // has no capability, and FILTER only searches the shell's cache.
            if line.offersArguments {
                guard explicit || filtering, line.selectable else { cancel(); return }
                // FILTER comes with an immediate ARGS from the shell's cache.
                if filtering {
                    guard placement?.isCurrent() == true else { cancel(); return }
                    awaitingArguments = .filter
                    return
                }
            }
            prepare(line, from: sender)
        case .arguments(let revision, let rows):
            guard peer == sender, let edit, edit.revision == revision, let request = awaitingArguments else { return }
            guard !IsSecureEventInputEnabled() else { cancel(); return }
            awaitingArguments = nil
            trace("arguments")
            arguments = rows
            switch request {
            case .open(let parsed): complete(edit, from: sender, request: parsed)
            case .filter: prepare(edit, from: sender)
            }
        case .files(let revision, let names):
            guard peer == sender, let edit, edit.revision == revision, pathMenu == .requested else { return }
            guard !IsSecureEventInputEnabled() else { cancel(); return }
            trace("files")
            pathMenu = .visible
            choices = Rules.Menu(items: names.map { Rules.Item(value: $0, detail: $0.hasSuffix("/") ? "目录" : "文件") })
            otherChoices = Rules.optionMenu(beforeCursor: edit.before, arguments: arguments)
            if choices.isEmpty {
                choices = otherChoices
                otherChoices = Rules.Menu(items: [])
                pathMenu = .options
            }
            show(edit, to: sender)
        case .next(let revision), .previous(let revision), .page(let revision), .accept(let revision):
            guard peer == sender, let edit, revision == edit.revision, edit.selectable,
                  let menuAnchor, panel?.isPresenting == true, choices.indices.contains(index),
                  !IsSecureEventInputEnabled(), placement?.isCurrent() == true else {
                if peer == sender && edit?.revision == revision { cancel() }
                else { close(revision) }
                return
            }
            if case .page = frame {
                guard !otherChoices.isEmpty else { return }
                swap(&choices, &otherChoices)
                swap(&index, &otherIndex)
                pathMenu = pathMenu == .visible ? .options : .visible
                display(at: menuAnchor)
            } else if case .accept = frame {
                if pathMenu == .visible {
                    // Only ZLE owns the actual suffix and shell quoting.
                    service?.reply("PICK\t\(revision)\t\(index + 1)", to: sender)
                    if choices[index].value.hasSuffix("/") { return } // ZLE sends FILTER for the child directory.
                    self.edit = nil
                } else if let position = choices.argumentPosition(at: index, in: arguments) {
                    // Dynamic words are append-only, with the suffix held by ZLE.
                    service?.reply("ARG\t\(revision)\t\(position)", to: sender)
                    self.edit = nil
                } else if let reply = edit.reply(for: choices[index], local: local, optionPage: pathMenu == .options) {
                    service?.reply(reply, to: sender)
                    self.edit = nil
                }
                cancel(animated: true)
            } else {
                let delta: Int
                if case .previous = frame { delta = -1 } else { delta = 1 }
                index = (index + delta + choices.count) % choices.count
                display(at: menuAnchor)
            }
        case .hide(let revision):
            if peer == sender {
                if revision > (edit?.revision ?? 0) { cancel(animated: !IsSecureEventInputEnabled()) }
            } else if peer == nil && time - started < 1 {
                pending?.cancel()
                if panel?.isPresenting == true { panel?.dismiss(animated: true) }
            }
        case nil:
            if peer == sender { cancel() }
        }
    }

    private func prepare(_ line: TerminalCompletionFrame.Edit, from sender: TerminalShell.Peer) {
        // For command names and unindexed tools ZLE sends no command text.
        // Answer QUERY/LIST immediately, without waiting behind two tasks.
        if line.before.isEmpty, line.kind == .open || line.kind == .filter {
            queryOrComplete(line, from: sender, request: line.request())
            return
        }
        // First use can decode a large command definition. Keep it off the IMK
        // thread and revalidate the revision before requesting any shell work.
        pending = Task { [weak self] in
            // Debounce ordinary typing before doing any catalog work. Explicit
            // Tab and a visible menu's filter remain immediate.
            if line.kind == .edit || line.kind == .legacy {
                do { try await Task.sleep(for: .milliseconds(24)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            let parsed = await Task.detached(priority: .userInitiated) { line.request() }.value
            guard let self, !Task.isCancelled, edit == line, peer == sender else { return }
            guard !IsSecureEventInputEnabled() else { cancel(); return }
            queryOrComplete(line, from: sender, request: parsed)
        }
    }

    private func queryOrComplete(_ line: TerminalCompletionFrame.Edit, from sender: TerminalShell.Peer, request: Rules.Request) {
        trace("parsed")
        if line.kind == .open && line.offersArguments {
            guard placement?.isCurrent() == true else { cancel(); return }
            awaitingArguments = .open(request)
            let mode = request.pathKind == nil ? "words" : "options"
            service?.reply("QUERY\t\(line.revision)\t\(mode)", to: sender)
        } else {
            complete(line, from: sender, request: request)
        }
    }

    private func complete(_ line: TerminalCompletionFrame.Edit, from sender: TerminalShell.Peer, request: Rules.Request) {
        if let kind = request.pathKind {
            guard placement?.isCurrent() == true else { cancel(); return }
            pathMenu = .requested
            trace("list")
            service?.reply("LIST\t\(line.revision)\t\(kind)", to: sender)
            return
        }
        if line.pathOffer == .bare && arguments.isEmpty { cancel(); return }
        guard settings.localResources, let source = request.source else {
            choices = request.menu(arguments: arguments)
            show(line, to: sender)
            return
        }
        let ticket = generation
        pending = Task { [weak self, arguments, localSnapshot] in
            if line.kind != .open {
                // Ordinary edits already waited 24 ms before parsing.
                do { try await Task.sleep(for: .milliseconds(line.kind == .filter ? 75 : 51)) } catch { return }
            }
            guard let self, generation == ticket, edit == line, !Task.isCancelled else { return }
            guard placement?.isCurrent() == true else { cancel(); return }
            let (values, menu, snapshot) = await Task.detached(priority: .userInitiated) {
                var reuse = localSnapshot
                let values = TerminalLocalValues.load(source, directory: line.directory, pid: sender.pid, snapshot: &reuse)
                return (values, request.menu(local: values, arguments: arguments), reuse)
            }.value
            guard generation == ticket, edit == line, peer == sender, !Task.isCancelled else { return }
            self.localSnapshot = snapshot
            local = values
            choices = menu
            show(line, to: sender)
        }
    }

    // ZLE can send the next revision before the host redraws its cursor.
    // Keep navigation on the same anchor and correct it once after redraw.
    private func show(_ line: TerminalCompletionFrame.Edit, to sender: TerminalShell.Peer) {
        trace(choices.isEmpty ? "empty" : "ready")
        guard !choices.isEmpty, let host else { cancel(animated: line.kind == .filter); return }
        pending = Task { [weak self] in
            for pass in 0...1 {
                if pass == 1 {
                    do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
                }
                guard let self, !Task.isCancelled, edit == line, peer == sender else { return }
                let cursor = InputFocus.shared.terminalCursor(for: host)
                var corrected: NSRect?
                if let cursor {
                    let frame = await Task.detached(priority: .userInitiated) { cursor.read(pid: host) }.value
                    guard !Task.isCancelled, edit == line, peer == sender else { return }
                    guard cursor == InputFocus.shared.terminalCursor(for: host) else { cancel(); return }
                    if let frame, let primary = NSScreen.screens.first,
                       let cell = TerminalFocus.Cursor.appKitRect(frame, primaryTop: primary.frame.maxY),
                       NSScreen.screens.contains(where: { $0.frame.intersects(cell) }) {
                        corrected = cell
                    }
                }
                guard let placement, placement.isCurrent() else { cancel(); return }
                // The second pass cannot use a failed AX correction. Avoid
                // asking a possibly busy host for geometry we would discard.
                if menuAnchor != nil, cursor != nil, corrected == nil { return }
                let (reported, level) = placement.measure()
                guard !Task.isCancelled, edit == line, peer == sender else { return }
                let caret = corrected ?? reported
                if let menuAnchor {
                    if caret == menuAnchor.caret && level == menuAnchor.level { return }
                }
                let first = menuAnchor == nil
                if present(at: caret, level: level) {
                    menuAnchor = (caret, level)
                    if first, line.kind != .legacy, line.selectable {
                        trace("shown", finished: true)
                        service?.reply("SHOW\t\(line.revision)", to: sender)
                    }
                } else if pass == 1 && first {
                    cancel()
                }
            }
        }
    }

    private func display(at anchor: (caret: NSRect, level: Int)) {
        if !present(at: anchor.caret, level: anchor.level) { cancel() }
    }

    private func present(at caret: NSRect, level: Int) -> Bool {
        guard !choices.isEmpty else { return false }
        let popup = panel ?? TerminalCompletionPanel()
        panel = popup
        let selectable = edit?.selectable == true
        return popup.present(choices, index: index, selectable: selectable, paths: pathMenu == .visible,
                             otherCount: otherChoices.count, legacy: edit?.kind == .legacy,
                             alternateKey: edit?.alternateKey == true, at: caret, level: level)
    }
}
