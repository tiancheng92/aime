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

@MainActor
private enum CandidateMotion {
    static let easeOutCubic = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    static let easeOutExpo = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)
    static let easeInOutSine = CAMediaTimingFunction(controlPoints: 0.37, 0.0, 0.63, 1.0)

    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    static func spring(keyPath: String, from: Any, to: Any,
                       stiffness: CGFloat, damping: CGFloat, mass: CGFloat = 1.0,
                       velocity: CGFloat = 0) -> CASpringAnimation {
        let animation = CASpringAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.mass = mass
        animation.stiffness = stiffness
        animation.damping = damping
        animation.initialVelocity = velocity
        animation.duration = animation.settlingDuration
        return animation
    }
}

private final class PopoverVisualEffectView: NSVisualEffectView {
    private let topHighlight = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .popover
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        topHighlight.zPosition = 100
        layer?.addSublayer(topHighlight)
        updateBorderColor()
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        topHighlight.frame = CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)
        CATransaction.commit()
    }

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
        layer?.borderColor = (dark ? NSColor.white.withAlphaComponent(0.19) : NSColor.black.withAlphaComponent(0.11)).cgColor
        topHighlight.backgroundColor = (dark ? NSColor.white.withAlphaComponent(0.12) : NSColor.white.withAlphaComponent(0.55)).cgColor
    }
}

private final class CandidateHairlineView: NSView {
    var horizontalInset: CGFloat = 0

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 1) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.withAlphaComponent(0.45).setFill()
        let x = horizontalInset
        let width = max(0, bounds.width - 2 * horizontalInset)
        NSRect(x: x, y: floor(bounds.midY), width: width, height: 0.5).fill()
    }
}

/// Live pulsing red dot with an expanding nonlinear ring for active voice dictation.
private final class RecordingPulseView: NSView {
    private let ringLayer = CALayer()
    private let dotLayer = CALayer()
    private var animating = false

    override var intrinsicContentSize: NSSize { NSSize(width: 18, height: 18) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        ringLayer.cornerRadius = 8
        dotLayer.cornerRadius = 4
        layer?.addSublayer(ringLayer)
        layer?.addSublayer(dotLayer)
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        ringLayer.bounds = CGRect(x: 0, y: 0, width: 16, height: 16)
        ringLayer.position = center
        dotLayer.bounds = CGRect(x: 0, y: 0, width: 8, height: 8)
        dotLayer.position = center
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            dotLayer.backgroundColor = NSColor.systemRed.cgColor
            ringLayer.backgroundColor = NSColor.systemRed.withAlphaComponent(0.32).cgColor
        }
    }

    func startAnimating() {
        updateColors()
        guard !animating else { return }
        animating = true
        guard !CandidateMotion.reduceMotion else {
            ringLayer.opacity = 0.45
            return
        }
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.55
        scale.toValue = 1.25
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0.75
        opacity.toValue = 0.0
        let group = CAAnimationGroup()
        group.animations = [scale, opacity]
        group.duration = 1.35
        group.timingFunction = CandidateMotion.easeOutCubic
        group.repeatCount = .infinity
        ringLayer.add(group, forKey: "dictation-pulse")
    }

    func stopAnimating() {
        animating = false
        ringLayer.removeAllAnimations()
        ringLayer.opacity = 0
    }
}

/// Compact 4-bar nonlinear oscillating waveform shown on the dictation header while listening.
private final class DictationWaveformView: NSView {
    private var bars: [CALayer] = []
    private var animating = false

    override var intrinsicContentSize: NSSize { NSSize(width: 24, height: 14) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        for _ in 0..<4 {
            let bar = CALayer()
            bar.cornerRadius = 1.25
            bar.cornerCurve = .continuous
            layer?.addSublayer(bar)
            bars.append(bar)
        }
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let barWidth: CGFloat = 2.5
        let spacing: CGFloat = 3.0
        let totalWidth = CGFloat(bars.count) * barWidth + CGFloat(bars.count - 1) * spacing
        let startX = (bounds.width - totalWidth) / 2
        let baseHeights: [CGFloat] = [5, 11, 8, 6]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in bars.enumerated() {
            let h = baseHeights[i]
            let x = startX + CGFloat(i) * (barWidth + spacing)
            bar.bounds = CGRect(x: 0, y: 0, width: barWidth, height: h)
            bar.position = CGPoint(x: x + barWidth / 2, y: bounds.midY)
        }
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color = NSColor.systemRed.withAlphaComponent(0.78).cgColor
            for bar in bars { bar.backgroundColor = color }
        }
    }

    func startAnimating() {
        updateColors()
        guard !animating else { return }
        animating = true
        guard !CandidateMotion.reduceMotion else { return }
        let peaks: [CGFloat] = [1.85, 0.48, 1.55, 1.95]
        let durations: [CFTimeInterval] = [0.56, 0.44, 0.62, 0.50]
        let offsets: [CFTimeInterval] = [0.0, 0.14, 0.28, 0.08]
        for (i, bar) in bars.enumerated() {
            let anim = CABasicAnimation(keyPath: "transform.scale.y")
            anim.fromValue = i == 1 ? 1.15 : 0.65
            anim.toValue = peaks[i]
            anim.duration = durations[i]
            anim.beginTime = CACurrentMediaTime() + offsets[i]
            anim.autoreverses = true
            anim.repeatCount = .infinity
            anim.timingFunction = CandidateMotion.easeInOutSine
            bar.add(anim, forKey: "wave")
        }
    }

    func stopAnimating() {
        animating = false
        for bar in bars { bar.removeAllAnimations() }
    }
}

private final class CandidateCardHeaderView: NSView {
    private let iconBadge = NSView()
    private let iconView = NSImageView()
    private let pulseView = RecordingPulseView()
    private let spinner = NSProgressIndicator()
    private let titleLabel = NSTextField(labelWithString: "")
    private let trailingBadge = NSTextField(labelWithString: "")
    private let waveform = DictationWaveformView()
    private let stack = NSStackView()
    private var badgeTint: NSColor = .controlAccentColor

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        iconBadge.wantsLayer = true
        iconBadge.layer?.cornerRadius = 6
        iconBadge.layer?.cornerCurve = .continuous
        iconBadge.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            iconBadge.widthAnchor.constraint(equalToConstant: 21),
            iconBadge.heightAnchor.constraint(equalToConstant: 21)
        ])

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconBadge.addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 12.5),
            iconView.heightAnchor.constraint(equalToConstant: 12.5)
        ])

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        iconBadge.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 13),
            spinner.heightAnchor.constraint(equalToConstant: 13)
        ])

        pulseView.isHidden = true
        pulseView.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            pulseView.widthAnchor.constraint(equalToConstant: 18),
            pulseView.heightAnchor.constraint(equalToConstant: 18)
        ])

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail

        trailingBadge.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        trailingBadge.textColor = .secondaryLabelColor
        trailingBadge.isHidden = true
        trailingBadge.setContentHuggingPriority(.required, for: .horizontal)

        waveform.isHidden = true
        waveform.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            waveform.widthAnchor.constraint(equalToConstant: 24),
            waveform.heightAnchor.constraint(equalToConstant: 14)
        ])

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 7, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(iconBadge)
        stack.addArrangedSubview(pulseView)
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(spacer)
        stack.addArrangedSubview(trailingBadge)
        stack.addArrangedSubview(waveform)
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        updateHeaderTint()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateHeaderTint()
    }

    private func updateHeaderTint() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            iconBadge.layer?.backgroundColor = badgeTint.withAlphaComponent(dark ? 0.22 : 0.13).cgColor
            layer?.backgroundColor = (dark ? NSColor.white.withAlphaComponent(0.025) : NSColor.black.withAlphaComponent(0.02)).cgColor
        }
    }

    func configure(title: String, symbol: String?, tint: NSColor, spinning: Bool,
                   trailing: String? = nil, dictationLive: Bool = false) {
        badgeTint = tint
        titleLabel.stringValue = title
        updateHeaderTint()

        if let trailing, !trailing.isEmpty {
            trailingBadge.stringValue = trailing
            trailingBadge.isHidden = false
        } else {
            trailingBadge.stringValue = ""
            trailingBadge.isHidden = true
        }

        if dictationLive {
            iconBadge.isHidden = true
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            pulseView.isHidden = false
            pulseView.startAnimating()
            waveform.isHidden = false
            waveform.startAnimating()
            return
        }

        pulseView.stopAnimating()
        pulseView.isHidden = true
        waveform.stopAnimating()
        waveform.isHidden = true
        iconBadge.isHidden = false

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
        pulseView.stopAnimating()
        waveform.stopAnimating()
    }
}

private final class CandidateButton: NSButton {
    var shortcut = ""
    var showsShortcut = true
    var isGridCell = false
    var usesSharedSelectionPill = false
    var buttonStyle: CandidateButtonStyle = .candidate
    var symbolName: String?
    var annotation: String?
    var onPointer: ((CandidateButton, NSEvent) -> Void)?
    private var tracking: NSTrackingArea?
    @objc private(set) var isHovered = false
    private var wordText = ""
    private var regularTitle = NSAttributedString()
    private var selectedTitle = NSAttributedString()
    private var shortcutInset: CGFloat = 0
    private var symbolImage: NSImage?
    private var cachedIntrinsicSize: NSSize = .zero
    private var regularTitleHeight: CGFloat = 0
    private var selectedTitleHeight: CGFloat = 0
    private static var symbolCache: [String: NSImage] = [:]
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
            let cacheKey = "\(symbolName)|\(iconSize)|\(weight.rawValue)"
            if let cached = Self.symbolCache[cacheKey] {
                symbolImage = cached
            } else if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: iconSize, weight: weight)) {
                Self.symbolCache[cacheKey] = image
                symbolImage = image
            } else {
                symbolImage = nil
            }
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
            let regularSize = regularTitle.size()
            let selectedSize = selectedTitle.size()
            regularTitleHeight = ceil(regularSize.height)
            selectedTitleHeight = ceil(selectedSize.height)
            let textWidth = ceil(max(regularSize.width, selectedSize.width) + shortcutInset)
            cachedIntrinsicSize = NSSize(width: textWidth + 18, height: 30)
        case .actionMenu:
            shortcutInset = 0
            regularTitle = NSAttributedString(string: word, attributes: [.font: Self.actionFont, .foregroundColor: NSColor.labelColor])
            selectedTitle = NSAttributedString(string: word, attributes: [.font: Self.actionFont, .foregroundColor: NSColor.alternateSelectedControlTextColor])
            let regularSize = regularTitle.size()
            regularTitleHeight = ceil(regularSize.height)
            selectedTitleHeight = regularTitleHeight
            var width: CGFloat = 18 // horizontal padding (9 + 9)
            let keycap = leadingKeycapSize
            if keycap.width > 0 { width += keycap.width + 6 }
            if symbolImage != nil { width += 14 + 5 }
            width += ceil(regularSize.width)
            cachedIntrinsicSize = NSSize(width: width, height: 32)
        case .primaryAction:
            shortcutInset = 0
            regularTitle = NSAttributedString(string: word, attributes: [.font: Self.actionFont, .foregroundColor: NSColor.alternateSelectedControlTextColor])
            selectedTitle = regularTitle
            let regularSize = regularTitle.size()
            regularTitleHeight = ceil(regularSize.height)
            selectedTitleHeight = regularTitleHeight
            var width: CGFloat = 20 // horizontal padding (10 + 10)
            if symbolImage != nil { width += 13 + 5 }
            width += ceil(regularSize.width)
            let hint = trailingHintSize
            if hint.width > 0 { width += 5 + hint.width }
            cachedIntrinsicSize = NSSize(width: max(56, width), height: 27)
        case .secondaryAction:
            shortcutInset = 0
            regularTitle = NSAttributedString(string: word, attributes: [.font: Self.secondaryFont, .foregroundColor: NSColor.labelColor])
            selectedTitle = NSAttributedString(string: word, attributes: [.font: Self.secondaryFont, .foregroundColor: NSColor.alternateSelectedControlTextColor])
            let regularSize = regularTitle.size()
            regularTitleHeight = ceil(regularSize.height)
            selectedTitleHeight = regularTitleHeight
            var width: CGFloat = 20 // horizontal padding (10 + 10)
            if symbolImage != nil { width += 13 + 5 }
            width += ceil(regularSize.width)
            let hint = trailingHintSize
            if hint.width > 0 { width += 5 + hint.width }
            cachedIntrinsicSize = NSSize(width: max(56, width), height: 27)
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

    // A panel that opens under a resting pointer receives mouseEntered without any movement. Like
    // hover selection, the hover tint waits for real motion, so an untouched candidate never looks
    // half-selected beside the current one.
    override func mouseEntered(with event: NSEvent) { onPointer?(self, event) }

    override func mouseExited(with event: NSEvent) {
        if isHovered {
            isHovered = false
            needsDisplay = true
        }
    }

    override func mouseMoved(with event: NSEvent) {
        if !isHovered, bounds.contains(convert(event.locationInWindow, from: nil)) {
            isHovered = true
            needsDisplay = true
        }
        onPointer?(self, event)
    }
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

    override var intrinsicContentSize: NSSize { cachedIntrinsicSize }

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
        let radius: CGFloat = 7.5
        if isCurrent {
            if !usesSharedSelectionPill {
                NSColor.controlAccentColor.setFill()
                NSBezierPath(roundedRect: highlight, xRadius: radius, yRadius: radius).fill()
            }
        } else if isHighlighted {
            NSColor.labelColor.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: highlight, xRadius: radius, yRadius: radius).fill()
        } else if isHovered {
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: highlight, xRadius: radius, yRadius: radius).fill()
        }

        let height = isCurrent ? selectedTitleHeight : regularTitleHeight
        let rect = NSRect(x: 9 + shortcutInset, y: floor((bounds.height - height) / 2),
                          width: max(0, bounds.width - 18 - shortcutInset), height: height)
        attributedTitle.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func drawActionMenuItem() {
        let highlight = bounds.insetBy(dx: 0, dy: 1)
        let radius: CGFloat = 7.5
        if isCurrent {
            if !usesSharedSelectionPill {
                NSColor.controlAccentColor.setFill()
                NSBezierPath(roundedRect: highlight, xRadius: radius, yRadius: radius).fill()
            }
        } else if isHighlighted {
            NSColor.controlAccentColor.withAlphaComponent(0.20).setFill()
            NSBezierPath(roundedRect: highlight, xRadius: radius, yRadius: radius).fill()
        } else if isHovered {
            NSColor.labelColor.withAlphaComponent(0.075).setFill()
            NSBezierPath(roundedRect: highlight, xRadius: radius, yRadius: radius).fill()
        }

        var x: CGFloat = 9
        let keycap = leadingKeycapSize
        if keycap.width > 0 {
            let capRect = NSRect(x: x, y: floor((bounds.height - keycap.height) / 2), width: keycap.width, height: keycap.height)
            let capPath = NSBezierPath(roundedRect: capRect, xRadius: 4.5, yRadius: 4.5)
            let capBg: NSColor = isCurrent
                ? NSColor.white.withAlphaComponent(0.24)
                : NSColor.labelColor.withAlphaComponent(isHovered ? 0.10 : 0.065)
            capBg.setFill()
            capPath.fill()
            let capBorder: NSColor = isCurrent
                ? NSColor.white.withAlphaComponent(0.28)
                : NSColor.separatorColor.withAlphaComponent(0.45)
            capBorder.setStroke()
            capPath.lineWidth = 0.5
            capPath.stroke()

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

        let titleHeight = isCurrent ? selectedTitleHeight : regularTitleHeight
        let textRect = NSRect(x: x, y: floor((bounds.height - titleHeight) / 2),
                              width: max(0, bounds.width - x - 9), height: titleHeight)
        attributedTitle.draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func drawCardActionButton() {
        let pill = bounds.insetBy(dx: 0, dy: 0.5)
        let radius: CGFloat = 7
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
            NSColor.white.withAlphaComponent(0.18).setStroke()
            path.lineWidth = 0.5
            path.stroke()
        } else {
            let fillAlpha: CGFloat = isHighlighted ? 0.16 : (isHovered ? 0.105 : 0.055)
            NSColor.labelColor.withAlphaComponent(fillAlpha).setFill()
            path.fill()
            NSColor.separatorColor.withAlphaComponent(0.42).setStroke()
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
        let rightReserve = hint.width > 0 ? (hint.width + 14) : 10
        let titleHeight = isCurrent ? selectedTitleHeight : regularTitleHeight
        let textRect = NSRect(x: x, y: floor((bounds.height - titleHeight) / 2),
                              width: max(0, bounds.width - x - rightReserve), height: titleHeight)
        attributedTitle.draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])

        if hint.width > 0 {
            let hintRect = NSRect(x: bounds.width - 8 - hint.width,
                                  y: floor((bounds.height - hint.height) / 2),
                                  width: hint.width, height: hint.height)
            let badgePath = NSBezierPath(roundedRect: hintRect, xRadius: 4, yRadius: 4)
            let badgeBg: NSColor = buttonStyle == .primaryAction
                ? NSColor.white.withAlphaComponent(0.20)
                : NSColor.labelColor.withAlphaComponent(0.06)
            badgeBg.setFill()
            badgePath.fill()

            let hintColor: NSColor = buttonStyle == .primaryAction
                ? NSColor.white.withAlphaComponent(0.92)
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
    /// The result card's title for a custom action; nil shows 「AI 解释」.
    var resultTitle: String?
    private let row = NSStackView()
    private let rowSelectionPill = CALayer()
    private let grid = CandidateGrid()
    private let gridSelectionPill = CALayer()
    private let gridScroll = NSScrollView()
    private var buttons: [CandidateButton] = []
    private var buttonWidthConstraints: [NSLayoutConstraint] = []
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
    private var lastDetailText: String?
    private var lastDetailStyle: CandidateDetailStyle = .plain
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
        row.wantsLayer = true
        Self.configureSelectionPill(rowSelectionPill)
        row.layer?.insertSublayer(rowSelectionPill, at: 0)

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.addArrangedSubview(row)

        grid.wantsLayer = true
        Self.configureSelectionPill(gridSelectionPill)
        grid.layer?.insertSublayer(gridSelectionPill, at: 0)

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
        scroll.wantsLayer = true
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

    private static func configureSelectionPill(_ pill: CALayer) {
        pill.cornerRadius = 7.5
        pill.cornerCurve = .continuous
        pill.zPosition = -1
        pill.borderWidth = 0.5
        pill.opacity = 0
        pill.isHidden = true
    }

    private func updateSelectionPillAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let accent = NSColor.controlAccentColor.cgColor
            let rim = NSColor.white.withAlphaComponent(0.22).cgColor
            for pill in [rowSelectionPill, gridSelectionPill] {
                pill.backgroundColor = accent
                pill.borderColor = rim
            }
        }
    }

    private func selectionPillRect(for button: CandidateButton) -> CGRect {
        var rect = button.frame.insetBy(dx: 0, dy: 1)
        if button.isGridCell {
            rect.size.width = min(rect.width, button.intrinsicContentSize.width)
        }
        return rect
    }

    private func updateSelectionPill(animated: Bool) {
        updateSelectionPillAppearance()
        let activePill = isExpandedLayout ? gridSelectionPill : rowSelectionPill
        let inactivePill = isExpandedLayout ? rowSelectionPill : gridSelectionPill

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        inactivePill.removeAllAnimations()
        inactivePill.isHidden = true
        inactivePill.opacity = 0
        CATransaction.commit()

        guard buttons.indices.contains(selectedSlot),
              buttons[selectedSlot].usesSharedSelectionPill else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            activePill.removeAllAnimations()
            activePill.isHidden = true
            activePill.opacity = 0
            CATransaction.commit()
            return
        }

        let targetButton = buttons[selectedSlot]
        let targetRect = selectionPillRect(for: targetButton)
        guard targetRect.width > 1, targetRect.height > 1 else { return }
        let targetPosition = CGPoint(x: targetRect.midX, y: targetRect.midY)
        let targetBounds = CGRect(origin: .zero, size: targetRect.size)

        let wasHidden = activePill.isHidden || activePill.opacity < 0.05
        let fromPosition = activePill.presentation()?.position ?? activePill.position
        let fromBounds = activePill.presentation()?.bounds ?? activePill.bounds

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        activePill.removeAllAnimations()
        activePill.isHidden = false
        activePill.position = targetPosition
        activePill.bounds = targetBounds
        activePill.opacity = 1
        CATransaction.commit()

        guard animated, !CandidateMotion.reduceMotion else { return }

        if wasHidden {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.0
            fade.toValue = 1.0
            fade.duration = 0.12
            fade.timingFunction = CandidateMotion.easeOutCubic
            let pop = CandidateMotion.spring(keyPath: "transform.scale", from: 0.92, to: 1.0,
                                             stiffness: 560, damping: 34, mass: 0.8)
            activePill.add(fade, forKey: "pill-fade")
            activePill.add(pop, forKey: "pill-pop")
        } else if abs(fromPosition.x - targetPosition.x) > 0.5
                    || abs(fromPosition.y - targetPosition.y) > 0.5
                    || abs(fromBounds.width - targetBounds.width) > 0.5
                    || abs(fromBounds.height - targetBounds.height) > 0.5 {
            let move = CandidateMotion.spring(keyPath: "position",
                                              from: NSValue(point: fromPosition),
                                              to: NSValue(point: targetPosition),
                                              stiffness: 560, damping: 36, mass: 0.85, velocity: 1.4)
            let resize = CandidateMotion.spring(keyPath: "bounds",
                                                from: NSValue(rect: fromBounds),
                                                to: NSValue(rect: targetBounds),
                                                stiffness: 560, damping: 36, mass: 0.85, velocity: 1.4)
            activePill.add(move, forKey: "pill-move")
            activePill.add(resize, forKey: "pill-resize")
        }
    }

    private func animatePopIn(singleGlyph: Bool) {
        guard !CandidateMotion.reduceMotion,
              let layer = contentView?.layer else { return }
        layer.removeAnimation(forKey: "pop-opacity")
        layer.removeAnimation(forKey: "pop-scale")
        layer.removeAnimation(forKey: "pop-translate")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.0
        fade.toValue = 1.0
        fade.duration = singleGlyph ? 0.10 : 0.14
        fade.timingFunction = CandidateMotion.easeOutCubic
        layer.add(fade, forKey: "pop-opacity")

        guard !singleGlyph else { return }
        let scale = CandidateMotion.spring(keyPath: "transform.scale", from: 0.96, to: 1.0,
                                           stiffness: 520, damping: 34, mass: 0.85, velocity: 1.2)
        let translate = CandidateMotion.spring(keyPath: "transform.translation.y", from: 4.0, to: 0.0,
                                               stiffness: 520, damping: 34, mass: 0.85)
        layer.add(scale, forKey: "pop-scale")
        layer.add(translate, forKey: "pop-translate")
    }

    private func clearRowAndStack() {
        cardHeader.stopAnimation()
        NSLayoutConstraint.deactivate(fullWidthConstraints)
        fullWidthConstraints.removeAll(keepingCapacity: true)
        NSLayoutConstraint.deactivate(buttonWidthConstraints)
        buttonWidthConstraints.removeAll(keepingCapacity: true)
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
                    let candidateStart = 5
                    let candidateEnd = NSRange(openRange, in: detail).location
                    let bracketStart = candidateEnd + 3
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
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 4
            let attributed = NSMutableAttributedString(string: detail, attributes: [
                .font: NSFont.systemFont(ofSize: 14.5, weight: .medium),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph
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
            paragraph.lineSpacing = 3.5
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
            paragraph.lineSpacing = 4
            return NSAttributedString(string: detail, attributes: [
                .font: NSFont.systemFont(ofSize: 13.5, weight: .regular),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph
            ])

        case .explanation:
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 5
            paragraph.paragraphSpacing = 7
            return NSAttributedString(string: detail, attributes: [
                .font: NSFont.systemFont(ofSize: 13.8, weight: .regular),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph
            ])

        case .translation:
            let ns = detail as NSString
            let firstBreak = ns.range(of: "\n")
            let bodyParagraph = NSMutableParagraphStyle()
            bodyParagraph.lineSpacing = 5
            bodyParagraph.paragraphSpacing = 6
            let attributed = NSMutableAttributedString(string: detail, attributes: [
                .font: NSFont.systemFont(ofSize: 15, weight: .regular),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: bodyParagraph
            ])
            if firstBreak.location != NSNotFound {
                let headerRange = NSRange(location: 0, length: firstBreak.location)
                let headerParagraph = NSMutableParagraphStyle()
                headerParagraph.paragraphSpacing = 8
                attributed.addAttributes([
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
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

        let boundsSpring = CandidateMotion.spring(keyPath: "bounds",
                                                  from: NSValue(rect: startBounds), to: NSValue(rect: endBounds),
                                                  stiffness: 440, damping: 36, mass: 0.92, velocity: 1.4)
        let positionSpring = CandidateMotion.spring(keyPath: "position",
                                                    from: NSValue(point: startPosition), to: NSValue(point: endPosition),
                                                    stiffness: 440, damping: 36, mass: 0.92, velocity: 1.4)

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
            context.duration = 0.18
            context.timingFunction = CandidateMotion.easeOutExpo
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
            row.spacing = 4
            row.edgeInsets = NSEdgeInsets(top: 5, left: 6, bottom: 5, right: 6)
            row.layer?.backgroundColor = nil
        } else if isCard {
            row.spacing = 7
            row.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 9, right: 12)
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            effectiveAppearance.performAsCurrentDrawingAppearance {
                row.layer?.backgroundColor = (dark ? NSColor.white.withAlphaComponent(0.025) : NSColor.black.withAlphaComponent(0.022)).cgColor
            }
        } else {
            row.spacing = CandidateGrid.columnSpacing
            row.edgeInsets = NSEdgeInsets(top: CandidateGrid.topInset, left: CandidateGrid.horizontalInset,
                                          bottom: CandidateGrid.bottomInset, right: CandidateGrid.horizontalInset)
            row.layer?.backgroundColor = nil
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
                button.usesSharedSelectionPill = true
            } else if isCard {
                let isPrimary = slot == 0 && (detailStyle == .explanation || detailStyle == .translation)
                button.buttonStyle = isPrimary ? .primaryAction : .secondaryAction
                button.usesSharedSelectionPill = false
            } else {
                button.buttonStyle = .candidate
                button.usesSharedSelectionPill = true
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
                        let constraint = button.widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth)
                        constraint.isActive = true
                        buttonWidthConstraints.append(constraint)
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
                cardHeader.configure(title: resultTitle ?? "AI 解释", symbol: resultTitle == nil ? "book.closed.fill" : "sparkles",
                                     tint: .controlAccentColor, spinning: false, trailing: "⌘C 复制")
            case .translation:
                cardHeader.configure(title: "AI 翻译", symbol: "globe", tint: .controlAccentColor,
                                     spinning: false, trailing: "↩ 替换")
            case .waiting(let action):
                cardHeader.configure(title: "AI \(action)", symbol: nil, tint: .controlAccentColor,
                                     spinning: true, trailing: "Esc 取消")
            case .message:
                cardHeader.configure(title: "提示", symbol: "info.circle.fill", tint: .systemOrange,
                                     spinning: false)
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
            let finalizing = detail?.contains("正在整理") == true || detail?.contains("正在准备") == true
            cardHeader.configure(title: finalizing ? "语音听写" : "正在听写",
                                 symbol: "mic.fill", tint: .systemRed,
                                 spinning: finalizing, dictationLive: !finalizing)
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
        let reduceMotion = CandidateMotion.reduceMotion
        let detailChanged = wasVisible && wasDetail && hasDetail && (detail != lastDetailText || detailStyle != lastDetailStyle)
        let heightGrew = targetFrame.height > previousVisualFrame.height + 2
        let heightShrank = targetFrame.height < previousVisualFrame.height - 2
        let widthGrew = targetFrame.width > previousVisualFrame.width + 10 && targetFrame.height >= previousVisualFrame.height - 1
        let aiWidthGrew = detailStyle == .aiSuggestion && targetFrame.width > previousVisualFrame.width + 6
            && targetFrame.height >= previousVisualFrame.height - 1
        let aiWidthShrank = detailStyle == .aiSuggestion && wasDetail && hasDetail
            && targetFrame.width < previousVisualFrame.width - 6
            && targetFrame.height <= previousVisualFrame.height + 1

        let shouldAnimateExpand = !reduceMotion && wasVisible && !singleGlyph && (
            (!wasExpanded && expanded && heightGrew)
            || ((hasDetail && (!wasDetail || detailStyle == .aiSuggestion || isCard || showsDictationHeader)) && (heightGrew || aiWidthGrew || widthGrew))
            || (!expanded && !wasExpanded && !hasDetail && !wasDetail && widthGrew)
        )
        let shouldAnimateCollapse = !reduceMotion && wasVisible && !singleGlyph && !words.isEmpty && !shouldAnimateExpand && (
            (wasExpanded && !expanded && heightShrank)
            || (wasDetail && !hasDetail && heightShrank)
            || (wasDetail && detailStyle == .aiSuggestion && (heightShrank || aiWidthShrank))
        )
        isExpandedLayout = expanded
        hadDetailLayout = hasDetail
        lastDetailText = detail
        lastDetailStyle = detailStyle

        level = .init(rawValue: max(NSWindow.Level.popUpMenu.rawValue, clientLevel + 1))
        if shouldAnimateCollapse {
            orderFrontRegardless()
            contentView?.layoutSubtreeIfNeeded()
            updateSelectionPill(animated: false)
            if expanded, buttons.indices.contains(self.selectedSlot) {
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
            if !wasVisible || abs(targetFrame.width - previousVisualFrame.width) > 0.5
                || abs(targetFrame.height - previousVisualFrame.height) > 0.5 {
                invalidateShadow()
            }
            orderFrontRegardless()
            contentView?.layoutSubtreeIfNeeded()
            updateSelectionPill(animated: false)
            if expanded, buttons.indices.contains(self.selectedSlot) {
                scrollGrid(to: self.selectedSlot)
            }
            if !wasVisible {
                animatePopIn(singleGlyph: singleGlyph)
            } else if shouldAnimateExpand {
                animateExpand(from: previousVisualFrame, to: targetFrame)
            }
        }
        if detailChanged && !reduceMotion, let scrollLayer = scroll.layer {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = 0.13
            transition.timingFunction = CandidateMotion.easeOutCubic
            scrollLayer.add(transition, forKey: "detail-fade")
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
        lastDetailText = nil
        lastDetailStyle = .plain
        cardHeader.stopAnimation()
        rowSelectionPill.removeAllAnimations()
        rowSelectionPill.isHidden = true
        rowSelectionPill.opacity = 0
        gridSelectionPill.removeAllAnimations()
        gridSelectionPill.isHidden = true
        gridSelectionPill.opacity = 0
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
        let oldRow = selectedSlot >= 0 ? selectedSlot / columnCount : 0
        let newRow = slot / columnCount
        if !gridScroll.isHidden && oldRow != newRow {
            for rowIndex in [oldRow, newRow] {
                let start = rowIndex * columnCount
                guard start < buttons.count else { continue }
                for button in buttons[start..<min(start + columnCount, buttons.count)] {
                    button.showsShortcut = rowIndex == newRow
                    if let word = button.toolTip { button.style(word: word, fonts: candidateFonts) }
                }
            }
            grid.selectedRow = newRow
        }
        if buttons.indices.contains(selectedSlot) { buttons[selectedSlot].isCurrent = false }
        selectedSlot = slot
        let button = buttons[slot]
        if button.buttonStyle != .primaryAction && button.buttonStyle != .secondaryAction {
            button.isCurrent = true
        }
        updateSelectionPill(animated: true)
    }
}
