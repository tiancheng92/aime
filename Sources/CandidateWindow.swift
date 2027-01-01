import AppKit
import CoreText
import QuartzCore

enum CandidateDetailStyle: Equatable {
    case plain
    case aiSuggestion
    /// The live shortcut belongs in the header, separate from recognized speech.
    case dictation(hint: String?, partialLength: Int = 0)
    case actionMenu
    case waiting(action: String)
    case message
    case explanation

    var isDictation: Bool {
        if case .dictation = self { return true }
        return false
    }

    /// A transcription can become final without changing any visible characters.
    /// This only changes foreground color and must not crossfade the entire card.
    func hasSameLayout(as other: Self) -> Bool {
        if case .dictation(let hint, _) = self, case .dictation(let previous, _) = other {
            return hint == previous
        }
        return self == other
    }

    var isCard: Bool {
        switch self {
        case .waiting, .message, .explanation: return true
        case .plain, .aiSuggestion, .dictation, .actionMenu: return false
        }
    }
}

private enum CandidateButtonStyle: Hashable {
    case candidate
    case correction
    case actionMenu
    case primaryAction
    case secondaryAction
}

@MainActor
enum SuggestionStyle {
    // Cached attributed strings can outlive the appearance in which they were
    // measured. Apply opacity only when the current appearance resolves the label.
    private static func label(alpha: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            var color = NSColor.labelColor
            appearance.performAsCurrentDrawingAppearance { color = color.withAlphaComponent(alpha) }
            return color
        }
    }

    static let number = label(alpha: 0.59)
    static let annotationFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)
    static let annotation = label(alpha: 0.58)
    static let selectedAnnotation = label(alpha: 0.87)
    static let provisionalSpeech = label(alpha: 0.69)

    static func badge(_ color: NSColor) -> [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: color]
    }

    static let shortcut: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
        .foregroundColor: label(alpha: 0.72)
    ]
}

@MainActor
enum CandidateMotion {
    nonisolated static let frameRate = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    // Almost constant speed over the first 1–2 refreshes, then ease to rest.
    // A steep ease-out repeatedly accelerates when new pointer events arrive.
    static let tracking = CAMediaTimingFunction(controlPoints: 0.29, 0.57, 0.45, 1)
    static let easeOutCubic = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    static let unfold = CAMediaTimingFunction(controlPoints: 0.24, 0.64, 0.29, 1)
    static let fold = CAMediaTimingFunction(controlPoints: 0.26, 0.08, 0.29, 1)
    static let easeInOutSine = CAMediaTimingFunction(controlPoints: 0.37, 0.0, 0.63, 1.0)

    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    enum StripStyle {
        case baseline, readable
        #if AIME_CANDIDATE_AUDIT
        case textFirst
        #endif
    }
    #if AIME_CANDIDATE_AUDIT
    static var stripStyle: StripStyle = .readable
    #else
    static let stripStyle: StripStyle = .readable
    #endif

    /// The native window contains both endpoints. Animate the visible rectangle
    /// inside it so the rim and rows travel on the same compositor frame.
    final class GridChange {
        let from: CGRect
        let to: CGRect
        let motion: Resize
        var rowShift: CGFloat = 0
        var columnShifts = [Int: CGFloat]()
        private let timing: CAMediaTimingFunction
        private var animations: [(CALayer, String)] = []

        init(from: CGRect, to: CGRect, at time: CFTimeInterval, previous: GridChange?) {
            self.from = from
            self.to = to
            motion = Resize(gridFrom: from, to: to, at: time, previous: previous?.motion)
            timing = motion.timing
        }

        // Sample the same timeline as the compositor, including before its
        // first presentation frame. All displacements settle at zero.
        func remaining(at time: CFTimeInterval) -> CGFloat {
            1 - motion.progress(at: time)
        }

        func bounds(at time: CFTimeInterval) -> CGRect {
            let left = remaining(at: time)
            return CGRect(x: to.minX + (from.minX - to.minX) * left,
                          y: to.minY + (from.minY - to.minY) * left,
                          width: to.width + (from.width - to.width) * left,
                          height: to.height + (from.height - to.height) * left)
        }

        func animate(_ layer: CALayer, _ path: String, from start: Any, to end: Any,
                     key: String? = nil, delay: Double = 0) {
            let animation = CABasicAnimation(keyPath: path)
            animation.fromValue = start
            animation.toValue = end
            animation.beginTime = layer.convertTime(motion.time + motion.duration * delay, from: nil)
            animation.duration = motion.duration * (1 - delay)
            animation.timingFunction = timing
            animation.preferredFrameRateRange = CandidateMotion.frameRate
            animation.fillMode = .both
            animation.isRemovedOnCompletion = false
            let name = key ?? "grid-" + path
            layer.add(animation, forKey: name)
            animations.append((layer, name))
        }

        func move(_ layer: CALayer?, from start: CGPoint, to end: CGPoint = .zero) {
            guard let layer, start != .zero || end != .zero else { return }
            let p = layer.position
            animate(layer, "position", from: CGPoint(x: p.x + start.x, y: p.y + start.y),
                    to: CGPoint(x: p.x + end.x, y: p.y + end.y))
        }

        func clear() {
            for (layer, key) in animations { layer.removeAnimation(forKey: key) }
            animations.removeAll()
        }
    }

    /// One monotone cubic drives the clip, glass and rim. Linear time control
    /// points let us sample its slope exactly when a new keystroke interrupts it.
    struct Resize {
        let start: CGFloat
        let end: CGFloat
        let time: CFTimeInterval
        let duration: CFTimeInterval
        let slope: CGFloat
        private(set) var quickReveal = false

        init(from start: CGFloat, to end: CGFloat, at time: CFTimeInterval, velocity: CGFloat,
             quickReveal: Bool = false) {
            self.start = start
            self.end = end
            self.time = time
            let delta = end - start
            self.quickReveal = quickReveal
            // Uncover new glyphs early. The cap, slots and glass still travel on
            // the same curve, including when only the inner columns grow.
            duration = quickReveal ? min(0.11, 0.065 + sqrt(abs(delta)) * 0.003)
                                   : min(0.215, (delta > 0 ? 0.125 : 0.105) + sqrt(abs(delta)) * 0.006)
            // Preserve forward velocity. A reversal comes to rest at the current
            // width, and never travels past the new edge (including on backspace).
            let initial: CGFloat = quickReveal ? 2.35 : 0.85
            slope = delta == 0 ? (quickReveal ? initial : 0)
                               : (velocity == 0 ? initial : min(3, max(0, velocity * duration / delta)))
        }

        /// Small caret steps should settle faster than a change in card width.
        /// Start from the window's actual position, preserving forward velocity
        /// when interrupted, but never coast past a backspace or a new target.
        init(following start: CGFloat, to end: CGFloat, at now: CFTimeInterval, previous: Resize?) {
            self.start = start
            self.end = end
            time = now
            let delta = end - start
            duration = min(0.135, 0.082 + sqrt(abs(delta)) * 0.006)
            if let previous, now < previous.time + previous.duration, delta != 0 {
                slope = min(3, max(0, previous.sample(at: now).velocity * duration / delta))
            } else {
                slope = 1.2
            }
        }

        /// Distance along the selection's path. The cap, its face and the light
        /// underneath all sample this one curve, including on a direction change.
        init(distance: CGFloat, at time: CFTimeInterval, speed: CGFloat?) {
            start = 0
            end = max(1, distance)
            self.time = time
            duration = min(0.19, 0.125 + sqrt(end) * 0.004)
            if let speed { slope = min(3, max(0, speed * duration / end)) }
            else { slope = 2.2 }
        }

        init(gridFrom from: CGRect, to: CGRect, at now: CFTimeInterval, previous: Resize?) {
            start = from.height
            end = to.height
            time = now
            let delta = end - start
            let distance = max(abs(delta), abs(from.width - to.width))
            duration = min(delta > 0 ? 0.205 : 0.175, 0.095 + sqrt(distance) * 0.007)
            if let previous, now < previous.time + previous.duration, delta != 0 {
                slope = min(3, max(0, previous.sample(at: now).velocity * duration / delta))
            } else {
                slope = 0.55
            }
        }

        func progress(at now: CFTimeInterval) -> CGFloat {
            let t = min(1, max(0, (now - time) / duration))
            return t * t * (3 - 2 * t) + slope * t * (1 - t) * (1 - t)
        }

        func sample(at now: CFTimeInterval) -> (width: CGFloat, velocity: CGFloat) {
            let t = min(1, max(0, (now - time) / duration))
            let speed = (1 - t) * (6 * t + slope * (1 - 3 * t))
            return (start + (end - start) * progress(at: now), (end - start) * speed / duration)
        }

        var timing: CAMediaTimingFunction {
            CAMediaTimingFunction(controlPoints: 1 / 3, Float(slope / 3), 2 / 3, 1)
        }

        func animation(_ path: String, from: Any, to: Any) -> CABasicAnimation {
            let result = CABasicAnimation(keyPath: path)
            result.preferredFrameRateRange = CandidateMotion.frameRate
            result.timingFunction = timing
            result.duration = duration
            result.fromValue = from
            result.toValue = to
            return result
        }
    }

    struct Selection {
        let direction: CGVector
        let motion: Resize

        init(from start: CGPoint, to end: CGPoint, at now: CFTimeInterval, previous: Selection?) {
            let dx = end.x - start.x, dy = end.y - start.y
            let distance = max(1, hypot(dx, dy))
            let unit = CGVector(dx: dx / distance, dy: dy / distance)
            direction = unit
            var speed: CGFloat?
            if let previous, now < previous.motion.time + previous.motion.duration {
                let projection = unit.dx * previous.direction.dx + unit.dy * previous.direction.dy
                speed = max(0, projection * previous.motion.sample(at: now).velocity)
            }
            motion = Resize(distance: distance, at: now, speed: speed)
        }
    }

    /// Translate the intact strip a couple of points toward its resting place.
    /// Only the outer layer moves. Text never scales and the hit targets stay put.
    @discardableResult
    static func transition(_ layer: CALayer, entering: Bool, caretOffset: CGFloat,
                           readable: Bool = false, resume: (() -> Void)? = nil) -> TimeInterval {
        let opening = entering && resume == nil
        let current = opening ? nil : layer.presentation()
        // A fresh strip starts legible. A reversal always starts where the
        // dismissal actually stopped, even below the usual starting opacity.
        let opacity: Float = opening ? (readable ? 0.90 : 0) : current?.opacity ?? layer.opacity
        let offset = opening ? caretOffset * (readable ? 0.12 : 1) : current?.transform.m42 ?? 0
        let duration: CFTimeInterval = entering ? 0.09 - Double(opacity) * 0.04 : 0.13
        if entering { resume?() }
        layer.removeAnimation(forKey: "pop-opacity")
        layer.removeAnimation(forKey: "grid-arrival")
        layer.removeAnimation(forKey: "strip-offset")
        func animate(_ key: String, _ path: String, _ start: CGFloat, _ end: CGFloat) {
            let motion = CABasicAnimation(keyPath: path)
            motion.fromValue = start
            motion.toValue = end
            motion.duration = duration
            motion.timingFunction = entering ? CandidateMotion.tracking : CandidateMotion.easeInOutSine
            motion.preferredFrameRateRange = CandidateMotion.frameRate
            if !entering {
                motion.fillMode = .forwards
                motion.isRemovedOnCompletion = false
            }
            layer.add(motion, forKey: key)
        }
        animate(entering ? "pop-opacity" : "dismiss-opacity", "opacity", CGFloat(opacity), entering ? 1 : 0)
        if caretOffset != 0 {
            animate("strip-offset", "transform.translation.y", offset, entering ? 0 : caretOffset * 0.65)
        }
        return duration
    }

    static func selection(keyPath: String, from: Any, to: Any) -> CABasicAnimation {
        Resize(distance: 72, at: 0, speed: nil).animation(keyPath, from: from, to: to)
    }

    static func spring(keyPath: String, from: Any, to: Any,
                       stiffness: CGFloat, damping: CGFloat, mass: CGFloat = 1.0,
                       velocity: CGFloat = 0) -> CASpringAnimation {
        let animation = CASpringAnimation(keyPath: keyPath)
        animation.preferredFrameRateRange = frameRate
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

final class CandidatePopoverView: NSVisualEffectView {
    let depth = CandidateDepth()
    private var pendingShadow: Task<Void, Never>?

    // WindowServer draws a full outline independently of the layer's opacity.
    // Every subsequent transition supersedes the previous shadow deadline.
    func setShadow(_ enabled: Bool, after delay: TimeInterval = 0) {
        pendingShadow?.cancel()
        pendingShadow = nil
        guard let window, window.hasShadow != enabled else { return }
        guard delay > 0 else { window.hasShadow = enabled; return }
        pendingShadow = Task { @MainActor [weak window] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            window?.hasShadow = enabled
        }
    }

    func appear(caretOffset: CGFloat, style: CandidateMotion.StripStyle = .baseline, resume: (() -> Void)?) {
        guard !CandidateMotion.reduceMotion, let layer else {
            resume?()
            setShadow(true)
            return
        }
        #if AIME_CANDIDATE_AUDIT
        depth.cancelSurfaceEntrance()
        if style == .textFirst, resume == nil {
            setShadow(false)
            setShadow(true, after: depth.fadeBehindText())
            return
        }
        #endif
        let duration = CandidateMotion.transition(layer, entering: true, caretOffset: caretOffset,
                                                  readable: style == .readable, resume: resume)
        setShadow(false)
        setShadow(true, after: duration)
    }
    fileprivate var selectionMotion: CandidateMotion.Selection?
    var holdsCard = false

    // Use the visible panel, independent of the first row, page header or scroll position.
    var centeredEmblemFrame: NSRect {
        NSRect(x: 0, y: bounds.midY - CandidateGrid.buttonHeight / 2,
               width: CandidateEmblem.width, height: CandidateGrid.buttonHeight)
    }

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
        if let layer { depth.install(on: layer) }
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        if !holdsCard { depth.layout(bounds.size, flipped: isFlipped) }
    }

    override func mouseExited(with event: NSEvent) { depth.reset(animated: true) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    func updateColors() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.borderColor = (dark ? NSColor.white.withAlphaComponent(0.09) : NSColor.black.withAlphaComponent(0.16)).cgColor
        depth.updateColors(appearance: effectiveAppearance, flipped: isFlipped)
    }

    /// The host supplies a rect in the selection layer's coordinate space.
    /// Both candidate panels share the same key face and interruptible motion.
    func updateSelectionPill(at target: CGRect?, expanded: Bool = false, animated: Bool,
                             reflow: CandidateMotion.Resize? = nil) {
        let activePill = expanded ? depth.grid : depth.row
        let inactivePill = expanded ? depth.row : depth.grid

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        inactivePill.removeAllAnimations()
        inactivePill.isHidden = true
        inactivePill.opacity = 0
        CATransaction.commit()

        guard let targetRect = target else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            selectionMotion = nil
            depth.select(nil)
            activePill.removeAllAnimations()
            activePill.isHidden = true
            activePill.opacity = 0
            CATransaction.commit()
            return
        }

        guard targetRect.width > 1, targetRect.height > 1 else { return }
        let targetPosition = CGPoint(x: targetRect.midX, y: targetRect.midY)
        let targetBounds = CGRect(origin: .zero, size: targetRect.size)

        let wasHidden = activePill.isHidden || activePill.opacity < 0.05
        let changesRow = expanded && abs(activePill.position.y - targetPosition.y) > 0.5
        // A decoder refresh can arrive between two arrow keys. Don't stop a
        // selection that is already travelling to exactly this destination.
        if !wasHidden, !animated, reflow == nil, !CandidateMotion.reduceMotion,
           activePill.position == targetPosition, activePill.bounds == targetBounds,
           activePill.animation(forKey: "pill-move") != nil, selectionMotion != nil { return }
        let presentation = activePill.presentation() ?? activePill
        let fromPosition = presentation.position
        let fromBounds = presentation.bounds
        let moving = !wasHidden && !CandidateMotion.reduceMotion
        let travel = moving && animated && reflow == nil &&
            (hypot(fromPosition.x - targetPosition.x, fromPosition.y - targetPosition.y) > 0.5 ||
             abs(fromBounds.width - targetBounds.width) > 0.5)
        selectionMotion = travel ? CandidateMotion.Selection(from: fromPosition, to: targetPosition,
            at: CACurrentMediaTime(), previous: selectionMotion) : nil
        let curve = moving ? (reflow ?? selectionMotion?.motion) : nil

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        depth.select(activePill)
        // Keep the hover lift settling when keyboard navigation takes over.
        for key in activePill.animationKeys() ?? [] where key.hasPrefix("pill-") {
            activePill.removeAnimation(forKey: key)
        }
        activePill.isHidden = false
        activePill.position = targetPosition
        activePill.bounds = targetBounds
        depth.layoutFace(of: activePill, fromWidth: curve == nil ? nil : fromBounds.width, resize: curve)
        activePill.opacity = 1
        CATransaction.commit()

        if let curve {
            activePill.add(curve.animation("position", from: NSValue(point: fromPosition),
                                           to: NSValue(point: targetPosition)), forKey: "pill-move")
            activePill.add(curve.animation("bounds", from: NSValue(rect: fromBounds),
                                           to: NSValue(rect: targetBounds)), forKey: "pill-resize")
        }
        guard animated, !CandidateMotion.reduceMotion, depth.enabled else { return }
        depth.illuminateSelection(towardRight: wasHidden || targetPosition.x >= fromPosition.x)
        if wasHidden {
            let pop = CandidateMotion.spring(keyPath: "transform.scale", from: 0.96, to: 1.0,
                                             stiffness: 610, damping: 40, mass: 0.8)
            activePill.add(pop, forKey: "pill-pop")
        } else if changesRow, let curve {
            // Compress the bevel a touch on a row change. Never lift the
            // selection off its baseline while travelling along a row.
            let bounce = CAKeyframeAnimation(keyPath: "transform")
            bounce.isAdditive = true
            bounce.values = [CGFloat(1), 0.972, 1.006, 1].map {
                NSValue(caTransform3D: CATransform3DMakeScale($0, $0, 1))
            }
            bounce.keyTimes = [0, 0.27, 0.75, 1]
            bounce.duration = curve.duration
            bounce.calculationMode = .cubic
            bounce.preferredFrameRateRange = CandidateMotion.frameRate
            activePill.add(bounce, forKey: "pill-bounce")
        }
    }
}

final class CandidateHairlineView: NSView {
    var horizontalInset: CGFloat = 0 {
        didSet { if oldValue != horizontalInset { needsDisplay = true } }
    }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 1) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.withAlphaComponent(horizontalInset > 0 ? 0.14 : 0.18).setFill()
        let x = horizontalInset
        let width = max(0, bounds.width - 2 * horizontalInset)
        NSRect(x: x, y: floor(bounds.midY), width: width, height: 0.5).fill()
    }
}

/// The recording indicator always stays red. Its rim follows the same meter as the waveform.
private final class RecordingPulseView: NSView {
    private let rim = CALayer()
    private let dot = CAGradientLayer()

    override var intrinsicContentSize: NSSize { NSSize(width: 18, height: 21) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let red = NSColor(srgbRed: 1, green: 0.26, blue: 0.28, alpha: 1)
        rim.bounds.size = CGSize(width: 16, height: 16)
        rim.cornerRadius = 8
        rim.borderColor = red.cgColor
        rim.borderWidth = 0.75
        dot.bounds.size = CGSize(width: 8, height: 8)
        dot.cornerRadius = 4
        dot.type = .radial
        dot.startPoint = CGPoint(x: 0.42, y: 0.78)
        dot.endPoint = CGPoint(x: 0.88, y: 1.24)
        dot.colors = [NSColor(srgbRed: 1, green: 0.63, blue: 0.52, alpha: 1).cgColor, red.cgColor]
        dot.shadowColor = red.cgColor
        dot.shadowRadius = 5
        dot.shadowOffset = .zero
        layer?.addSublayer(rim)
        layer?.addSublayer(dot)
        setLevel(0)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rim.position = CGPoint(x: bounds.midX, y: bounds.midY)
        dot.position = rim.position
        CATransaction.commit()
    }

    func stopAnimating() {
        rim.removeAllAnimations()
        dot.removeAllAnimations()
    }

    func setLevel(_ level: CGFloat) {
        let scale = 0.85 + level * 0.15
        rim.transform = CATransform3DMakeScale(scale, scale, 1)
        rim.opacity = Float(0.52 + level * 0.4)
        dot.shadowOpacity = Float(0.35 + level * 0.55)
    }
}

/// Keep one second of the 30 Hz meter, interpolating one bar between adjacent samples.
/// No animation clock runs while listening. The microphone supplies each update.
private final class DictationWaveformView: NSView {
    let light = RecordingPulseView()
    private var levels = Array(repeating: CGFloat.zero, count: 30)
    private let track = CALayer()
    private let grid = CAShapeLayer()
    private let dots = CAShapeLayer()
    private var bars: [CALayer] = []
    private var envelope: [CGFloat] = []
    private var processing = false
    private var reduced = false

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 21) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(grid)
        layer?.addSublayer(track)
    }

    required init?(coder: NSCoder) { nil }

    // Ordinary typing creates the same panel. Allocate the meter only on first use.
    private func prepareBars() {
        let last = 2 * (levels.count - 1)
        for i in 0...last {
            let bar = CALayer()
            bar.name = "dictation-level"
            let distance = CGFloat(min(i, last - i))
            let fade = 0.25 + 0.75 * min(distance / 9, 1)
            envelope.append(fade)
            bar.opacity = Float(0.65 + 0.35 * fade)
            track.addSublayer(bar)
            bars.append(bar)
        }
        updateColors()
    }

    override func layout() {
        super.layout()
        guard !bars.isEmpty else { return }
        let step = min(3.5, max(0, bounds.width - 12) / CGFloat(bars.count))
        let diameter = min(2, step * 0.6)
        let center = CGFloat(bars.count - 1) / 2
        let matrix = CGMutablePath()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.frame = bounds
        grid.frame = bounds
        dots.frame = track.bounds
        for (i, bar) in bars.enumerated() {
            let x = bounds.midX + (CGFloat(i) - center) * step
            bar.position = CGPoint(x: x, y: bounds.midY)
            bar.cornerRadius = diameter / 2
            bar.bounds.size.width = diameter
            if !grid.isHidden {
                for row in -3...3 {
                    let y = bounds.midY + CGFloat(row) * 3
                    matrix.addEllipse(in: CGRect(x: x - diameter / 2, y: y - diameter / 2,
                                                  width: diameter, height: diameter))
                }
            }
        }
        grid.path = matrix
        dots.path = matrix
        drawLevels(duration: 0)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    func updateColors() {
        guard !bars.isEmpty else { return }
        let theme = CandidateTheme.current
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        grid.isHidden = theme != .amber
        track.mask = theme == .amber ? dots : nil
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint = theme.accent
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            grid.fillColor = tint.withAlphaComponent(0.09).cgColor
            for (i, bar) in bars.enumerated() {
                let position = CGFloat(i) / CGFloat(bars.count - 1)
                let end = dark ? theme.skin.secondary : theme.skin.print
                let mix: CGFloat
                switch theme {
                case .ice: mix = 0.55 * (1 - envelope[i])
                case .amber: mix = 0.15
                case .aurora: mix = sin(.pi * position)
                case .circuit: mix = i % 6 < 2 ? 1 : 0
                case .spectrum: mix = position
                case .graphite: mix = 0
                }
                bar.backgroundColor = (tint.blended(withFraction: mix, of: end) ?? tint).cgColor
            }
        }
        CATransaction.commit()
        needsLayout = true
    }

    func push(_ level: Float) {
        guard !processing, !reduced else { return }
        let value = level.isFinite ? CGFloat(min(1, max(0, level))) : 0
        guard levels.contains(where: { $0 != value }) else { return }
        levels.removeFirst()
        levels.append(value)
        drawLevels(duration: 1.0 / 30)
    }

    private func drawLevels(duration: TimeInterval) {
        CATransaction.begin()
        CATransaction.setDisableActions(duration == 0)
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear))
        light.setLevel(levels.last ?? 0)
        for (i, bar) in bars.enumerated() {
            let sample = (levels[i / 2] + levels[(i + 1) / 2]) * 0.5
            let height = bar.bounds.width + sample * 18 * envelope[i]
            if bar.bounds.height != height { bar.bounds.size.height = height }
        }
        CATransaction.commit()
    }

    func resetLevels(animated: Bool) {
        levels = Array(repeating: 0, count: levels.count)
        drawLevels(duration: animated && !reduced ? 0.17 : 0)
    }

    func configure(processing: Bool, reduced: Bool) {
        if bars.isEmpty { prepareBars() }
        guard processing != self.processing || reduced != self.reduced else { return }
        self.processing = processing
        self.reduced = reduced
        light.stopAnimating()
        for bar in bars { bar.removeAllAnimations() }
        resetLevels(animated: processing)
        guard processing && !reduced else { return }
        for (index, bar) in bars.enumerated() {
            let wave = CAKeyframeAnimation(keyPath: "opacity")
            wave.values = [0.28, 1, 0.28, 0.28]
            wave.keyTimes = [0, 0.12, 0.26, 1]
            wave.duration = 1.35
            wave.timeOffset = -Double(index) * 0.016
            wave.repeatCount = .infinity
            bar.add(wave, forKey: "dictation-progress")
        }
    }

    func stopAnimating() {
        processing = false
        reduced = false
        light.stopAnimating()
        for bar in bars { bar.removeAllAnimations() }
        resetLevels(animated: false)
    }
}

private final class CandidateCardHeaderView: NSView {
    private let iconBadge = NSView()
    private let iconView = NSImageView()
    private lazy var microphoneImage = NSImage(systemSymbolName: "mic", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
    enum VoiceState { case inactive, listening, processing }
    private var voiceState = VoiceState.inactive
    private let spacer = NSView()
    private let spinner = CAGradientLayer()
    private let titleLabel = NSTextField(labelWithString: "")
    private let trailingBadge = NSTextField(labelWithString: "")
    let waveform = DictationWaveformView()
    private let stack = NSStackView()
    private var badgeTint: NSColor?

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

        iconBadge.layer?.borderWidth = 0.6

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconBadge.addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14)
        ])

        spinner.type = .conic
        spinner.bounds.size = CGSize(width: 14, height: 14)
        spinner.position = CGPoint(x: 10.5, y: 10.5)
        spinner.startPoint = CGPoint(x: 0.5, y: 0.5)
        spinner.endPoint = CGPoint(x: 0.5, y: 1)
        spinner.locations = [0, 0.27, 0.8, 1]
        let ring = CAShapeLayer()
        ring.frame = spinner.bounds
        ring.path = CGPath(ellipseIn: spinner.bounds.insetBy(dx: 1.25, dy: 1.25), transform: nil)
        ring.fillColor = nil
        ring.strokeColor = NSColor.white.cgColor
        ring.lineWidth = 2
        spinner.mask = ring
        spinner.isHidden = true
        iconBadge.layer?.addSublayer(spinner)

        let pulseView = waveform.light
        pulseView.isHidden = true
        pulseView.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            pulseView.widthAnchor.constraint(equalToConstant: pulseView.intrinsicContentSize.width),
            pulseView.heightAnchor.constraint(equalToConstant: pulseView.intrinsicContentSize.height)
        ])

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.lineBreakMode = .byTruncatingTail

        trailingBadge.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        trailingBadge.textColor = .secondaryLabelColor
        trailingBadge.setContentHuggingPriority(.required, for: .horizontal)
        trailingBadge.isHidden = true

        waveform.isHidden = true
        waveform.heightAnchor.constraint(equalToConstant: waveform.intrinsicContentSize.height).isActive = true
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 7, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(greaterThanOrEqualToConstant: 33).isActive = true
        stack.addArrangedSubview(iconBadge)
        stack.addArrangedSubview(pulseView)
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(spacer)
        stack.addArrangedSubview(waveform)
        stack.addArrangedSubview(trailingBadge)
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged),
                                               name: .candidateThemeChanged, object: nil)
        updateHeaderTint()
    }

    @objc private func themeChanged() {
        waveform.updateColors()
        updateHeaderTint()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateHeaderTint()
    }

    private func updateHeaderTint() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (dark ? NSColor.white.withAlphaComponent(0.025) : NSColor.black.withAlphaComponent(0.02)).cgColor
            let tint = badgeTint ?? CandidateTheme.current.accent
            iconView.contentTintColor = tint
            iconBadge.layer?.backgroundColor = tint.withAlphaComponent(0.1).cgColor
            iconBadge.layer?.borderColor = tint.withAlphaComponent(0.26).cgColor
            spinner.colors = [0.14, 0.28, 0.85, 1.0].map { tint.withAlphaComponent($0).cgColor }
        }
        CATransaction.commit()
    }

    func configure(title: String, symbol: String?, tint: NSColor, spinning: Bool,
                   trailing: String? = nil, voice state: VoiceState = .inactive) {
        let customTint = state == .inactive && tint != .controlAccentColor ? tint : nil
        if state != voiceState {
            if state != .processing || voiceState != .listening { stopAnimation() }
            voiceState = state
        }
        if badgeTint != customTint {
            badgeTint = customTint
            updateHeaderTint()
        }
        titleLabel.stringValue = title

        trailingBadge.stringValue = trailing ?? ""
        trailingBadge.isHidden = trailingBadge.stringValue.isEmpty

        waveform.light.isHidden = state != .listening
        spacer.isHidden = state != .inactive
        waveform.isHidden = state == .inactive
        iconBadge.isHidden = state == .listening
        spinner.isHidden = !spinning || state != .inactive
        iconBadge.setAccessibilityElement(!spinner.isHidden)
        if !spinner.isHidden {
            iconBadge.setAccessibilityRole(.progressIndicator)
            iconBadge.setAccessibilityLabel(title)
        } else {
            spinner.removeAnimation(forKey: "wait-spin")
        }
        if state != .inactive {
            if state == .processing {
                iconView.image = microphoneImage
                iconView.isHidden = false
            }
            refreshMotion()
            return
        }

        if spinning {
            iconView.isHidden = true
            refreshMotion()
        } else {
            if let symbol,
               let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11.5, weight: .semibold)) {
                iconView.image = image
                iconView.isHidden = false
            } else {
                iconView.isHidden = true
            }
        }
    }

    /// Update a visible operation immediately when Reduce Motion changes.
    func refreshMotion() {
        switch voiceState {
        case .inactive:
            guard !spinner.isHidden, !CandidateMotion.reduceMotion else {
                spinner.removeAnimation(forKey: "wait-spin")
                return
            }
            guard spinner.animation(forKey: "wait-spin") == nil else { return }
            let rotation = CABasicAnimation(keyPath: "transform.rotation.z")
            rotation.fromValue = 0
            rotation.toValue = -2 * Double.pi
            rotation.duration = 0.86
            rotation.repeatCount = .infinity
            rotation.timingFunction = CAMediaTimingFunction(name: .linear)
            spinner.add(rotation, forKey: "wait-spin")
        case .listening:
            waveform.configure(processing: false, reduced: CandidateMotion.reduceMotion)
        case .processing:
            waveform.configure(processing: true, reduced: CandidateMotion.reduceMotion)
        }
    }

    func stopAnimation() {
        if voiceState != .inactive {
            waveform.stopAnimating()
        }
        voiceState = .inactive
        spinner.removeAnimation(forKey: "wait-spin")
        spinner.isHidden = true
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
    private var candidateLines: CandidateLines?
    private var shortcutInset: CGFloat = 0
    private var symbolImage: NSImage?
    private var cachedIntrinsicSize: NSSize = .zero
    private var regularTitleHeight: CGFloat = 0
    private var selectedTitleHeight: CGFloat = 0
    /// What `draw` shows. NSButton's own title stays empty: setting it costs a cell update per keystroke.
    private var displayTitle = NSAttributedString()
    /// Reads as the shown text, shortcut and annotation included.
    override var title: String {
        get { displayTitle.string }
        set { super.title = newValue }
    }
    /// Caps a row candidate or a long custom action's width. Inactive in grids and cards.
    lazy var widthLimit = widthAnchor.constraint(lessThanOrEqualToConstant: 220)
    private static var symbolCache: [String: NSImage] = [:]

    /// Everything `style` derives a look from. Candidates repeat from one keystroke to the next, so measured
    /// titles are shared across buttons and refreshes.
    private struct StyleKey: Hashable {
        let word: String
        let shortcut: String
        let showsShortcut: Bool
        let annotation: String?
        let symbolName: String?
        let style: CandidateButtonStyle
        let theme: CandidateTheme
        let fonts: ObjectIdentifier
    }

    private struct Styled {
        let regular: NSAttributedString
        let selected: NSAttributedString
        let lines: CandidateLines?
        let shortcutInset: CGFloat
        let size: NSSize
        let regularHeight: CGFloat
        let selectedHeight: CGFloat
        let symbol: NSImage?
    }

    private static var styleCache = [StyleKey: Styled]()
    private static var styleOrder = [StyleKey]()
    private static var oldestStyle = 0
    private var styleKey: StyleKey?

    /// Fonts were replaced; their identities may be reused.
    static func clearStyleCache() {
        styleCache.removeAll()
        styleOrder.removeAll()
        oldestStyle = 0
    }

    static func trimStyles(critical: Bool) {
        if critical { clearStyleCache(); return }
        let keep = 128
        guard styleOrder.count > keep else { return }
        // Preserve the insertion ring's most recent titles, even after wrap.
        let start = (oldestStyle + styleOrder.count - keep) % styleOrder.count
        let keys = (0..<keep).map { styleOrder[(start + $0) % styleOrder.count] }
        var retained = [StyleKey: Styled](minimumCapacity: keep)
        for key in keys { retained[key] = styleCache[key] }
        styleCache = retained
        styleOrder = keys
        oldestStyle = 0
    }

    /// Evict one entry per miss. Clearing all 512 measured titles at once
    /// would release a thousand attributed strings on a single keystroke.
    private static func cache(_ style: Styled, for key: StyleKey) {
        if styleOrder.count < 512 {
            styleOrder.append(key)
        } else {
            styleCache.removeValue(forKey: styleOrder[oldestStyle])
            styleOrder[oldestStyle] = key
            oldestStyle = (oldestStyle + 1) % styleOrder.count
        }
        styleCache[key] = style
    }

    /// Hover belongs to the previous pointer event. Selection and the width
    /// constraint go straight to their new values without a blank intermediate state.
    func clearHover() {
        if isHovered { isHovered = false; needsDisplay = true }
    }

    func limitWidth(to width: CGFloat?) {
        if let width, widthLimit.constant != width { widthLimit.constant = width }
        if widthLimit.isActive != (width != nil) { widthLimit.isActive = width != nil }
    }

    func stopReflow() {
        layer?.removeAnimation(forKey: "slot-x")
        layer?.removeAnimation(forKey: "slot-width")
    }

    /// Reveal extra characters from the right as the next slot slides aside.
    /// The panel tracks the visible frames until the row settles.
    func reflow(from old: NSRect, using resize: CandidateMotion.Resize) {
        guard let layer else { return }
        let revealing = layer.animation(forKey: "slot-width") != nil
        stopReflow()
        if abs(old.minX - frame.minX) > 0.5 {
            layer.add(resize.animation("position.x", from: old.minX, to: frame.minX), forKey: "slot-x")
        }
        if old.width < frame.width - 0.5 {
            layerContentsPlacement = .left
            clipsToBounds = true
            // Leave a little of the label's 9 pt padding inside the moving bevel.
            let inset: CGFloat = resize.quickReveal ? 3 : 6
            let start = revealing ? old.width : old.width - inset
            layer.add(resize.animation("bounds.size.width", from: max(1, start), to: frame.width - inset),
                      forKey: "slot-width")
        }
    }
    private static let shortcutFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    private static let actionFont = NSFont.systemFont(ofSize: 13, weight: .medium)
    private static let secondaryFont = NSFont.systemFont(ofSize: 12.5, weight: .regular)
    private static let badgeFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)

    var isCurrent = false {
        didSet {
            guard oldValue != isCurrent else { return }
            displayTitle = isCurrent ? selectedTitle : regularTitle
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
                .font: SuggestionStyle.annotationFont,
                .foregroundColor: annotationColor
            ]))
        }
        return title
    }

    func style(word: String, fonts: (first: NSFont, other: NSFont)) {
        let key = StyleKey(word: word, shortcut: shortcut, showsShortcut: showsShortcut, annotation: annotation,
                           symbolName: symbolName, style: buttonStyle, theme: CandidateTheme.current, fonts: ObjectIdentifier(fonts.first))
        if key == styleKey { return }
        styleKey = key
        let previousSize = cachedIntrinsicSize
        if let styled = Self.styleCache[key] {
            wordText = word
            apply(styled)
        } else {
            measure(word: word, fonts: fonts)
            Self.cache(Styled(regular: regularTitle, selected: selectedTitle, lines: candidateLines, shortcutInset: shortcutInset,
                              size: cachedIntrinsicSize, regularHeight: regularTitleHeight,
                              selectedHeight: selectedTitleHeight, symbol: symbolImage), for: key)
        }
        if previousSize != cachedIntrinsicSize { invalidateIntrinsicContentSize() }
        finishStyle()
    }

    func restyle(fonts: (first: NSFont, other: NSFont)) {
        style(word: wordText, fonts: fonts)
        needsDisplay = true
    }

    private func apply(_ styled: Styled) {
        regularTitle = styled.regular
        selectedTitle = styled.selected
        candidateLines = styled.lines
        shortcutInset = styled.shortcutInset
        cachedIntrinsicSize = styled.size
        regularTitleHeight = styled.regularHeight
        selectedTitleHeight = styled.selectedHeight
        symbolImage = styled.symbol
    }

    private func finishStyle() {
        displayTitle = isCurrent ? selectedTitle : regularTitle
        if buttonStyle == .correction {
            setAccessibilityLabel(displayTitle.string)
        } else {
            setAccessibilityLabel(showsShortcut && !shortcut.isEmpty ? "\(shortcut) \(wordText)" : wordText)
        }
        needsDisplay = true
    }

    private func measure(word: String, fonts: (first: NSFont, other: NSFont)) {
        wordText = word
        candidateLines = nil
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
        case .correction:
            let title = NSMutableAttributedString(string: "后文纠错　", attributes: SuggestionStyle.badge(CandidateTheme.current.accent))
            title.append(NSAttributedString(string: word, attributes: [.font: fonts.other, .foregroundColor: NSColor.labelColor]))
            if !shortcut.isEmpty {
                title.append(NSAttributedString(string: "　[\(shortcut)]", attributes: SuggestionStyle.shortcut))
            }
            regularTitle = title
            selectedTitle = title
            shortcutInset = 0
            measureCandidateTitles()
        case .candidate:
            shortcutInset = showsShortcut || shortcut.isEmpty ? 0
                : ((shortcut + "  ") as NSString).size(withAttributes: [.font: Self.shortcutFont]).width
            let theme = CandidateTheme.current
            regularTitle = candidateTitle(for: word, font: fonts.other, wordColor: .labelColor,
                                          shortcutColor: SuggestionStyle.number, annotationColor: SuggestionStyle.annotation)
            selectedTitle = candidateTitle(for: word, font: fonts.first, wordColor: theme.selectionInk,
                                           shortcutColor: theme.accent, annotationColor: SuggestionStyle.selectedAnnotation)
            measureCandidateTitles(fonts: fonts)
        case .actionMenu:
            shortcutInset = 0
            regularTitle = NSAttributedString(string: word, attributes: [.font: Self.actionFont, .foregroundColor: NSColor.labelColor])
            selectedTitle = NSAttributedString(string: word, attributes: [.font: Self.actionFont, .foregroundColor: CandidateTheme.current.selectionInk])
            let regularSize = regularTitle.size()
            regularTitleHeight = ceil(regularSize.height)
            selectedTitleHeight = regularTitleHeight
            var width: CGFloat = 18 // horizontal padding (9 + 9)
            let keycap = leadingKeycapSize
            if keycap.width > 0 { width += keycap.width + 6 }
            if symbolImage != nil { width += 14 + 5 }
            width += ceil(regularSize.width)
            cachedIntrinsicSize = NSSize(width: width, height: 32)
        case .primaryAction, .secondaryAction:
            shortcutInset = 0
            if buttonStyle == .primaryAction {
                regularTitle = NSAttributedString(string: word, attributes: [.font: Self.actionFont, .foregroundColor: NSColor.white])
                selectedTitle = regularTitle
            } else {
                regularTitle = NSAttributedString(string: word, attributes: [.font: Self.secondaryFont, .foregroundColor: NSColor.labelColor])
                selectedTitle = NSAttributedString(string: word, attributes: [.font: Self.secondaryFont, .foregroundColor: NSColor.alternateSelectedControlTextColor])
            }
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
    }

    /// Shape a short, single-line candidate once. Reuse the same glyphs for
    /// measurement, repainting and selection changes. AppKit still handles
    /// truncation, emoji, bidirectional text and unusual font metrics.
    private struct CandidateLines {
        let regular: CTLine
        let selected: CTLine
        let baseline: CGFloat
        let height: CGFloat
        let width: CGFloat

        init?(regularTitle: NSAttributedString, selectedTitle: NSAttributedString, fonts: (first: NSFont, other: NSFont)) {
            guard (1...64).contains(regularTitle.length), regularTitle.string.unicodeScalars.allSatisfy({
                switch $0.value {
                case 0x20...0x7e, 0xc0...0x24f, 0x2009, 0x4e00...0x9fff: return true
                default: return false
                }
            }) else { return nil }
            regular = CTLineCreateWithAttributedString(regularTitle)
            selected = CTLineCreateWithAttributedString(selectedTitle)
            var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
            let normalWidth = CTLineGetTypographicBounds(regular, &ascent, &descent, &leading)
            // AppKit reserves the requested face's line height even if all
            // glyphs came from a fallback font with different metrics.
            guard leading == 0, ascent == fonts.other.ascender, descent == -fonts.other.descender else { return nil }
            baseline = ceil(ascent)
            height = baseline + ceil(descent)
            let activeWidth = CTLineGetTypographicBounds(selected, &ascent, &descent, &leading)
            guard leading == 0, ascent == fonts.first.ascender, descent == -fonts.first.descender,
                  ceil(ascent) == baseline, ceil(descent) + baseline == height else { return nil }
            width = max(normalWidth, activeWidth)
        }
    }

    private func measureCandidateTitles(fonts: (first: NSFont, other: NSFont)? = nil) {
        if let fonts, let lines = CandidateLines(regularTitle: regularTitle, selectedTitle: selectedTitle, fonts: fonts) {
            candidateLines = lines
            regularTitleHeight = lines.height
            selectedTitleHeight = lines.height
            cachedIntrinsicSize = NSSize(width: ceil(lines.width + shortcutInset) + 18, height: 30)
            return
        }
        let regularSize = regularTitle.size()
        let selectedSize = selectedTitle.size()
        regularTitleHeight = ceil(regularSize.height)
        selectedTitleHeight = ceil(selectedSize.height)
        let textWidth = ceil(max(regularSize.width, selectedSize.width) + shortcutInset)
        cachedIntrinsicSize = NSSize(width: textWidth + 18, height: 30)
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

    /// The word under the pointer when the press began. A reused button may show another word by the release,
    /// and that word must not be chosen.
    private(set) var pressedWord: String?

    override func mouseDown(with event: NSEvent) {
        pressedWord = toolTip
        let panel = window as? CandidateWindow
        panel?.press(self, event: event)
        defer {
            pressedWord = nil
            panel?.releasePress()
        }
        // Tracks the press and sends the action before returning.
        super.mouseDown(with: event)
    }

    /// Whether a click now chooses the word the user pressed.
    var clickMatchesPress: Bool { pressedWord == nil || pressedWord == toolTip }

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
        case .candidate, .correction:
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

        let (title, rect) = candidateLabel
        if let lines = candidateLines, bounds.width >= cachedIntrinsicSize.width, isFlipped,
           let context = NSGraphicsContext.current?.cgContext {
            let matrix = context.textMatrix
            context.saveGState()
            context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            context.textPosition = CGPoint(x: rect.minX, y: rect.minY + lines.baseline)
            CTLineDraw(isCurrent ? lines.selected : lines.regular, context)
            context.restoreGState()
            context.textMatrix = matrix
        } else {
            title.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }

    // Share the key-face baseline so moving the selection never nudges the text.
    var candidateLabel: (NSAttributedString, CGRect) {
        let height = max(regularTitleHeight, selectedTitleHeight)
        let centered = (bounds.height - height) / 2
        let offset: CGFloat = usesSharedSelectionPill ? (isFlipped ? -1 : 1) : 0
        let y = CandidateTheme.current == .graphite ? centered : floor(centered) + offset
        let rect = NSRect(x: 9 + shortcutInset, y: y,
                          width: max(0, bounds.width - 18 - shortcutInset), height: height)
        return (displayTitle, rect)
    }

    /// A short cylindrical edge, light-catching face and fine rim. Only action controls
    /// use this drawing path; ordinary candidates still reuse the shared selection layer.
    private func drawCap(_ rect: NSRect, radius: CGFloat, tint: NSColor? = nil, depth: CGFloat) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let ledge = isHighlighted ? 0.5 : depth
        let side = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        if CandidateTheme.current == .graphite {
            (tint ?? NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.19 : isHovered ? 0.13 : 0.08)).setFill()
            side.fill()
            return
        }
        var face = rect
        face.size.height -= ledge
        if !isFlipped { face.origin.y += ledge }
        let top = NSBezierPath(roundedRect: face, xRadius: radius, yRadius: radius)
        let colors: [NSColor]
        let edge: NSColor
        if let tint {
            let base = tint.usingColorSpace(.sRGB) ?? .systemBlue
            func shade(_ amount: CGFloat) -> NSColor {
                base.blended(withFraction: abs(amount), of: amount > 0 ? .white : .black) ?? base
            }
            edge = shade(-0.45)
            colors = dark ? [shade(0.26), shade(-0.07), shade(-0.23), shade(-0.34)]
                          : [shade(0.54), shade(0.06), shade(-0.12), shade(-0.25)]
        } else if buttonStyle == .actionMenu {
            edge = NSColor(white: dark ? 0.02 : 0.61, alpha: 1)
            let shades: [CGFloat] = dark ? [0.22, 0.20, 0.12, 0.09] : [1, 0.99, 0.94, 0.91]
            colors = shades.map { NSColor(white: $0, alpha: 1) }
        } else {
            edge = dark ? NSColor(white: 0.05, alpha: 1)
                        : NSColor(srgbRed: 0.63, green: 0.70, blue: 0.80, alpha: 1)
            colors = dark
                ? [0.38, 0.25, 0.17, 0.13].map { NSColor(white: $0, alpha: 1) }
                : [.white, NSColor(srgbRed: 0.98, green: 0.99, blue: 1, alpha: 1),
                   NSColor(srgbRed: 0.91, green: 0.94, blue: 0.99, alpha: 1),
                   NSColor(srgbRed: 0.85, green: 0.89, blue: 0.96, alpha: 1)]
        }
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowBlurRadius = isHighlighted ? 0.5 : 1.25
        shadow.shadowColor = edge.withAlphaComponent(isHovered ? 0.64 : 0.42)
        shadow.shadowOffset = NSSize(width: 0, height: -0.7)
        shadow.set()
        edge.setFill()
        side.fill()
        NSGraphicsContext.restoreGraphicsState()
        let stops: [CGFloat] = [0, 0.12, 0.74, 1]
        NSGradient(colors: colors, atLocations: stops, colorSpace: .sRGB)?.draw(in: top, angle: isFlipped ? 90 : -90)
        if isHighlighted || isHovered {
            (isHighlighted ? NSColor.black.withAlphaComponent(0.15) : NSColor.white.withAlphaComponent(0.08)).setFill()
            top.fill()
        }
        let rim: NSColor
        if buttonStyle == .actionMenu {
            rim = isHighlighted ? CandidateTheme.current.accent : NSColor.labelColor.withAlphaComponent(0.22)
        } else {
            rim = NSColor.white.withAlphaComponent(dark ? 0.16 : 0.70)
        }
        rim.setStroke()
        top.lineWidth = 0.55
        top.stroke()
    }

    private var capOffset: CGFloat {
        (isFlipped ? -1 : 1) * (isHighlighted ? 0 : 0.75)
    }

    private func drawShortcut(in rect: NSRect) {
        drawCap(rect, radius: 4.3, depth: 1.25)
        let label = NSAttributedString(string: shortcut, attributes: [
            .font: Self.badgeFont, .foregroundColor: NSColor.labelColor
        ])
        let size = label.size()
        label.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2 + capOffset))
    }

    private func drawActionTitle(from x: CGFloat, reserving right: CGFloat, offset: CGFloat) {
        let height = isCurrent ? selectedTitleHeight : regularTitleHeight
        let rect = NSRect(x: x, y: floor((bounds.height - height) / 2) + offset,
                          width: max(0, bounds.width - x - right), height: height)
        NSGraphicsContext.saveGraphicsState()
        if buttonStyle == .primaryAction || (isCurrent && effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua) {
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
            shadow.shadowBlurRadius = 1
            shadow.shadowOffset = NSSize(width: 0, height: -0.5)
            shadow.set()
        }
        // A single measured line must not wrap into a zero-height second line.
        if displayTitle.size().width <= rect.width + 0.5 {
            displayTitle.draw(at: rect.origin)
        } else {
            displayTitle.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawActionMenuItem() {
        // The shared selection pill provides the sole colored surface in the menu.
        if isHighlighted || (isHovered && !isCurrent) {
            let highlight = bounds.insetBy(dx: 0, dy: 1)
            (isHighlighted ? NSColor.black.withAlphaComponent(0.12) : NSColor.labelColor.withAlphaComponent(0.075)).setFill()
            NSBezierPath(roundedRect: highlight, xRadius: 7.5, yRadius: 7.5).fill()
        }

        var x: CGFloat = 9
        let keycap = leadingKeycapSize
        if keycap.width > 0 {
            drawShortcut(in: NSRect(x: x, y: floor((bounds.height - keycap.height) / 2),
                                    width: keycap.width, height: keycap.height))
            x += keycap.width + 6
        }
        let offset: CGFloat = isHighlighted ? (isFlipped ? 0.75 : -0.75) : 0
        if let symbolImage {
            let symbol = NSRect(x: x - 1, y: floor((bounds.height - 16) / 2) + offset, width: 16, height: 16)
            let theme = CandidateTheme.current
            drawTintedSymbol(symbolImage, in: symbol, color: isCurrent ? theme.selectionInk : theme.accent)
            x += 14 + 5
        }
        drawActionTitle(from: x, reserving: 8, offset: offset)
    }

    /// Keep the original button's footprint, including its shortcut, as the card fades.
    func confirmCopy(fonts: (first: NSFont, other: NSFont)) {
        let size = cachedIntrinsicSize
        buttonStyle = .secondaryAction
        symbolName = "checkmark.circle.fill"
        shortcut = ""
        toolTip = "已复制"
        style(word: "已复制", fonts: fonts)
        cachedIntrinsicSize = size
    }

    private func drawCardActionButton() {
        let primary = buttonStyle == .primaryAction
        let copied = symbolName == "checkmark.circle.fill"
        drawCap(bounds.insetBy(dx: 0.5, dy: 1), radius: 7, tint: primary ? CandidateTheme.current.actionTint : nil, depth: 1.75)
        var x: CGFloat = copied ? floor((bounds.width - 18 - displayTitle.size().width) / 2) : 10
        if let symbolImage {
            let iconRect = NSRect(x: x, y: floor((bounds.height - 13) / 2) + capOffset, width: 13, height: 13)
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            drawTintedSymbol(symbolImage, in: iconRect, color: copied ? .systemGreen : (primary || dark ? .white : .labelColor))
            x += 13 + 5
        }
        let hint = trailingHintSize
        drawActionTitle(from: x, reserving: hint.width > 0 ? hint.width + 14 : 10, offset: capOffset)
        if hint.width > 0 {
            drawShortcut(in: NSRect(x: bounds.width - 8 - hint.width, y: floor((bounds.height - hint.height) / 2) + capOffset,
                                    width: hint.width, height: hint.height))
        }
    }
}

final class CandidateGrid: NSView {
    // The flat theme has no lower bevel to compensate for.
    static var lift: CGFloat { CandidateTheme.current == .graphite ? 0 : 1 }
    static var topInset: CGFloat { 7 - lift }
    static var bottomInset: CGFloat { 7 + lift }
    static let horizontalInset: CGFloat = 7
    static let buttonHeight: CGFloat = 30
    static let rowSpacing: CGFloat = 6
    static let rowPitch: CGFloat = buttonHeight + rowSpacing
    static let columnSpacing: CGFloat = 2
    var leadingInset = horizontalInset
    var trailingInset = horizontalInset
    override var isFlipped: Bool { true }

    static func totalHeight(forRows rows: Int) -> CGFloat {
        guard rows > 0 else { return 0 }
        return topInset + bottomInset + buttonHeight + CGFloat(rows - 1) * rowPitch
    }

    static func alignedOffset(_ y: CGFloat) -> CGFloat {
        (y / rowPitch).rounded() * rowPitch
    }

    static func pageOffset(from y: CGFloat, height: CGFloat, forward: Bool) -> CGFloat {
        let step = max(1, floor(height / rowPitch) - 1) * rowPitch
        return alignedOffset(y) + (forward ? step : -step)
    }

    func dividers(in rect: CGRect, draw: (CGRect) -> Void) {
        var rowIndex = max(1, Int(rect.minY / Self.rowPitch))
        while true {
            let y = Self.topInset + CGFloat(rowIndex) * Self.rowPitch - Self.rowSpacing / 2
            guard y < bounds.height - Self.bottomInset, y - 1 <= rect.maxY else { break }
            if rect.minY <= y + 1 {
                draw(CGRect(x: leadingInset, y: floor(y), width: max(0, bounds.width - leadingInset - trailingInset), height: 0.5))
            }
            rowIndex += 1
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.withAlphaComponent(0.18).setFill()
        dividers(in: dirtyRect) { $0.fill() }
    }
}

/// Keep AppKit's thumb tracking and page clicks, but share the disclosure
/// column instead of letting an overlay cover the last word or the arrow.
private final class CandidateScroller: NSScroller {
    weak var viewport: NSScrollView?
    private var hovering = false { didSet { needsDisplay = true } }

    init(viewport: NSScrollView) {
        self.viewport = viewport
        super.init(frame: NSRect(x: 0, y: 0, width: 16, height: 100))
        scrollerStyle = .legacy
        wantsLayer = true
        layer?.zPosition = CandidateDepth.textPlane + 1
        target = self
        action = #selector(moveThumb)
        isEnabled = true
        isContinuous = true
        setAccessibilityLabel("候选词滚动条")
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                       owner: self, userInfo: nil))
        viewport.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(syncPosition),
                                                name: NSView.boundsDidChangeNotification, object: viewport.contentView)
    }

    required init?(coder: NSCoder) { nil }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hovering = false
    }
    override func scrollWheel(with event: NSEvent) { viewport?.scrollWheel(with: event) }

    override func draw(_ dirtyRect: NSRect) {
        func capsule(_ rect: NSRect, width: CGFloat, color: NSColor) {
            let bar = NSRect(x: bounds.midX - width / 2, y: rect.minY, width: width, height: rect.height)
            color.setFill()
            NSBezierPath(roundedRect: bar, xRadius: width / 2, yRadius: width / 2).fill()
        }
        let active = hovering || hitPart != .noPart
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        capsule(rect(for: .knobSlot), width: active ? 6 : 3, color: .labelColor.withAlphaComponent(active ? 0.10 : 0.055))
        capsule(rect(for: .knob), width: active || contrast ? 6 : 4,
                color: active ? CandidateTheme.current.accent : .labelColor.withAlphaComponent(contrast ? 0.72 : 0.36))
    }

    @objc func syncPosition() {
        guard superview != nil, let viewport, let document = viewport.documentView else { return }
        let clip = viewport.documentVisibleRect
        let height = document.bounds.height
        guard height > clip.height, clip.height > 0 else { return }
        knobProportion = clip.height / height
        doubleValue = min(1, max(0, clip.minY / (height - clip.height)))
        needsDisplay = true
    }

    @objc private func moveThumb() {
        guard let viewport, let document = viewport.documentView else { return }
        let clip = viewport.documentVisibleRect
        let bottom = max(0, document.bounds.height - clip.height)
        let y: CGFloat
        switch hitPart {
        case .incrementPage, .decrementPage:
            y = CandidateGrid.pageOffset(from: clip.minY, height: clip.height, forward: hitPart == .incrementPage)
        default: y = CGFloat(doubleValue) * bottom
        }
        let scale = window?.backingScaleFactor ?? 1
        viewport.contentView.scroll(to: NSPoint(x: 0, y: min(bottom, max(0, (y * scale).rounded() / scale))))
        viewport.reflectScrolledClipView(viewport.contentView)
    }
}

/// A non-activating panel keeps clicks on a candidate in the original editing session.
final class CandidateWindow: NSPanel {
    static func trimStyles(critical: Bool) {
        CandidateButton.trimStyles(critical: critical)
    }

    struct Correction {
        let text: String
        let shortcut: String
        let accept: () -> Void
    }

    /// The result card's title for a custom action; nil shows 「AI 解释」.
    var resultTitle: String?
    private let emblem = CandidateEmblem(frame: .zero)
    private let toggleGrid = NSButton(frame: .zero)
    private var onToggleGrid: (() -> Void)?
    private let row = NSStackView()
    private let correctionRow = NSStackView()
    private lazy var correctionButton = makeCandidateButton()
    private var onCorrection: (() -> Void)?
    private let background = CandidatePopoverView()
    private var rowSelectionPill: CAGradientLayer { background.depth.row }
    private let grid = CandidateGrid()
    private var gridSelectionPill: CAGradientLayer { background.depth.grid }
    private lazy var gridScroll: NSScrollView = {
        let view = NSScrollView()
        grid.wantsLayer = true
        grid.layer?.insertSublayer(gridSelectionPill, at: 0)
        view.drawsBackground = false
        view.wantsLayer = true
        view.layer?.mask = gridMask
        view.verticalLineScroll = CandidateGrid.rowPitch
        view.horizontalScrollElasticity = .none
        view.documentView = grid
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()
    private let gridMask = CAGradientLayer()
    private lazy var gridScroller = CandidateScroller(viewport: gridScroll)
    private var buttons: [CandidateButton] = []
    /// Buttons kept between refreshes; slot n always reuses the same one, so a row that keeps its length is
    /// restyled in place instead of rebuilt.
    private var buttonPool: [CandidateButton] = []
    private let cardSpacer = NSView()
    private var gridSize: [NSLayoutConstraint] = []
    private var fullWidthConstraints: [NSLayoutConstraint] = []
    private let stack = NSStackView()
    // Most IMK clients only show plain words. A header owns a waveform,
    // badges and a spinner, and a text preview owns a complete TextKit stack.
    private var header: CandidateCardHeaderView?
    private var cardHeader: CandidateCardHeaderView {
        if let header { return header }
        let view = CandidateCardHeaderView()
        header = view
        return view
    }
    private let topDivider = CandidateHairlineView()
    private let detailDivider = CandidateHairlineView()
    private let bottomDivider = CandidateHairlineView()
    private lazy var preview: NSTextView = {
        let preview = NSTextView()
        preview.isEditable = false
        preview.isSelectable = false
        preview.drawsBackground = false
        preview.font = .systemFont(ofSize: 14)
        preview.textContainerInset = NSSize(width: 8, height: 6)
        preview.autoresizingMask = [.width]
        preview.isVerticallyResizable = true
        preview.textContainer?.widthTracksTextView = true
        return preview
    }()
    private lazy var scroll: NSScrollView = {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.wantsLayer = true
        scroll.documentView = preview
        scroll.translatesAutoresizingMaskIntoConstraints = false
        return scroll
    }()
    private var previewSize = [NSLayoutConstraint]()
    private var onPick: ((Int) -> Void)?
    private var onHover: ((Int) -> Void)?
    private var onCandidateMenu: ((Int, String) -> NSMenu?)?
    private var editableSentence: String?
    private var onSentenceMenu: ((Int) -> NSMenu?)?
    private var pointerAtRefresh: NSPoint?
    private var movingPress: (button: NSButton, word: String?, rect: NSRect)?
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
    // Store only the displayed page, never a slice retaining the decoder's
    // other candidates. Client identity, selection and callbacks are live.
    private struct Page: Equatable {
        let words: [String]
        let labels: [String]
        let symbols: [String]?
        let annotations: [String?]?
        let columns: Int?
        let prediction: Bool
        let toggle: Bool
        let hover: Bool
        let visible: NSRect
    }
    private var page: Page?
    private var gridWidths = [CGFloat]()
    private var gridLeading: CGFloat = 0
    private var gridButtonCount = 0
    #if AIME_CANDIDATE_AUDIT
    private(set) var reusedCells = 0
    private(set) var reusedGridFrames = 0
    #endif
    private var frameTarget: NSRect?
    /// Paint only the visible, unnumbered labels when Core Animation needs
    /// the outgoing rows. Never force a synchronous display of the NSScrollView.
    private final class Fold: NSObject, CALayerDelegate {
        let rows = CALayer()
        let image = CALayer()
        var labels: [(NSAttributedString, CGRect)] = []
        var dividers: [CGRect] = []
        var separator = NSColor.clear

        func draw(_ layer: CALayer, in ctx: CGContext) {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            ctx.translateBy(x: 0, y: layer.bounds.height)
            ctx.scaleBy(x: 1, y: -1)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            separator.setFill()
            for line in dividers { line.fill() }
            for (text, rect) in labels {
                text.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            }
        }
    }
    private struct GridSource {
        let motion: CandidateMotion.GridChange?
        let origin: CGPoint
        let row: CGFloat
        var columns: [String: (x: CGFloat, shift: CGFloat)] = [:]
        let departing: Fold?
    }
    private var gridChange: CandidateMotion.GridChange?
    private var folding: Fold?
    private var caretOffset: CGFloat = 0
    private var animatingBounds = false
    /// The card is narrower than the window and held at its width by a filled animation.
    private var cardHeld = false
    private var widthMotion: CandidateMotion.Resize?
    private var caretMotion: CandidateMotion.Resize?
    private var geometryLink: CADisplayLink?
    /// `NSScreen.visibleFrame` asks the window server for the Dock and menu bar on every call, which costs
    /// milliseconds; keyed by the screen's frame.
    private var visibleFrames = [NSRect: (visible: NSRect, time: TimeInterval)]()
    private var animationToken = 0
    // The window can still be on screen for a few frames after a commit.
    private var isDismissing = false
    var isPresenting: Bool { isVisible && !isDismissing }
    var isShowingCorrection: Bool { isPresenting && onCorrection != nil }

    static func makeCandidateFonts() -> (first: NSFont, other: NSFont) {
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

    init(deferCreation: Bool = true) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: deferCreation)
        isOpaque = false
        animationBehavior = .none
        backgroundColor = .clear
        hasShadow = true
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false
        isFloatingPanel = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        contentView = background

        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = CandidateGrid.columnSpacing
        row.edgeInsets = NSEdgeInsets(top: CandidateGrid.topInset, left: CandidateGrid.horizontalInset,
                                      bottom: CandidateGrid.bottomInset, right: CandidateGrid.horizontalInset)
        row.wantsLayer = true
        row.layer?.insertSublayer(rowSelectionPill, at: 0)
        correctionRow.orientation = row.orientation
        correctionRow.alignment = row.alignment
        correctionRow.edgeInsets = row.edgeInsets

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.addArrangedSubview(row)

        detailDivider.horizontalInset = 8

        stack.wantsLayer = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(stack)
        background.addSubview(emblem)
        emblem.isHidden = true
        emblem.autoresizingMask = [.minYMargin]
        toggleGrid.title = ""
        toggleGrid.target = self
        toggleGrid.action = #selector(toggleGridClicked)
        toggleGrid.isBordered = false
        toggleGrid.refusesFirstResponder = true
        toggleGrid.imagePosition = .imageOnly
        toggleGrid.wantsLayer = true
        toggleGrid.layer?.zPosition = CandidateDepth.textPlane + 1
        toggleGrid.autoresizingMask = [.minYMargin]
        background.depth.content = stack.layer
        stack.layer?.zPosition = CandidateDepth.textPlane
        // Track the content, not the transparent slack to the right of a held card.
        stack.addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                            owner: background, userInfo: nil))
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            stack.topAnchor.constraint(equalTo: background.topAnchor)
        ])

        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged),
                                               name: .candidateThemeChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(displayOptionsChanged),
                                               name: NSColor.systemColorsDidChangeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayOptionsChanged),
                                                         name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        let changed = Notification.Name(kCTFontManagerRegisteredFontsChangedNotification as String)
        for center in [NotificationCenter.default, DistributedNotificationCenter.default()] {
            center.addObserver(self, selector: #selector(fontsChanged), name: changed, object: nil)
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    @objc private func themeChanged() {
        page = nil
        if isExpandedLayout { gridScroller.needsDisplay = true }
        background.updateColors()
        emblem.refreshColors()
        for button in buttons { button.restyle(fonts: candidateFonts) }
        if onCorrection != nil { correctionButton.restyle(fonts: candidateFonts) }
        if let detail = lastDetailText, lastDetailStyle == .aiSuggestion {
            setPreview(styledDetail(detail, style: .aiSuggestion, singleGlyph: false), style: .aiSuggestion)
        }
        // A visible page can change themes without another keystroke.
        let emblemWidth = emblem.prediction ? CandidateEmblem.predictionWidth : CandidateEmblem.width
        guard isPresenting, !buttons.isEmpty, lastDetailStyle == .plain || lastDetailStyle == .aiSuggestion,
              emblem.frame.width != emblemWidth || row.edgeInsets.top != CandidateGrid.topInset, let screen else { return }
        finishGeometry()
        caretMotion = nil
        emblem.isHidden = emblemWidth == 0
        emblem.frame.size.width = emblemWidth
        let leading = CandidateGrid.horizontalInset + emblemWidth
        let visible = visibleFrame(of: screen)
        if isExpandedLayout {
            grid.leadingInset = leading
            layoutGrid(in: visible)
        } else {
            row.edgeInsets = NSEdgeInsets(top: CandidateGrid.topInset, left: leading,
                                         bottom: CandidateGrid.bottomInset, right: row.edgeInsets.right)
        }
        let anchor = lastCaret ?? NSRect(x: frame.minX, y: frame.maxY + 4, width: 0, height: 0)
        let target = Self.frame(for: stack.fittingSize, at: anchor, in: visible)
        setFrame(target, display: false)
        background.layoutSubtreeIfNeeded()
        background.depth.layout(target.size, flipped: background.isFlipped)
        if !isExpandedLayout { emblem.frame.origin.y = firstRowY }
        if toggleGrid.superview != nil { toggleGrid.setFrameOrigin(NSPoint(x: target.width - 27, y: firstRowY)) }
        if gridScroller.superview != nil { gridScroller.frame.origin.x = gridScrollerX }
        updateSelectionPill(animated: false)
    }

    private var firstRowY: CGFloat {
        background.isFlipped ? CandidateGrid.topInset : background.bounds.height - CandidateGrid.topInset - CandidateGrid.buttonHeight
    }

    // Warm the primary screen's Dock bounds too. Placement still follows the actual caret.
    func prepareForTyping(pageSize: Int) {
        if let screen = NSScreen.screens.first { _ = visibleFrame(of: screen) }
        let button = makeCandidateButton()
        button.shortcut = "1"
        button.style(word: "中", fonts: candidateFonts)
        buttonPool.append(button)
        while buttonPool.count < pageSize { buttonPool.append(makeCandidateButton()) }
        Self.arrange(buttonPool, in: row)
        installGridToggle(expanded: false)
    }

    private func installGridToggle(expanded: Bool) {
        // Avoid loading the system symbol catalog on the first keystroke.
        let chevron = NSImage(size: NSSize(width: 11, height: 8), flipped: expanded) { _ in
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 1.75, y: 5.5))
            path.line(to: NSPoint(x: 5.5, y: 1.75))
            path.line(to: NSPoint(x: 9.25, y: 5.5))
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.lineWidth = 1.25
            NSColor.black.setStroke()
            path.stroke()
            return true
        }
        chevron.isTemplate = true
        toggleGrid.image = chevron
        toggleGrid.contentTintColor = .secondaryLabelColor
        toggleGrid.setAccessibilityLabel(expanded ? "收起候选" : "展开候选")
        if toggleGrid.superview == nil { background.addSubview(toggleGrid) }
    }

    @objc private func toggleGridClicked() {
        guard isVisible, toggleGrid.superview === background else { return }
        onToggleGrid?()
    }

    @objc private func displayOptionsChanged(_ notification: Notification) {
        page = nil
        background.updateColors()
        let reduced = CandidateMotion.reduceMotion
        background.depth.motionChanged(reduceMotion: reduced)
        if reduced {
            if isDismissing { dismiss(); return }
            background.setShadow(true)
            background.selectionMotion = nil
            for key in ["pop-opacity", "strip-offset", "grid-arrival"] {
                background.layer?.removeAnimation(forKey: key)
            }
            finishGeometry()
            if let motion = caretMotion {
                caretMotion = nil
                setFrameOrigin(NSPoint(x: motion.end, y: frame.minY))
            }
            emblem.stopSignal()
        }
        header?.refreshMotion()
    }

    private func finishGeometry() {
        if animatingBounds || frameTarget != nil || widthMotion != nil {
            let target = frameTarget ?? NSRect(x: frame.minX, y: frame.minY,
                                               width: widthMotion?.end ?? frame.width, height: frame.height)
            cancelResize()
            background.holdsCard = false
            settleFrame(target)
            background.depth.layout(target.size, flipped: background.isFlipped)
            invalidateShadow()
        }
        buttons.forEach { $0.stopReflow() }
        toggleGrid.layer?.removeAnimation(forKey: "toggle-x")
    }

    @objc private func fontsChanged(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            page = nil
            candidateFonts = Self.makeCandidateFonts()
            CandidateButton.clearStyleCache()
            for button in buttons {
                if let word = button.toolTip { button.style(word: word, fonts: candidateFonts) }
            }
            if onCorrection != nil, let text = correctionButton.toolTip {
                correctionButton.style(word: text, fonts: candidateFonts)
            }
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // AppKit hit-tests the final layout. During reflow a different word (or
    // the disclosure button) can still be travelling through that location.
    private var rowIsMoving: Bool {
        gridChange != nil || (!isExpandedLayout && lastDetailStyle == .plain && !row.isHidden && (
            buttons.contains { $0.layer?.animation(forKey: "slot-x") != nil ||
                               $0.layer?.animation(forKey: "slot-width") != nil } ||
            toggleGrid.layer?.animation(forKey: "toggle-x") != nil))
    }

    private func movingButton(at point: NSPoint) -> (button: NSButton, rect: NSRect)? {
        let surface = gridChange == nil ? nil : background.layer?.presentation()
        func hit(_ button: NSButton) -> NSRect? {
            guard let parent = button.superview, !button.isHidden else { return nil }
            if let surface, let live = button.layer?.presentation() {
                // Include the moving stack as well as the column offset.
                var rect = live.convert(live.bounds, to: surface)
                if let candidate = button as? CandidateButton, candidate.isGridCell {
                    rect.size.width = min(rect.width, candidate.intrinsicContentSize.width)
                }
                return rect.contains(point) ? rect : nil
            }
            let rect = parent.convert(button.layer?.presentation()?.frame ?? button.frame, to: background)
            return rect.contains(point) ? rect : nil
        }
        if let rect = hit(toggleGrid) { return (toggleGrid, rect) }
        var candidates = buttons[...]
        if isExpandedLayout {
            // Only horizontal offsets differ within a row. Convert through the
            // moving stack and clip once instead of visiting every hidden cell.
            guard let surface, gridMaskFrame(surface.bounds).contains(point),
                  let document = grid.layer?.presentation() else { return nil }
            let y = document.convert(point, from: surface).y - CandidateGrid.topInset
            guard y >= 0, y < grid.bounds.height,
                  y.truncatingRemainder(dividingBy: CandidateGrid.rowPitch) < CandidateGrid.buttonHeight else { return nil }
            let first = Int(y / CandidateGrid.rowPitch) * columnCount
            guard first < buttons.count else { return nil }
            candidates = buttons[first..<min(first + columnCount, buttons.count)]
        }
        for button in candidates.reversed() {
            if let rect = hit(button) { return (button, rect) }
        }
        return nil
    }

    // A context click uses the same moving cell as a normal click. Never
    // open a menu for the final position of a label still sliding into view.
    func candidateMenu(at windowPoint: NSPoint) -> NSMenu? {
        guard isPresenting, let onCandidateMenu else { return nil }
        if let sentence = editableSentence, let onSentenceMenu, lastDetailStyle == .aiSuggestion,
           let manager = preview.layoutManager, let container = preview.textContainer,
           let range = preview.string.range(of: sentence, options: .backwards) {
            let local = preview.convert(windowPoint, from: nil)
            if preview.visibleRect.contains(local) {
                let origin = preview.textContainerOrigin
                let point = NSPoint(x: local.x - origin.x, y: local.y - origin.y)
                let glyph = manager.glyphIndex(for: point, in: container)
                guard glyph < manager.numberOfGlyphs,
                      manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(point)
                else { return nil }
                let index = manager.characterIndexForGlyph(at: glyph)
                let span = NSRange(range, in: preview.string)
                guard NSLocationInRange(index, span) else { return nil }
                let start = String.Index(utf16Offset: index - span.location, in: sentence)
                return onSentenceMenu(sentence.distance(from: sentence.startIndex, to: start))
            }
        }
        let point = background.convert(windowPoint, from: nil)
        if animatingBounds || gridChange != nil || cardHeld {
            let clip = background.layer?.presentation()?.bounds ?? gridChange?.bounds(at: CACurrentMediaTime())
            if let clip, !clip.contains(point) { return nil }
        }
        let hit = rowIsMoving ? movingButton(at: point)?.button : background.hitTest(point)
        guard let button = hit as? CandidateButton, buttons.indices.contains(button.tag),
              buttons[button.tag] === button, let word = button.toolTip else { return nil }
        return onCandidateMenu(button.tag, word)
    }

    func menuItem(_ title: String, enabled: Bool = true, perform: @escaping () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(performMenuItem(_:)), keyEquivalent: "")
        item.target = self
        item.isEnabled = enabled
        item.representedObject = perform
        return item
    }

    @objc private func performMenuItem(_ item: NSMenuItem) {
        guard isPresenting, item.isEnabled else { return }
        (item.representedObject as? () -> Void)?()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)),
           onCandidateMenu != nil {
            if let menu = candidateMenu(at: event.locationInWindow) {
                NSMenu.popUpContextMenu(menu, with: event, for: background)
            }
            return
        }
        if event.type == .leftMouseUp, let press = movingPress {
            movingPress = nil
            releasePress()
            // Keep the original press area even if the animation has finished.
            guard isPresenting, press.button.window === self, press.button.toolTip == press.word,
                  press.rect.contains(convertPoint(toScreen: event.locationInWindow)) else { return }
            press.button.sendAction(press.button.action, to: press.button.target)
            return
        }
        if event.type == .leftMouseDown {
            movingPress = nil
            if isPresenting, rowIsMoving {
                let point = background.convert(event.locationInWindow, from: nil)
                if let gridChange, !(background.layer?.presentation()?.bounds ??
                    gridChange.bounds(at: CACurrentMediaTime())).contains(point) { return }
                let model = background.hitTest(point)
                let hit = movingButton(at: point)
                if let hit, gridChange != nil || model !== hit.button {
                    movingPress = (hit.button, hit.button.toolTip, convertToScreen(background.convert(hit.rect, to: nil)))
                    press(hit.button, event: event)
                    return
                }
                // Don't activate a button that hasn't arrived yet. Other controls
                // (e.g. the separate correction row) still use normal tracking.
                if hit == nil, model === toggleGrid || model?.superview === row || model?.superview === grid { return }
                if gridChange != nil && model is NSScroller { finishGeometry() }
            }
        }
        // A non-key panel can receive a move at window level without dispatching it to its button.
        if event.type == .mouseMoved, let hit = pointerTarget(for: event) {
            if onHover != nil, let button = hit.button { selectHoveredButton(button) }
            background.depth.follow(hit.point, overSelection: hit.button?.isCurrent == true)
            if hit.moving { return }
        }
        super.sendEvent(event)
    }

    private func pointerTarget(for event: NSEvent) -> (point: NSPoint, moving: Bool, button: CandidateButton?)? {
        guard isPresenting, event.window === self, event.timestamp >= selectionTime,
              convertPoint(toScreen: event.locationInWindow) != pointerAtRefresh else { return nil }
        let point = background.convert(event.locationInWindow, from: nil)
        // A genuine pointer move can reach a new candidate before the rim
        // does. Finish the reveal before hit testing, but ignore spare width.
        if stack.frame.contains(point), animatingBounds, let widthMotion, widthMotion.end > widthMotion.start,
           background.layer?.presentation()?.bounds.contains(point) == false {
            finishGeometry()
        }
        let moving = rowIsMoving
        let target = moving ? movingButton(at: point)?.button : background.hitTest(point)
        if (!stack.frame.contains(point) && !(moving && target != nil)) ||
            (animatingBounds && background.layer?.presentation()?.bounds.contains(point) == false) {
            background.depth.reset(animated: true)
            return nil
        }
        return (point, moving, target as? CandidateButton)
    }

    fileprivate func press(_ button: NSButton, event: NSEvent) {
        guard isPresenting, button.window === self else { return }
        background.depth.follow(background.convert(event.locationInWindow, from: nil),
                                overSelection: button.isAccessibilitySelected(), pressed: true)
    }

    fileprivate func releasePress() { background.depth.release() }

    /// The usable area of `screen`, cached. Screen changes clear it at once; a value older than two seconds
    /// (the Dock may have moved) is still used for this refresh and re-read after the key event.
    private func visibleFrame(of screen: NSScreen) -> NSRect {
        let key = screen.frame, now = ProcessInfo.processInfo.systemUptime
        guard let cached = visibleFrames[key] else {
            let visible = screen.visibleFrame
            visibleFrames[key] = (visible, now)
            return visible
        }
        if now - cached.time > 2 {
            visibleFrames[key]?.time = now
            DispatchQueue.main.async { [weak self, weak screen] in
                guard let self, let screen, screen.frame == key else { return }
                self.visibleFrames[key] = (screen.visibleFrame, ProcessInfo.processInfo.systemUptime)
            }
        }
        return cached.visible
    }

    @objc private func screensChanged(_ notification: Notification) {
        page = nil
        visibleFrames.removeAll()
    }

    private func placement(at caret: NSRect, for target: CompositionTarget) -> (NSRect, NSScreen, NSRect?)? {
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
                let previous = lastCaret
                lastCaret = rect
                return (rect, screen, previous)
            }
        }
        guard let screen = editorScreen ?? NSScreen.main ?? screens.first else { return nil }
        let visible = visibleFrame(of: screen), pointer = NSEvent.mouseLocation
        let fallback = visible.contains(pointer) ? pointer : NSPoint(x: visible.midX, y: visible.midY)
        return (NSRect(origin: fallback, size: .zero), screen, nil)
    }

    static func frame(for size: NSSize, at caret: NSRect, in visible: NSRect) -> NSRect {
        let width = min(size.width, visible.width), height = min(size.height, visible.height)
        let below = caret.minY - height - 4
        let proposed = below >= visible.minY ? below : caret.maxY + 4
        // AppKit positions the panel in whole points. Use the same endpoint
        // for immediate placement, animation and a second decoder refresh.
        let x = max(visible.minX, min(caret.minX.rounded(), floor(visible.maxX - width)))
        let y = max(visible.minY, min(proposed, visible.maxY - height))
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private func selectionPillRect(for button: CandidateButton) -> CGRect {
        // A wrapped menu's two lines share the same pill on the outer row.
        let frame = button.buttonStyle == .actionMenu ? row.convert(button.bounds, from: button) : button.frame
        var rect = frame.insetBy(dx: 0, dy: background.depth.enabled ? 0 : 1)
        if button.isGridCell {
            rect.size.width = min(rect.width, button.intrinsicContentSize.width)
        }
        return rect
    }

    private func updateSelectionPill(animated: Bool, reflow: CandidateMotion.Resize? = nil) {
        let target = buttons.indices.contains(selectedSlot) && buttons[selectedSlot].usesSharedSelectionPill
            ? selectionPillRect(for: buttons[selectedSlot]) : nil
        background.updateSelectionPill(at: target, expanded: isExpandedLayout, animated: animated, reflow: reflow)
    }

    private func makeCandidateButton() -> CandidateButton {
        // A titled push button computes a bezel and fitting size we never use.
        let button = CandidateButton(frame: .zero)
        button.title = ""
        button.target = self
        button.action = #selector(pick(_:))
        button.isBordered = false
        button.lineBreakMode = .byTruncatingTail
        return button
    }

    /// Keep the shared prefix attached. Adding one candidate or a detail
    /// below the row shouldn't recreate constraints for every existing cell.
    private static func arrange(_ views: [NSView], in stack: NSStackView) {
        let current = stack.arrangedSubviews
        var shared = 0
        while shared < current.count, shared < views.count, current[shared] === views[shared] {
            shared += 1
        }
        for view in current.dropFirst(shared) {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for view in views.dropFirst(shared) { stack.addArrangedSubview(view) }
    }

    /// Balance two lines by measured width. Keep the original slot order and
    /// shortcuts, including 0 for restore, regardless of the break position.
    private func actionMenuViews(in visible: NSRect) -> [NSView] {
        let available = min(680, visible.width - 24) - row.edgeInsets.left - row.edgeInsets.right
        let widths = buttons.map { min(220, $0.intrinsicContentSize.width) }
        let total = widths.reduce(0, +) + row.spacing * CGFloat(buttons.count - 1)
        var split = buttons.count
        if total > available, buttons.count > 1 {
            var left: CGFloat = 0, best = CGFloat.infinity
            for index in 1..<buttons.count {
                left += widths[index - 1] + row.spacing
                let difference = abs((left - row.spacing) - (total - left))
                if difference <= best { best = difference; split = index }
            }
        }

        // Reserve short titles at their natural width, then share the remaining
        // space between long names. The full name stays available as a tooltip.
        func fit(_ range: Range<Int>) {
            var remaining = available - row.spacing * CGFloat(range.count - 1)
            for (offset, index) in range.sorted(by: { widths[$0] < widths[$1] }).enumerated() {
                let width = min(widths[index], floor(remaining / CGFloat(range.count - offset)))
                remaining -= width
                let button = buttons[index]
                button.limitWidth(to: width < button.intrinsicContentSize.width ? width : nil)
            }
        }
        fit(0..<split)
        guard split < buttons.count else { return buttons }
        fit(split..<buttons.count)
        let lines = NSStackView()
        lines.orientation = .vertical
        lines.alignment = .leading
        lines.spacing = row.spacing
        for range in [0..<split, split..<buttons.count] {
            let line = NSStackView()
            line.orientation = .horizontal
            line.alignment = .centerY
            line.spacing = row.spacing
            for button in buttons[range] {
                button.removeFromSuperview()
                line.addArrangedSubview(button)
            }
            lines.addArrangedSubview(line)
        }
        return [lines]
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
            let local = detail.hasPrefix("本机 AI   ")
            let title = local ? "✦  本机 AI 整句建议 · 右键改词" : "✦  整句建议"
            let line = NSMutableAttributedString(string: title, attributes: SuggestionStyle.badge(CandidateTheme.current.accent))
            let prefix = local ? "本机 AI   " : "AI   "
            if detail.hasPrefix(prefix), detail.hasSuffix("]"),
               let boundary = detail.range(of: "   [", options: .backwards) {
                let sentence = detail[..<boundary.lowerBound].dropFirst(prefix.count)
                line.append(NSAttributedString(string: "    " + sentence, attributes: [
                    .font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: NSColor.labelColor
                ]))
                line.append(NSAttributedString(string: String(detail[boundary.lowerBound...]), attributes: SuggestionStyle.shortcut))
            } else {
                let status = detail.hasPrefix("AI ") ? String(detail.dropFirst(3)) : detail
                line.append(NSAttributedString(string: "    " + status, attributes: [
                    .font: NSFont.systemFont(ofSize: 12.5), .foregroundColor: NSColor.secondaryLabelColor
                ]))
            }
            return line

        case .dictation(_, let partialLength):
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 4
            let transcript = NSMutableAttributedString(string: detail, attributes: [
                .font: NSFont.systemFont(ofSize: 14.5, weight: .medium),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph
            ])
            if partialLength > 0, partialLength <= transcript.length {
                transcript.addAttribute(.foregroundColor, value: SuggestionStyle.provisionalSpeech,
                                        range: NSRange(location: transcript.length - partialLength, length: partialLength))
            }
            return transcript

        case .waiting, .message:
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

    /// Use the free space in a short suggestion for the shortcut. Long
    /// suggestions retain their inline hint and wrap in the same text view.
    private func setPreview(_ text: NSAttributedString, style: CandidateDetailStyle) {
        guard style == .aiSuggestion, let container = preview.textContainer,
              text.string.hasSuffix("]"), let marker = text.string.range(of: "   [", options: .backwards) else {
            preview.textStorage?.setAttributedString(text)
            return
        }
        let width = container.containerSize.width - 2 * container.lineFragmentPadding
        guard text.size().width + 8 < width else {
            preview.textStorage?.setAttributedString(text)
            return
        }
        let result = NSMutableAttributedString(attributedString: text)
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = [NSTextTab(textAlignment: .right, location: width - 1)]
        result.replaceCharacters(in: NSRange(location: NSRange(marker, in: text.string).location, length: 3), with: "\t")
        result.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: result.length))
        preview.textStorage?.setAttributedString(result)
    }

    private func measureSingleLineWidth(of attributed: NSAttributedString, maxWidth: CGFloat) -> CGFloat {
        let rect = attributed.boundingRect(with: NSSize(width: maxWidth, height: CGFloat.greatestFiniteMagnitude),
                                           options: [.usesLineFragmentOrigin, .usesFontLeading])
        return ceil(rect.width)
    }

    private func cancelResize(replacingGrid: Bool = false) {
        animationToken &+= 1
        finishGridChange(restoreShadow: !replacingGrid)
        animatingBounds = false
        cardHeld = false
        widthMotion = nil
        background.depth.finishReveal()
        emblem.layer?.removeAnimation(forKey: "expand-emblem")
        // A new keystroke can change the width before the entrance has finished.
        for key in ["expand-bounds", "expand-position", "card-bounds", "card-position"] {
            background.layer?.removeAnimation(forKey: key)
        }
    }

    private func animateExpand(from previousFrame: NSRect, to targetFrame: NSRect) {
        guard let background = contentView as? CandidatePopoverView,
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

        func expansion(_ keyPath: String, _ from: NSValue, _ to: NSValue) -> CABasicAnimation {
            let motion = CABasicAnimation(keyPath: keyPath)
            motion.fromValue = from
            motion.toValue = to
            motion.timingFunction = CandidateMotion.unfold
            motion.duration = 0.205
            motion.preferredFrameRateRange = CandidateMotion.frameRate
            return motion
        }
        let bounds = expansion("bounds", NSValue(rect: startBounds), NSValue(rect: endBounds))
        let position = expansion("position", NSValue(point: startPosition), NSValue(point: endPosition))

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.animationToken == token else { return }
            self.animatingBounds = false
            self.invalidateShadow()
        }
        layer.add(bounds, forKey: "expand-bounds")
        layer.add(position, forKey: "expand-position")
        if isExpandedLayout && !emblem.isHidden {
            // The panel reveals a clipped grid. Follow the center of the visible
            // portion so the logo stays in view throughout the expansion.
            let offset = startBounds.midY - endBounds.midY
            let slide = expansion("transform.translation.y", NSNumber(value: Double(offset)), NSNumber(value: 0))
            emblem.layer?.add(slide, forKey: "expand-emblem")
        }
        CATransaction.commit()
        trackGeometry()
    }

    /// Moves the card's right edge from `startWidth` to `targetFrame.width` inside the current window, which may be
    /// wider than the card. Left and top edges stay put, so the content does not move. The card keeps its width
    /// afterwards, so a later change that still fits needs no window resize, a window-server round trip of
    /// several milliseconds; a window left far wider than its card is fitted once the card settles.
    private func animateCard(_ resize: CandidateMotion.Resize, to targetFrame: NSRect) {
        guard let layer = contentView?.layer else { setFrame(targetFrame, display: true); return }
        let startWidth = resize.start
        let height = layer.bounds.height
        let start = CGRect(x: 0, y: 0, width: startWidth, height: height)
        let end = CGRect(x: 0, y: 0, width: targetFrame.width, height: height)
        let position = { (rect: CGRect) in CGPoint(x: layer.anchorPoint.x * rect.width, y: layer.anchorPoint.y * rect.height) }
        let token = animationToken
        let moving = abs(startWidth - targetFrame.width) > 0.5 && !CandidateMotion.reduceMotion
        // A card as wide as its window needs no hold.
        guard moving || frame.width - targetFrame.width > 0.5 else { return }
        widthMotion = resize
        let animations: [CAAnimation]
        if moving {
            animations = [
                resize.animation("bounds", from: NSValue(rect: start), to: NSValue(rect: end)),
                resize.animation("position", from: NSValue(point: position(start)), to: NSValue(point: position(end)))
            ]
        } else {
            animations = [("bounds", NSValue(rect: end)), ("position", NSValue(point: position(end)))].map { key, value in
                let hold = CABasicAnimation(keyPath: key)
                hold.fromValue = value
                hold.toValue = value
                hold.duration = 0.01
                return hold
            }
        }
        for animation in animations {
            animation.fillMode = .forwards
            animation.isRemovedOnCompletion = false
        }
        animatingBounds = moving
        cardHeld = true
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.animationToken == token else { return }
            self.animatingBounds = false
            self.background.depth.finishReveal()
            if self.frame.width - targetFrame.width > Self.cardSlack {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                // A later keystroke may have moved the window without changing
                // the width. The completion owns only the spare width.
                var fitted = self.frame
                fitted.size.width = targetFrame.width
                self.setFrame(fitted, display: true)
                layer.removeAnimation(forKey: "card-bounds")
                layer.removeAnimation(forKey: "card-position")
                CATransaction.commit()
                self.cardHeld = false
                self.widthMotion = nil
            }
            self.invalidateShadow()
        }
        layer.add(animations[0], forKey: "card-bounds")
        layer.add(animations[1], forKey: "card-position")
        if moving && !hadDetailLayout { background.depth.revealRow(resize, height: height) }
        CATransaction.commit()
        if moving { trackGeometry() }
    }

    /// Spare width a window may keep beyond its card, and the extra a growing window takes so that the next few
    /// keystrokes fit without a resize. Clicks on the clear spare area reach the window underneath.
    private static let cardSlack: CGFloat = 120
    private static let growthSlack: CGFloat = 32

    /// Move the panel itself so its hit targets, text and shadow stay together.
    /// An unchanged decoder refresh must not restart the same trip.
    private func followCaret(to x: CGFloat) {
        guard caretMotion?.end != x else { return }
        trackGeometry()
        caretMotion = CandidateMotion.Resize(following: frame.minX, to: x, at: CACurrentMediaTime(),
                                             previous: caretMotion)
    }

    private func trackGeometry() {
        guard geometryLink == nil, let view = contentView else { return }
        let link = view.displayLink(target: self, selector: #selector(updateGeometry(_:)))
        link.preferredFrameRateRange = CandidateMotion.frameRate
        link.add(to: .main, forMode: .common)
        geometryLink = link
    }

    @objc private func updateGeometry(_ link: CADisplayLink) {
        guard link === geometryLink else { return }
        advanceGeometry(at: link.targetTimestamp)
    }

    func advanceGeometry(at timestamp: CFTimeInterval) {
        guard let link = geometryLink else { return }
        if let motion = caretMotion {
            let x = timestamp >= motion.time + motion.duration
                ? motion.end : motion.sample(at: timestamp).width.rounded()
            if x == motion.end { caretMotion = nil }
            if x != frame.minX { setFrameOrigin(NSPoint(x: x, y: frame.minY)) }
        }
        // Moving the window already carries its shadow. Only a change to
        // the content layer's bounds requires redrawing it every frame.
        if animatingBounds && hasShadow { invalidateShadow() }
        if !animatingBounds && caretMotion == nil {
            link.invalidate()
            geometryLink = nil
        }
    }

    private func outgoingRows(selected: Int, columns: Int) -> Fold? {
        let rect = gridScroll.documentVisibleRect
        guard rect.intersects(buttons[selected].frame) else { return nil }
        let fold = Fold()
        let first = max(0, Int((rect.minY - CandidateGrid.topInset) / CandidateGrid.rowPitch)) * columns
        let end = min(buttons.count, (Int(rect.maxY / CandidateGrid.rowPitch) + 1) * columns)
        for button in buttons[first..<end] where button.tag / columns != selected / columns {
            let frame = button.frame
            guard rect.intersects(frame) else { continue }
            let (title, box) = button.candidateLabel
            fold.labels.append((title, box.offsetBy(dx: frame.minX - rect.minX, dy: frame.minY - rect.minY)))
        }
        grid.dividers(in: rect) { fold.dividers.append($0.offsetBy(dx: -rect.minX, dy: -rect.minY)) }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            fold.separator = NSColor.separatorColor.withAlphaComponent(0.18).usingColorSpace(.sRGB) ?? .clear
        }
        fold.image.frame = CGRect(origin: .zero, size: rect.size)
        fold.image.contentsScale = backingScaleFactor
        fold.image.delegate = fold
        fold.image.setNeedsDisplay()
        fold.rows.name = "folding-rows"
        fold.rows.zPosition = CandidateDepth.textPlane - 1
        fold.rows.addSublayer(fold.image)
        return fold
    }

    private func finishGridChange(restoreShadow: Bool = true) {
        guard let gridChange else { return }
        gridChange.clear()
        self.gridChange = nil
        grid.layer?.mask = nil
        folding?.rows.removeFromSuperlayer()
        folding = nil
        if restoreShadow && !isDismissing { background.setShadow(true) }
    }

    /// Leave the glass lip and rounded edges exposed even halfway through a
    /// scroll. The narrow fade applies to the words, never to the panel border.
    private func maskGrid(_ mask: CAGradientLayer, in rect: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.anchorPoint = .zero
        mask.colors = [NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        mask.locations = [0, 0.022, 0.978, 1]
        mask.frame = gridMaskFrame(rect)
        CATransaction.commit()
    }

    private func gridMaskFrame(_ rect: CGRect) -> CGRect {
        var area = rect.insetBy(dx: 0, dy: 5)
        area.size.width = max(1, area.width - grid.trailingInset + 4)
        return area
    }

    // Fade the last few points of a cut glyph as the disclosure column moves.
    // This mask belongs to the text, inside the separate top/bottom clip.
    private func fadeTrailingText(_ layer: CALayer?, during change: CandidateMotion.GridChange) {
        guard let layer, abs(change.from.width - change.to.width) > 1 else { return }
        let start = gridMaskFrame(change.from).width
        let end = gridMaskFrame(change.to).width
        let width = max(start, end)
        let fade = CAGradientLayer()
        fade.colors = [NSColor.black.cgColor, NSColor.clear.cgColor]
        fade.startPoint = CGPoint(x: max(0, 1 - 16 / width), y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        fade.anchorPoint = CGPoint(x: 1, y: 0)
        fade.bounds.size = CGSize(width: width, height: layer.bounds.height)
        fade.position = CGPoint(x: end, y: 0)
        layer.mask = fade
        change.animate(fade, "position.x", from: start, to: end)
    }

    private func animateGrid(from previous: CGRect, to target: CGRect, source: GridSource) {
        guard let root = background.layer else { return }
        let bounds = background.bounds
        // Layout may take a refresh or more. Sample the old curve here, just
        // before submission, instead of replaying a frame from before layout.
        // AppKit still has to draw the cells and submit the transaction.
        // Allow for the draw and composite passes, capped at one 60 Hz frame.
        let hz = max(60, screen?.maximumFramesPerSecond ?? 60)
        let now = CACurrentMediaTime() + min(2 / Double(hz), 1.0 / 60)
        let remaining = source.motion?.remaining(at: now) ?? 0
        let from = source.motion?.bounds(at: now).offsetBy(dx: source.origin.x - frame.minX,
                                                         dy: source.origin.y - frame.minY)
            ?? previous.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let to = target.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let change = CandidateMotion.GridChange(from: from, to: to, at: now, previous: source.motion)
        gridChange = change
        animatingBounds = true
        if frame != target { frameTarget = target }
        // The WindowServer casts the shadow of the entire backing window,
        // even through its transparent, not-yet-revealed area.
        background.setShadow(false)
        let token = animationToken
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.animationToken == token, self.gridChange === change else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.animatingBounds = false
            self.frameTarget = nil
            if self.frame != target {
                self.setFrame(target, display: false)
                self.background.layoutSubtreeIfNeeded()
                self.background.depth.layout(target.size, flipped: self.background.isFlipped)
            }
            self.finishGridChange()
            CATransaction.commit()
        }
        func position(_ rect: CGRect) -> CGPoint {
            CGPoint(x: rect.minX + root.anchorPoint.x * rect.width,
                    y: rect.minY + root.anchorPoint.y * rect.height)
        }
        change.animate(root, "bounds", from: from, to: to, key: "expand-bounds")
        change.animate(root, "position", from: position(from), to: position(to), key: "expand-position")
        background.depth.transitionGrid(change, in: bounds)

        // Align the numbered row with the old strip. Above the caret the
        // top edge moves, so the rows have to travel with it to reveal row 0 first.
        let start = CGPoint(x: from.minX, y: from.maxY - bounds.height)
        let end = CGPoint(x: to.minX, y: to.maxY - bounds.height)
        var offset = start
        let distance = source.row + (source.motion?.rowShift ?? 0) * remaining
        if let departing = source.departing {
            folding = departing
            let rows = departing.rows
            let image = departing.image
            rows.frame = bounds
            image.frame.origin.y = bounds.height - image.bounds.height
            let fade = CAGradientLayer()
            maskGrid(fade, in: to)
            rows.mask = fade
            root.addSublayer(rows)
            fadeTrailingText(image, during: change)
            change.animate(fade, "position", from: gridMaskFrame(from).origin, to: fade.position)
            change.animate(fade, "bounds.size", from: gridMaskFrame(from).size, to: fade.bounds.size)
            change.move(image, from: CGPoint(x: start.x, y: start.y + source.row - distance),
                        to: CGPoint(x: end.x, y: end.y + source.row))
            change.animate(rows, "opacity", from: 1, to: 0)
            change.rowShift = distance
            offset.y -= distance
        } else if isExpandedLayout, buttons.indices.contains(selectedSlot) {
            let shift = buttons[selectedSlot].frame.minY - gridScroll.documentVisibleRect.minY
                - CandidateGrid.topInset - distance
            change.rowShift = -shift
            offset.y += shift
            let initial = gridMaskFrame(CGRect(origin: CGPoint(x: 0, y: shift), size: from.size))
            fadeTrailingText(grid.layer, during: change)
            change.animate(gridMask, "position", from: initial.origin, to: gridMask.position)
            change.animate(gridMask, "bounds.size", from: initial.size, to: gridMask.bounds.size)
        }
        change.move(stack.layer, from: offset, to: end)
        if !emblem.isHidden {
            change.move(emblem.layer, from: CGPoint(x: from.minX, y: from.midY - bounds.midY),
                        to: CGPoint(x: to.minX, y: to.midY - bounds.midY))
        }
        if toggleGrid.superview != nil {
            let right = toggleGrid.frame.midX + 16
            change.move(toggleGrid.layer, from: CGPoint(x: from.maxX - right, y: start.y),
                        to: CGPoint(x: to.maxX - right, y: end.y))
        }
        if isExpandedLayout, gridScroller.superview != nil, let bar = gridScroller.layer {
            change.animate(bar, "opacity", from: 0, to: 1, delay: 0.68)
        }
        if buttons.indices.contains(selectedSlot) {
            let first = selectedSlot / columnCount * columnCount
            for button in buttons.dropFirst(first).prefix(columnCount) {
                guard let word = button.toolTip, let column = source.columns[word] else { continue }
                let shift = CGPoint(x: column.x + column.shift * remaining - button.frame.minX, y: 0)
                change.columnShifts[button.tag] = shift.x
                // AppKit creates offscreen cells' layers lazily after scrolling.
                if shift.x != 0 { button.wantsLayer = true }
                change.move(button.layer, from: shift)
                if button.tag == selectedSlot {
                    change.move(isExpandedLayout ? gridSelectionPill : rowSelectionPill, from: shift)
                }
            }
        }
        CATransaction.commit()
    }

    private func settleFrame(_ target: NSRect) {
        frameTarget = nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            // Replace the animator's in-flight fold. A direct setFrame leaves
            // it running, so it can move the next candidate row back again.
            self.animator().setFrame(target, display: true)
        }
    }

    private func animateFrame(from startFrame: NSRect, to targetFrame: NSRect,
                              resize: CandidateMotion.Resize? = nil) {
        let token = animationToken
        frameTarget = targetFrame
        setFrame(startFrame, display: false)
        let duration = resize?.duration ?? 0.175

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = resize?.timing ?? CandidateMotion.fold
            context.allowsImplicitAnimation = true
            self.animator().setFrame(targetFrame, display: true)
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.animationToken == token else { return }
                self.frameTarget = nil
                if self.frame != targetFrame { self.setFrame(targetFrame, display: true) }
                self.background.depth.layout(targetFrame.size, flipped: self.background.isFlipped)
                self.invalidateShadow()
            }
        })
    }

    func updateDictationLevel(_ level: Float) {
        guard isVisible, lastDetailStyle.isDictation else { return }
        header?.waveform.push(level)
    }

    func resetDictationLevel() {
        header?.waveform.resetLevels(animated: true)
    }

    func show(words: ArraySlice<String>, at caret: NSRect, clientLevel: Int, target: CompositionTarget,
              settings: ShortcutSettings, detail: String? = nil, labels: [String]? = nil,
              symbols: [String]? = nil, annotations: [String?]? = nil, detailStyle: CandidateDetailStyle = .plain,
              suggestionPending: Bool = false, prediction: Bool = false,
              correction: Correction? = nil, expandedColumns: Int? = nil,
              selectedSlot: Int = 0, onHover: ((Int) -> Void)? = nil,
              onToggleGrid: (() -> Void)? = nil, onCandidateMenu: ((Int, String) -> NSMenu?)? = nil,
              editableSentence: String? = nil, onSentenceMenu: ((Int) -> NSMenu?)? = nil,
              onPick: @escaping (Int) -> Void) {
        if lastDetailStyle == .explanation, background.layer?.animation(forKey: "copy-fade") != nil {
            background.layer?.removeAnimation(forKey: "copy-fade")
            background.setShadow(true)
        }
        let opening = !isVisible
        let wasPresenting = !opening && !isDismissing
        let wasExpanded = isExpandedLayout
        let wasDetail = hadDetailLayout
        let previousSlot = self.selectedSlot
        let previousColumns = columnCount
        // A decoder refinement may return the same visible page. Always
        // renew the callbacks and pointer guard, even if no drawing is needed.
        self.onPick = onPick
        self.onHover = onHover
        self.onCandidateMenu = onCandidateMenu
        self.editableSentence = editableSentence
        self.onSentenceMenu = onSentenceMenu
        onCorrection = correction?.accept
        self.selectedSlot = words.isEmpty || selectedSlot < 0 ? -1 : min(selectedSlot, words.count - 1)
        pointerAtRefresh = NSEvent.mouseLocation
        selectionTime = ProcessInfo.processInfo.systemUptime
        guard let (anchor, screen, previousCaret) = placement(at: caret, for: target) else { dismiss(); return }
        let visible = visibleFrame(of: screen)
        let wantedLevel = NSWindow.Level(rawValue: max(NSWindow.Level.popUpMenu.rawValue, clientLevel + 1))
        let expanded = expandedColumns != nil && !words.isEmpty && !detailStyle.isCard && detailStyle != .actionMenu
        let isCandidateList = !words.isEmpty && (detailStyle == .plain || detailStyle == .aiSuggestion)
        let showToggle = isCandidateList && onToggleGrid != nil && (expanded || detail == nil)
        self.onToggleGrid = showToggle ? onToggleGrid : nil
        let emblemWidth: CGFloat = isCandidateList ? (prediction && !expanded ? CandidateEmblem.predictionWidth : CandidateEmblem.width) : 0
        let leadingInset = CandidateGrid.horizontalInset + emblemWidth
        let trailingInset = CandidateGrid.horizontalInset + (showToggle ? 21 : 0)
        let maxColumns = max(1, Int((visible.width - leadingInset - trailingInset - 18) / 54))
        columnCount = max(1, min(expandedColumns ?? words.count, words.count, maxColumns))
        let shortcuts = (0..<(expanded ? columnCount : words.count)).map { column in
            labels.flatMap { $0.indices.contains(column) ? $0[column] : nil } ?? settings.label(for: .candidate(column + 1))
        }
        // Action cards may have transient state (e.g. copy confirmation).
        // Reuse only ordinary candidates, predictions and live transcripts.
        let next = correction == nil && (isCandidateList || detailStyle.isDictation)
            ? Page(words: Array(words), labels: shortcuts, symbols: symbols, annotations: annotations,
                   columns: expanded ? columnCount : nil, prediction: prediction, toggle: showToggle,
                   hover: onHover != nil, visible: visible)
            : nil
        if wasPresenting, let next, previousCaret == anchor,
           (previousSlot == self.selectedSlot || (next.columns == nil && buttons.indices.contains(self.selectedSlot))),
           level == wantedLevel, lastDetailStyle == detailStyle, lastDetailText == detail, next == page {
            for button in buttons where button.isHovered { button.clearHover() }
            if previousSlot != self.selectedSlot {
                let destination = self.selectedSlot
                self.selectedSlot = previousSlot
                setSelectedSlot(destination)
            }
            if !detailStyle.isDictation { background.depth.reset(animated: false) }
            background.depth.setProcessing(detailStyle == .aiSuggestion && suggestionPending,
                                           fade: detailStyle == .aiSuggestion && !suggestionPending)
            // A repeated decoder result must not undo a manual scroll.
            // A user may have scrolled a long preview between identical updates.
            // Keep following the transcript, or return to the start of a hint.
            if detail != nil, preview.bounds.height > scroll.contentView.bounds.height {
                let location = detailStyle.isDictation ? (preview.textStorage?.length ?? 0) : 0
                preview.scrollRangeToVisible(NSRange(location: location, length: 0))
            }
            return
        }
        // placement() clears the old caret on a client switch. Never carry
        // another field's outgoing cells or animation across that boundary.
        let sameAnchor = previousCaret.map {
            abs($0.minY - anchor.minY) < 1 && abs($0.minX - anchor.minX) <= 96 &&
                screen.frame.contains(NSPoint(x: $0.minX, y: $0.midY))
        } == true
        let reopening = isDismissing && detailStyle == .plain && detail == nil && !wasDetail &&
            !prediction && page?.prediction == false && sameAnchor
        movingPress = nil
        let priorPage = wasPresenting && wasExpanded == expanded && previousColumns == columnCount &&
            lastDetailStyle == detailStyle && page?.visible == visible && page?.hover == next?.hover &&
            page?.prediction == next?.prediction && page?.toggle == next?.toggle ? page : nil
        page = next

        let previousMotion = widthMotion?.sample(at: CACurrentMediaTime())
        let previousVisualFrame: NSRect = {
            if let gridChange {
                return gridChange.bounds(at: CACurrentMediaTime()).offsetBy(dx: frame.minX, dy: frame.minY)
            }
            if animatingBounds || cardHeld, let presentation = contentView?.layer?.presentation() {
                let bounds = presentation.bounds
                if bounds.width > 1, bounds.height > 1 {
                    return NSRect(x: frame.minX + bounds.minX, y: frame.minY + bounds.minY,
                                  width: bounds.width, height: bounds.height)
                }
            }
            // Several refreshes can arrive in one run-loop turn before Core
            // Animation has a presentation layer. Never expose the spare width.
            if let previousMotion {
                return NSRect(x: frame.minX, y: frame.minY, width: previousMotion.width, height: frame.height)
            }
            return frame
        }()

        if !fullWidthConstraints.isEmpty {
            NSLayoutConstraint.deactivate(fullWidthConstraints)
            fullWidthConstraints.removeAll(keepingCapacity: true)
        }

        let reduceMotion = CandidateMotion.reduceMotion
        let sameWord = buttons.indices.contains(previousSlot) &&
            buttons[previousSlot].toolTip == words.dropFirst(max(0, self.selectedSlot)).first
        let switchesGrid = wasPresenting && sameAnchor && expanded != wasExpanded && !reduceMotion && !wasDetail &&
            detail == nil && correction == nil && !words.isEmpty && sameWord
        var gridSource: GridSource?
        if switchesGrid {
            // A strip that will reappear on the other side of the caret has
            // no outgoing animation. Don't prepare a copy of its old rows.
            let foldsInPlace = wasExpanded && (previousVisualFrame.maxY <= anchor.minY ||
                anchor.minY - CandidateGrid.totalHeight(forRows: 1) - 4 < visible.minY)
            let row = wasExpanded ? buttons[previousSlot].frame.minY - gridScroll.documentVisibleRect.minY
                - CandidateGrid.topInset : 0
            var source = GridSource(motion: gridChange, origin: frame.origin, row: row,
                                    departing: foldsInPlace ? outgoingRows(selected: previousSlot, columns: previousColumns) : nil)
            let first = previousSlot / previousColumns * previousColumns
            for button in buttons.dropFirst(first).prefix(previousColumns) {
                if let word = button.toolTip {
                    let x = gridChange == nil ? button.layer?.presentation()?.frame.minX ?? button.frame.minX : button.frame.minX
                    source.columns[word] = (x, gridChange?.columnShifts[button.tag] ?? 0)
                }
            }
            gridSource = source
        }
        let singleGlyph = words.isEmpty && detail?.count == 1 && detailStyle == .plain
        let isCard = detailStyle.isCard && detail != nil
        let showsDictationHeader = detailStyle.isDictation && detail != nil
        let updatingDictation = showsDictationHeader && wasPresenting && lastDetailStyle.isDictation
        topDivider.horizontalInset = isCard || showsDictationHeader ? 10 : 0
        bottomDivider.horizontalInset = 10
        if !isCard && !showsDictationHeader { header?.stopAnimation() }

        let hadLogo = !opening && !emblem.isHidden && !emblem.prediction
        emblem.prediction = prediction && !expanded
        if emblemWidth == 0 && !emblem.isHidden { emblem.stopSignal() }
        emblem.isHidden = emblemWidth == 0
        if showToggle {
            if toggleGrid.superview == nil || expanded != wasExpanded {
                installGridToggle(expanded: expanded)
            }
        } else if toggleGrid.superview != nil {
            toggleGrid.removeFromSuperview()
        }
        row.isHidden = expanded || words.isEmpty
        let hasAnnotations = annotations?.contains(where: { $0 != nil }) == true
        let widthCap: CGFloat = hasAnnotations ? 360 : 220
        let available = visible.width - leadingInset - trailingInset - 24
        let maxWidth = max(46, min(widthCap, available / CGFloat(max(1, words.count)) - CandidateGrid.columnSpacing))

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
            row.edgeInsets = NSEdgeInsets(top: CandidateGrid.topInset, left: leadingInset,
                                          bottom: CandidateGrid.bottomInset, right: trailingInset)
            row.layer?.backgroundColor = nil
        }

        let previousRow = wasPresenting && !wasExpanded && !expanded && lastDetailStyle == .plain && detailStyle == .plain
            ? buttons.map(\.frame) : []
        // Keep the button array in ordinal order. Shape the viewport first
        // when opening a grid on a later page. All widths are still known
        // before showing it, so scrolling never changes the column edges.
        if buttons.count != words.count {
            while buttonPool.count < words.count { buttonPool.append(makeCandidateButton()) }
            buttons = Array(buttonPool.prefix(words.count))
        }
        let first = expanded ? max(self.selectedSlot, 0) / columnCount * columnCount : 0
        let firstEnd = expanded ? min(words.count, first + columnCount * 7) : words.count
        for index in 0..<words.count {
            let slot = first > 0 && index < firstEnd ? (first + index) % firstEnd : index
            let word = words[words.startIndex + slot]
            let column = expanded ? slot % columnCount : slot
            let label = shortcuts[column]
            let button = buttons[slot]
            button.clearHover()
            let numbered = !expanded || slot / columnCount == max(0, self.selectedSlot) / columnCount
            let annotation = annotations.flatMap { $0.indices.contains(slot) ? $0[slot] : nil }
            let symbol = symbols.flatMap { $0.indices.contains(slot) ? $0[slot] : nil }
            if let priorPage, priorPage.words.indices.contains(slot), priorPage.words[slot] == word,
               button.shortcut == label, button.showsShortcut == numbered, button.annotation == annotation,
               button.symbolName == symbol, button.buttonStyle == .candidate, !isCard,
               expanded || button.widthLimit.constant == maxWidth {
                if button.isCurrent != (slot == self.selectedSlot) { button.isCurrent = slot == self.selectedSlot }
                #if AIME_CANDIDATE_AUDIT
                reusedCells += 1
                #endif
                continue
            }
            if button.tag != slot { button.tag = slot }
            button.shortcut = label
            button.isGridCell = expanded
            button.symbolName = symbol
            button.annotation = annotation

            if detailStyle == .actionMenu {
                button.buttonStyle = .actionMenu
                button.usesSharedSelectionPill = true
            } else if isCard {
                button.limitWidth(to: nil)
                let isPrimary = slot == 0 && detailStyle == .explanation
                button.buttonStyle = isPrimary ? .primaryAction : .secondaryAction
                button.usesSharedSelectionPill = false
            } else {
                button.limitWidth(to: expanded ? nil : maxWidth)
                button.buttonStyle = .candidate
                button.usesSharedSelectionPill = true
            }

            button.showsShortcut = numbered
            button.style(word: word, fonts: candidateFonts)
            button.isCurrent = slot == self.selectedSlot && button.buttonStyle != .primaryAction && button.buttonStyle != .secondaryAction
            if onHover == nil {
                button.onPointer = nil
            } else if button.onPointer == nil {
                button.onPointer = { [weak self] button, event in
                    guard let self, pointerTarget(for: event)?.button === button else { return }
                    selectHoveredButton(button)
                }
            }
            if button.toolTip != word { button.toolTip = word }
        }
        // Unused buttons leave the view tree, so nothing stale can be found or clicked.
        for button in buttonPool.dropFirst(buttons.count) where button.superview != nil {
            button.stopReflow()
            button.removeFromSuperview()
        }

        // The correction stays outside the selection and numbered prediction slots.
        if let correction {
            let button = correctionButton
            button.clearHover()
            button.buttonStyle = .correction
            button.shortcut = correction.shortcut
            button.toolTip = correction.text
            button.style(word: correction.text, fonts: candidateFonts)
        }

        var rowViews = [NSView]()
        if !expanded && !buttons.isEmpty {
            if isCard {
                cardSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
                // Trailing: close + primary copy
                rowViews = [cardSpacer] + (detailStyle == .explanation && buttons.count == 2 ? [buttons[1], buttons[0]] : buttons)
            } else if detailStyle == .actionMenu {
                rowViews = actionMenuViews(in: visible)
            } else {
                rowViews = buttons
            }
        }
        Self.arrange(rowViews, in: row)
        if expanded {
            for button in buttons where button.superview !== grid {
                button.removeFromSuperview()
                // Leaving a stack view turned frame layout off; the grid places cells by frame.
                button.translatesAutoresizingMaskIntoConstraints = true
                grid.addSubview(button)
            }
        }

        if expanded {
            grid.leadingInset = leadingInset
            grid.trailingInset = trailingInset
            layoutGrid(in: visible)
        } else if wasExpanded {
            gridButtonCount = 0
            gridScroller.removeFromSuperview()
        }

        if isCard {
            switch detailStyle {
            case .explanation:
                cardHeader.configure(title: resultTitle ?? "AI 解释", symbol: resultTitle == nil ? "book.closed" : "sparkles",
                                     tint: .controlAccentColor, spinning: false, trailing: "⌘C 复制")
            case .waiting(let action):
                cardHeader.configure(title: "AI \(action)", symbol: nil, tint: .controlAccentColor,
                                     spinning: true)
            case .message:
                cardHeader.configure(title: "提示", symbol: "info.circle", tint: .systemOrange,
                                     spinning: false)
            default:
                break
            }
            Self.arrange([cardHeader, topDivider, scroll] + (row.isHidden ? [] : [bottomDivider, row]), in: stack)
        } else if case .dictation(let hint, _) = detailStyle, showsDictationHeader {
            cardHeader.configure(title: hint == nil ? "语音听写" : "正在听写",
                                 symbol: nil, tint: .systemBlue, spinning: false,
                                 trailing: hint, voice: hint == nil ? .processing : .listening)
            Self.arrange([cardHeader, topDivider, scroll], in: stack)
        } else {
            var views: [NSView] = expanded ? [row, gridScroll] : [row]
            if correction != nil {
                Self.arrange([correctionButton], in: correctionRow)
                if !words.isEmpty { views.append(detailDivider) }
                views.append(correctionRow)
            } else if detail != nil {
                if !row.isHidden || expanded { views.append(detailDivider) }
                views.append(scroll)
            }
            Self.arrange(views, in: stack)
        }

        if let detail {
            let styled = styledDetail(detail, style: detailStyle, singleGlyph: singleGlyph)
            let horizontalInset: CGFloat = singleGlyph ? 4 : (isCard || showsDictationHeader ? 12 : 10)
            let verticalInset: CGFloat = detailStyle == .explanation ? 14
                : (singleGlyph ? 4 : (isCard ? 10 : (showsDictationHeader ? 8 : 6)))
            preview.textContainerInset = NSSize(width: horizontalInset, height: verticalInset)
            scroll.hasVerticalScroller = !singleGlyph

            let wordWidth = expanded ? gridScroll.fittingSize.width : (row.isHidden ? 0 : row.fittingSize.width)
            let maxCardWidth = min(visible.width - 24, detailStyle == .explanation ? 480 : 420)
            let naturalWidth = measureSingleLineWidth(of: styled, maxWidth: maxCardWidth - 2 * horizontalInset) + 2 * horizontalInset + 20

            let width: CGFloat
            if singleGlyph {
                width = 36
            } else if detailStyle == .explanation {
                width = min(visible.width - 24, max(300, max(wordWidth, min(maxCardWidth, naturalWidth))))
            } else if isCard {
                width = min(visible.width - 24, max(230, max(wordWidth, min(400, naturalWidth))))
            } else if showsDictationHeader {
                width = min(visible.width - 24, max(380, min(440, naturalWidth)))
            } else if detailStyle == .aiSuggestion {
                width = min(visible.width - 16, max(wordWidth, min(560, naturalWidth)))
            } else {
                width = min(visible.width - 16, max(200, max(wordWidth, min(480, naturalWidth))))
            }

            // Overlay scrollers take no space. Subtracting a fixed allowance here
            // makes a one-line transcript measure two lines right before display.
            let scrollerAllowance: CGFloat = showsDictationHeader || isCard
                ? (scroll.scrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0)
                : (singleGlyph ? 0 : 12)
            // Resize the clip before measuring the document. Otherwise the
            // width autoresizing mask adds the old-to-new delta a second time
            // when a narrow progress card is replaced by a long response.
            if scroll.frame.width != width {
                scroll.setFrameSize(NSSize(width: width, height: scroll.frame.height))
            }
            preview.frame.size.width = max(1, width - scrollerAllowance)
            preview.textContainer?.containerSize = NSSize(width: max(1, preview.frame.width - 2 * horizontalInset),
                                                          height: CGFloat.greatestFiniteMagnitude)
            setPreview(styled, style: detailStyle)
            preview.alignment = singleGlyph ? .center : .natural
            preview.layoutManager?.ensureLayout(for: preview.textContainer!)
            let textHeight = preview.layoutManager?.usedRect(for: preview.textContainer!).height ?? 20

            let shown: CGFloat
            if singleGlyph {
                shown = max(36, ceil(textHeight) + 12)
                preview.textContainerInset.height = floor((shown - textHeight) / 2)
            } else {
                let maxDetailHeight = min(detailStyle == .explanation ? 280 : 220,
                                          visible.height / 3)
                shown = min(max(30, ceil(textHeight) + 2 * verticalInset + 2), maxDetailHeight)
            }

            scroll.setFrameSize(NSSize(width: width, height: shown))
            Self.updateSize(of: scroll, width: width, height: shown, constraints: &previewSize)
            preview.scrollRangeToVisible(NSRange(location: showsDictationHeader ? styled.length : 0, length: 0))
            preview.setAccessibilityLabel(detail)
        } else if lastDetailText != nil {
            preview.string = ""
            preview.setAccessibilityLabel(nil)
        }

        if let header, header.superview === stack {
            fullWidthConstraints.append(header.widthAnchor.constraint(equalTo: stack.widthAnchor))
        }
        for view in [topDivider, detailDivider, bottomDivider] where view.superview === stack {
            fullWidthConstraints.append(view.widthAnchor.constraint(equalTo: stack.widthAnchor))
        }
        if isCard, !row.isHidden, row.superview === stack {
            fullWidthConstraints.append(row.widthAnchor.constraint(equalTo: stack.widthAnchor))
        }
        if !fullWidthConstraints.isEmpty { NSLayoutConstraint.activate(fullWidthConstraints) }

        let size: NSSize
        if isCandidateList, detail == nil, correction == nil {
            // Only the top and leading edges are pinned. Let AppKit lay out
            // the actual cells once, including width caps and pixel rounding.
            // Asking for fittingSize would solve a second layout on each key.
            stack.layoutSubtreeIfNeeded()
            size = stack.frame.size
        } else {
            size = stack.fittingSize
        }
        let targetFrame = Self.frame(for: size, at: anchor, in: visible)
        let hasDetail = (detail != nil && !singleGlyph) || (correction != nil && !words.isEmpty)
        // Incoming partial results frequently share a prefix. Repeated crossfades
        // would momentarily double the strokes of every previously spoken word.
        let detailChanged = wasPresenting && wasDetail && hasDetail &&
            (!detailStyle.hasSameLayout(as: lastDetailStyle) || (!updatingDictation && detail != lastDetailText))
        let heightGrew = targetFrame.height > previousVisualFrame.height + 2
        let heightShrank = targetFrame.height < previousVisualFrame.height - 2
        let widthGrew = targetFrame.width > previousVisualFrame.width + 10 && targetFrame.height >= previousVisualFrame.height - 1
        let aiWidthGrew = detailStyle == .aiSuggestion && targetFrame.width > previousVisualFrame.width + 6
            && targetFrame.height >= previousVisualFrame.height - 1
        let aiWidthShrank = detailStyle == .aiSuggestion && wasDetail && hasDetail
            && targetFrame.width < previousVisualFrame.width - 6
            && targetFrame.height <= previousVisualFrame.height + 1

        // A caret can advance on every keystroke. Only a change of line or
        // presentation should end a width transition.
        // Reuse the outgoing edge only on the same line and in the same client.
        // The new labels and selection are independent of the old ones.
        let sameLine = (wasPresenting || reopening) && !expanded && !wasExpanded && !singleGlyph
            && abs(targetFrame.height - previousVisualFrame.height) < 0.5
            && abs(targetFrame.maxY - previousVisualFrame.maxY) < 1
            && detailStyle.hasSameLayout(as: lastDetailStyle) && hasDetail == wasDetail
            && (!words.isEmpty || updatingDictation || correction != nil)
        let movingLeftEdge = abs(targetFrame.minX - previousVisualFrame.minX) >= 0.5
        let pinnedRight = sameLine && movingLeftEdge
            && (targetFrame.maxX >= visible.maxX - 0.5 || previousVisualFrame.maxX >= visible.maxX - 0.5)
            && abs(targetFrame.width - previousVisualFrame.width) > 0.5 && !reduceMotion
        // Follow typing and backspace locally. A different client, line,
        // screen or distant insertion point needs the new position at once.
        let cardWindow: NSRect? = {
            guard sameLine, !pinnedRight, frameTarget == nil, !reduceMotion else { return nil }
            var x = targetFrame.minX
            if isCandidateList, let previousCaret,
               screen.frame.contains(NSPoint(x: previousCaret.minX, y: previousCaret.midY)),
               abs(previousCaret.minY - anchor.minY) < 1, abs(frame.minX - x) <= 96,
               frame.minX + targetFrame.width <= visible.maxX {
                x = frame.minX
            }
            let room = visible.maxX - max(x, targetFrame.minX)
            let width = min(room, targetFrame.width <= frame.width + 0.5
                            ? frame.width : targetFrame.width + Self.growthSlack)
            return NSRect(x: x, y: targetFrame.minY, width: width, height: targetFrame.height)
        }()
        // A second pass of the decoder often replaces words without changing
        // geometry. Let the existing animation finish on its original deadline.
        let sameGrid = sameAnchor && wasPresenting && wasExpanded && expanded && !reduceMotion &&
            targetFrame == frame && background.layer?.animation(forKey: "expand-bounds") != nil
        let continuing = sameGrid || (wasPresenting && cardWindow?.size == frame.size && widthMotion?.end == targetFrame.width)
        // When moving across the text, restart at the new side of the caret.
        // Neither the animated card nor its transparent window spans the line.
        let relocates = sameAnchor && wasPresenting && (wasExpanded != expanded) &&
            ((targetFrame.minY >= anchor.maxY) != (previousVisualFrame.minY >= anchor.maxY))
        var gridStart = previousVisualFrame
        if relocates && expanded {
            gridStart.origin.y = targetFrame.minY >= anchor.maxY ? targetFrame.minY : targetFrame.maxY - gridStart.height
        }
        let transitionGrid = switchesGrid && (expanded || !relocates) &&
            (heightGrew || heightShrank) && (abs(gridStart.maxY - targetFrame.maxY) < 1 ||
                                            abs(gridStart.minY - targetFrame.minY) < 1)
        if !continuing {
            // Grid transitions use explicit layer animations, so there is no
            // NSWindow animator to settle when one replaces another.
            if gridChange != nil { frameTarget = nil }
            cancelResize(replacingGrid: transitionGrid)
        }
        caretOffset = !words.isEmpty && !expanded && detailStyle == .plain && !hasDetail
            ? (targetFrame.maxY <= anchor.minY ? 2.5 : -2.5) : 0
        let stripStyle = caretOffset != 0 ? CandidateMotion.stripStyle : .baseline
        if !wasPresenting {
            background.selectionMotion = nil
            background.appear(caretOffset: caretOffset, style: stripStyle,
                              resume: isDismissing ? { self.cancelDismissal() } : nil)
        }
        let resize = CandidateMotion.Resize(from: previousVisualFrame.width, to: targetFrame.width,
                                             at: CACurrentMediaTime(), velocity: previousMotion?.velocity ?? 0,
                                             quickReveal: stripStyle != .baseline && cardWindow != nil)
        if relocates, !transitionGrid, !reduceMotion, let layer = background.layer {
            layer.removeAnimation(forKey: "pop-opacity")
            layer.removeAnimation(forKey: "strip-offset")
            let arrival = CABasicAnimation(keyPath: "opacity")
            arrival.fromValue = 0.55
            arrival.toValue = 1
            arrival.duration = 0.12
            arrival.timingFunction = CandidateMotion.tracking
            arrival.preferredFrameRateRange = CandidateMotion.frameRate
            layer.add(arrival, forKey: "grid-arrival")
        }
        let shouldAnimateExpand = !transitionGrid && !relocates && !continuing && !reduceMotion && wasPresenting && !singleGlyph && cardWindow == nil && !pinnedRight && (
            ((hasDetail && (!wasDetail || detailStyle == .aiSuggestion || isCard || showsDictationHeader)) && (heightGrew || aiWidthGrew || widthGrew))
            || (!expanded && !wasExpanded && !hasDetail && !wasDetail && widthGrew)
        )
        // A short row can be wider than the card it replaces, e.g. reopening
        // the action menu during copy feedback. Give its hit targets the full
        // width immediately instead of clipping them inside the old frame.
        let canCollapse = targetFrame.width <= previousVisualFrame.width + 0.5 && detailStyle != .actionMenu
        let shouldAnimateCollapse = !transitionGrid && !relocates && canCollapse && !reduceMotion && wasPresenting && !singleGlyph && !words.isEmpty && !shouldAnimateExpand && (
            (wasDetail && !hasDetail && heightShrank)
            || (wasDetail && detailStyle == .aiSuggestion && (heightShrank || aiWidthShrank))
        )
        isExpandedLayout = expanded
        hadDetailLayout = hasDetail
        lastDetailText = detail
        lastDetailStyle = detailStyle

        let usesDepth = !singleGlyph && (!words.isEmpty || correction != nil || detail != nil)
        let styleChanged = background.depth.enabled != usesDepth
        background.holdsCard = cardWindow != nil
        let keepPointer = updatingDictation && targetFrame == previousVisualFrame
        let thickRim = detailStyle == .aiSuggestion || (detailStyle == .plain && (!words.isEmpty || correction != nil))
        background.depth.configure(enabled: usesDepth, reduceMotion: reduceMotion,
                                   keepPointer: keepPointer, thickRim: thickRim)
        if styleChanged { background.updateColors() }
        background.depth.setProcessing(detailStyle == .aiSuggestion && suggestionPending,
                                       fade: detailStyle == .aiSuggestion && !suggestionPending)
        let previousLevel = level
        // Setting the level is a window-server call even when it does not change.
        if level != wantedLevel { level = wantedLevel }
        if let cardWindow, cardWindow.minX != targetFrame.minX, !shouldAnimateCollapse {
            followCaret(to: targetFrame.minX)
        } else {
            caretMotion = nil
        }
        if shouldAnimateCollapse || pinnedRight {
            if level != previousLevel { orderFrontRegardless() }
            contentView?.layoutSubtreeIfNeeded()
            updateSelectionPill(animated: false)
            if expanded, buttons.indices.contains(self.selectedSlot) {
                scrollGrid(to: self.selectedSlot, opening: !wasExpanded || !sameAnchor)
            }
            // At the screen edge the left side moves instead. Resize the window
            // itself so labels, pointer locations and the right rim stay aligned.
            animateFrame(from: previousVisualFrame, to: targetFrame, resize: pinnedRight ? resize : nil)
        } else {
            // The interrupted animation keeps moving while we lay out the
            // new content. Its backing window already covers both endpoints.
            let previous = gridSource?.motion == nil ? gridStart : frame
            let windowFrame = transitionGrid ? targetFrame.union(previous).integral : targetFrame
            if frameTarget != nil {
                settleFrame(windowFrame)
            } else if let cardWindow {
                if frame != cardWindow { setFrame(cardWindow, display: false) }
            } else if frame != windowFrame {
                // Drawing waits for the end of this run loop turn, after the key callback has returned to the host.
                setFrame(windowFrame, display: false)
            }
            // A held card refreshes the shadow as it moves, after the key callback.
            if cardWindow == nil, !wasPresenting || abs(targetFrame.width - previousVisualFrame.width) > 0.5
                || abs(targetFrame.height - previousVisualFrame.height) > 0.5 {
                invalidateShadow()
            }
            // Ordering a visible panel to the front again costs a window-server round trip per keystroke.
            if opening || level != previousLevel { orderFrontRegardless() }
            contentView?.layoutSubtreeIfNeeded()
            if cardWindow != nil, !previousRow.isEmpty {
                // The outer rim, neighbouring labels and the selected cap all
                // travel together. An unchanged second pass must not interrupt them.
                let changed = buttons.count != previousRow.count ||
                    zip(buttons, previousRow).contains { $0.frame != $1 }
                if changed {
                    for (button, old) in zip(buttons, previousRow) where button.frame != old {
                        button.reflow(from: button.layer?.presentation()?.frame ?? old, using: resize)
                    }
                }
                if changed || self.selectedSlot != previousSlot {
                    updateSelectionPill(animated: false, reflow: self.selectedSlot == previousSlot ? resize : nil)
                }
            } else {
                buttons.forEach { $0.stopReflow() }
                updateSelectionPill(animated: opening && usesDepth)
            }
            if expanded, buttons.indices.contains(self.selectedSlot) {
                scrollGrid(to: self.selectedSlot, opening: !wasExpanded || !sameAnchor)
            }
            if cardWindow != nil {
                if !continuing { animateCard(resize, to: targetFrame) }
            } else if shouldAnimateExpand {
                animateExpand(from: previousVisualFrame, to: targetFrame)
            }
        }
        if !continuing && !shouldAnimateCollapse && !pinnedRight {
            background.depth.layout(transitionGrid ? background.bounds.size : targetFrame.size, flipped: background.isFlipped,
                                    resize: cardWindow == nil ? nil : resize)
        }
        // Accessories stay outside the stack so slot indices, hit testing and
        // the grid's scroll position remain independent of them.
        if isCandidateList {
            let y = firstRowY
            let centered = expanded || (wasExpanded && (transitionGrid || shouldAnimateCollapse) && !hasDetail && !prediction)
            emblem.autoresizingMask = centered ? [.minYMargin, .maxYMargin] : [.minYMargin]
            let marker = centered ? background.centeredEmblemFrame
                : NSRect(x: 0, y: y, width: emblemWidth, height: CandidateGrid.buttonHeight)
            if emblem.frame != marker { emblem.frame = marker }
            if !hadLogo {
                emblem.signal(entering: true)
            } else if (!sameWord && self.selectedSlot >= 0) || (detailStyle == .aiSuggestion && detailChanged) {
                emblem.signal(towardRight: self.selectedSlot >= previousSlot)
            }
            if showToggle {
                let frame = NSRect(x: size.width - 27, y: y, width: 22, height: CandidateGrid.buttonHeight)
                if toggleGrid.frame != frame {
                    let start = toggleGrid.layer?.presentation()?.position.x ?? toggleGrid.frame.minX
                    toggleGrid.frame = frame
                    toggleGrid.layer?.removeAnimation(forKey: "toggle-x")
                    if cardWindow != nil, !previousRow.isEmpty, start > 0, !reduceMotion {
                        toggleGrid.layer?.add(resize.animation("position.x", from: start, to: frame.minX), forKey: "toggle-x")
                    }
                }
            }
        }
        if expanded, gridScroller.superview != nil {
            let top = showToggle ? CandidateGrid.topInset + CandidateGrid.rowPitch : 10
            let height = gridScroll.bounds.height - top - 10
            let width = gridScroller.frame.width
            gridScroller.frame = NSRect(x: gridScrollerX,
                                        y: background.bounds.height - top - height, width: width, height: height)
            gridScroller.syncPosition()
        }
        if transitionGrid, let gridSource {
            animateGrid(from: gridStart, to: targetFrame, source: gridSource)
        }
        if detailChanged && detail != nil && !reduceMotion, let scrollLayer = scroll.layer {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = 0.13
            transition.timingFunction = CandidateMotion.easeOutCubic
            scrollLayer.add(transition, forKey: "detail-fade")
        }
    }

    private static func updateSize(of view: NSView, width: CGFloat, height: CGFloat,
                                   constraints: inout [NSLayoutConstraint]) {
        if constraints.isEmpty {
            constraints = [view.widthAnchor.constraint(equalToConstant: width),
                           view.heightAnchor.constraint(equalToConstant: height)]
            NSLayoutConstraint.activate(constraints)
        } else {
            if constraints[0].constant != width { constraints[0].constant = width }
            if constraints[1].constant != height { constraints[1].constant = height }
        }
    }

    private var gridScrollerX: CGFloat { gridScroll.frame.width - 16 - gridScroller.frame.width / 2 }

    private func layoutGrid(in visible: NSRect) {
        let pitch = CandidateGrid.rowPitch
        let buttonHeight = CandidateGrid.buttonHeight
        let topInset = CandidateGrid.topInset
        let spacing = CandidateGrid.columnSpacing
        let rows = (buttons.count + columnCount - 1) / columnCount
        let maxVisibleHeight = max(CandidateGrid.totalHeight(forRows: 1), visible.height / 3)
        let maxRowsFit = max(1, Int((maxVisibleHeight - topInset - CandidateGrid.bottomInset - buttonHeight) / pitch) + 1)
        let visibleRowCount = min(rows, 7, maxRowsFit)
        if rows > visibleRowCount {
            grid.trailingInset = max(grid.trailingInset, 28)
            if gridScroller.superview == nil { background.addSubview(gridScroller) }
        } else {
            gridScroller.removeFromSuperview()
        }
        let padding = grid.leadingInset + grid.trailingInset
        let totalSpacing = CGFloat(max(0, columnCount - 1)) * spacing
        let maxWidth = min(210, floor((visible.width - padding - totalSpacing) / CGFloat(columnCount)))
        var widths = Array(repeating: min(52, maxWidth), count: columnCount)
        for button in buttons {
            let column = button.tag % columnCount
            widths[column] = min(maxWidth, max(widths[column], button.intrinsicContentSize.width))
        }
        if gridWidths != widths || gridButtonCount != buttons.count || gridLeading != grid.leadingInset {
            gridWidths = widths
            gridLeading = grid.leadingInset
            gridButtonCount = buttons.count
            var left = grid.leadingInset
            for (slot, button) in buttons.enumerated() {
                let column = slot % columnCount
                if column == 0 { left = grid.leadingInset }
                let rect = NSRect(x: left, y: topInset + CGFloat(slot / columnCount) * pitch,
                                  width: widths[column], height: buttonHeight)
                if button.frame != rect { button.frame = rect }
                left += widths[column] + spacing
            }
        } else {
            #if AIME_CANDIDATE_AUDIT
            reusedGridFrames += 1
            #endif
        }
        let width = widths.reduce(padding + totalSpacing, +)
        let size = NSSize(width: width, height: CandidateGrid.totalHeight(forRows: rows))
        if grid.frame.size != size { grid.setFrameSize(size) }
        let height = CandidateGrid.totalHeight(forRows: visibleRowCount)
        maskGrid(gridMask, in: CGRect(x: 0, y: 0, width: width, height: height))
        Self.updateSize(of: gridScroll, width: width, height: height, constraints: &gridSize)
    }

    /// The caller owns dismissal so that starting another action can cancel it.
    func showCopyConfirmation() -> Duration {
        guard isVisible, lastDetailStyle == .explanation, let button = buttons.first else { return .zero }
        button.confirmCopy(fonts: candidateFonts)
        guard !CandidateMotion.reduceMotion, let layer = background.layer else { return .milliseconds(350) }
        let hold: TimeInterval = 0.35
        background.setShadow(true)
        background.setShadow(false, after: hold)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + hold
        fade.duration = 0.15
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        layer.add(fade, forKey: "copy-fade")
        return .seconds(hold + fade.duration)
    }

    private func cancelDismissal() {
        isDismissing = false
        ignoresMouseEvents = false
        background.layer?.removeAnimation(forKey: "dismiss-opacity")
        background.layer?.removeAnimation(forKey: "strip-offset")
    }

    func dismiss(animated: Bool = false) {
        guard isVisible || isDismissing || lastClient != nil || onPick != nil || geometryLink != nil else { return }
        // Drop the actions immediately, while the existing selection, text and
        // clipped width can finish fading together without a final layout jump.
        caretMotion = nil
        movingPress = nil
        onPick = nil
        onHover = nil
        onCandidateMenu = nil
        editableSentence = nil
        onSentenceMenu = nil
        onCorrection = nil
        onToggleGrid = nil
        if animated, isVisible, !CandidateMotion.reduceMotion, let layer = background.layer {
            guard !isDismissing else { return }
            isDismissing = true
            ignoresMouseEvents = true
            // The WindowServer shadow leaves an opaque rim when only the
            // content layer fades. Restore it on reentry or after orderOut.
            background.setShadow(false)
            animationToken &+= 1
            let token = animationToken
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, self.isDismissing, self.animationToken == token else { return }
                self.dismiss()
            }
            CandidateMotion.transition(layer, entering: false, caretOffset: caretOffset)
            CATransaction.commit()
            return
        }
        orderOut(nil)
        if isDismissing { cancelDismissal() }
        background.setShadow(true)
        cancelResize()
        background.layer?.removeAllAnimations()
        background.depth.setProcessing(false)
        emblem.stopSignal()
        toggleGrid.layer?.removeAnimation(forKey: "toggle-x")
        if isExpandedLayout {
            toggleGrid.removeFromSuperview()
            gridScroller.removeFromSuperview()
        }
        buttons.forEach { $0.stopReflow() }
        background.depth.reset(animated: false)
        geometryLink?.invalidate()
        geometryLink = nil
        isExpandedLayout = false
        gridButtonCount = 0
        page = nil
        hadDetailLayout = false
        if lastDetailText != nil {
            preview.string = ""
            preview.setAccessibilityLabel(nil)
        }
        lastDetailText = nil
        lastDetailStyle = .plain
        header?.stopAnimation()
        rowSelectionPill.removeAllAnimations()
        rowSelectionPill.isHidden = true
        rowSelectionPill.opacity = 0
        gridSelectionPill.removeAllAnimations()
        gridSelectionPill.isHidden = true
        gridSelectionPill.opacity = 0
        selectedSlot = -1
        lastClient = nil
        lastCaret = nil
        if frameTarget != nil { settleFrame(frame) }
    }

    @objc private func pick(_ sender: NSButton) {
        if let onCorrection, sender === correctionButton {
            guard isVisible, sender.window === self, correctionButton.clickMatchesPress else { return }
            onCorrection()
            return
        }
        guard isPresenting, buttons.indices.contains(sender.tag), buttons[sender.tag] === sender,
              (sender as? CandidateButton)?.clickMatchesPress != false else { return }
        highlight(slot: sender.tag)
        onPick?(sender.tag)
    }

    private func scrollGrid(to slot: Int, opening: Bool = false, align: Bool = false) {
        guard buttons.indices.contains(slot) else { return }
        let top = CGFloat(slot / columnCount) * CandidateGrid.rowPitch
        let clip = gridScroll.documentVisibleRect
        let bottom = top + CandidateGrid.totalHeight(forRows: 1)
        // Include both margins so the highlighted key never touches the rim.
        let current = align ? CandidateGrid.alignedOffset(clip.minY) : clip.minY
        let offset = opening ? top : min(top, max(current, bottom - clip.height))
        let y = max(0, min(offset, grid.bounds.height - clip.height))
        if y != clip.minY {
            gridScroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            gridScroll.reflectScrolledClipView(gridScroll.contentView)
        }
    }

    func highlight(slot: Int) {
        guard isPresenting, buttons.indices.contains(slot) else { return }
        background.depth.reset(animated: true)
        pointerAtRefresh = NSEvent.mouseLocation
        selectionTime = ProcessInfo.processInfo.systemUptime
        setSelectedSlot(slot)
        if isExpandedLayout { scrollGrid(to: slot, align: true) }
    }

    private func selectHoveredButton(_ button: CandidateButton) {
        guard buttons.indices.contains(button.tag), buttons[button.tag] === button else { return }
        pointerAtRefresh = nil
        guard selectedSlot != button.tag else { return }
        setSelectedSlot(button.tag)
        onHover?(button.tag)
    }

    private func setSelectedSlot(_ slot: Int) {
        guard selectedSlot != slot else { return }
        if gridChange != nil {
            (isExpandedLayout ? gridSelectionPill : rowSelectionPill).removeAnimation(forKey: "grid-position")
        }
        let oldRow = selectedSlot >= 0 ? selectedSlot / columnCount : 0
        let newRow = slot / columnCount
        if isExpandedLayout && oldRow != newRow {
            for rowIndex in [oldRow, newRow] {
                let start = rowIndex * columnCount
                guard start < buttons.count else { continue }
                for button in buttons[start..<min(start + columnCount, buttons.count)] {
                    button.showsShortcut = rowIndex == newRow
                    if let word = button.toolTip { button.style(word: word, fonts: candidateFonts) }
                }
            }
        }
        if buttons.indices.contains(selectedSlot) { buttons[selectedSlot].isCurrent = false }
        emblem.signal(towardRight: slot > selectedSlot)
        selectedSlot = slot
        let button = buttons[slot]
        if button.buttonStyle != .primaryAction && button.buttonStyle != .secondaryAction {
            button.isCurrent = true
        }
        updateSelectionPill(animated: true)
    }
}

/// A local sample of the candidate strip. No IMK client, input session or floating panel.
@MainActor
final class SettingsCandidatePreview: NSView {
    private let depth = CandidateDepth()
    private let emblem = CandidateEmblem(frame: .zero)
    private let fonts = CandidateWindow.makeCandidateFonts()
    private var buttons = [CandidateButton]()
    private var count = 0
    private var selected = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        guard let layer else { return }
        depth.install(on: layer)
        depth.configure(enabled: true, reduceMotion: CandidateMotion.reduceMotion, thickRim: true)
        depth.row.zPosition = CandidateDepth.textPlane - 1
        layer.addSublayer(depth.row)
        depth.select(depth.row)
        addSubview(emblem)
        for word in ["世界", "时节", "师姐", "视界", "食街", "石阶", "使节", "十届", "市界"] {
            let button = CandidateButton(title: "", target: nil, action: nil)
            button.isBordered = false
            button.refusesFirstResponder = true
            button.setAccessibilityElement(false)
            button.usesSharedSelectionPill = true
            button.shortcut = String(buttons.count + 1)
            button.style(word: word, fonts: fonts)
            button.wantsLayer = true
            button.layer?.zPosition = CandidateDepth.textPlane
            addSubview(button)
            buttons.append(button)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
                                       owner: self, userInfo: nil))
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refreshAppearance),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(previewTheme),
                                               name: .candidateThemeChanged, object: nil)
        refreshAppearance()
        setPageSize(5)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    @objc private func previewTheme() {
        refreshAppearance()
        invalidateIntrinsicContentSize()
        needsLayout = true
        if window?.isVisible == true && !isHiddenOrHasHiddenAncestor {
            emblem.signal(entering: true)
            depth.illuminateSelection(towardRight: true)
        }
    }

    @objc private func refreshAppearance() {
        depth.updateColors(appearance: effectiveAppearance, flipped: isFlipped)
        depth.motionChanged(reduceMotion: CandidateMotion.reduceMotion)
        emblem.isHidden = CandidateEmblem.width == 0
        emblem.refreshColors()
        for button in buttons { button.restyle(fonts: fonts) }
    }

    func setPageSize(_ size: Int) {
        let size = min(buttons.count, max(1, size))
        guard size != count else { return }
        count = size
        for (i, button) in buttons.enumerated() { button.isHidden = i >= count }
        depth.reset(animated: false)
        selected = 0
        setAccessibilityLabel("候选框预览，每页 \(count) 个候选词")
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    // All examples are two characters with single-digit shortcuts. On a narrow
    // card share the labels' outer padding instead of truncating the last word.
    private var slotWidth: CGFloat { (buttons.first?.intrinsicContentSize.width ?? 0) + CandidateGrid.columnSpacing }
    private var margins: CGFloat { CandidateEmblem.width + 2 * CandidateGrid.horizontalInset - CandidateGrid.columnSpacing }
    private var pitch: CGFloat { min(slotWidth, (bounds.width - margins) / CGFloat(max(count, 1))) }

    override var intrinsicContentSize: NSSize {
        NSSize(width: CGFloat(count) * slotWidth + margins, height: 42)
    }

    override func layout() {
        super.layout()
        guard count > 0, pitch > CandidateGrid.columnSpacing, bounds.height > 0 else { return }
        depth.layout(bounds.size, flipped: isFlipped)
        let centerY = bounds.midY + CandidateGrid.lift
        emblem.frame = NSRect(x: 0, y: centerY - CandidateGrid.buttonHeight / 2,
                              width: CandidateEmblem.width, height: CandidateGrid.buttonHeight)
        for (i, button) in buttons.prefix(count).enumerated() {
            let size = button.intrinsicContentSize
            let x = bounds.midX + CandidateEmblem.width / 2 + (CGFloat(i) + 0.5 - CGFloat(count) / 2) * pitch
            button.frame = NSRect(x: round(x - size.width / 2), y: centerY - size.height / 2, width: size.width, height: size.height)
        }
        select(selected, animated: false)
    }

    private func select(_ index: Int, animated: Bool) {
        guard !animated || selected != index else { return }
        let towardRight = index > selected
        if animated { emblem.signal(towardRight: towardRight) }
        selected = index
        for (i, button) in buttons.enumerated() { button.isCurrent = i == index }
        let pill = depth.row
        let previous = pill.presentation()?.position ?? pill.position
        let frame = buttons[index].frame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pill.removeAnimation(forKey: "pill-move")
        pill.position = CGPoint(x: frame.midX, y: frame.midY)
        pill.bounds.size = CGSize(width: pitch - CandidateGrid.columnSpacing, height: frame.height)
        depth.layoutFace(of: pill, fromWidth: nil)
        pill.isHidden = false
        pill.opacity = 1
        CATransaction.commit()
        if animated, !CandidateMotion.reduceMotion {
            depth.illuminateSelection(towardRight: towardRight)
            pill.add(CandidateMotion.selection(keyPath: "position", from: NSValue(point: previous),
                                                to: NSValue(point: pill.position)), forKey: "pill-move")
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let slot = buttons.prefix(count).firstIndex(where: { $0.frame.contains(point) }) {
            select(slot, animated: true)
        }
        depth.follow(point, overSelection: buttons[selected].frame.contains(point))
    }
    override func mouseExited(with event: NSEvent) {
        depth.reset(animated: true)
        select(0, animated: true)
    }
}
