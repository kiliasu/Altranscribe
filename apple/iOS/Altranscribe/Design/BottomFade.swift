import SwiftUI

extension View {
    /// Fades scrolling content out above a bar pinned to the bottom, and hides it behind the bar, so nothing reads
    /// through the bar's glass. The content fades; nothing is drawn behind the bar. `bar` is the bar's height, the
    /// home indicator's room not included; zero means there is no bar and nothing fades.
    func fadesUnderBottomBar(_ bar: CGFloat) -> some View { modifier(BottomFade(bar: bar)) }
}

private struct BottomFade: ViewModifier {
    let bar: CGFloat
    @State private var bottomInset: CGFloat = .zero
    /// About a line of text, at whatever size the text is.
    @ScaledMetric(relativeTo: .body) private var fade = Space.x32

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomInset = $0 }
            .mask {
                // The mask spans the whole screen, title bar included; only its foot is cleared.
                VStack(spacing: .zero) {
                    Rectangle()
                    if bar > .zero {
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: fade)
                        // The content's inset already counts the bar as well as the home indicator.
                        Color.clear.frame(height: max(.zero, bottomInset - Space.x12))
                    }
                }
                .ignoresSafeArea()
            }
    }
}

/// Measures a bar's height for `fadesUnderBottomBar`.
struct BarHeightReader: ViewModifier {
    @Binding var height: CGFloat
    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
    }
}
