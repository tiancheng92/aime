import AppKit
import CoreText
import QuartzCore

enum CandidateDetailStyle: Equatable {
    case plain
    case aiSuggestion
    case dictation
    case actionMenu
    case waiting(action: String)
    case message
    case explanation
    case translation

    var isCard: Bool {
        switch self {
        case .waiting, .message, .explanation, .translation: return true
        case .plain, .aiSuggestion, .dictation, .actionMenu: return false
        }
    }
}

private enum CandidateButtonStyle {
    case candidate
    case actionMenu
    case primaryAction
    case secondaryAction
}

private final class PopoverVisualEffectView: NSVisualEffectView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .popover
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        updateBorderColor()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorderColor()
    }

    override func updateLayer() {
        super.updateLayer()
        updateBorderColor()
    }

    private func updateBorderColor() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.borderColor = (dark ? NSColor.white.withAlphaComponent(0.16) : NSColor.black.withAlphaComponent(0.10)).cgColor
    }
}

private final class CandidateHairlineView: NSView {
    var horizontalInset: CGFloat = 0

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 1) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.withAlphaComponent(0.5).setFill()
        let x = horizontalInset
        let width = max(0, bounds.width - 2 * horizontalInset)
        NSRect(x: x, y: floor(bounds.midY), width: width, height: 0.5).fill()
    }
}

private final class CandidateCardHeaderView: NSView {
    private let iconView = NSImageView()
    private let spinner = NSProgressIndicator()
    private let titleLabel = NSTextField(labelWithString: "")
    private let stack = NSStackView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.imageScaling = .scaleProportionallyDown
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14)
        ])

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            spinner.widthAnchor.constraint(equalToConstant: 13),
            spinner.heightAnchor.constraint(equalToConstant: 13)
        ])

        titleLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 7, left: 12, bottom: 6, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(iconView)
        stack.addArrangedSubview(spinner)
        stack.addArrangedSubview(titleLabel)
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configure(title: String, symbol: String?, tint: NSColor, spinning: Bool) {
        titleLabel.stringValue = title
        if spinning {
            iconView.isHidden = true
            spinner.isHidden = false
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            if let symbol,
               let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11.5, weight: .semibold)) {
                iconView.image = image
                iconView.contentTintColor = tint
                iconView.isHidden = false
            } else {
                iconView.isHidden = true
            }
        }
    }

    func stopAnimation() {
        spinner.stopAnimation(nil)
    }
}

private final class CandidateButton: NSButton {
    var shortcut = ""
    var showsShortcut = true
    var isGridCell = false
    var buttonStyle: CandidateButtonStyle = .candidate
    var symbolName: String?
    var annotation: String?
    var onPointer: ((CandidateButton, NSEvent) -> Void)?
    private var tracking: NSTrackingArea?
    private var isHovered = false
    private var wordText = ""
    private var regularTitle = NSAttributedString()
    private var selectedTitle = NSAttributedString()
    private var shortcutInset: CGFloat = 0
    private var symbolImage: NSImage?
    private static let shortcutFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    private static let annotationFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)
    private static let actionFont = NSFont.systemFont(ofSize: 13, weight: .medium)
    private static let secondaryFont = NSFont.systemFont(ofSize: 12.5, weight: .regular)
    private static let badgeFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)

    var isCurrent = false {
        didSet {
            attributedTitle = isCurrent ? selectedTitle : regularTitle
            setAccessibilitySelected(isCurrent)
            needsDisplay = true
        }
    }

    private func candidateTitle(for word: String, font face: NSFont, wordColor: NSColor,
                                shortcutColor: NSColor, annotationColor: NSColor) -> NSAttributedString {
        let title = NSMutableAttributedString()
        if showsShortcut && !shortcut.isEmpty {
            title.append(NSAttributedString(string: shortcut + "  ", attributes: [
                .font: Self.shortcutFont,
                .foregroundColor: shortcutColor
            ]))
        }
        title.append(NSAttributedString(string: word, attributes: [.font: face, .foregroundColor: wordColor]))
        if let annotation, !annotation.isEmpty {
            title.append(NSAttributedString(string: " " + annotation, attributes: [
                .font: Self.annotationFont,
                .foregroundColor: annotationColor
            ]))
        }
        return title
    }

    func style(word: String, fonts: (first: NSFont, other: NSFont)) {
        wordText = word
        let iconSize: CGFloat = buttonStyle == .actionMenu ? 12.5 : 11.5
        if let symbolName {
            let weight: NSFont.Weight = buttonStyle == .primaryAction ? .semibold : .medium
            symbolImage = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: iconSize, weight: weight))
        } else {
            symbolImage = nil
        }

        switch buttonStyle {
        case .candidate:
            shortcutInset = showsShortcut || shortcut.isEmpty ? 0
                : ((shortcut + "  ") as NSString).size(withAttributes: [.font: Self.shortcutFont]).width
            let shortcutRegularColor = NSColor.labelColor.withAlphaComponent(0.68)
            let shortcutSelectedColor = NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.86)
            let annotationRegularColor = NSColor.labelColor.withAlphaComponent(0.58)
            let annotationSelectedColor = NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.82)
            regularTitle = candidateTitle(for: word, font: fonts.other, wordColor: .labelColor,
                                          shortcutColor: shortcutRegularColor, annotationColor: annotationRegularColor)
            selectedTitle = candidateTitle(for: word, font: fonts.first, wordColor: .alternateSelectedControlTextColor,
                                           shortcutColor: shortcutSelectedColor, annotationColor: annotationSelectedColor)
        case .actionMenu:
            shortcutInset = 0
            regularTitle = NSAttributedString(string: word, attributes: [.font: Self.actionFont, .foregroundColor: NSColor.labelColor])
            selectedTitle = NSAttributedString(string: word, attributes: [.font: Self.actionFont, .foregroundColor: NSColor.alternateSelectedControlTextColor])
        case .primaryAction:
            shortcutInset = 0
            regularTitle = NSAttributedString(string: word, attributes: [.font: Self.actionFont, .foregroundColor: NSColor.alternateSelectedControlTextColor])
            selectedTitle = regularTitle
        case .secondaryAction:
            shortcutInset = 0
            regularTitle = NSAttributedString(string: word, attributes: [.font: Self.secondaryFont, .foregroundColor: NSColor.labelColor])
            selectedTitle = NSAttributedString(string: word, attributes: [.font: Self.secondaryFont, .foregroundColor: NSColor.alternateSelectedControlTextColor])
        }

        attributedTitle = isCurrent ? selectedTitle : regularTitle
        setAccessibilityLabel(showsShortcut && !shortcut.isEmpty ? "\(shortcut) \(word)" : word)
        invalidateIntrinsicContentSize()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard tracking == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        if !isHovered {
            isHovered = true
            needsDisplay = true
        }
        onPointer?(self, event)
    }

    override func mouseExited(with event: NSEvent) {
        if isHovered {
            isHovered = false
            needsDisplay = true
        }
    }

    override func mouseMoved(with event: NSEvent) { onPointer?(self, event) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var leadingKeycapSize: NSSize {
        guard buttonStyle == .actionMenu, showsShortcut, !shortcut.isEmpty else { return .zero }
        let textSize = (shortcut as NSString).size(withAttributes: [.font: Self.badgeFont])
        return NSSize(width: max(16, ceil(textSize.width) + 8), height: 17)
    }

    private var trailingHintSize: NSSize {
        guard (buttonStyle == .primaryAction || buttonStyle == .secondaryAction), showsShortcut, !shortcut.isEmpty else { return .zero }
        let textSize = (shortcut as NSString).size(withAttributes: [.font: Self.badgeFont])
        return NSSize(width: ceil(textSize.width) + 6, height: 16)
    }

    override var intrinsicContentSize: NSSize {
        switch buttonStyle {
        case .candidate:
            // Keep every hit target stationary when the selected word changes weight.
            let textWidth = ceil(max(regularTitle.size().width, selectedTitle.size().width) + shortcutInset)
            return NSSize(width: textWidth + 18, height: 30)
        case .actionMenu:
            var width: CGFloat = 16 // horizontal padding (8 + 8)
            let keycap = leadingKeycapSize
            if keycap.width > 0 { width += keycap.width + 6 }
            if symbolImage != nil { width += 14 + 5 }
            width += ceil(regularTitle.size().width)
            return NSSize(width: width, height: 30)
        case .primaryAction, .secondaryAction:
            var width: CGFloat = 20 // horizontal padding (10 + 10)
            if symbolImage != nil { width += 13 + 5 }
            width += ceil(regularTitle.size().width)
            let hint = trailingHintSize
            if hint.width > 0 { width += 5 + hint.width }
            return NSSize(width: max(56, width), height: 27)
        }
    }

    private func drawTintedSymbol(_ image: NSImage, in rect: NSRect, color: NSColor) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let configured = image.withSymbolConfiguration(.init(hierarchicalColor: color)) ?? image
            let size = configured.size
            let scale = min(rect.width / max(1, size.width), rect.height / max(1, size.height))
            let drawSize = NSSize(width: size.width * scale, height: size.height * scale)
            let drawRect = NSRect(x: rect.minX + floor((rect.width - drawSize.width) / 2),
                                  y: rect.minY + floor((rect.height - drawSize.height) / 2),
                                  width: drawSize.width, height: drawSize.height)
            configured.draw(in: drawRect)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        switch buttonStyle {
        case .candidate:
            drawCandidate()
        case .actionMenu:
            drawActionMenuItem()
        case .primaryAction, .secondaryAction:
            drawCardActionButton()
        }
    }

    private func drawCandidate() {
        var highlight = bounds.insetBy(dx: 0, dy: 1)
        if isGridCell { highlight.size.width = min(highlight.width, intrinsicContentSize.width) }
        let radius: CGFloat = 7
        if isCurrent {
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: highlight, xRadius: radius, yRadius: radius).fill()
        } else if isHighlighted {
            NSColor.labelColor.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: highlight, xRadius: radius, yRadius: radius).fill()
        } else if isHovered {
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: highlight, xRadius: radius, yRadius: radius).fill()
        }

        let height = ceil(attributedTitle.size().height)
        let rect = NSRect(x: 9 + shortcutInset, y: floor((bounds.height - height) / 2),
                          width: max(0, bounds.width - 18 - shortcutInset), height: height)
        attributedTitle.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func drawActionMenuItem() {
        let highlight = bounds.insetBy(dx: 0, dy: 1)
        let radius: CGFloat = 7
        if isCurrent {
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: highlight, xRadius: radius, yRadius: radius).fill()
        } else if isHighlighted {
            NSColor.controlAccentColor.withAlphaComponent(0.20).setFill()
            NSBezierPath(roundedRect: highlight, xRadius: radius, yRadius: radius).fill()
        } else if isHovered {
            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: highlight, xRadius: radius, yRadius: radius).fill()
        }

        var x: CGFloat = 8
        let keycap = leadingKeycapSize
        if keycap.width > 0 {
            let capRect = NSRect(x: x, y: floor((bounds.height - keycap.height) / 2), width: keycap.width, height: keycap.height)
            let capBg: NSColor = isCurrent
                ? NSColor.white.withAlphaComponent(0.22)
                : NSColor.labelColor.withAlphaComponent(isHovered ? 0.11 : 0.07)
            capBg.setFill()
            NSBezierPath(roundedRect: capRect, xRadius: 4, yRadius: 4).fill()

            let capText = NSAttributedString(string: shortcut, attributes: [
                .font: Self.badgeFont,
                .foregroundColor: isCurrent ? NSColor.white : NSColor.secondaryLabelColor
            ])
            let capSize = capText.size()
            let textRect = NSRect(x: capRect.minX + floor((capRect.width - capSize.width) / 2),
                                  y: capRect.minY + floor((capRect.height - capSize.height) / 2),
                                  width: ceil(capSize.width), height: ceil(capSize.height))
            capText.draw(with: textRect, options: [.usesLineFragmentOrigin])
            x += keycap.width + 6
        }

        if let symbolImage {
            let iconRect = NSRect(x: x, y: floor((bounds.height - 14) / 2), width: 14, height: 14)
            let tint: NSColor = isCurrent ? .white : .controlAccentColor
            drawTintedSymbol(symbolImage, in: iconRect, color: tint)
            x += 14 + 5
        }

        let titleHeight = ceil(attributedTitle.size().height)
        let textRect = NSRect(x: x, y: floor((bounds.height - titleHeight) / 2),
                              width: max(0, bounds.width - x - 8), height: titleHeight)
        attributedTitle.draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func drawCardActionButton() {
        let pill = bounds.insetBy(dx: 0, dy: 0.5)
        let radius: CGFloat = 6.5
        let path = NSBezierPath(roundedRect: pill, xRadius: radius, yRadius: radius)

        if buttonStyle == .primaryAction {
            NSColor.controlAccentColor.setFill()
            path.fill()
            if isHighlighted {
                NSColor.black.withAlphaComponent(0.14).setFill()
                path.fill()
            } else if isHovered {
                NSColor.white.withAlphaComponent(0.10).setFill()
                path.fill()
            }
        } else {
            let fillAlpha: CGFloat = isHighlighted ? 0.16 : (isHovered ? 0.11 : 0.06)
            NSColor.labelColor.withAlphaComponent(fillAlpha).setFill()
            path.fill()
            NSColor.separatorColor.withAlphaComponent(0.35).setStroke()
            path.lineWidth = 0.5
            path.stroke()
        }

        var x: CGFloat = 10
        if let symbolImage {
            let iconRect = NSRect(x: x, y: floor((bounds.height - 13) / 2), width: 13, height: 13)
            let tint: NSColor = buttonStyle == .primaryAction ? .white : .secondaryLabelColor
            drawTintedSymbol(symbolImage, in: iconRect, color: tint)
            x += 13 + 5
        }

        let hint = trailingHintSize
        let rightReserve = hint.width > 0 ? (hint.width + 13) : 10
        let titleHeight = ceil(attributedTitle.size().height)
        let textRect = NSRect(x: x, y: floor((bounds.height - titleHeight) / 2),
                              width: max(0, bounds.width - x - rightReserve), height: titleHeight)
        attributedTitle.draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])

        if hint.width > 0 {
            let hintRect = NSRect(x: bounds.width - 8 - hint.width,
                                  y: floor((bounds.height - hint.height) / 2),
                                  width: hint.width, height: hint.height)
            let hintColor: NSColor = buttonStyle == .primaryAction
                ? NSColor.white.withAlphaComponent(0.84)
                : .secondaryLabelColor
            let hintText = NSAttributedString(string: shortcut, attributes: [
                .font: Self.badgeFont,
                .foregroundColor: hintColor
            ])
            let hintSize = hintText.size()
            let drawRect = NSRect(x: hintRect.minX + floor((hintRect.width - hintSize.width) / 2),
                                  y: hintRect.minY + floor((hintRect.height - hintSize.height) / 2),
                                  width: ceil(hintSize.width), height: ceil(hintSize.height))
            hintText.draw(with: drawRect, options: [.usesLineFragmentOrigin])
        }
    }
}

private final class CandidateGrid: NSView {
    static let topInset: CGFloat = 4
    static let bottomInset: CGFloat = 4
    static let horizontalInset: CGFloat = 5
    static let buttonHeight: CGFloat = 30
    static let rowSpacing: CGFloat = 4
    static let rowPitch: CGFloat = buttonHeight + rowSpacing
    static let columnSpacing: CGFloat = 2
    var selectedRow = 0 { didSet { if oldValue != selectedRow { needsDisplay = true } } }
    override var isFlipped: Bool { true }

    static func totalHeight(forRows rows: Int) -> CGFloat {
        guard rows > 0 else { return 0 }
        return topInset + bottomInset + buttonHeight + CGFloat(rows - 1) * rowPitch
    }

    override func draw(_ dirtyRect: NSRect) {
        if selectedRow >= 0 {
            let y = Self.topInset + CGFloat(selectedRow) * Self.rowPitch
            let rowRect = NSRect(x: Self.horizontalInset - 1, y: y,
                                 width: max(0, bounds.width - 2 * (Self.horizontalInset - 1)), height: Self.buttonHeight)
            if dirtyRect.intersects(rowRect) {
                NSColor.labelColor.withAlphaComponent(0.032).setFill()
                NSBezierPath(roundedRect: rowRect, xRadius: 7, yRadius: 7).fill()
            }
        }
        NSColor.separatorColor.withAlphaComponent(0.45).setFill()
        var rowIndex = 1
        while true {
            let y = Self.topInset + CGFloat(rowIndex) * Self.rowPitch - Self.rowSpacing / 2
            guard y < bounds.height - Self.bottomInset else { break }
            if dirtyRect.minY <= y + 1 && y - 1 <= dirtyRect.maxY {
                NSRect(x: 8, y: floor(y), width: max(0, bounds.width - 16), height: 0.5).fill()
            }
            rowIndex += 1
        }
    }
}

/// A non-activating panel keeps clicks on a candidate in the original editing session.
final class CandidateWindow: NSPanel {
    private let row = NSStackView()
    private let grid = CandidateGrid()
    private let gridScroll = NSScrollView()
    private var buttons: [CandidateButton] = []
    private var gridSize: [NSLayoutConstraint] = []
    private var fullWidthConstraints: [NSLayoutConstraint] = []
    private let stack = NSStackView()
    private let cardHeader = CandidateCardHeaderView()
    private let topDivider = CandidateHairlineView()
    private let detailDivider = CandidateHairlineView()
    private let bottomDivider = CandidateHairlineView()
    private let preview = NSTextView()
    private let scroll = NSScrollView()
    private var onPick: ((Int) -> Void)?
    private var onHover: ((Int) -> Void)?
    private var pointerAtRefresh: NSPoint?
    private var selectionTime: TimeInterval = 0
    private(set) var selectedSlot = -1
    private(set) var columnCount = 1
    private weak var lastClient: AnyObject?
    private var lastCaret: NSRect?
    private var candidateFonts = makeCandidateFonts()
    private var isExpandedLayout = false
    private var hadDetailLayout = false
    private var animatingFrame = false
    private var animatingBounds = false
    private var animationToken = 0

    private static func makeCandidateFonts() -> (first: NSFont, other: NSFont) {
        let descriptor = CTFontDescriptorCreateWithNameAndSize("BabelStoneHan" as CFString, 15)
        let fallback = CTFontDescriptorCreateMatchingFontDescriptor(descriptor, NSSet(object: kCTFontNameAttribute) as CFSet)
        func font(weight: NSFont.Weight) -> NSFont {
            let system = NSFont.systemFont(ofSize: 15, weight: weight)
            guard let fallback, let cascade = CTFontCopyDefaultCascadeListForLanguages(system, nil) as? [CTFontDescriptor] else {
                return system
            }
            // Keep the language- and weight-specific system faces ahead of the optional Han font.
            let extended = system.fontDescriptor.addingAttributes([.cascadeList: cascade + [fallback]])
            return NSFont(descriptor: extended, size: system.pointSize) ?? system
        }
        return (font(weight: .medium), font(weight: .regular))
    }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false
        isFloatingPanel = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let background = PopoverVisualEffectView()
        contentView = background

        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = CandidateGrid.columnSpacing
        row.edgeInsets = NSEdgeInsets(top: CandidateGrid.topInset, left: CandidateGrid.horizontalInset,
                                      bottom: CandidateGrid.bottomInset, right: CandidateGrid.horizontalInset)

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.addArrangedSubview(row)

        gridScroll.drawsBackground = false
        gridScroll.hasVerticalScroller = true
        gridScroll.autohidesScrollers = true
        gridScroll.documentView = grid
        gridScroll.translatesAutoresizingMaskIntoConstraints = false
        gridScroll.isHidden = true
        stack.addArrangedSubview(gridScroll)

        detailDivider.horizontalInset = 8

        preview.isEditable = false
        preview.isSelectable = false
        preview.drawsBackground = false
        preview.font = .systemFont(ofSize: 14)
        preview.textContainerInset = NSSize(width: 8, height: 6)
        preview.autoresizingMask = [.width]
        preview.isVerticallyResizable = true
        preview.textContainer?.widthTracksTextView = true

        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = preview

        stack.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            stack.topAnchor.constraint(equalTo: background.topAnchor)
        ])

        let changed = Notification.Name(kCTFontManagerRegisteredFontsChangedNotification as String)
        for center in [NotificationCenter.default, DistributedNotificationCenter.default()] {
            center.addObserver(self, selector: #selector(fontsChanged), name: changed, object: nil)
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    @objc private func fontsChanged(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            candidateFonts = Self.makeCandidateFonts()
            for button in buttons {
                if let word = button.toolTip { button.style(word: word, fonts: candidateFonts) }
            }
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        // A non-key panel can receive a move at window level without dispatching it to its button.
        if event.type == .mouseMoved, onHover != nil, let contentView,
           let button = contentView.hitTest(contentView.convert(event.locationInWindow, from: nil)) as? CandidateButton {
            hover(button, event: event)
        }
        super.sendEvent(event)
    }

    private func placement(at caret: NSRect, for target: CompositionTarget) -> (NSRect, NSScreen)? {
        let client: AnyObject
        let editorScreen: NSScreen?
        switch target {
        case .trial(let view): client = view; editorScreen = view.window?.screen
        case .system(let host): client = host as AnyObject; editorScreen = nil
        }
        if lastClient !== client { lastCaret = nil }
        lastClient = client
        let screens = NSScreen.screens
        for rect in [caret, lastCaret].compactMap({ $0 }) {
            let point = NSPoint(x: rect.minX, y: rect.midY)
            if rect.height > 0, rect.maxY.isFinite, point.x.isFinite, point.y.isFinite,
               let screen = screens.first(where: { $0.frame.contains(point) }),
               rect == caret || editorScreen == nil || editorScreen == screen {
                lastCaret = rect
                return (rect, screen)
            }
        }
        guard let screen = editorScreen ?? NSScreen.main ?? screens.first else { return nil }
        let visible = screen.visibleFrame, pointer = NSEvent.mouseLocation
        let fallback = visible.contains(pointer) ? pointer : NSPoint(x: visible.midX, y: visible.midY)
        return (NSRect(origin: fallback, size: .zero), screen)
    }

    static func frame(for size: NSSize, at caret: NSRect, in visible: NSRect) -> NSRect {
        let width = min(size.width, visible.width), height = min(size.height, visible.height)
        let below = caret.minY - height - 4
        let proposed = below >= visible.minY ? below : caret.maxY + 4
        let x = max(visible.minX, min(caret.minX, visible.maxX - width))
        let y = max(visible.minY, min(proposed, visible.maxY - height))
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private func clearRowAndStack() {
        cardHeader.stopAnimation()
        NSLayoutConstraint.deactivate(fullWidthConstraints)
        fullWidthConstraints.removeAll(keepingCapacity: true)
        for view in row.arrangedSubviews {
            row.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for button in buttons {
            button.removeFromSuperview()
        }
        buttons.removeAll(keepingCapacity: true)
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
    }

    private func styledDetail(_ detail: String, style: CandidateDetailStyle, singleGlyph: Bool) -> NSAttributedString {
        if singleGlyph {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            return NSAttributedString(string: detail, attributes: [
                .font: NSFont.systemFont(ofSize: 15, weight: .medium),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph
            ])
        }

        switch style {
        case .aiSuggestion:
            let attributed = NSMutableAttributedString(string: detail, attributes: [
                .font: NSFont.systemFont(ofSize: 13.5, weight: .regular),
                .foregroundColor: NSColor.labelColor
            ])
            let ns = detail as NSString
            if detail.hasPrefix("AI   ") {
                attributed.addAttributes([
                    .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                    .foregroundColor: NSColor.controlAccentColor
                ], range: NSRange(location: 0, length: 2))
                if let openRange = detail.range(of: "   [", options: .backwards), detail.hasSuffix("]") {
                    let bracketStart = ns.range(of: "[", options: .backwards).location
                    if bracketStart != NSNotFound {
                        let candidateStart = 5
                        let candidateEnd = NSRange(openRange, in: detail).location
                        if candidateEnd > candidateStart {
                            attributed.addAttributes([
                                .font: NSFont.systemFont(ofSize: 14, weight: .medium),
                                .foregroundColor: NSColor.labelColor
                            ], range: NSRange(location: candidateStart, length: candidateEnd - candidateStart))
                        }
                        attributed.addAttributes([
                            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                            .foregroundColor: NSColor.secondaryLabelColor
                        ], range: NSRange(location: bracketStart, length: ns.length - bracketStart))
                    }
                }
            } else if detail.hasPrefix("AI ") {
                attributed.addAttributes([
                    .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                    .foregroundColor: NSColor.controlAccentColor
                ], range: NSRange(location: 0, length: 2))
                attributed.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor,
                                        range: NSRange(location: 2, length: ns.length - 2))
                let escRange = ns.range(of: "Esc 取消")
                if escRange.location != NSNotFound {
                    attributed.addAttributes([
                        .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
                        .foregroundColor: NSColor.secondaryLabelColor
                    ], range: escRange)
                }
            }
            return attributed

        case .dictation:
            let attributed = NSMutableAttributedString(string: detail, attributes: [
                .font: NSFont.systemFont(ofSize: 14, weight: .medium),
                .foregroundColor: NSColor.labelColor
            ])
            let ns = detail as NSString
            for hint in ["松开上屏", "再次触发听写上屏"] {
                let range = ns.range(of: hint)
                if range.location != NSNotFound {
                    attributed.addAttributes([
                        .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
                        .foregroundColor: NSColor.secondaryLabelColor
                    ], range: range)
                }
            }
            return attributed

        case .waiting:
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 3
            let attributed = NSMutableAttributedString(string: detail, attributes: [
                .font: NSFont.systemFont(ofSize: 13.5, weight: .regular),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph
            ])
            let ns = detail as NSString
            let escRange = ns.range(of: "按 Esc 取消")
            if escRange.location != NSNotFound {
                attributed.addAttributes([
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor
                ], range: escRange)
            } else {
                let fallbackRange = ns.range(of: "Esc 取消")
                if fallbackRange.location != NSNotFound {
                    attributed.addAttributes([
                        .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
                        .foregroundColor: NSColor.secondaryLabelColor
                    ], range: fallbackRange)
                }
            }
            return attributed

        case .message:
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 3.5
            return NSAttributedString(string: detail, attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .regular),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph
            ])

        case .explanation:
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 4.5
            paragraph.paragraphSpacing = 6
            return NSAttributedString(string: detail, attributes: [
                .font: NSFont.systemFont(ofSize: 13.5, weight: .regular),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph
            ])

        case .translation:
            let ns = detail as NSString
            let firstBreak = ns.range(of: "\n")
            let bodyParagraph = NSMutableParagraphStyle()
            bodyParagraph.lineSpacing = 4.5
            bodyParagraph.paragraphSpacing = 5
            let attributed = NSMutableAttributedString(string: detail, attributes: [
                .font: NSFont.systemFont(ofSize: 14.5, weight: .regular),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: bodyParagraph
            ])
            if firstBreak.location != NSNotFound {
                let headerRange = NSRange(location: 0, length: firstBreak.location)
                let headerParagraph = NSMutableParagraphStyle()
                headerParagraph.paragraphSpacing = 6
                attributed.addAttributes([
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                    .foregroundColor: NSColor.secondaryLabelColor,
                    .paragraphStyle: headerParagraph
                ], range: headerRange)
                let arrowRange = ns.range(of: "→", options: [], range: headerRange)
                if arrowRange.location != NSNotFound {
                    attributed.addAttribute(.foregroundColor, value: NSColor.controlAccentColor, range: arrowRange)
                }
            }
            return attributed

        case .plain, .actionMenu:
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 3
            return NSAttributedString(string: detail, attributes: [
                .font: NSFont.systemFont(ofSize: 13.5, weight: .regular),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph
            ])
        }
    }

    private func measureSingleLineWidth(of attributed: NSAttributedString, maxWidth: CGFloat) -> CGFloat {
        let rect = attributed.boundingRect(with: NSSize(width: maxWidth, height: CGFloat.greatestFiniteMagnitude),
                                           options: [.usesLineFragmentOrigin, .usesFontLeading])
        return ceil(rect.width)
    }

    private func cancelAnimations() {
        animationToken &+= 1
        animatingBounds = false
        contentView?.layer?.removeAllAnimations()
    }

    private func animateExpand(from previousFrame: NSRect, to targetFrame: NSRect) {
        guard let background = contentView as? PopoverVisualEffectView,
              let layer = background.layer else { return }
        background.layoutSubtreeIfNeeded()
        let endBounds = layer.bounds
        let endPosition = layer.position
        guard endBounds.width > 1, endBounds.height > 1 else { return }

        let expandingDownward = abs(previousFrame.maxY - targetFrame.maxY) <= abs(previousFrame.minY - targetFrame.minY)
        let startWidth = min(endBounds.width, max(60, previousFrame.width))
        let startHeight = min(endBounds.height, max(28, previousFrame.height))
        let startX = max(0, min(endBounds.width - startWidth, previousFrame.minX - targetFrame.minX))
        let startY: CGFloat = expandingDownward ? (endBounds.height - startHeight) : 0
        let startBounds = CGRect(x: startX, y: startY, width: startWidth, height: startHeight)
        // Keeping position synchronized with bounds.origin + anchorPoint * bounds.size locks Row 0 pixel-stationary.
        let startPosition = CGPoint(x: startX + layer.anchorPoint.x * startWidth,
                                    y: startY + layer.anchorPoint.y * startHeight)

        let token = animationToken
        animatingBounds = true

        let boundsSpring = CASpringAnimation(keyPath: "bounds")
        boundsSpring.fromValue = NSValue(rect: startBounds)
        boundsSpring.toValue = NSValue(rect: endBounds)
        boundsSpring.mass = 1.0
        boundsSpring.stiffness = 400
        boundsSpring.damping = 38
        boundsSpring.initialVelocity = 1.5
        boundsSpring.duration = boundsSpring.settlingDuration

        let positionSpring = CASpringAnimation(keyPath: "position")
        positionSpring.fromValue = NSValue(point: startPosition)
        positionSpring.toValue = NSValue(point: endPosition)
        positionSpring.mass = 1.0
        positionSpring.stiffness = 400
        positionSpring.damping = 38
        positionSpring.initialVelocity = 1.5
        positionSpring.duration = positionSpring.settlingDuration

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.animationToken == token else { return }
            self.animatingBounds = false
            self.invalidateShadow()
        }
        layer.add(boundsSpring, forKey: "expand-bounds")
        layer.add(positionSpring, forKey: "expand-position")
        CATransaction.commit()
    }

    private func animateCollapse(from startFrame: NSRect, to targetFrame: NSRect) {
        let token = animationToken
        animatingFrame = true
        setFrame(startFrame, display: false)

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.19
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            context.allowsImplicitAnimation = true
            self.animator().setFrame(targetFrame, display: true)
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.animationToken == token else { return }
                self.animatingFrame = false
                self.invalidateShadow()
            }
        })
    }

    func show(words: ArraySlice<String>, at caret: NSRect, clientLevel: Int, target: CompositionTarget,
              settings: ShortcutSettings, detail: String? = nil, labels: [String]? = nil,
              symbols: [String]? = nil, annotations: [String?]? = nil, detailStyle: CandidateDetailStyle = .plain,
              expandedColumns: Int? = nil,
              selectedSlot: Int = 0, onHover: ((Int) -> Void)? = nil,
              onPick: @escaping (Int) -> Void) {
        let wasVisible = isVisible
        let wasExpanded = isExpandedLayout
        let wasDetail = hadDetailLayout
        let previousVisualFrame: NSRect = {
            if animatingBounds, let presentation = contentView?.layer?.presentation() {
                let bounds = presentation.bounds
                if bounds.width > 1, bounds.height > 1 {
                    return NSRect(x: frame.minX + bounds.minX, y: frame.minY + bounds.minY,
                                  width: bounds.width, height: bounds.height)
                }
            }
            return frame
        }()
        cancelAnimations()

        self.onPick = onPick
        self.onHover = onHover
        if words.isEmpty || selectedSlot < 0 {
            self.selectedSlot = -1
        } else {
            self.selectedSlot = min(selectedSlot, words.count - 1)
        }
        pointerAtRefresh = NSEvent.mouseLocation
        selectionTime = ProcessInfo.processInfo.systemUptime
        guard let (anchor, screen) = placement(at: caret, for: target) else { return }
        let visible = screen.visibleFrame

        clearRowAndStack()

        let expanded = expandedColumns != nil && !words.isEmpty && !detailStyle.isCard && detailStyle != .actionMenu
        let singleGlyph = words.isEmpty && detail?.count == 1 && detailStyle == .plain
        let isCard = detailStyle.isCard && detail != nil
        let showsDictationHeader = detailStyle == .dictation && detail != nil

        gridScroll.isHidden = !expanded
        row.isHidden = expanded || words.isEmpty
        columnCount = max(1, min(expandedColumns ?? words.count, words.count, max(1, Int((visible.width - 32) / 54))))
        let hasAnnotations = annotations?.contains(where: { $0 != nil }) == true
        let widthCap: CGFloat = hasAnnotations ? 360 : 220
        let maxWidth = max(46, min(widthCap, (visible.width - 44) / CGFloat(max(1, words.count)) - row.spacing))

        if detailStyle == .actionMenu {
            row.spacing = 3
            row.edgeInsets = NSEdgeInsets(top: 5, left: 6, bottom: 5, right: 6)
        } else if isCard {
            row.spacing = 6
            row.edgeInsets = NSEdgeInsets(top: 7, left: 10, bottom: 8, right: 10)
        } else {
            row.spacing = CandidateGrid.columnSpacing
            row.edgeInsets = NSEdgeInsets(top: CandidateGrid.topInset, left: CandidateGrid.horizontalInset,
                                          bottom: CandidateGrid.bottomInset, right: CandidateGrid.horizontalInset)
        }

        for (slot, word) in words.enumerated() {
            let column = expanded ? slot % columnCount : slot
            let label = labels.flatMap { $0.indices.contains(column) ? $0[column] : nil } ?? settings.label(for: .candidate(column + 1))
            let button = CandidateButton(title: "", target: self, action: #selector(pick(_:)))
            button.tag = slot
            button.isBordered = false
            button.shortcut = label
            button.isGridCell = expanded
            button.symbolName = symbols.flatMap { $0.indices.contains(slot) ? $0[slot] : nil }
            button.annotation = annotations.flatMap { $0.indices.contains(slot) ? $0[slot] : nil }

            if detailStyle == .actionMenu {
                button.buttonStyle = .actionMenu
            } else if isCard {
                let isPrimary = slot == 0 && (detailStyle == .explanation || detailStyle == .translation)
                button.buttonStyle = isPrimary ? .primaryAction : .secondaryAction
            } else {
                button.buttonStyle = .candidate
            }

            button.showsShortcut = !expanded || slot / columnCount == max(0, self.selectedSlot) / columnCount
            button.style(word: word, fonts: candidateFonts)
            button.isCurrent = slot == self.selectedSlot && button.buttonStyle != .primaryAction && button.buttonStyle != .secondaryAction
            if onHover != nil {
                button.onPointer = { [weak self] button, event in self?.hover(button, event: event) }
            }
            button.lineBreakMode = .byTruncatingTail
            button.toolTip = word
            buttons.append(button)
            if expanded {
                grid.addSubview(button)
            }
        }

        if !expanded && !buttons.isEmpty {
            if isCard {
                let spacer = NSView()
                spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
                switch detailStyle {
                case .translation where buttons.count == 3:
                    // Leading: swap direction; Trailing: cancel + primary replace
                    row.addArrangedSubview(buttons[1])
                    row.addArrangedSubview(spacer)
                    row.addArrangedSubview(buttons[2])
                    row.addArrangedSubview(buttons[0])
                case .explanation where buttons.count == 2:
                    // Trailing: close + primary copy
                    row.addArrangedSubview(spacer)
                    row.addArrangedSubview(buttons[1])
                    row.addArrangedSubview(buttons[0])
                default:
                    row.addArrangedSubview(spacer)
                    for button in buttons { row.addArrangedSubview(button) }
                }
            } else {
                for button in buttons {
                    row.addArrangedSubview(button)
                    if detailStyle != .actionMenu {
                        button.widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth).isActive = true
                    }
                }
            }
        }

        if expanded {
            grid.selectedRow = max(0, self.selectedSlot) / columnCount
            layoutGrid(in: visible)
        }

        if isCard {
            switch detailStyle {
            case .explanation:
                cardHeader.configure(title: "AI 解释", symbol: "book.closed", tint: .controlAccentColor, spinning: false)
            case .translation:
                cardHeader.configure(title: "AI 翻译", symbol: "globe", tint: .controlAccentColor, spinning: false)
            case .waiting(let action):
                cardHeader.configure(title: "AI \(action)", symbol: nil, tint: .controlAccentColor, spinning: true)
            case .message:
                cardHeader.configure(title: "提示", symbol: "info.circle.fill", tint: .secondaryLabelColor, spinning: false)
            default:
                break
            }
            stack.addArrangedSubview(cardHeader)
            stack.addArrangedSubview(topDivider)
            stack.addArrangedSubview(scroll)
            if !row.isHidden {
                stack.addArrangedSubview(bottomDivider)
                stack.addArrangedSubview(row)
            }
        } else if showsDictationHeader {
            cardHeader.configure(title: "语音听写", symbol: "mic.fill", tint: .systemRed, spinning: false)
            stack.addArrangedSubview(cardHeader)
            stack.addArrangedSubview(topDivider)
            stack.addArrangedSubview(scroll)
        } else {
            // Keep row first and gridScroll second so Pinyin composition layout invariants always hold.
            stack.addArrangedSubview(row)
            stack.addArrangedSubview(gridScroll)
            if detail != nil {
                if !row.isHidden || !gridScroll.isHidden {
                    stack.addArrangedSubview(detailDivider)
                }
                stack.addArrangedSubview(scroll)
            }
        }

        if let detail {
            let styled = styledDetail(detail, style: detailStyle, singleGlyph: singleGlyph)
            let horizontalInset: CGFloat = singleGlyph ? 4 : (isCard || showsDictationHeader ? 12 : 10)
            let verticalInset: CGFloat = singleGlyph ? 4 : (isCard ? 10 : (showsDictationHeader ? 8 : 6))
            preview.textContainerInset = NSSize(width: horizontalInset, height: verticalInset)
            scroll.hasVerticalScroller = !singleGlyph

            let wordWidth = expanded ? gridScroll.fittingSize.width : (row.isHidden ? 0 : row.fittingSize.width)
            let maxCardWidth = min(visible.width - 24, (detailStyle == .explanation || detailStyle == .translation) ? 480 : 420)
            let naturalWidth = measureSingleLineWidth(of: styled, maxWidth: maxCardWidth - 2 * horizontalInset) + 2 * horizontalInset + 20

            let width: CGFloat
            if singleGlyph {
                width = 36
            } else if detailStyle == .explanation || detailStyle == .translation {
                width = min(visible.width - 24, max(300, max(wordWidth, min(maxCardWidth, naturalWidth))))
            } else if isCard {
                width = min(visible.width - 24, max(230, max(wordWidth, min(400, naturalWidth))))
            } else if showsDictationHeader {
                width = min(visible.width - 24, max(220, min(440, naturalWidth)))
            } else if detailStyle == .aiSuggestion {
                width = min(visible.width - 16, max(wordWidth, min(560, naturalWidth)))
            } else {
                width = min(visible.width - 16, max(200, max(wordWidth, min(480, naturalWidth))))
            }

            let scrollerAllowance: CGFloat = singleGlyph ? 0 : 12
            preview.frame.size.width = max(1, width - scrollerAllowance)
            preview.textContainer?.containerSize = NSSize(width: max(1, preview.frame.width - 2 * horizontalInset),
                                                          height: CGFloat.greatestFiniteMagnitude)
            preview.textStorage?.setAttributedString(styled)
            preview.alignment = singleGlyph ? .center : .natural
            preview.layoutManager?.ensureLayout(for: preview.textContainer!)
            let textHeight = preview.layoutManager?.usedRect(for: preview.textContainer!).height ?? 20

            let shown: CGFloat
            if singleGlyph {
                shown = max(36, ceil(textHeight) + 12)
                preview.textContainerInset.height = floor((shown - textHeight) / 2)
            } else {
                let maxDetailHeight = min((detailStyle == .explanation || detailStyle == .translation) ? 280 : 220,
                                          visible.height / 3)
                shown = min(max(30, ceil(textHeight) + 2 * verticalInset + 2), maxDetailHeight)
            }

            scroll.setFrameSize(NSSize(width: width, height: shown))
            scroll.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.deactivate(scroll.constraints.filter { $0.identifier == "preview-size" })
            let dimensions = [scroll.widthAnchor.constraint(equalToConstant: width),
                              scroll.heightAnchor.constraint(equalToConstant: shown)]
            for constraint in dimensions { constraint.identifier = "preview-size" }
            NSLayoutConstraint.activate(dimensions)
            preview.scrollRangeToVisible(NSRange(location: 0, length: 0))
            preview.setAccessibilityLabel(detail)
        }

        for view in [cardHeader, topDivider, detailDivider, bottomDivider] where view.superview === stack {
            fullWidthConstraints.append(view.widthAnchor.constraint(equalTo: stack.widthAnchor))
        }
        if isCard, !row.isHidden, row.superview === stack {
            fullWidthConstraints.append(row.widthAnchor.constraint(equalTo: stack.widthAnchor))
        }
        NSLayoutConstraint.activate(fullWidthConstraints)

        let size = stack.fittingSize
        let targetFrame = Self.frame(for: size, at: anchor, in: visible)
        let hasDetail = detail != nil && !singleGlyph
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let heightGrew = targetFrame.height > previousVisualFrame.height + 2
        let heightShrank = targetFrame.height < previousVisualFrame.height - 2
        let aiWidthGrew = detailStyle == .aiSuggestion && targetFrame.width > previousVisualFrame.width + 6
            && targetFrame.height >= previousVisualFrame.height - 1
        let aiWidthShrank = detailStyle == .aiSuggestion && wasDetail && hasDetail
            && targetFrame.width < previousVisualFrame.width - 6
            && targetFrame.height <= previousVisualFrame.height + 1

        let shouldAnimateExpand = !reduceMotion && wasVisible && !singleGlyph && (
            (!wasExpanded && expanded && heightGrew)
            || ((hasDetail && (!wasDetail || detailStyle == .aiSuggestion || isCard)) && (heightGrew || aiWidthGrew))
        )
        let shouldAnimateCollapse = !reduceMotion && wasVisible && !singleGlyph && !words.isEmpty && !shouldAnimateExpand && (
            (wasExpanded && !expanded && heightShrank)
            || (wasDetail && !hasDetail && heightShrank)
            || (wasDetail && detailStyle == .aiSuggestion && (heightShrank || aiWidthShrank))
        )
        isExpandedLayout = expanded
        hadDetailLayout = hasDetail

        level = .init(rawValue: max(NSWindow.Level.popUpMenu.rawValue, clientLevel + 1))
        if shouldAnimateCollapse {
            orderFrontRegardless()
            if expanded, buttons.indices.contains(self.selectedSlot) {
                contentView?.layoutSubtreeIfNeeded()
                scrollGrid(to: self.selectedSlot)
            }
            animateCollapse(from: previousVisualFrame, to: targetFrame)
        } else {
            if animatingFrame {
                animatingFrame = false
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    setFrame(targetFrame, display: true)
                }
            } else {
                setFrame(targetFrame, display: true)
            }
            invalidateShadow()
            orderFrontRegardless()
            if expanded, buttons.indices.contains(self.selectedSlot) {
                contentView?.layoutSubtreeIfNeeded()
                scrollGrid(to: self.selectedSlot)
            }
            if shouldAnimateExpand {
                animateExpand(from: previousVisualFrame, to: targetFrame)
            }
        }
    }

    private func layoutGrid(in visible: NSRect) {
        let pitch = CandidateGrid.rowPitch
        let buttonHeight = CandidateGrid.buttonHeight
        let topInset = CandidateGrid.topInset
        let padding = CandidateGrid.horizontalInset
        let spacing = CandidateGrid.columnSpacing
        let rows = (buttons.count + columnCount - 1) / columnCount
        let maxVisibleHeight = max(CandidateGrid.totalHeight(forRows: 1), visible.height / 3)
        let maxRowsFit = max(1, Int((maxVisibleHeight - topInset - CandidateGrid.bottomInset - buttonHeight) / pitch) + 1)
        let visibleRowCount = min(rows, 7, maxRowsFit)
        let scroller = rows > visibleRowCount && gridScroll.scrollerStyle == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        let totalSpacing = CGFloat(max(0, columnCount - 1)) * spacing
        let maxWidth = min(210, floor((visible.width - 2 * padding - totalSpacing - scroller) / CGFloat(columnCount)))
        var widths = Array(repeating: min(52, maxWidth), count: columnCount)
        for button in buttons {
            let column = button.tag % columnCount
            widths[column] = min(maxWidth, max(widths[column], button.intrinsicContentSize.width))
        }
        var left = padding
        for (slot, button) in buttons.enumerated() {
            let column = slot % columnCount
            if column == 0 { left = padding }
            button.frame = NSRect(x: left, y: topInset + CGFloat(slot / columnCount) * pitch,
                                  width: widths[column], height: buttonHeight)
            left += widths[column] + spacing
        }
        let width = widths.reduce(2 * padding + totalSpacing, +)
        grid.setFrameSize(NSSize(width: width, height: CandidateGrid.totalHeight(forRows: rows)))
        NSLayoutConstraint.deactivate(gridSize)
        gridSize = [gridScroll.widthAnchor.constraint(equalToConstant: width + scroller),
                    gridScroll.heightAnchor.constraint(equalToConstant: CandidateGrid.totalHeight(forRows: visibleRowCount))]
        NSLayoutConstraint.activate(gridSize)
    }

    func dismiss() {
        cancelAnimations()
        isExpandedLayout = false
        hadDetailLayout = false
        cardHeader.stopAnimation()
        onPick = nil
        onHover = nil
        selectedSlot = -1
        lastClient = nil
        lastCaret = nil
        preview.string = ""
        if animatingFrame {
            animatingFrame = false
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                setFrame(frame, display: false)
            }
        }
        orderOut(nil)
    }

    @objc private func pick(_ sender: NSButton) {
        guard isVisible, buttons.indices.contains(sender.tag), buttons[sender.tag] === sender else { return }
        highlight(slot: sender.tag)
        onPick?(sender.tag)
    }

    private func scrollGrid(to slot: Int) {
        guard buttons.indices.contains(slot) else { return }
        var rect = buttons[slot].frame
        if slot < columnCount {
            rect.size.height += rect.minY
            rect.origin.y = 0
        } else if slot >= buttons.count - columnCount {
            rect.size.height += CandidateGrid.bottomInset
        }
        grid.scrollToVisible(rect)
    }

    func highlight(slot: Int) {
        guard buttons.indices.contains(slot) else { return }
        pointerAtRefresh = NSEvent.mouseLocation
        selectionTime = ProcessInfo.processInfo.systemUptime
        setSelectedSlot(slot)
        if !gridScroll.isHidden { scrollGrid(to: slot) }
    }

    private func hover(_ button: CandidateButton, event: NSEvent) {
        guard isVisible, event.window === self, event.timestamp >= selectionTime,
              buttons.indices.contains(button.tag), buttons[button.tag] === button,
              button.bounds.contains(button.convert(event.locationInWindow, from: nil)),
              convertPoint(toScreen: event.locationInWindow) != pointerAtRefresh else { return }
        pointerAtRefresh = nil
        guard selectedSlot != button.tag else { return }
        setSelectedSlot(button.tag)
        onHover?(button.tag)
    }

    private func setSelectedSlot(_ slot: Int) {
        guard selectedSlot != slot else { return }
        if !gridScroll.isHidden && selectedSlot / columnCount != slot / columnCount {
            for index in [selectedSlot, slot] where buttons.indices.contains(index) {
                let start = index / columnCount * columnCount
                for button in buttons[start..<min(start + columnCount, buttons.count)] {
                    button.showsShortcut = index == slot
                    if let word = button.toolTip { button.style(word: word, fonts: candidateFonts) }
                }
            }
            grid.selectedRow = slot / columnCount
        }
        if buttons.indices.contains(selectedSlot) { buttons[selectedSlot].isCurrent = false }
        selectedSlot = slot
        let button = buttons[slot]
        if button.buttonStyle != .primaryAction && button.buttonStyle != .secondaryAction {
            button.isCurrent = true
        }
    }
}
