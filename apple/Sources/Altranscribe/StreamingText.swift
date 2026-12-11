import SwiftUI

/// Draw the complete result immediately; only its changed suffix settles into place.
/// A single Text preserves native wrapping, selection and accessibility for both scripts and emoji.
///
/// The settling is the text renderer's own animation: SwiftUI interpolates its progress and redraws the laid-out
/// text, without evaluating this view or laying the text out again for each frame. A clock that redrew the view
/// every frame cost about a fifth of a processor core while words were arriving.
struct StreamingText: View {
    let text: String
    var active = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var stableCharacters = Int.max
    @State private var progress: CGFloat = 1

    init(_ text: String, active: Bool = true) { self.text = text; self.active = active }

    var body: some View {
        Self.content(text, stableCharacters: stableCharacters)
            .textRenderer(StreamingTextRenderer(progress: progress))
            .onChange(of: text) { old, new in
                // In Low Power Mode, with Reduce Motion or in an inactive window, the words simply appear.
                guard active && !reduceMotion && !ProcessInfo.processInfo.isLowPowerModeEnabled else { return settle() }
                var instant = Transaction(); instant.disablesAnimations = true
                withTransaction(instant) {
                    stableCharacters = Self.commonPrefix(old, new)
                    progress = 0
                }
                // At full progress the suffix is drawn like the rest, so it can stay marked until the next change.
                withAnimation(.easeOut(duration: 0.18)) { progress = 1 }
            }
            .onChange(of: active) { _, _ in settle() }
            .onDisappear { settle() }
    }

    private func settle() {
        var instant = Transaction(); instant.disablesAnimations = true
        withTransaction(instant) {
            progress = 1
            stableCharacters = Int.max
        }
    }

    static func commonPrefix(_ old: String, _ new: String) -> Int {
        zip(old, new).prefix { $0 == $1 }.count
    }

    static func content(_ text: String, stableCharacters: Int) -> Text {
        let boundary = text.index(text.startIndex, offsetBy: min(stableCharacters, text.count))
        let prefix = Text(verbatim: String(text[..<boundary]))
        let suffix = Text(verbatim: String(text[boundary...])).customAttribute(StreamingSuffix())
        return Text("\(prefix)\(suffix)")
    }
}

/// Keep layout at its full reading size while the previous sentence gently recedes.
struct SentenceEmphasis: ViewModifier {
    let current: Bool?
    /// Earlier sentences also step back in size. Not on the caption panel's glass, where the scaled text looks soft.
    var scales = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(current == false && scales && !reduceMotion ? 0.96 : 1, anchor: .leading)
            .opacity(current == false ? 0.72 : 1)
            .animation(reduceMotion ? .easeInOut(duration: 0.12) : .smooth(duration: 0.55), value: current)
    }
}

private struct StreamingSuffix: TextAttribute { }

struct StreamingTextRenderer: TextRenderer {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }
    var displayPadding: EdgeInsets { EdgeInsets(top: 0, leading: 0, bottom: 2, trailing: 0) }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line {
                var drawing = context
                if run[StreamingSuffix.self] != nil {
                    let amount = min(1, max(0, progress))
                    drawing.opacity *= 0.45 + 0.55 * amount
                    drawing.translateBy(x: 0, y: 2 * (1 - amount))
                }
                drawing.draw(run)
            }
        }
    }
}
