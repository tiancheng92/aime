import AppKit
import QuartzCore

/// Bevels and shadows give the panel depth while the glass and text stay level.
@MainActor
final class CandidateDepth {
    static let textPlane: CGFloat = 16
    private let edge = CAGradientLayer()
    private let glass = CAGradientLayer()
    private let trim = CandidateTrim()
    private let skylight = CAGradientLayer()
    private let reflection = CAGradientLayer()
    private let sheen = CAGradientLayer()
    private let reveal = CAGradientLayer()
    private let beam = CAGradientLayer()
    private var processing = false
    private let rowLight = CandidateKeyLight(flipped: false)
    private let gridLight = CandidateKeyLight(flipped: true)
    let row = CAGradientLayer()
    let grid = CAGradientLayer()
    private let rowFace = CAGradientLayer()
    private let gridFace = CAGradientLayer()
    weak var content: CALayer?
    private var thickRim = false
    private var restingShadow: Float = 0.45

    private var pointer: CGPoint?
    private var pressed = false
    private(set) var enabled = true
    private var reduceMotion = false
    private var activePill: CAGradientLayer?
    private let radius: CGFloat = 12

    func install(on backing: CALayer) {
        edge.name = "candidate-edge"
        glass.name = "candidate-glass"
        reflection.name = "candidate-reflection"
        for surface in [edge, glass] {
            surface.cornerRadius = radius
            surface.cornerCurve = .continuous
            surface.zPosition = surface === glass ? 8 : 1
            backing.addSublayer(surface)
        }
        glass.cornerRadius = radius - 1.25
        glass.borderWidth = 0.7
        glass.masksToBounds = true
        skylight.type = .radial
        skylight.startPoint = CGPoint(x: 0.5, y: 0.5)
        skylight.endPoint = CGPoint(x: 1, y: 1)
        skylight.bounds.size = CGSize(width: 360, height: 224)
        glass.addSublayer(skylight)
        trim.install(in: glass)
        reflection.type = .radial
        reflection.startPoint = CGPoint(x: 0.5, y: 0.5)
        reflection.endPoint = CGPoint(x: 1, y: 1)
        reflection.opacity = 0
        reflection.bounds.size = CGSize(width: 208, height: 148)
        glass.addSublayer(reflection)
        beam.name = "candidate-progress"
        beam.opacity = 0
        beam.anchorPoint = .zero
        beam.startPoint = CGPoint(x: 0, y: 0.5)
        beam.endPoint = CGPoint(x: 1, y: 0.5)
        beam.shadowOffset = .zero
        beam.shadowOpacity = 1
        beam.shadowRadius = 4
        glass.addSublayer(beam)

        sheen.name = "candidate-key-sheen"
        sheen.type = .radial
        sheen.startPoint = CGPoint(x: 0.5, y: 0.5)
        sheen.endPoint = CGPoint(x: 1, y: 1)
        sheen.bounds.size = CGSize(width: 96, height: 44)
        sheen.opacity = 0

        reveal.anchorPoint = .zero
        reveal.name = "candidate-reveal"
        reveal.colors = [NSColor.black.cgColor, NSColor.clear.cgColor]
        for (pill, face) in [(row, rowFace), (grid, gridFace)] {
            pill.name = "candidate-selection"
            pill.cornerRadius = 8.5
            pill.cornerCurve = .continuous
            pill.shadowRadius = 4
            pill.zPosition = -5
            pill.opacity = 0
            pill.isHidden = true
            // Anchor the cap on the left and clip the pointer light to it.
            face.name = "candidate-key-face"
            face.cornerRadius = 8
            face.cornerCurve = .continuous
            face.anchorPoint = .zero
            face.borderWidth = 0.5
            face.masksToBounds = true
            pill.addSublayer(face)
            (pill === row ? rowLight : gridLight).install(on: pill, face: face)
        }
    }

    /// Resolve dynamic colors only on appearance changes. Both the backdrop and
    /// the labels still follow the system appearance.
    func updateColors(appearance: NSAppearance, flipped: Bool) {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let solid = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        func tone(_ rgb: Int, _ alpha: CGFloat = 1) -> CGColor {
            CandidateSkin.color(rgb, alpha).cgColor
        }
        func fill(_ layer: CAGradientLayer, _ colors: [CGColor], _ stops: [NSNumber], flipped: Bool) {
            guard colors.count > 1 else {
                layer.colors = nil
                layer.backgroundColor = colors.first
                return
            }
            layer.backgroundColor = nil
            layer.startPoint = CGPoint(x: 0.5, y: flipped ? 0 : 1)
            layer.endPoint = CGPoint(x: 0.5, y: flipped ? 1 : 0)
            layer.locations = stops
            layer.colors = colors
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let theme = CandidateTheme.current
        let skin = theme.skin
        let amber = theme == .amber
        let flat = theme == .graphite
        let light = dark ? skin.light : skin.actionTint
        let palette = dark ? skin.darkFace : skin.lightFace
        let colors = palette.map { tone($0) }
        var side = [CGColor]()
        if !flat {
            let base = CandidateSkin.color(palette[2])
            let amounts = dark ? [0.68, 0.26, 0.12, amber ? 0.82 : 0.44] : [0.50, 0.65, 0.80, 0.54]
            side = amounts.map { (base.blended(withFraction: CGFloat($0), of: light) ?? base).cgColor }
        }
        let surface: [CGColor]
        let frame: [CGColor]
        edge.borderWidth = flat ? (contrast ? 1 : 0.5) : 0
        if flat {
            // Only the outer panel and moving face need a fill. Keep the glass for the progress indicator.
            frame = [dark ? tone(0x222326) : skin.paper.cgColor]
            surface = []
            edge.borderColor = light.withAlphaComponent(contrast ? 1 : 0.28).cgColor
            glass.borderColor = CGColor.clear
        } else if dark {
            // Neutral black behind the glyphs. Only the lip picks up the light.
            let opacity: CGFloat = solid || contrast ? 1 : 0.985
            let graphite = CandidateSkin.color(0x0b0b0d)
            func polish(_ amount: CGFloat) -> CGColor {
                (graphite.blended(withFraction: amount, of: light) ?? graphite).cgColor
            }
            frame = [tone(0x535356), tone(0x252527), tone(0x131315), tone(0x060607),
                     polish(0.24), tone(0x040405)]
            surface = [tone(0x1f1f21, opacity), tone(0x141416, opacity), tone(0x0c0c0d, opacity),
                       tone(0x080809, opacity), polish(0.11)]
            glass.borderColor = tone(0xffffff, contrast ? 0.84 : 0.035)
        } else {
            // Opaque enamel with a pigmented lip. Keep the ink crisp even over
            // a black editor and avoid a blue cast on warm or green themes.
            func wash(_ ink: NSColor, _ amount: CGFloat) -> CGColor {
                (skin.paper.blended(withFraction: amount, of: ink) ?? skin.paper).cgColor
            }
            frame = [wash(light, 0.25), wash(light, 0.10), wash(light, 0.23),
                     wash(light, 0.46), wash(light, 0.29), wash(light, 0.14)]
            surface = [tone(0xffffff), wash(.white, 0.84), wash(.white, 0.57),
                       skin.paper.cgColor, wash(.white, 0.58)]
            glass.borderColor = contrast ? light.cgColor : tone(0xffffff)
        }
        trim.update(theme, hidden: !dark || contrast || flat)
        skylight.isHidden = flat
        reflection.isHidden = flat
        sheen.isHidden = flat
        fill(edge, frame, [0, 0.07, 0.48, 0.92, 0.98, 1], flipped: flipped)
        fill(glass, surface, [0, 0.07, 0.48, 0.94, 1], flipped: flipped)
        let clearLight = light.withAlphaComponent(0).cgColor
        skylight.colors = [light.withAlphaComponent(dark ? 0.055 : 0.035).cgColor, clearLight]
        reflection.colors = [light.withAlphaComponent(contrast ? 0.04 : (dark ? 0.11 : 0.085)).cgColor,
                             light.withAlphaComponent(dark ? 0.04 : 0.025).cgColor, clearLight]
        reflection.locations = [0, 0.52, 1]
        sheen.colors = [light.withAlphaComponent(contrast ? 0.035 : (dark ? 0.10 : 0.065)).cgColor, clearLight]
        beam.colors = [clearLight, light.cgColor, dark ? tone(0xffffff) : skin.print.cgColor, light.cgColor, clearLight]
        beam.shadowOpacity = dark && !flat ? 1 : 0
        beam.shadowColor = light.cgColor
        restingShadow = flat ? 0 : (dark ? (amber ? 0.64 : 0.45) : 0.14)
        for (pill, face) in [(row, rowFace), (grid, gridFace)] {
            let inverted = pill === grid
            pill.cornerRadius = skin.radius
            face.cornerRadius = pill.cornerRadius - 0.5
            fill(pill, side, [0, 0.6, 0.92, 1], flipped: inverted)
            face.isHidden = !enabled
            fill(face, colors, [0, 0.12, 0.49, 0.91, 1], flipped: inverted)
            face.borderWidth = contrast ? 1 : (flat ? 0 : dark ? 0.5 : 0.65)
            face.borderColor = light.withAlphaComponent(contrast ? 1 : (dark && !amber ? 0.36 : 0.56)).cgColor
            // The settings preview can switch themes without changing width.
            if !pill.bounds.isEmpty { alignFace(face, on: pill) }
            pill.shadowColor = dark ? tone(0x000000) : skin.actionTint.cgColor
            pill.shadowOffset = CGSize(width: 0, height: inverted ? 2 : -2)
            pill.shadowOpacity = enabled ? restingShadow : 0
            (inverted ? gridLight : rowLight).update(theme: theme, light: light, dark: dark, contrast: contrast)
        }
        CATransaction.commit()
    }

    func motionChanged(reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
        if processing { updateBeam() }
        if reduceMotion {
            rowLight.stop()
            gridLight.stop()
            beam.removeAnimation(forKey: "fade")
            reset(animated: false)
            for key in activePill?.animationKeys() ?? [] where key.hasPrefix("pill-") {
                activePill?.removeAnimation(forKey: key)
            }
            for face in [rowFace, gridFace] { face.removeAnimation(forKey: "face-width") }
        }
    }

    /// Only an actual pending request gets a repeating animation. Keep its
    /// phase through candidate refreshes and stop it on every dismissal.
    func setProcessing(_ active: Bool, fade: Bool = false) {
        guard processing != active else {
            if !active && !fade { beam.removeAnimation(forKey: "fade") }
            return
        }
        processing = active
        updateBeam(fade: fade)
    }

    private func updateBeam(fade: Bool = false) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let lastPosition = fade ? beam.presentation()?.locations : nil
        beam.removeAllAnimations()
        beam.opacity = processing ? 1 : 0
        beam.locations = lastPosition ?? [0.26, 0.45, 0.50, 0.55, 0.74]
        if processing && !reduceMotion {
            let sweep = CAKeyframeAnimation(keyPath: "locations")
            sweep.values = [[0, 0, 0, 0, 0], [0, 0.19, 0.24, 0.29, 0.48],
                            [0.52, 0.71, 0.76, 0.81, 1], [1, 1, 1, 1, 1]]
            sweep.keyTimes = [0, 0.24, 0.76, 1]
            sweep.duration = 1.45
            sweep.repeatCount = .infinity
            beam.add(sweep, forKey: "sweep")
        } else if fade && !reduceMotion {
            let end = CABasicAnimation(keyPath: "opacity")
            end.fromValue = 1
            end.toValue = 0
            end.duration = 0.22
            beam.add(end, forKey: "fade")
        }
        CATransaction.commit()
    }

    func configure(enabled: Bool, reduceMotion: Bool, keepPointer: Bool = false, thickRim: Bool = false) {
        self.reduceMotion = reduceMotion
        if !keepPointer || reduceMotion || !enabled { reset(animated: false) }
        self.thickRim = thickRim
        self.enabled = enabled
        edge.isHidden = !enabled
        glass.isHidden = !enabled
    }

    #if AIME_CANDIDATE_AUDIT
    /// Comparison only. The label and the selected key are opaque at rest
    /// while the decorative layers appear underneath them.
    func fadeBehindText() -> TimeInterval {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.09
        fade.timingFunction = CandidateMotion.tracking
        fade.preferredFrameRateRange = CandidateMotion.frameRate
        for layer in [edge, glass] { layer.add(fade, forKey: "surface-entrance") }
        return fade.duration
    }

    func cancelSurfaceEntrance() {
        for layer in [edge, glass] { layer.removeAnimation(forKey: "surface-entrance") }
    }
    #endif

    /// The clipped edge, rim and glass share one timing curve even on reversal.
    func layout(_ size: CGSize, flipped: Bool, resize: CandidateMotion.Resize? = nil) {
        guard enabled, size.width > 3, size.height > 3 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        skylight.position = CGPoint(x: 45, y: flipped ? size.height : 0)
        for layer in [edge, glass] {
            let inset: CGFloat = layer === glass ? 0.85 : 0
            let ledge: CGFloat = layer === glass ? (thickRim ? 3.0 : 2.25) : 0
            let width = size.width - 2 * inset
            layer.bounds.size = CGSize(width: width, height: size.height - ledge - inset)
            layer.position = CGPoint(x: size.width / 2, y: size.height / 2 + (flipped ? -1 : 1) * (ledge - inset) / 2)
            layer.removeAnimation(forKey: "surface-width")
            layer.removeAnimation(forKey: "surface-center")
            if let resize, abs(resize.start - size.width) > 0.5, !reduceMotion {
                layer.add(resize.animation("bounds.size.width", from: max(1, resize.start - 2 * inset), to: width),
                          forKey: "surface-width")
                layer.add(resize.animation("position.x", from: resize.start / 2, to: size.width / 2),
                          forKey: "surface-center")
            }
        }
        trim.layout(in: CGRect(x: 0, y: 0, width: max(size.width, resize?.start ?? 0), height: glass.bounds.height),
                    flipped: flipped)
        beam.position = CGPoint(x: 0, y: flipped ? glass.bounds.height - 2 : 0.5)
        beam.bounds.size = CGSize(width: glass.bounds.width, height: 1.5)
        CATransaction.commit()
    }

    // The callout supplies its own contour. Keep the trim on the body, clear of the tip.
    func layoutCallout(in bounds: CGRect, body: CGRect) {
        for layer in [edge, glass] {
            layer.cornerRadius = 0
            layer.borderWidth = 0
            layer.frame = bounds
        }
        skylight.position = CGPoint(x: 45, y: body.minY)
        trim.layout(in: body.insetBy(dx: 0, dy: 1.5), flipped: false)
    }

    /// Preserve the measured insets and ledge thickness throughout the reveal.
    /// Clipping full-size glass alone loses the lower highlight until the last frame.
    func transitionGrid(_ change: CandidateMotion.GridChange, in bounds: CGRect) {
        for layer in [edge, glass] {
            let dx = layer.position.x - bounds.midX, dy = layer.position.y - bounds.midY
            let dw = layer.bounds.width - bounds.width, dh = layer.bounds.height - bounds.height
            change.animate(layer, "bounds.size", from: CGSize(width: change.from.width + dw, height: change.from.height + dh),
                           to: CGSize(width: change.to.width + dw, height: change.to.height + dh))
            change.animate(layer, "position", from: CGPoint(x: change.from.midX + dx, y: change.from.midY + dy),
                           to: CGPoint(x: change.to.midX + dx, y: change.to.midY + dy))
        }
    }

    func select(_ pill: CAGradientLayer?) {
        if activePill !== pill {
            if let previous = activePill { (previous === row ? rowLight : gridLight).stop() }
            activePill?.setAffineTransform(.identity)
            activePill = pill
            sheen.removeFromSuperlayer()
            sheen.removeAllAnimations()
            sheen.opacity = 0
            if let pill { (pill === row ? rowFace : gridFace).addSublayer(sheen) }
        }
    }

    /// Reveal trailing characters just inside the moving rim, without stretching
    /// glyphs or moving their hit areas. The mask is detached once the bar settles.
    func revealRow(_ resize: CandidateMotion.Resize, height: CGFloat) {
        guard let content, resize.end - resize.start > 5, !reduceMotion else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        reveal.bounds.size = CGSize(width: resize.end, height: height)
        // Keep the last glyph opaque once the moving rim reaches its
        // resting inset, before the mask is detached by the completion.
        let inset: CGFloat = resize.quickReveal ? 12 : 21
        reveal.startPoint = CGPoint(x: max(0, 1 - inset / resize.end), y: 0.5)
        reveal.endPoint = CGPoint(x: 1 - 3 / resize.end, y: 0.5)
        reveal.add(resize.animation("position.x", from: resize.start - resize.end, to: 0), forKey: "reveal")
        content.mask = reveal
        CATransaction.commit()
    }

    func finishReveal() {
        if content?.mask === reveal {
            content?.mask = nil
            reveal.removeAnimation(forKey: "reveal")
        }
    }

    private func alignFace(_ face: CALayer, on pill: CALayer) {
        if CandidateTheme.current == .graphite {
            face.position = CGPoint(x: 0.5, y: 0.5)
            face.bounds.size.height = max(1, pill.bounds.height - 1)
            return
        }
        let thickness: CGFloat = (CandidateTheme.current == .amber ? 1.5 : 0.5) + (thickRim ? 0.5 : 0)
        face.position = CGPoint(x: 0.5, y: pill === grid ? 0 : thickness)
        face.bounds.size.height = max(1, pill.bounds.height - thickness)
    }

    /// Keep the bevel the same thickness during a short-to-long word change.
    /// Called inside the same disabled-actions transaction as the selection bounds.
    func layoutFace(of pill: CAGradientLayer, fromWidth: CGFloat?, resize: CandidateMotion.Resize? = nil) {
        let face = pill === row ? rowFace : gridFace
        alignFace(face, on: pill)
        let width = max(1, pill.bounds.width - 1)
        face.bounds.size.width = width
        face.removeAnimation(forKey: "face-width")
        var lightMotion: CABasicAnimation?
        if let fromWidth, abs(fromWidth - pill.bounds.width) > 0.5 {
            let start = max(1, fromWidth - 1)
            let motion = resize?.animation("bounds.size.width", from: start, to: width)
                ?? CandidateMotion.selection(keyPath: "bounds.size.width", from: start, to: width)
            face.add(motion, forKey: "face-width")
            motion.fromValue = fromWidth
            motion.toValue = pill.bounds.width
            lightMotion = motion
        }
        (pill === grid ? gridLight : rowLight).layout(pill.bounds.size, motion: lightMotion)
    }

    func illuminateSelection(towardRight: Bool) {
        guard enabled, !reduceMotion, let activePill else { return }
        (activePill === row ? rowLight : gridLight).illuminate(towardRight: towardRight)
    }

    func follow(_ point: CGPoint, overSelection: Bool, pressed: Bool = false) {
        guard enabled, !reduceMotion else { return }
        guard edge.bounds.contains(point) else { reset(animated: true); return }
        let tracking = pointer != nil && !pressed && !self.pressed
        pointer = point
        self.pressed = pressed
        apply(overSelection: overSelection, animated: true, tracking: tracking)
    }

    func release() {
        // Tracking a drag can consume the exit event before it reaches the panel.
        if pressed { reset(animated: true) }
    }

    func reset(animated: Bool) {
        guard pointer != nil || (!animated && reflection.animation(forKey: "opacity") != nil) else { return }
        pointer = nil
        pressed = false
        apply(overSelection: false, animated: animated && !reduceMotion)
    }

    private func apply(overSelection: Bool, animated: Bool, tracking: Bool = false) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        let duration: CFTimeInterval = pressed ? 0.065 : (pointer == nil ? 0.23 : 0.105)
        CATransaction.setAnimationDuration(tracking ? 0.070 : duration)
        CATransaction.setAnimationTimingFunction(tracking ? CandidateMotion.tracking : CandidateMotion.easeOutCubic)
        if !reflection.isHidden, let point = pointer {
            // Start at the pointer on entry instead of flying in from the last window.
            if reflection.opacity == 0 { CATransaction.setDisableActions(true) }
            reflection.position = point
            CATransaction.setDisableActions(!animated)
        }
        reflection.opacity = pointer == nil || reflection.isHidden ? 0 : 1
        if let pill = activePill {
            if overSelection {
                let scale = 1 + (pressed ? -0.064 : 0.045) * min(1, 85 / max(1, pill.bounds.width))
                let offset: CGFloat = (pill === grid ? -1 : 1) * (pressed ? -1.15 : 1)
                pill.setAffineTransform(CGAffineTransform(translationX: 0, y: offset).scaledBy(x: scale, y: scale))
            } else {
                pill.setAffineTransform(.identity)
            }
            pill.shadowOpacity = overSelection && restingShadow > 0 ? (pressed ? 0.22 : restingShadow + 0.26) : restingShadow
            if !sheen.isHidden, overSelection, !pressed, let pointer, let face = sheen.superlayer {
                let local = face.convert(pointer, from: edge.superlayer)
                if sheen.opacity == 0 { CATransaction.setDisableActions(true) }
                sheen.position = CGPoint(x: min(face.bounds.width, max(0, local.x)),
                                         y: (pill === grid ? 0 : face.bounds.height * 0.75) + local.y * 0.25)
                CATransaction.setDisableActions(!animated)
                sheen.opacity = 1
            } else {
                sheen.opacity = 0
            }
        }
        if !animated {
            reflection.removeAllAnimations()
            sheen.removeAllAnimations()
            activePill?.removeAnimation(forKey: "transform")
            activePill?.removeAnimation(forKey: "shadowOpacity")
        }
        CATransaction.commit()
    }
}

/// Dark glass has a narrow, patterned lower lip. Clip a fixed-pitch tile with
/// the changing glass bounds so typing never compresses the engraving.
@MainActor
private final class CandidateTrim {
    private let band = CAReplicatorLayer()
    private let ink = CAGradientLayer()
    private let shape = CAShapeLayer()
    private let pitch: CGFloat = 192
    private var theme: CandidateTheme?

    func install(in glass: CALayer) {
        band.name = "candidate-trim"
        band.anchorPoint = .zero
        band.bounds.size = CGSize(width: pitch, height: 7)
        band.instanceTransform = CATransform3DMakeTranslation(pitch, 0, 0)
        ink.frame = band.bounds
        ink.startPoint = CGPoint(x: 0, y: 0.5)
        ink.endPoint = CGPoint(x: 1, y: 0.5)
        shape.frame = ink.bounds
        shape.contentsScale = 2
        ink.mask = shape
        band.addSublayer(ink)
        glass.addSublayer(band)
    }

    func layout(in rect: CGRect, flipped: Bool) {
        band.position = CGPoint(x: rect.minX, y: flipped ? rect.maxY : rect.minY)
        band.setAffineTransform(CGAffineTransform(scaleX: 1, y: flipped ? -1 : 1))
        // The extra tile stays under the clip through a final fractional step.
        band.instanceCount = max(1, Int(ceil(rect.width / pitch)) + 1)
    }

    func update(_ theme: CandidateTheme, hidden: Bool) {
        band.isHidden = hidden
        guard !hidden, theme != self.theme else { return }
        self.theme = theme
        let primary = theme.skin.light, secondary = theme.skin.secondary
        ink.colors = [primary.withAlphaComponent(0.22).cgColor, secondary.withAlphaComponent(0.46).cgColor,
                      primary.withAlphaComponent(0.44).cgColor, primary.withAlphaComponent(0.22).cgColor]
        let path = CGMutablePath()
        func dot(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) {
            path.addEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
        }
        switch theme {
        case .graphite: return
        case .ice:
            // A pair of tapered, overlapping facets under the polished edge.
            path.addLines(between: [CGPoint(x: 0, y: 0.5), CGPoint(x: 138, y: 0.5), CGPoint(x: 174, y: 2.6)])
            path.closeSubpath()
            path.addLines(between: [CGPoint(x: 24, y: 3.6), CGPoint(x: 70, y: 1.2), CGPoint(x: 178, y: 0.5)])
            path.closeSubpath()
        case .amber:
            for i in 0..<64 {
                let x = CGFloat(i) * 3 + 1.5
                dot(x, 1.4, i % 4 == 0 ? 0.9 : 0.64)
                dot(x, 4, 0.44)
            }
        case .aurora:
            for i in 0...2 {
                let offset = 0.85 + 0.8 * CGFloat(i)
                path.move(to: CGPoint(x: 0, y: offset))
                path.addCurve(to: CGPoint(x: pitch, y: offset), control1: CGPoint(x: 65, y: -offset),
                              control2: CGPoint(x: 127, y: 3 * offset))
            }
            shape.path = path.copy(strokingWithWidth: 0.72, lineCap: .butt, lineJoin: .round, miterLimit: 1)
            return
        case .circuit:
            let lines = CGMutablePath()
            lines.addLines(between: [CGPoint(x: 0, y: 1.5), CGPoint(x: 29, y: 1.5), CGPoint(x: 32, y: 4.5),
                                     CGPoint(x: 57, y: 4.5), CGPoint(x: 60, y: 1.5), CGPoint(x: 109, y: 1.5)])
            lines.addLines(between: [CGPoint(x: 136, y: 4.5), CGPoint(x: 165, y: 4.5),
                                     CGPoint(x: 168, y: 1.5), CGPoint(x: pitch, y: 1.5)])
            path.addPath(lines.copy(strokingWithWidth: 0.7, lineCap: .butt, lineJoin: .round, miterLimit: 1))
            for x: CGFloat in [32, 57, 136] { dot(x, 4.5, 1.1) }
            dot(109, 1.5, 1.1)
        case .spectrum:
            for i in 0..<64 {
                let phase = CGFloat(i) * .pi / 64
                let height = 0.9 + 3.6 * abs(sin(phase * 4) * cos(phase * 13))
                path.addRoundedRect(in: CGRect(x: CGFloat(i) * 3 + 0.75, y: 0.5, width: 1.5, height: height),
                                    cornerWidth: 0.65, cornerHeight: 0.65)
            }
        }
        shape.path = path
    }
}
