import SwiftUI

extension View {
    /// Fades scrolling content out above a bar pinned to the bottom, and hides it behind the bar, so nothing reads
    /// through the bar's glass. The content fades; nothing is drawn behind the bar. `bar` is the bar's height, the
    /// home indicator's room not included; zero means there is no bar and nothing fades. `title`: it fades out under the
    /// top bar as well, before the title there, which has no glass to keep the words passing under it from its own.
    func fadesUnderBottomBar(_ bar: CGFloat, title: Bool = false) -> some View { modifier(BottomFade(bar: bar, title: title)) }
}

private struct BottomFade: ViewModifier {
    let bar: CGFloat
    let title: Bool
    @State private var insets = EdgeInsets()
    /// About a line of text, at whatever size the text is.
    @ScaledMetric(relativeTo: .body) private var fade = Space.x32

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { insets = $0 }
            .mask {
                // The mask spans the whole screen, title bar included; only its ends are cleared.
                VStack(spacing: .zero) {
                    if title {
                        // Whole again where the first line stands before anything is scrolled.
                        Color.clear.frame(height: max(.zero, insets.top - Space.x12))
                        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                            .frame(height: Space.x20)
                    }
                    Rectangle()
                    if bar > .zero {
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: fade)
                        // The content's inset already counts the bar as well as the home indicator.
                        Color.clear.frame(height: max(.zero, insets.bottom - Space.x12))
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
