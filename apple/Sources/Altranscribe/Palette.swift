import SwiftUI
import AppKit

/// The app is neutral; colour means state: red records (and a failure, in another shape), orange asks for an action,
/// green is done. What is selected, hovered or pressed is a veil of the text colour, and controls that would take the
/// system blue take graphite instead; the accent is left to what AppKit draws itself, such as a sheet's default button,
/// focus rings and selected text. Increased Contrast doubles every veil.
extension Color {
    private static func veil(_ light: CGFloat, _ dark: CGFloat) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
            case .darkAqua: NSColor(white: 1, alpha: dark)
            case .accessibilityHighContrastDarkAqua: NSColor(white: 1, alpha: dark * 2)
            case .accessibilityHighContrastAqua: NSColor(white: 0, alpha: light * 2)
            default: NSColor(white: 0, alpha: light)
            }
        })
    }

    static let rowSelected = veil(0.08, 0.12)
    static let rowHover = veil(0.04, 0.06)
    static let rowPressed = veil(0.11, 0.16)

    /// The tint of switches, checkboxes, progress and drawn checks.
    static let ink = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 0.60, alpha: 1) : NSColor(white: 0.23, alpha: 1)
    })

    /// The fill of a primary button and the colour of its label: near black on a light page, near white on a dark one.
    static let inkFill = shade(light: 0.13, dark: 0.93, contrastLight: 0, contrastDark: 1)
    static let inkLabel = shade(light: 1, dark: 0.10, contrastLight: 1, contrastDark: 0)

    /// A transcript that failed: a red wash in its row, under the selection's veil.
    static let rowFailed = Color(nsColor: NSColor(name: nil) { appearance in
        switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
        case .darkAqua: NSColor.systemRed.withAlphaComponent(0.13)
        case .accessibilityHighContrastDarkAqua: NSColor.systemRed.withAlphaComponent(0.30)
        case .accessibilityHighContrastAqua: NSColor.systemRed.withAlphaComponent(0.20)
        default: NSColor.systemRed.withAlphaComponent(0.10)
        }
    })

    private static func shade(light: CGFloat, dark: CGFloat, contrastLight: CGFloat, contrastDark: CGFloat) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
            case .darkAqua: NSColor(white: dark, alpha: 1)
            case .accessibilityHighContrastDarkAqua: NSColor(white: contrastDark, alpha: 1)
            case .accessibilityHighContrastAqua: NSColor(white: contrastLight, alpha: 1)
            default: NSColor(white: light, alpha: 1)
            }
        })
    }
}

/// The primary action of a bar: a solid capsule of its own, opaque on the bar's glass in either appearance. Start is
/// ink; Stop, the one place red stands for a session being recorded, is red.
struct PrimaryCapsuleStyle: ButtonStyle {
    enum Role { case start, stop }
    var role: Role = .start
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(.titleAndIcon)
            .font(.callout.weight(.semibold))
            .foregroundStyle(enabled ? (role == .stop ? Color.white : Color.inkLabel) : Color.secondary.opacity(0.6))
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(Capsule().fill(enabled ? (role == .stop ? Color(nsColor: .systemRed) : Color.inkFill) : Color.rowSelected))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(.capsule)
            .contentShape(.focusEffect, .capsule)
    }
}

/// The widths content keeps to in a wide window: the reading column, and the panel under it, whose controls start
/// on the text's edge.
enum Measure {
    static let column: CGFloat = 680
    static let panel: CGFloat = 704
    /// The live transport: its state and three controls on one line, an hour-long clock and a count of lines still to
    /// translate included, and no wider.
    static let transport: CGFloat = 520
    /// From the edge of the page to the panel; with the panel's own padding, the column's margin.
    static let panelMargin: CGFloat = 20
}
