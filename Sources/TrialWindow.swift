import AppKit
import Carbon

final class TrialTextView: NSTextView {
    lazy var composition = PinyinComposition()
    private var globe = GlobeKeyState()

    override func flagsChanged(with event: NSEvent) {
        composition.observeShift(event, in: .trial(self))
        _ = routeGlobe(event)
        super.flagsChanged(with: event)
    }

    // Return true only for a physical Globe edge or a chord involving that held key.
    private func routeGlobe(_ event: NSEvent) -> Bool {
        guard composition.usesGlobeGesture else { globe = GlobeKeyState(); return false }
        let keyboard = event.type == .keyDown || event.type == .keyUp || event.type == .flagsChanged
        let wasDown = globe.isDown
        guard wasDown || (keyboard && event.keyCode == UInt16(kVK_Function)) else { return false }
        switch globe.consume(event) {
        case .pressed:
            let handled = composition.gestureKey(ShortcutKey.globeKey.chord, pressed: true, target: .trial(self))
            if !handled { globe = GlobeKeyState() }
            return handled
        case .released: return composition.gestureKey(ShortcutKey.globeKey.chord, pressed: false, target: .trial(self))
        case .cancelled: composition.cancelGestures(); return true
        case nil: return wasDown
        }
    }
    private let host = Bundle.main.bundleIdentifier.map(AppInputHost.application)
        ?? .process(ProcessInfo.processInfo.processIdentifier)

    // This editor interprets its own key events, even with another system input source active.
    override var inputContext: NSTextInputContext? { nil }

    override func keyDown(with event: NSEvent) {
        if routeGlobe(event) { super.keyDown(with: event); return }
        let modes = composition.trialInputModes
        let mode = modes.enter(host, refresh: false)
        let target = CompositionTarget.trial(self)
        composition.applyInputMode(mode, client: target)
        let handled = composition.handle(event, client: target)
        if composition.inputMode != mode { modes.toggled(to: composition.inputMode, in: host) }
        if handled { return }
        if event.modifierFlags.intersection([.control, .command]).isEmpty,
           let text = event.characters, !text.isEmpty,
           text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) &&
               $0.properties.generalCategory != .privateUse }) {
            insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        } else {
            super.keyDown(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown { composition.cancelShift() }
        if globe.isDown, routeGlobe(event) { return super.performKeyEquivalent(with: event) }
        if event.type == .keyDown, !event.isARepeat, window?.firstResponder === self, event.modifierFlags.contains(.command) {
            let chord = ShortcutKey.chord(code: Int(event.keyCode), modifiers: event.modifierFlags)
            if composition.gestureKey(chord, pressed: true, target: .trial(self)) { return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if routeGlobe(event) || !composition.handle(event, client: .trial(self)) { super.keyUp(with: event) }
    }

    override func mouseDown(with event: NSEvent) {
        _ = routeGlobe(event)
        composition.mouseDown(in: .trial(self))
        super.mouseDown(with: event)
    }

    override func resignFirstResponder() -> Bool {
        globe = GlobeKeyState()
        composition.end(client: .trial(self), commit: false)
        return super.resignFirstResponder()
    }
}

@MainActor
final class TrialWindow: NSObject, NSWindowDelegate {
    static let shared = TrialWindow()
    private let editor = TrialTextView(frame: .zero)
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 300),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                  backing: .buffered, defer: false)

    private override init() {
        super.init()
        window.title = "AIME · 本机试打"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.minSize = NSSize(width: 450, height: 200)
        let hint = NSTextField(wrappingLabelWithString: "中文模式下输入 nihao，可选取「你好」。")
        hint.textColor = .secondaryLabelColor
        let settings = NSButton(title: "设置…", target: self, action: #selector(openSettings))
        let systemSetup = NSButton(title: "添加到系统输入法…", target: self, action: #selector(openSystemSetup))
        let toolbar = NSStackView(views: [hint, NSView(), systemSetup, settings])

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        editor.frame = scroll.contentView.bounds
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticTextReplacementEnabled = false
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.textContainerInset = NSSize(width: 8, height: 8)
        editor.font = .systemFont(ofSize: 19)
        editor.setAccessibilityLabel("拼音试打编辑区")
        scroll.documentView = editor

        let content = NSView()
        window.contentView = content
        for view in [toolbar, scroll] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            toolbar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            toolbar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            toolbar.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            scroll.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16)
        ])
        window.center()
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(editor)
    }

    func windowDidResignKey(_ notification: Notification) {
        editor.composition.end(client: .trial(editor), commit: false)
    }

    @objc private func openSystemSetup() { InputSourceSetup.openSettings() }
    @objc private func openSettings() { SettingsWindow.shared.show() }
}
