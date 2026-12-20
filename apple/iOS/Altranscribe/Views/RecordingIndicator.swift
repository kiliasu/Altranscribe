import SwiftUI
import UIKit

/// The red dot of a session being recorded. Core Animation pulses it, so it costs the app nothing per frame; with
/// Reduce Motion it stays still.
struct RecordingDot: UIViewRepresentable {
    var diameter: CGFloat = 8
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var appearsActive

    func makeUIView(context: Context) -> DotView { DotView() }
    func updateUIView(_ view: DotView, context: Context) {
        view.update(pulsing: !reduceMotion && appearsActive)
        view.alpha = appearsActive ? 1 : 0.5
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: DotView, context: Context) -> CGSize? {
        CGSize(width: diameter, height: diameter)
    }

    final class DotView: UIView {
        private var pulsing = false
        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .systemRed
            isAccessibilityElement = false
            // The system takes a layer's animations away while the app is in the background.
            NotificationCenter.default.addObserver(self, selector: #selector(returned),
                                                   name: UIApplication.willEnterForegroundNotification, object: nil)
        }
        @objc private func returned() {
            if pulsing { pulsing = false; update(pulsing: true) }
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layoutSubviews() {
            super.layoutSubviews()
            layer.cornerRadius = bounds.width / 2
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            // A view taken off screen loses its animations; put the pulse back when it returns.
            if window != nil, pulsing { pulsing = false; update(pulsing: true) }
        }
        func update(pulsing: Bool) {
            guard pulsing != self.pulsing else { return }
            self.pulsing = pulsing
            layer.removeAnimation(forKey: "pulse")
            guard pulsing else { return }
            let pulse = CAKeyframeAnimation(keyPath: "opacity")
            pulse.values = [1, 0.35, 1]
            pulse.keyTimes = [0, 0.5, 1]
            pulse.duration = 1.6
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pulse.isRemovedOnCompletion = false
            layer.add(pulse, forKey: "pulse")
        }
    }
}

/// The input level as four bars, read from the recorder twenty times a second by the view itself.
struct LevelBars: UIViewRepresentable {
    let levels: LevelMonitor
    @Environment(\.appearsActive) private var appearsActive

    func makeUIView(context: Context) -> BarsView { BarsView(levels: levels) }
    func updateUIView(_ view: BarsView, context: Context) { view.alpha = appearsActive ? 1 : 0.5 }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: BarsView, context: Context) -> CGSize? {
        CGSize(width: 19, height: 14)
    }

    final class BarsView: UIView {
        private let levels: LevelMonitor
        private let bars = (0..<4).map { _ in CALayer() }
        private var link: CADisplayLink?
        private var shown: Float = -1
        init(levels: LevelMonitor) {
            self.levels = levels
            super.init(frame: .zero)
            bars.forEach { layer.addSublayer($0) }
            isAccessibilityElement = false
            registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: BarsView, _) in
                view.setNeedsLayout()
            }
        }
        required init?(coder: NSCoder) { fatalError() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            link?.invalidate(); link = nil
            guard window != nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 20, preferred: 20)
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        @objc private func tick() {
            // A level that rises shows at once and falls back gently, as a meter's needle does.
            let level = levels.level
            let next = level > shown ? level : max(level, shown - 0.08)
            guard abs(next - shown) > 0.01 else { return }
            shown = next
            setNeedsLayout()
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin(); CATransaction.setDisableActions(true)
            let width: CGFloat = 3, gap = (bounds.width - width * 4) / 3
            let color = UIColor.label.resolvedColor(with: traitCollection)
            for (index, bar) in bars.enumerated() {
                let threshold = Float(index) / 4.5
                let lit = shown > threshold
                let tallest = bounds.height * (0.45 + 0.55 * CGFloat(index + 1) / 4)
                let height = lit ? max(4, tallest * CGFloat(min(1, 0.35 + (shown - threshold) * 2))) : 4
                bar.frame = CGRect(x: CGFloat(index) * (width + gap), y: (bounds.height - height) / 2, width: width, height: height)
                bar.cornerRadius = width / 2
                bar.backgroundColor = color.withAlphaComponent(lit ? 0.9 : 0.25).cgColor
            }
            CATransaction.commit()
        }
    }
}
