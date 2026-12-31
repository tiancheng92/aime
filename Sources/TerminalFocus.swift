import AppKit
import Carbon
import InputMethodKit

/// Only the element with keyboard focus can identify a terminal. A terminal tab, title,
/// shell process or a search field inside a terminal panel isn't evidence of input focus.
enum TerminalFocus: Equatable {
    case unknown, ordinary, terminal
    case windowOnly(Set<TerminalCell>)

    struct Element {
        let role: String
        var subrole: String? = nil
        var identifier: String? = nil
        var domID: String? = nil
        var classes: [String] = []
        var roleDescription: String? = nil
        var label: String? = nil
        var help: String? = nil

        var isTerminal: Bool {
            guard subrole != "AXSecureTextField", subrole != "AXSearchField",
                  !classes.contains("cm-content"), !classes.contains("inputarea") else { return false }
            let text = role == "AXTextField" || role == "AXTextArea"
            let group = role == "AXGroup"
            guard text || group else { return false }
            if text && classes.contains("xterm-helper-textarea") { return true }
            if role == "AXTextArea" && help == "Terminal content area" { return true }
            // hterm exposes a focusable log with an explicit role description.
            if let roleDescription, ["terminal", "terminal emulator", "终端", "終端機"]
                .contains(roleDescription.lowercased()) { return true }
            for id in [identifier, domID].compactMap({ $0?.lowercased() }) {
                if ["terminalinput", "terminal-input", "terminaltextview", "terminalview",
                    "terminal-input-field", "xterm-helper-textarea"].contains(id) { return true }
            }
            guard text, let label else { return false }
            return ["terminal input", "终端输入", "終端機輸入"].contains(label.lowercased())
        }
    }

    // An xterm helper is a single cell positioned at the cursor. A regular
    // terminal text area covers the entire viewport and is never a caret.
    struct Cursor: Equatable, @unchecked Sendable {
        let element: AXUIElement
        static func == (lhs: Cursor, rhs: Cursor) -> Bool { CFEqual(lhs.element, rhs.element) }

        // Read geometry only, off the input thread. The helper moves after
        // the terminal processes the keystroke; never cache its old frame.
        func read(pid: pid_t, focusedWindow: Bool = false) -> CGRect? {
            var owner: pid_t = 0
            guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
                  AXUIElementGetPid(element, &owner) == .success, owner == pid else { return nil }
            AXUIElementSetMessagingTimeout(element, 0.025)
            let keys = [kAXFocusedAttribute, kAXPositionAttribute, kAXSizeAttribute]
            var point = CGPoint.zero, size = CGSize.zero
            // A window returned by AXFocusedWindow need not itself be the focused UI element.
            guard let values = attributes(element, keys), focusedWindow || values[0] as? Bool == true,
                  CFGetTypeID(values[1]) == AXValueGetTypeID(), CFGetTypeID(values[2]) == AXValueGetTypeID(),
                  AXValueGetValue(values[1] as! AXValue, .cgPoint, &point),
                  AXValueGetValue(values[2] as! AXValue, .cgSize, &size) else { return nil }
            return CGRect(origin: point, size: size)
        }

        static func appKitRect(_ frame: CGRect, primaryTop: CGFloat) -> NSRect? {
            guard frame.origin.x.isFinite, frame.origin.y.isFinite,
                  (5..<160).contains(frame.size.height), frame.size.width >= 2,
                  frame.size.width <= frame.height * 2 else { return nil }
            return NSRect(x: frame.minX, y: primaryTop - frame.maxY, width: frame.width, height: frame.height)
        }
    }

    // Keep related metadata in one cross-process request. Missing optional
    // attributes keep their slot as AX errors and fail the individual casts.
    static func attributes(_ element: AXUIElement, _ keys: [String]) -> [AnyObject]? {
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &raw) == .success,
              let values = raw as? [AnyObject], values.count == keys.count else { return nil }
        return values
    }

    static func read(_ focus: AXUIElement, window: AXUIElement, onCursor: ((Cursor) -> Void)? = nil) -> TerminalFocus {
        if CFEqual(focus, window) {
            var pid: pid_t = 0
            guard AXUIElementGetPid(window, &pid) == .success, pid > 0 else { return .unknown }
            return .windowOnly(TerminalCell.attached(to: pid))
        }
        // Batch the metadata in one round trip. Do not read AXValue, selected text or the title.
        let keys = [kAXRoleAttribute, kAXSubroleAttribute, "AXIdentifier", "AXDOMClassList",
                    kAXRoleDescriptionAttribute, kAXDescriptionAttribute, "AXDOMIdentifier", kAXHelpAttribute]
        AXUIElementSetMessagingTimeout(focus, 0.08)
        guard let values = attributes(focus, keys),
              let role = values[0] as? String else { return .unknown }
        let element = Element(role: role, subrole: values[1] as? String, identifier: values[2] as? String,
                              domID: values[6] as? String, classes: values[3] as? [String] ?? [],
                              roleDescription: values[4] as? String, label: values[5] as? String, help: values[7] as? String)
        guard element.isTerminal else { return .ordinary }
        if element.classes.contains("xterm-helper-textarea") { onCursor?(Cursor(element: focus)) }
        return .terminal
    }

    var needsAccessibilityTree: Bool {
        switch self {
        case .unknown: return true
        case .windowOnly(let cells): return cells.isEmpty
        case .ordinary, .terminal: return false
        }
    }

    // Only for a self-drawn host whose AX focus is the window. nil means that IMK
    // couldn't identify the control, e.g. during a click or an active composition.
    static func probeGrid(_ client: IMKTextInput, cells: Set<TerminalCell>,
                          allowUnconfirmedPTY: Bool = false,
                          marked: (() -> NSRange)? = nil, selected: (() -> NSRange)? = nil) -> Bool? {
        guard !IsSecureEventInputEnabled() else { return nil }
        return matchesGrid(cells, allowUnconfirmedPTY: allowUnconfirmedPTY,
                           marked: marked?() ?? client.markedRange(), selection: selected?() ?? client.selectedRange(), caret: { index in
            var rect = NSRect.zero
            _ = client.attributes(forCharacterIndex: index, lineHeightRectangle: &rect)
            return rect
        }, characterIndex: { point in
            var inside = ObjCBool(false)
            let index = client.characterIndex(for: point, tracking: Int(kIMKNearestBoundaryMode), inMarkedRange: &inside)
            return inside.boolValue ? nil : index
        })
    }

    static func matchesGrid(_ cells: Set<TerminalCell>, allowUnconfirmedPTY: Bool = false,
                            marked: @autoclosure () -> NSRange, selection: @autoclosure () -> NSRange,
                            caret: (Int) -> NSRect, characterIndex: (NSPoint) -> Int?) -> Bool? {
        guard !cells.isEmpty || allowUnconfirmedPTY else { return nil }
        let mark = marked()
        guard mark.location == NSNotFound || mark.length == 0 else { return nil }
        let range = selection()
        guard range.location >= 0, range.location != NSNotFound,
              range.length >= 0, range.length != NSNotFound else { return nil }
        guard range.location == 0, range.length == 0 else { return false }

        func valid(_ rect: NSRect) -> Bool {
            rect.size.width > 0 && rect.size.height >= 5 && rect.midX.isFinite && rect.midY.isFinite
        }
        let start = caret(0)
        guard valid(start) else { return nil }
        // IMK documents only index 0 outside composition. Some self-drawn clients
        // also project offsets 1 and 2 into virtual cells. Stop at the first
        // unusable rectangle and never request document text to confirm a hit.
        func step(_ index: Int, after previous: NSRect) -> (NSRect, CGFloat)? {
            let rect = caret(index)
            guard valid(rect), abs(rect.midY - start.midY) <= 0.5,
                  abs(rect.height - start.height) <= 0.5 else { return nil }
            return (rect, rect.minX - previous.minX)
        }
        guard let (next, first) = step(1, after: start) else { return nil }
        if first == 0 { return false } // Empty editor or clamped index.
        guard first > 2, first <= start.height, let (_, second) = step(2, after: next) else { return nil }
        if second == 0 { return false }
        guard second > 2, abs(first - second) < 1.1 else { return nil }

        // Monospaced text also advances uniformly. A real document index two
        // cells away rules out a terminal, even when a background PTY matches.
        let point = NSPoint(x: start.midX + 2 * first, y: start.midY)
        guard point.x.isFinite, let hit = characterIndex(point), hit >= 0 else { return nil }
        if hit != NSNotFound && hit > 0 { return false }
        if cells.isEmpty { return hit == 0 ? true : nil }
        // PTY cell sizes can be rounded to whole pixels. Both measurements must
        // agree with the same PTY, even when several shells are open.
        let width = (first + second) / 2
        guard cells.contains(where: { abs($0.width - width) <= 1 && abs($0.height - start.height) <= 0.5 })
        else { return nil }
        return true
    }
}

/// Metadata only. A PTY may stay alive behind an editor, so a match here alone never
/// decides the input mode. Only used on the AX worker for a window without a focused view.
struct TerminalCell: Hashable {
    let width: CGFloat
    let height: CGFloat

    init?(_ size: winsize) {
        guard size.ws_col > 0, size.ws_row > 0, size.ws_xpixel > 0, size.ws_ypixel > 0 else { return nil }
        width = CGFloat(size.ws_xpixel) / CGFloat(size.ws_col)
        height = CGFloat(size.ws_ypixel) / CGFloat(size.ws_row)
        guard width >= 2, height >= 5, width <= height else { return nil }
    }

    static func attached(to pid: pid_t) -> Set<TerminalCell> {
        // The shell can be a direct child, or a grandchild via a login/PTY helper.
        // Bound work even when a large host launches many unrelated subprocesses.
        func children(_ parent: pid_t) -> [pid_t] {
            var pids = [pid_t](repeating: 0, count: 32)
            let bytes = Int32(pids.count * MemoryLayout<pid_t>.stride)
            let count = proc_listchildpids(parent, &pids, bytes)
            return Array(pids.prefix(max(0, Int(count))).filter { $0 > 0 })
        }
        guard pid > 0 else { return [] }
        var host = proc_bsdinfo()
        let bytes = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &host, bytes) == bytes,
              host.pbi_uid == getuid() else { return [] }
        var cells = Set<TerminalCell>()
        // A shell and its foreground job can use the same PTY. Resolve each
        // device once in this scan. No geometry survives a resize or a new scan.
        var devices = Set<UInt32>()
        let direct = children(pid)
        var remaining = 64
        for parent in [pid] + direct {
            let candidates = parent == pid ? direct : children(parent)
            for child in candidates {
                guard remaining > 0 else { return cells }
                remaining -= 1
                var info = proc_bsdinfo()
                // Ignore a controlling terminal inherited from the app's launcher.
                guard proc_pidinfo(child, PROC_PIDTBSDINFO, 0, &info, bytes) == bytes,
                      info.pbi_ppid == UInt32(parent), info.pbi_uid == getuid(),
                      info.e_tdev != host.e_tdev, info.e_tdev != UInt32.max, info.e_tdev != 0,
                      devices.insert(info.e_tdev).inserted,
                      let cell = geometry(device: dev_t(bitPattern: info.e_tdev)) else { continue }
                cells.insert(cell)
            }
        }
        return cells
    }

    static func geometry(device: dev_t) -> TerminalCell? {
        var buffer = [CChar](repeating: 0, count: 128)
        guard let name = devname_r(device, S_IFCHR, &buffer, Int32(buffer.count)) else { return nil }
        let tty = String(cString: name)
        guard tty.hasPrefix("ttys"), !tty.contains("/") else { return nil }
        // O_EVTONLY grants no data access. Never read, write, or change terminal state.
        let fd = open("/dev/" + tty, O_EVTONLY | O_NOCTTY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var metadata = stat(), size = winsize()
        guard fstat(fd, &metadata) == 0, metadata.st_rdev == device, metadata.st_uid == getuid(),
              metadata.st_mode & S_IFMT == S_IFCHR, ioctl(fd, TIOCGWINSZ, &size) == 0 else { return nil }
        return TerminalCell(size)
    }
}
