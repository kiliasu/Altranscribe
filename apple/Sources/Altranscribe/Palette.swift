import SwiftUI
import AppKit

/// The app is neutral; colour means state: red records, orange asks for an action, green is done. What is selected,
/// hovered or pressed is a veil of the text colour, the way the latest chat apps mark it, and controls that would take
/// the system blue take graphite instead. Increased Contrast doubles every veil.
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
}

/// The widths content keeps to in a wide window: the reading column, and the panel under it, whose controls start
/// on the text's edge.
enum Measure {
    static let column: CGFloat = 680
    static let panel: CGFloat = 704
    /// From the edge of the page to the panel; with the panel's own padding, the column's margin.
    static let panelMargin: CGFloat = 20
}
