import AppKit
import QuartzCore

/// The mark of a tab that the person did not see yet (`TabMark`), in Apolix Nebula Pink:
/// - done: a dot that pops in (a small spring), then stays still;
/// - question: the same dot, with a slow, soft glow pulse (a 2 s cycle) until the person opens the tab;
/// - background: a hollow ring; when the background task ends, the ring fills into the dot.
/// With "Reduce motion" on in the Accessibility settings, the marks fade in and the dot fades in over the ring, without a
/// change of size; the glow of a question still pulses, because it does not move.
final class TabMarkView: NSView {
    /// Apolix Nebula Pink, #F4ACB7.
    static let pink = NSColor(srgbRed: 244/255, green: 172/255, blue: 183/255, alpha: 1)
    /// Room for the glow around the dot, so that it fades out before the edge of the view.
    static let size: CGFloat = 28
    private static let diameter: CGFloat = 7
    private static let ringWidth: CGFloat = 1.5
    private static let pulseKey = "pulse"

    private(set) var mark = TabMark.none
    /// The dot, the ring, and the glow; the pop-in scales this layer.
    private let content = CALayer()
    private let dot = CAShapeLayer()
    private let ring = CAShapeLayer()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.size, height: Self.size))
        layer = CALayer()
        wantsLayer = true
        layer?.masksToBounds = false
        if #available(macOS 14, *) { clipsToBounds = false }
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
        for shape in [ring, dot] {
            shape.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
            content.addSublayer(shape)
        }
        dot.fillColor = Self.pink.cgColor
        dot.shadowColor = Self.pink.cgColor
        dot.shadowOffset = .zero
        dot.shadowRadius = 3
        dot.shadowOpacity = 0
        ring.fillColor = nil
        ring.strokeColor = Self.pink.cgColor
        ring.lineWidth = Self.ringWidth
        layer?.addSublayer(content)
        content.opacity = 0
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.size),
            heightAnchor.constraint(equalToConstant: Self.size),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.bounds = bounds
        content.position = CGPoint(x: bounds.midX, y: bounds.midY)
        let circle = CGRect(x: bounds.midX - Self.diameter / 2, y: bounds.midY - Self.diameter / 2,
                            width: Self.diameter, height: Self.diameter)
        for shape in [dot, ring] {
            shape.bounds = bounds
            shape.position = CGPoint(x: bounds.midX, y: bounds.midY)
        }
        dot.path = CGPath(ellipseIn: circle, transform: nil)
        dot.shadowPath = dot.path
        // The outer edge of the ring is the edge of the dot.
        ring.path = CGPath(ellipseIn: circle.insetBy(dx: Self.ringWidth / 2, dy: Self.ringWidth / 2), transform: nil)
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        [dot, ring].forEach { $0.contentsScale = scale }
    }

    #if DEBUG
    /// Tests: Reduce motion on or off, in place of the Accessibility setting of this Mac.
    static var reduceMotionOverride: Bool?
    private var reduceMotion: Bool { Self.reduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    #else
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    #endif

    func show(_ next: TabMark, animation: TabMarkAnimation?) {
        let previous = mark
        mark = next
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.opacity = next == .none ? 0 : 1
        content.transform = CATransform3DIdentity
        dot.opacity = next == .background ? 0 : 1
        dot.transform = CATransform3DIdentity
        ring.opacity = next == .background ? 1 : 0
        CATransaction.commit()
        if next != .question { stopPulse() }
        guard next != .none else {
            content.removeAllAnimations()
            dot.removeAllAnimations()
            ring.removeAllAnimations()
            return
        }
        let motion = !reduceMotion
        switch animation {
        case .popIn?: popIn(motion: motion)
        case .fill? where previous == .background: fill(motion: motion)
        default: break
        }
        if next == .question { startPulse() }
    }

    private static func fade(from: Float, to: Float, duration: CFTimeInterval, timing: CAMediaTimingFunctionName) -> CABasicAnimation {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = to
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: timing)
        return fade
    }

    /// A small spring scale-in with a short fade; only the fade with Reduce motion.
    private func popIn(motion: Bool) {
        guard motion else {
            content.add(Self.fade(from: 0, to: 1, duration: 0.25, timing: .easeOut), forKey: "fade")
            return
        }
        let spring = CASpringAnimation(keyPath: "transform.scale")
        spring.fromValue = 0.3
        spring.toValue = 1
        spring.mass = 1
        spring.stiffness = 320
        spring.damping = 15
        spring.duration = spring.settlingDuration
        content.add(spring, forKey: "pop")
        content.add(Self.fade(from: 0, to: 1, duration: 0.14, timing: .easeOut), forKey: "fade")
    }

    /// The dot grows from the centre of the ring until it fills it, while the ring goes. With Reduce motion, the dot
    /// fades in over the ring.
    private func fill(motion: Bool) {
        if motion {
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 0
            grow.toValue = 1
            grow.duration = 0.32
            grow.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
            dot.add(grow, forKey: "fill")
        } else {
            dot.add(Self.fade(from: 0, to: 1, duration: 0.32, timing: .easeOut), forKey: "fill")
        }
        ring.add(Self.fade(from: 1, to: 0, duration: 0.32, timing: .easeIn), forKey: "fill")
    }

    /// A soft pink glow that swells and fades, about every 2 s.
    private func startPulse() {
        guard dot.animation(forKey: Self.pulseKey) == nil else { return }
        let glow = CABasicAnimation(keyPath: "shadowOpacity")
        glow.fromValue = 0.1
        glow.toValue = 0.9
        let radius = CABasicAnimation(keyPath: "shadowRadius")
        radius.fromValue = 1.5
        radius.toValue = 4
        let group = CAAnimationGroup()
        group.animations = [glow, radius]
        group.duration = 1
        group.autoreverses = true
        group.repeatCount = .infinity
        group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        // The pulse starts after the pop-in.
        group.beginTime = CACurrentMediaTime() + 0.25
        group.fillMode = .backwards
        dot.add(group, forKey: Self.pulseKey)
    }

    private func stopPulse() {
        dot.removeAnimation(forKey: Self.pulseKey)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.shadowOpacity = 0
        CATransaction.commit()
    }

    #if DEBUG
    /// Test action: the mark, and the animation that shows it now ("question~pulse").
    var state: String {
        var text = mark.rawValue
        if dot.animation(forKey: Self.pulseKey) != nil { text += "~pulse" }
        return text
    }
    #endif
}
