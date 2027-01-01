import AppKit
import QuartzCore

/// The custom artwork fills the card. A standard radio cell only tracks
/// clicks over the native indicator and title, which we don't draw.
private final class ThemeSwatchCell: NSButtonCell {
    override func hitTest(for event: NSEvent, in cellFrame: NSRect, of controlView: NSView) -> NSCell.HitResult {
        let point = controlView.convert(event.locationInWindow, from: nil)
        guard controlView.isMousePoint(point, in: cellFrame) else { return [] }
        return isEnabled ? [.contentArea, .trackableArea] : .contentArea
    }
}

/// Each radio button previews the same motif used behind the working candidate strip.
final class ThemeSwatch: NSButton {
    let theme: CandidateTheme
    private var hover = false

    init(theme: CandidateTheme) {
        self.theme = theme
        super.init(frame: .zero)
        cell = ThemeSwatchCell(textCell: "")
        setButtonType(.radio)
        isBordered = false
        title = theme.title
        identifier = NSUserInterfaceItemIdentifier("theme.\(theme.rawValue)")
        setAccessibilityLabel(theme.title)
        wantsLayer = true
        focusRingType = .exterior
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited],
                                       owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: 90, height: 56) }
    // AppKit doesn't group borderless radio buttons for arrow navigation.
    // Handle only plain arrows while a swatch itself owns keyboard focus.
    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              event.specialKey == .leftArrow || event.specialKey == .rightArrow,
              let group = superview as? NSStackView else {
            super.keyDown(with: event)
            return
        }
        let items = group.arrangedSubviews.compactMap { $0 as? ThemeSwatch }.filter { $0.isEnabled && !$0.isHidden }
        guard let index = items.firstIndex(of: self) else { return }
        let offset = event.specialKey == .rightArrow ? 1 : -1
        let next = items[(index + offset + items.count) % items.count]
        if window?.makeFirstResponder(next) == true { next.sendAction(next.action, to: next.target) }
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }
    override func mouseEntered(with event: NSEvent) { setHover(true) }
    override func mouseExited(with event: NSEvent) { setHover(false) }
    private func setHover(_ value: Bool) {
        guard hover != value else { return }
        hover = value
        guard state != .on else { return }
        needsDisplay = true
        Self.animateChange(on: self)
    }

    static func animateChange(on view: NSView) {
        guard view.window?.isVisible == true, !view.isHiddenOrHasHiddenAncestor,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.16
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        view.layer?.add(fade, forKey: "theme-fade")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let active = state == .on
        let tint = theme.accent
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.7, dy: 0.7), xRadius: 8, yRadius: 8)
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        if dark {
            tint.withAlphaComponent(isHighlighted ? 0.24 : active ? 0.13 : hover ? 0.10 : 0.045).setFill()
            path.fill()
        } else {
            let paper = theme.skin.paper
            let base = paper.withAlphaComponent(isHighlighted ? 1 : active ? 0.92 : hover ? 0.72 : 0.49)
            NSGradient(starting: base, ending: active ? base : .white)?.draw(in: path, angle: isFlipped ? 90 : -90)
        }
        (active ? tint : tint.withAlphaComponent(contrast ? 0.58 : hover ? 0.46 : dark ? 0.16 : 0.25)).setStroke()
        path.lineWidth = active ? 1.3 : 0.6
        path.stroke()
        let art = NSRect(x: 8, y: isFlipped ? 4 : 25, width: bounds.width - 16, height: bounds.height - 29)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: art, xRadius: 4, yRadius: 4).addClip()
        NSGraphicsContext.current?.cgContext.setAlpha(active || hover ? 1 : dark ? 0.85 : 0.92)
        Self.drawPattern(theme, in: art, dark: dark)
        NSGraphicsContext.restoreGraphicsState()

        let label = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: active ? .semibold : .medium),
            .foregroundColor: active ? tint : NSColor.labelColor
        ])
        let size = label.size()
        let x = (bounds.width - size.width) / 2
        let y = (isFlipped ? bounds.height - 15 : 15) - size.height / 2
        label.draw(at: NSPoint(x: floor(x), y: floor(y)))
        if active {
            let mark = NSRect(x: x - 12, y: y + (size.height - 6) / 2, width: 6, height: 6)
            tint.setFill()
            NSBezierPath(ovalIn: mark).fill()
        }
    }

    static func drawPattern(_ theme: CandidateTheme, in rect: NSRect, dark: Bool) {
        let tint = dark ? theme.skin.light : theme.actionTint
        let end = dark ? theme.skin.secondary : theme.skin.print
        let wide = rect.width > 180
        let w = rect.width, h = rect.height
        func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            NSPoint(x: rect.minX + x * w, y: rect.minY + y * h)
        }
        switch theme {
        case .graphite:
            guard !wide else { return }
            let key = NSRect(x: rect.midX - w * 0.19, y: rect.midY - 8, width: w * 0.38, height: 16)
            tint.withAlphaComponent(0.18).setFill()
            NSBezierPath(roundedRect: key, xRadius: 4, yRadius: 4).fill()
            for x in [0.14, 0.5, 0.86] {
                let dash = NSRect(x: rect.minX + w * (x - 0.1), y: rect.midY - 1, width: w * 0.2, height: 2)
                tint.withAlphaComponent(x == 0.5 ? 1 : 0.5).setFill()
                NSBezierPath(roundedRect: dash, xRadius: 1, yRadius: 1).fill()
            }
        case .ice:
            for i in -2...2 {
                let beam = NSBezierPath()
                let t = CGFloat(i)
                beam.move(to: point(0, 0.5 + t * 0.23))
                beam.curve(to: point(1, 0.5 - t * 0.23), controlPoint1: point(0.45, 0.5 + t * 0.06),
                           controlPoint2: point(0.55, 0.5 - t * 0.06))
                beam.lineWidth = i == 0 ? 1.6 : dark ? 0.8 : 1
                (i < 0 ? end : tint).withAlphaComponent(i == 0 ? 1 : dark ? 0.55 : 0.63).setStroke()
                beam.stroke()
            }
        case .amber:
            let step: CGFloat = wide ? 8 : 5
            let size: CGFloat = wide ? 2 : 2.5
            for x in stride(from: rect.minX + 2, to: rect.maxX, by: step) {
                for y in stride(from: rect.minY + 2, to: rect.maxY, by: step) {
                    (dark ? tint : end).withAlphaComponent(0.67 + 0.32 * sin((x + y) / 10)).setFill()
                    NSBezierPath(roundedRect: NSRect(x: x, y: y, width: size, height: size), xRadius: 0.6, yRadius: 0.6).fill()
                }
            }
        case .aurora:
            for i in 0..<15 {
                let wave = NSBezierPath()
                let t = CGFloat(i) / 14
                wave.move(to: point(0, 0.5 + 0.38 * t))
                wave.curve(to: point(1, 0.12 + t * 0.61), controlPoint1: point(0.35, -0.9 + t),
                           controlPoint2: point(0.6, 2.05 - 1.4 * t))
                (tint.blended(withFraction: t, of: end) ?? tint).withAlphaComponent(0.6).setStroke()
                wave.lineWidth = wide ? 1.5 : 0.85
                wave.stroke()
            }
        case .circuit:
            for sign: CGFloat in [-1, 1] {
                for i in 0..<3 {
                    let t = CGFloat(i)
                    func node(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
                        point(0.5 + sign * (0.5 - x), 0.5 + sign * (y - 0.5))
                    }
                    let line = NSBezierPath()
                    line.move(to: node(0, 0.44 + 0.18 * t))
                    line.line(to: node(0.15 + 0.07 * t, 0.44 + 0.18 * t))
                    line.line(to: node(0.22 + 0.07 * t, 0.16 + 0.18 * t))
                    let via = node(0.47 + 0.06 * t, 0.16 + 0.18 * t)
                    line.line(to: via)
                    tint.setStroke()
                    line.stroke()
                    tint.setFill()
                    NSBezierPath(ovalIn: NSRect(x: via.x - 2, y: via.y - 2, width: 4, height: 4)).fill()
                }
            }
        case .spectrum:
            let pitch: CGFloat = wide ? 8 : 4
            for x in stride(from: rect.minX + 2, to: rect.maxX - 1, by: pitch) {
                let v = 0.12 + 0.85 * abs(sin(x / 13) * cos(x / 6))
                let bar = NSRect(x: x, y: rect.midY - v*h/2, width: pitch * 0.58, height: v*h)
                let mix = 0.45 + 0.45 * sin(x / 23)
                (tint.blended(withFraction: mix, of: end) ?? tint).setFill()
                NSBezierPath(roundedRect: bar, xRadius: 1, yRadius: 1).fill()
            }
        }
    }
}
