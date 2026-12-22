import SwiftUI
import UIKit

/// The side margin and readable width the system gives this column, read from a UIKit view placed behind it, so text
/// lines up with list rows and large titles without a number of our own.
struct LayoutMetrics: Equatable {
    var margin: CGFloat = Space.x16
    var readableWidth: CGFloat = .infinity
    /// The page's width inside its safe area, which a phone on its side narrows at both ends.
    var width: CGFloat = .zero
}

extension EnvironmentValues {
    @Entry var layoutMetrics = LayoutMetrics()
}

extension View {
    /// Reads the column's system margin and readable width and hands them to the views inside.
    func readsLayoutMetrics() -> some View { modifier(LayoutMetricsReader()) }
}

private struct LayoutMetricsReader: ViewModifier {
    @State private var metrics = LayoutMetrics()
    func body(content: Content) -> some View {
        content
            .environment(\.layoutMetrics, metrics)
            .background { LayoutProbe(metrics: $metrics).accessibilityHidden(true) }
    }
}

private struct LayoutProbe: UIViewRepresentable {
    @Binding var metrics: LayoutMetrics

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.changed = { metrics in
            if metrics != self.metrics { self.metrics = metrics }
        }
        return view
    }
    func updateUIView(_ view: ProbeView, context: Context) {}

    final class ProbeView: UIView {
        var changed: (LayoutMetrics) -> Void = { _ in }
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            insetsLayoutMarginsFromSafeArea = true
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }
        override func layoutMarginsDidChange() {
            super.layoutMarginsDidChange()
            report()
        }
        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            report()
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }
        /// The page this view is on: its controller's minimum margins are the ones list rows and large titles use.
        private var page: UIViewController? {
            var responder: UIResponder? = self
            while let next = responder?.next {
                if let controller = next as? UIViewController { return controller }
                responder = next
            }
            return nil
        }
        private func report() {
            guard let page, window != nil else { return }
            let margin = page.systemMinimumLayoutMargins.leading
            let readable = page.view.readableContentGuide.layoutFrame.width
            let metrics = LayoutMetrics(margin: margin, readableWidth: readable > margin * 2 ? readable : .infinity,
                                        width: page.view.safeAreaLayoutGuide.layoutFrame.width)
            DispatchQueue.main.async { self.changed(metrics) }
        }
    }
}

extension LayoutMetrics {
    /// The width a column of text takes: the system's readable width, no longer than the measure.
    func textWidth(_ measure: CGFloat) -> CGFloat { min(readableWidth, measure) }
}
