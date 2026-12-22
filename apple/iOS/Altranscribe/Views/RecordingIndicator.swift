import SwiftUI
import UIKit

/// The input level as four bars, read from the recorder twenty times a second by the view itself.
struct LevelBars: UIViewRepresentable {
    let levels: LevelMonitor
    @Environment(\.appearsActive) private var appearsActive

    func makeUIView(context: Context) -> BarsView { BarsView(levels: levels) }
    func updateUIView(_ view: BarsView, context: Context) { view.alpha = appearsActive ? 1 : 0.5 }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: BarsView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? Size.levelBar, height: proposal.height ?? Size.levelBar)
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
            let width = Size.levelBarWidth, gap = (bounds.width - width * 4) / 3
            let color = UIColor.label.resolvedColor(with: traitCollection)
            for (index, bar) in bars.enumerated() {
                let threshold = Float(index) / 4.5
                let lit = shown > threshold
                let tallest = bounds.height * (0.45 + 0.55 * CGFloat(index + 1) / 4)
                let height = lit ? max(Size.levelBarRest, tallest * CGFloat(min(1, 0.35 + (shown - threshold) * 2))) : Size.levelBarRest
                bar.frame = CGRect(x: CGFloat(index) * (width + gap), y: (bounds.height - height) / 2, width: width, height: height)
                bar.cornerRadius = width / 2
                bar.backgroundColor = color.withAlphaComponent(lit ? 0.9 : 0.25).cgColor
            }
            CATransaction.commit()
        }
    }
}
