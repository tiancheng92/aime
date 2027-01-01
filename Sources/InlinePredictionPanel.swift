import AppKit
import Carbon
import InputMethodKit

/// A preview never becomes marked text: some editors commit their mark on focus loss.
@MainActor
final class InlinePredictionPanel: NSPanel {
    struct Placement: Equatable {
        let caret: NSRect
        let ownerWindow: AXUIElement?
    }

    private let surface = CandidatePopoverView()
    private let silhouette = CAShapeLayer()
    private let rim = CAShapeLayer()
    private let keycap = NSBox()
    let preview = NSTextField(wrappingLabelWithString: "")
    private let hint = NSTextField(labelWithString: "")
    private(set) var placement: Placement?
    private(set) var acceptTab: (() -> Bool)?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        isFloatingPanel = true
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hasShadow = true
        contentView?.autoresizesSubviews = false
        surface.holdsCard = true
        surface.blendingMode = .withinWindow
        surface.layer?.cornerRadius = 0
        surface.layer?.borderWidth = 0
        surface.layer?.mask = silhouette
        rim.fillColor = nil
        rim.strokeColor = NSColor.gray.withAlphaComponent(0.54).cgColor
        rim.zPosition = CandidateDepth.textPlane
        surface.layer?.addSublayer(rim)
        surface.depth.row.zPosition = CandidateDepth.textPlane - 1
        surface.layer?.addSublayer(surface.depth.row)
        keycap.boxType = .custom
        keycap.titlePosition = .noTitle
        keycap.borderWidth = 0.5
        keycap.borderColor = .separatorColor
        keycap.cornerRadius = 5
        keycap.fillColor = .quaternaryLabelColor
        preview.font = CandidateWindow.makeCandidateFonts().first
        preview.isSelectable = false
        preview.lineBreakMode = .byWordWrapping
        hint.font = .systemFont(ofSize: 11, weight: .semibold)
        hint.textColor = .labelColor
        hint.alignment = .center
        for view in [surface, preview, keycap, hint] { contentView?.addSubview(view) }
        NotificationCenter.default.addObserver(self, selector: #selector(refreshAppearance),
                                               name: .candidateThemeChanged, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refreshAppearance),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        refreshAppearance()
        setAccessibilityLabel("悬浮补全")
    }

    @objc private func refreshAppearance() {
        surface.updateColors()
        preview.textColor = CandidateTheme.current.selectionInk
        rim.lineWidth = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 2 : 1.25
    }

    // Trace the caret-facing edge and the other three sides as one closed outline.
    private func outline(_ body: CGRect, tip: CGPoint) -> CGPath {
        let left = body.minX, right = body.maxX
        let down = tip.y < body.minY
        let near = down ? body.minY : body.maxY
        let far = down ? body.maxY : body.minY
        let center = min(max(tip.x, left + 22), right - 22)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: left, y: body.midY))
        path.addArc(tangent1End: CGPoint(x: left, y: near), tangent2End: CGPoint(x: center, y: near), radius: 12)
        path.addLine(to: CGPoint(x: center - 10, y: near))
        path.addCurve(to: tip, control1: CGPoint(x: center - 6, y: near), control2: CGPoint(x: tip.x - 2, y: tip.y))
        path.addCurve(to: CGPoint(x: center + 10, y: near), control1: CGPoint(x: tip.x + 2, y: tip.y),
                      control2: CGPoint(x: center + 6, y: near))
        path.addArc(tangent1End: CGPoint(x: right, y: near), tangent2End: CGPoint(x: right, y: far), radius: 12)
        path.addArc(tangent1End: CGPoint(x: right, y: far), tangent2End: CGPoint(x: left, y: far), radius: 12)
        path.addArc(tangent1End: CGPoint(x: left, y: far), tangent2End: CGPoint(x: left, y: near), radius: 12)
        path.closeSubpath()
        return path
    }

    func measure(_ target: CompositionTarget, at anchor: InputAnchor, field: AXUIElement? = nil,
                 onFailure: (String) -> Void = { _ in }) -> Placement? {
        let selection = anchor.selection
        let previous = anchor.before.suffix(1)
        let length = previous.utf16.count
        guard selection.length == 0, selection.location < NSNotFound, selection.location >= max(1, length),
              previous.last?.isNewline != true else { return nil }
        let range = NSRange(location: selection.location - length, length: length)
        var rect = NSRect.zero
        var ownerWindow: AXUIElement?
        switch target {
        case .system(let client):
            guard !TerminalEdits.terminalFocused else { return nil }
            let ticket = CompositionTarget.KeyReads.revision
            var canRead: Bool {
                ticket == CompositionTarget.KeyReads.revision && target.allowsAssistance &&
                    !TemporaryPrivacyMode.enabled && ticket == CompositionTarget.KeyReads.revision
            }
            // IMK indices are relative to the composition. After commit, 0 means the insertion point.
            let attributes = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &rect)
            guard canRead else { return nil }
            if (attributes?[IMKTextOrientationName as String] as? NSNumber)?.boolValue == false {
                onFailure("应用报告竖排文字")
                return nil
            }
            func valid(_ r: NSRect) -> Bool {
                r.minX.isFinite && r.midY.isFinite && (5...256).contains(r.height) && (0...r.height).contains(r.width)
            }
            func precedingGlyph() -> NSRect? {
                guard previous.unicodeScalars.last?.properties.isIdeographic == true, canRead else { return nil }
                var actual = NSRange(location: NSNotFound, length: 0)
                let glyph = client.firstRect(forCharacterRange: range, actualRange: &actual)
                guard canRead, actual == range, valid(glyph), glyph.width >= glyph.height * 0.5 else { return nil }
                return glyph
            }
            if !valid(rect) {
                var actual = NSRange(location: NSNotFound, length: 0)
                rect = client.firstRect(forCharacterRange: selection, actualRange: &actual)
                guard canRead else { return nil }
                let unspecified = actual.location == NSNotFound || (anchor.probedEnd && actual == NSRange())
                if !valid(rect) || (!unspecified && actual != selection) {
                    if let bounds = CompositionTarget.inlineCaret(in: field, selection: selection), valid(bounds), canRead {
                        rect = bounds
                    } else if let glyph = precedingGlyph() {
                        rect = NSRect(x: glyph.maxX, y: glyph.minY, width: 0, height: glyph.height)
                    } else {
                        onFailure(valid(rect) ? "光标矩形与选区不一致" : "应用未提供光标矩形")
                        return nil
                    }
                }
            }
            if let field, let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
               let top = NSScreen.screens.first?.frame.maxY,
               let bounds = TerminalFocus.Cursor(element: field).read(pid: pid),
               bounds.width > 0, bounds.maxX.isFinite {
                guard canRead, bounds.insetBy(dx: -2, dy: -2).contains(NSPoint(x: rect.minX, y: top - rect.midY))
                else { onFailure("光标已离开输入框"); return nil }
            }
            if field == nil, !anchor.before.isEmpty {
                // Some custom editors expose text and a caret, but no AX field or point-to-index mapping.
                var marked = ObjCBool(false)
                let point = NSPoint(x: rect.minX, y: rect.midY)
                let index = anchor.probedEnd && AXIsProcessTrusted() ? NSNotFound :
                    client.characterIndex(for: point, tracking: Int(kIMKNearestBoundaryMode), inMarkedRange: &marked)
                if index == NSNotFound || index < 0 {
                    guard !marked.boolValue, canRead, let top = NSScreen.screens.first?.frame.maxY,
                          let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                          case .element(let window) = target.focusedElementLookup(timeout: 0.025, attribute: kAXFocusedWindowAttribute),
                          let bounds = TerminalFocus.Cursor(element: window).read(pid: pid, focusedWindow: true),
                          canRead else { onFailure("应用未提供前台窗口边界"); return nil }
                    guard bounds.contains(NSPoint(x: rect.minX, y: top - rect.midY)) else {
                        onFailure("应用返回的光标位于窗口外")
                        return nil
                    }
                    ownerWindow = window
                }
            }
        case .trial(let editor):
            guard length > 0, !editor.isFieldEditor, let window = editor.window, editor.selectedRange() == selection,
                  let storage = editor.textStorage, selection.location <= storage.length else { return nil }
            rect = editor.firstRect(forCharacterRange: selection, actualRange: nil)
            let visible = window.convertToScreen(editor.convert(editor.visibleRect, to: nil))
            guard visible.insetBy(dx: -1, dy: -1).contains(NSPoint(x: rect.minX, y: rect.midY)) else { return nil }
        }
        guard rect.minX.isFinite, rect.midY.isFinite, rect.height > 0, rect.width >= 0, rect.width <= rect.height,
              NSScreen.screens.contains(where: { $0.visibleFrame.contains(NSPoint(x: rect.minX, y: rect.midY)) })
        else { onFailure("光标不在屏幕内"); return nil }
        return Placement(caret: rect, ownerWindow: ownerWindow)
    }

    func previewFrame(_ word: String, shortcut: String, at position: Placement) -> NSRect? {
        let caret = position.caret
        guard !word.isEmpty, !word.contains(where: \.isNewline), !shortcut.isEmpty,
              let screen = NSScreen.screens.first(where: {
                  $0.visibleFrame.contains(NSPoint(x: caret.minX, y: caret.midY))
              }) else { return nil }
        let visible = screen.visibleFrame
        let inset: CGFloat = 6
        let safe = visible.insetBy(dx: inset, dy: inset)
        preview.stringValue = word
        hint.stringValue = shortcut
        hint.sizeToFit()
        let keyWidth = max(34, ceil(hint.frame.width) + 12)
        let leading: CGFloat = 15
        let trailing = 18 + keyWidth + 9
        let limit = min(320, safe.width - leading - trailing)
        guard limit > 0, let cell = preview.cell else { return nil }
        // Balance two short lines instead of leaving a single character below a full row.
        let natural = ceil(cell.cellSize.width)
        let width = min(limit, natural > 180 ? ceil(natural / 2) + 14 : max(18, natural))
        let size = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude))
        let height = max(42, ceil(size.height) + 20)
        let markHeight: CGFloat = 9
        let panelWidth = leading + width + trailing + 2 * inset
        let panelHeight = height + markHeight
        // Only the tip can enter the side margins when the caret is against a screen edge.
        let x = min(max(visible.minX, round(caret.minX - inset - 23)), visible.maxX - panelWidth)
        let below = floor(caret.minY - 2 - panelHeight)
        let under = below >= safe.minY
        let y = under ? below : ceil(caret.maxY + 2)
        let frame = NSRect(x: x, y: y, width: panelWidth, height: panelHeight)
        guard visible.contains(frame), frame.maxY <= safe.maxY else { return nil }

        let body = NSRect(x: inset, y: under ? 0 : markHeight, width: panelWidth - 2 * inset, height: height)
        let tip = CGPoint(x: min(max(caret.minX - x, 1), panelWidth - 1), y: under ? panelHeight - 1 : 1)
        let path = outline(body, tip: tip)
        surface.frame = NSRect(origin: .zero, size: frame.size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surface.depth.layoutCallout(in: surface.bounds, body: body)
        for layer in [silhouette, rim] {
            layer.frame = surface.bounds
            layer.contentsScale = screen.backingScaleFactor
            layer.path = path
        }
        CATransaction.commit()
        surface.updateSelectionPill(at: NSRect(x: body.minX + 6, y: body.minY + 7,
                                              width: width + 18, height: height - 13), animated: false)
        let mid = body.midY + 0.5
        preview.frame = NSRect(x: body.minX + leading, y: round(mid - size.height / 2), width: width, height: ceil(size.height))
        keycap.frame = NSRect(x: preview.frame.maxX + 18, y: round(mid - 11), width: keyWidth, height: 22)
        hint.frame = NSRect(x: keycap.frame.minX, y: round(mid - hint.frame.height / 2), width: keyWidth, height: hint.frame.height)
        return frame
    }

    func show(at position: Placement, frame: NSRect, level clientLevel: Int) -> Bool {
        level = NSWindow.Level(rawValue: max(NSWindow.Level.popUpMenu.rawValue, clientLevel + 1))
        setFrame(frame, display: true)
        invalidateShadow()
        placement = position
        if !isVisible { orderFrontRegardless() }
        return isVisible
    }

    // Some apps use Tab for focus navigation before their text view can send it to IMK.
    func prioritizeTab(in field: AXUIElement, accept: @escaping () -> Bool) {
        var pid: pid_t = 0
        guard isVisible, AXIsProcessTrusted(), AXUIElementGetPid(field, &pid) == .success,
              pid == NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.025)
        let focus = placement?.ownerWindow == field ? kAXFocusedWindowAttribute : kAXFocusedUIElementAttribute
        acceptTab = {
            var current: CFTypeRef?
            guard !IsSecureEventInputEnabled(), pid == NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  AXUIElementCopyAttributeValue(app, focus as CFString, &current) == .success,
                  let current, CFEqual(current, field) else { return false }
            return accept()
        }
    }

    nonisolated static func isTab(_ event: CGEvent, shifted: Bool = false) -> Bool {
        event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_Tab) &&
            event.getIntegerValueField(.keyboardEventAutorepeat) == 0 &&
            event.flags.intersection([.maskShift, .maskControl, .maskCommand, .maskAlternate, .maskSecondaryFn])
                == (shifted ? .maskShift : [])
    }

    func dismiss() {
        acceptTab = nil
        if isVisible { orderOut(nil) }
        placement = nil
        preview.stringValue = ""
    }
}
