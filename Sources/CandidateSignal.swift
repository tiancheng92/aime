import AppKit
import QuartzCore

/// The logo and prediction label share the space before the numbered slots.
final class CandidateEmblem: NSView {
    private static let sideInset: CGFloat = 8
    private static let matrixWidth: CGFloat = 22
    private static let dividerInset: CGFloat = 1
    static var width: CGFloat { CandidateTheme.current == .graphite ? 0 : sideInset * 2 + matrixWidth + dividerInset }
    static let predictionWidth: CGFloat = 84
    private let dots = CAGradientLayer()
    private let inactive = NSBezierPath()
    private let dash = NSBezierPath()
    private let stencil = CAShapeLayer()

    var prediction = false {
        didSet {
            guard oldValue != prediction else { return }
            stopSignal()
            dots.isHidden = prediction
            setAccessibilityElement(prediction)
            setAccessibilityLabel(prediction ? "下词预测" : nil)
            needsDisplay = true
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(false)
        setAccessibilityRole(.staticText)
        wantsLayer = true
        layer?.zPosition = CandidateDepth.textPlane + 1

        // Pixel rendition of Artwork/AIME-mark.svg. The legs slope outwards
        // and the green dash is separate from both feet, unlike a letter A.
        let rows = [
            "....###....",
            "....###....",
            "...#####...",
            "...##.##...",
            "..##...##..",
            "..##...##..",
            ".##.....##.",
            ".##.....##.",
            "##..+++..##",
            "##..+++..##"
        ]
        let lit = CGMutablePath()
        for (y, row) in rows.reversed().enumerated() {
            for (x, pixel) in row.enumerated() {
                let cell = CGRect(x: 2 * x, y: 2 * y, width: 2, height: 2)
                let dot = cell.insetBy(dx: 0.25, dy: 0.25)
                switch pixel {
                case "#": lit.addEllipse(in: dot)
                case "+": dash.appendOval(in: dot)
                default: inactive.appendOval(in: dot)
                }
            }
        }
        dots.name = "candidate-emblem"
        dots.bounds.size = CGSize(width: rows[0].count * 2, height: rows.count * 2)
        stencil.frame = dots.bounds
        stencil.path = lit
        dots.mask = stencil
        dots.shadowPath = lit
        dots.shadowOffset = .zero
        dots.shadowRadius = 2.5
        layer?.addSublayer(dots)
        refreshColors()
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dots.position = CGPoint(x: Self.sideInset + dots.bounds.midX, y: bounds.midY)
        stencil.contentsScale = layer?.contentsScale ?? 2
        CATransaction.commit()
    }

    func refreshColors() {
        stopSignal()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint = CandidateTheme.current.accent.cgColor
            dots.colors = [tint, tint]
            dots.locations = nil
            dots.shadowColor = tint
            dots.shadowOpacity = isDark ? 0.65 : 0.20
        }
        CATransaction.commit()
        needsDisplay = true
    }

    private var isDark: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

    /// Rise from the feet on entry, then follow the selection with a shorter
    /// glint. Coalesce rapid events instead of rewinding an unfinished sweep.
    func signal(entering: Bool = false, towardRight: Bool = true) {
        guard !isHidden, !prediction, !CandidateMotion.reduceMotion else { return }
        // An idle panel can retain a completed animation until its next commit.
        let now = dots.convertTime(CACurrentMediaTime(), from: nil)
        if !entering, let active = dots.animation(forKey: "signal"), now < active.beginTime + active.duration { return }
        let start = entering ? CGPoint(x: 0.5, y: -0.75) : CGPoint(x: towardRight ? -0.75 : 1.75, y: 0.15)
        let end = CGPoint(x: 1 - start.x, y: 1 - start.y)
        // Overscan keeps the bright band clear of both edges at rest.
        let sweep = CABasicAnimation(keyPath: "locations")
        sweep.fromValue = [0, 0.01, 0.15, 0.29, 1]
        let settled: [NSNumber] = [0, 0.71, 0.85, 0.99, 1]
        sweep.toValue = settled
        sweep.beginTime = now
        sweep.duration = entering ? 0.48 : 0.24
        sweep.timingFunction = CAMediaTimingFunction(name: .linear)
        sweep.preferredFrameRateRange = CandidateMotion.frameRate
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint = CandidateTheme.current.accent
            let peak = isDark ? NSColor.white : CandidateTheme.current.skin.light
            let ahead = tint.withAlphaComponent(entering ? 0.36 : 1).cgColor
            dots.colors = [tint.cgColor, tint.cgColor, peak.cgColor, ahead, ahead]
        }
        dots.startPoint = start
        dots.endPoint = end
        dots.locations = settled
        dots.add(sweep, forKey: "signal")
        CATransaction.commit()
    }

    func stopSignal() { dots.removeAnimation(forKey: "signal") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    override func draw(_ dirtyRect: NSRect) {
        let color = CandidateTheme.current.accent
        if prediction {
            let glow = NSShadow()
            glow.shadowOffset = .zero
            glow.shadowBlurRadius = 5
            glow.shadowColor = CandidateTheme.current == .graphite ? nil : color.withAlphaComponent(isDark ? 0.65 : 0.20)
            let text = "✦  下词预测" as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: color, .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .shadow: glow
            ]
            text.draw(at: NSPoint(x: 10, y: floor(bounds.midY - text.size(withAttributes: attributes).height / 2)),
                      withAttributes: attributes)
        } else {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.cgContext.translateBy(x: dots.frame.minX, y: dots.frame.minY)
            color.withAlphaComponent(isDark ? 0.10 : 0.09).setFill()
            inactive.fill()
            let green = isDark ? NSColor(srgbRed: 0.02, green: 0.96, blue: 0.63, alpha: 1)
                               : NSColor(srgbRed: 0, green: 0.53, blue: 0.32, alpha: 1)
            green.setFill()
            dash.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        NSColor.labelColor.withAlphaComponent(0.22).setFill()
        NSRect(x: bounds.maxX - Self.dividerInset, y: bounds.midY - 9, width: 0.5, height: 18).fill()
    }
}

/// Decoration lives on the moving selection, never on the text or its hit area.
/// The row and the flipped grid share a design but have opposite lower edges.
@MainActor
final class CandidateKeyLight {
    private let rail = CAGradientLayer()
    private let stencil = CAShapeLayer()
    private let bevel = CAShapeLayer()
    private let accents = CAShapeLayer()
    private let dots = CAShapeLayer()
    private let prism = CAGradientLayer()
    private let flipped: Bool
    private var theme: CandidateTheme?
    private var dark = false
    private var size = CGSize.zero

    init(flipped: Bool) { self.flipped = flipped }

    func install(on pill: CALayer, face: CALayer) {
        rail.anchorPoint = .zero
        rail.startPoint = CGPoint(x: 0, y: 0.5)
        rail.endPoint = CGPoint(x: 1, y: 0.5)
        rail.shadowOffset = .zero
        rail.shadowRadius = 3
        pill.addSublayer(rail)
        accents.name = "candidate-corner-lights"
        accents.lineCap = .round
        accents.lineWidth = 1.15
        accents.fillColor = nil
        pill.addSublayer(accents)
        dots.name = "candidate-matrix"
        face.addSublayer(dots)
        prism.name = "candidate-prism"
        prism.anchorPoint = .zero
        prism.startPoint = CGPoint(x: 0, y: flipped ? 0 : 1)
        prism.endPoint = CGPoint(x: 1, y: flipped ? 1 : 0)
        face.addSublayer(prism)
        for shape in [stencil, bevel, accents, dots] { shape.contentsScale = 2 }
    }

    func update(theme: CandidateTheme, light: NSColor, dark: Bool, contrast: Bool) {
        let changed = theme != self.theme || dark != self.dark
        self.dark = dark
        self.theme = theme
        let skin = theme.skin
        let secondary = dark ? skin.secondary : skin.print
        let tint = light.cgColor
        let clear = light.withAlphaComponent(0).cgColor
        let peak = light.blended(withFraction: dark ? 0.68 : 0.45, of: dark ? .white : .black) ?? light
        rail.locations = [0, 0.30, 0.5, 0.70, 1]
        rail.shadowColor = tint
        rail.shadowOpacity = dark ? 0.87 : 0
        rail.shadowRadius = theme == .ice || theme == .amber ? 3 : 2
        rail.opacity = contrast ? 1 : 0.88
        rail.isHidden = theme == .graphite
        rail.superlayer?.mask = theme == .circuit ? bevel : nil
        rail.mask = nil
        rail.name = "candidate-light-rail"
        rail.colors = [clear, tint, peak.cgColor, tint, clear]
        accents.strokeColor = tint
        accents.lineWidth = theme == .circuit ? 0.9 : 1.15
        accents.opacity = theme == .circuit ? 0.64 : 0.76
        accents.isHidden = theme != .amber && theme != .circuit
        dots.isHidden = theme != .amber || contrast
        prism.opacity = dark ? 1 : 0.46
        prism.isHidden = contrast || (theme != .ice && theme != .aurora && theme != .spectrum)
        switch theme {
        case .graphite: break
        case .ice:
            // A broad, slanted facet inside the glass, leaving just one lit lower edge.
            prism.colors = [clear, light.withAlphaComponent(0.10).cgColor, clear, secondary.withAlphaComponent(0.10).cgColor]
            prism.locations = [0, 0.37, 0.40, 1]
        case .amber:
            rail.opacity = 0.36
            dots.fillColor = light.withAlphaComponent(dark ? 0.24 : 0.20).cgColor
            if dots.path == nil {
                let pattern = CGMutablePath()
                // Fixed pitch keeps the points round as the face widens.
                for row in 0..<16 {
                    for col in 0..<256 {
                        let r: CGFloat = (row + col) % 4 == 0 ? 0.92 : 0.62
                        let x = CGFloat(col) * 3 + (row.isMultiple(of: 2) ? 1 : 2.5)
                        pattern.addEllipse(in: CGRect(x: x, y: CGFloat(row) * 2.5 + 1, width: r, height: r))
                    }
                }
                dots.path = pattern
            }
        case .aurora, .circuit, .spectrum:
            rail.mask = stencil
            rail.name = "candidate-\(theme.rawValue)"
            rail.colors = [secondary.cgColor, tint, peak.cgColor, secondary.cgColor, tint]
            prism.colors = [light.withAlphaComponent(0.15).cgColor, clear, secondary.withAlphaComponent(0.28).cgColor]
            prism.locations = [0, 0.43, 1]
        }
        if changed {
            stop()
            accents.path = nil
            stencil.path = nil
            bevel.path = nil
            if size != .zero { layout(size, motion: nil, force: true) }
        }
    }

    /// All paths use points above the lower edge. Keep a constant number of
    /// segments per theme so Core Animation can interpolate a width reversal.
    func layout(_ dimensions: CGSize, motion: CABasicAnimation?, force: Bool = false) {
        guard let theme else { return }
        if dimensions == size && motion == nil && !force {
            stop()
            return
        }
        size = dimensions
        guard !rail.isHidden else { return }
        let w = size.width, h = size.height
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: flipped ? h - y : y) }
        func trace(_ layer: CAShapeLayer, _ path: CGPath) {
            let previous = layer.presentation()?.path ?? layer.path
            layer.path = path
            if let previous, let change = motion?.copy() as? CABasicAnimation {
                change.keyPath = "path"
                change.fromValue = previous
                change.toValue = path
                layer.add(change, forKey: "trace-width")
            }
        }
        stop()
        rail.position = .zero
        rail.bounds.size = size
        prism.bounds.size = size
        if let motion {
            rail.add(motion, forKey: "rail-width")
            if !prism.isHidden { prism.add(motion, forKey: "prism-width") }
        }
        let path = CGMutablePath()
        switch theme {
        case .graphite: return
        case .ice, .amber:
            let bottom = point(0, theme == .amber ? -2 : 0).y
            rail.position = CGPoint(x: 0, y: bottom - 0.5)
            rail.bounds.size.height = 1
            guard theme == .amber else { return }
            for dx: CGFloat in [-1, 1] {
                for dy: CGFloat in [-1, 1] {
                    let x = dx < 0 ? w - 1 : 1
                    let y = dy < 0 ? h - 1 : 1
                    path.addLines(between: [point(x + 6 * dx, y), point(x + 2.5 * dx, y),
                                            point(x, y + 2.5 * dy), point(x, y + 6 * dy)])
                }
            }
            for i in -7...7 {
                let x = w / 2 + CGFloat(i) * min(2.75, w / 18)
                path.move(to: CGPoint(x: x, y: bottom))
                path.addLine(to: CGPoint(x: x + 0.18, y: bottom))
            }
            trace(accents, path)
        case .aurora:
            // Two tapering strands meet at the inflection and fan out at the ends.
            for shift: CGFloat in [0, 1.6] {
                path.move(to: point(4, 5.6 + shift))
                path.addCurve(to: point(w - 4, 5.6 + shift),
                              control1: point(w * 0.36, -5 + shift * 2),
                              control2: point(w * 0.61, 5.8 - shift))
                path.addCurve(to: point(4, 5.6 + shift),
                              control1: point(w * 0.58, 2.2 + shift),
                              control2: point(w * 0.30, -3 + shift * 2))
                path.closeSubpath()
            }
            trace(stencil, path)
        case .circuit:
            let outline = CGMutablePath()
            outline.addLines(between: [point(0, 2), point(2, 0), point(w - 6, 0), point(w, 6),
                                       point(w, h - 2), point(w - 2, h), point(6, h), point(0, h - 6)])
            outline.closeSubpath()
            trace(bevel, outline)
            trace(accents, outline)
            let wire = CGMutablePath()
            wire.addLines(between: [point(1, 5), point(6, 5), point(9, 2), point(w * 0.58, 2),
                                    point(w * 0.58 + 2, 4), point(w - 8, 4), point(w - 4, 8)])
            wire.addLines(between: [point(w - 2, h - 4), point(w - 7, h - 4), point(w - 9, h - 2),
                                    point(w * 0.55, h - 2)])
            path.addPath(wire.copy(strokingWithWidth: 0.8, lineCap: .round, lineJoin: .bevel, miterLimit: 1))
            for p in [point(6, 5), point(w * 0.58, 2), point(w - 4, 8), point(w * 0.55, h - 2)] {
                path.addEllipse(in: CGRect(x: p.x - 1.25, y: p.y - 1.25, width: 2.5, height: 2.5))
            }
            trace(stencil, path)
        case .spectrum:
            let levels: [CGFloat] = [1, 2, 3, 1.5, 2, 4, 3, 1.5, 1, 2.5, 3, 1.5, 2, 4, 2.5, 1.5, 1]
            let pitch = max(0.5, min(5, (w - 13) / CGFloat(levels.count)))
            let bar = min(2, pitch * 0.58)
            for (index, level) in levels.enumerated() {
                let x = w / 2 + CGFloat(index - 8) * pitch
                let y = point(x, flipped ? level + 0.6 : 0.6).y
                path.addRoundedRect(in: CGRect(x: x - bar / 2, y: y, width: bar, height: level),
                                    cornerWidth: bar / 2, cornerHeight: bar / 2)
            }
            trace(stencil, path)
        }
    }

    func illuminate(towardRight: Bool) {
        guard let theme else { return }
        func pulse(_ layer: CALayer, _ keyPath: String, _ values: [Any], _ key: String) {
            let light = CAKeyframeAnimation(keyPath: keyPath)
            light.values = values
            light.duration = theme == .aurora ? 0.42 : (dark ? 0.28 : 0.24)
            light.preferredFrameRateRange = CandidateMotion.frameRate
            light.timingFunction = CandidateMotion.easeInOutSine
            layer.add(light, forKey: key)
        }
        guard !rail.isHidden, let center = rail.locations else { return }
        let leading: [NSNumber] = towardRight ? [0, 0.54, 0.78, 0.91, 1] : [0, 0.09, 0.22, 0.46, 1]
        pulse(rail, "locations", [rail.presentation()?.locations ?? center, leading, center], "rail-glow")
        switch theme {
        case .graphite: break
        case .ice:
            if dark {
                pulse(rail, "shadowRadius", [3, 5.5, 3], "ice-flare")
            } else {
                pulse(rail, "transform.scale.y", [1, 1.65, 1], "ice-ink")
            }
        case .amber:
            pulse(accents, "opacity", [accents.opacity, 1, accents.opacity], "corner-glow")
            pulse(accents, "lineWidth", [1.15, dark ? 1.75 : 1.50, 1.15], "corner-flare")
        case .aurora:
            pulse(prism, "locations", [[0, 0.43, 1], [0, towardRight ? 0.81 : 0.15, 1], [0, 0.43, 1]], "aurora-flow")
        case .circuit:
            pulse(rail, "opacity", [dark ? 0.45 : 0.65, 1, 0.60, 1, rail.opacity], "circuit-charge")
        case .spectrum:
            // Scale from the baseline, including the inverted coordinate system of the grid.
            func beat(_ factor: CGFloat) -> NSValue {
                let offset = flipped ? size.height * (1 - factor) : 0
                return NSValue(caTransform3D: CATransform3DTranslate(CATransform3DMakeScale(1, factor, 1),
                                                                    0, offset / factor, 0))
            }
            pulse(rail, "transform", [beat(1), beat(0.42), beat(dark ? 1.29 : 1.16), beat(0.74), beat(1)], "spectrum-beat")
        }
    }

    func stop() {
        for layer in [rail, prism, accents, stencil, bevel] as [CALayer] {
            layer.removeAllAnimations()
        }
    }
}
