import SwiftUI

/// The one spacing scale. Nothing else is passed to `spacing:` or `padding` in the app's views.
enum Space {
    static let x4: CGFloat = 4, x8: CGFloat = 8, x12: CGFloat = 12, x16: CGFloat = 16
    static let x20: CGFloat = 20, x24: CGFloat = 24, x32: CGFloat = 32, x44: CGFloat = 44
}

/// Sizes of drawn things, not gaps.
enum Size {
    /// The smallest thing that can be tapped.
    static let target: CGFloat = 44
    /// What goes inside a 44 pt glass button: the system's glass style adds about 8 pt around its label.
    static let glassLabel: CGFloat = target - Space.x16
    /// The red disc of Record; with the ring around it the button is 72 across.
    static let recordDisc: CGFloat = 56
    /// The disc of the small Record on a page without the library; 44 across with its ring.
    static let smallRecordDisc: CGFloat = 28
    /// Record in the phone's bottom bar: still the largest thing in the row, 56 across with its ring, its foot level
    /// with the row's others so it keeps clear of the Home indicator; as tall as they are when the phone is on its side.
    static let barRecordDisc: CGFloat = 40
    static let barRecordLift: CGFloat = 4
    static let lowBarRecordDisc: CGFloat = 33
    /// A bordered button's words, as tall as its target needs inside its capsule.
    static let borderedLabel: CGFloat = 30
    /// How far a phone's bottom bar keeps its controls from the screen's sides.
    static let bottomBarInset: CGFloat = 28
    /// A running session's bar in a phone's bottom row, beside search. The bar centres the two together, a little right
    /// of the middle: at this width search stays exactly where it is without a session, and the bar's leading edge
    /// comes a few points inside the language's. Measured against that row.
    static func sessionBarWidth(in page: CGFloat) -> CGFloat {
        max(target * 4, page - bottomBarInset * 2 - (target + Space.x4) - Space.x24)
    }
    /// The words the language capsule has room for in a phone's bottom row, beside Record and search: the row less its
    /// edges, Record's item and search's, the gaps between them and the capsule's own glass around its words. A bar
    /// gives an item the room it asks for and puts away what no longer fits, so the capsule asks for no more.
    static func capsuleRoom(in page: CGFloat) -> CGFloat {
        max(target * 2, page - bottomBarInset * 2 - (target + Space.x12) - (target + Space.x4) - Space.x24 - Space.x24)
    }
    /// The tallest of the level bars, each bar's width, and how short one is when unlit.
    static let levelBar: CGFloat = 16
    static let levelBarWidth: CGFloat = 3
    static let levelBarRest: CGFloat = 4
    /// The empty-detail glyph on a wide screen.
    static let emptyGlyph: CGFloat = 56
    /// Captions' text before it is pinched: the large title, half as large again.
    static let captionText: CGFloat = 48
    /// The ring of a file being transcribed, beside a line of small text, and its stroke.
    static let progressRing: CGFloat = 16
    static let ringLine: CGFloat = 2
    /// The longest line of text, about seventy characters of body text. On iPadOS 27 the system's readable width is the
    /// whole column less its margins, so text on a wide window is held to this as well.
    static let measure: CGFloat = 640
}

/// Corner radii that are not capsules, circles or the system's.
enum Radius {
    /// Content cards: the problem row, the summary later.
    static let card: CGFloat = 20
    /// The large Stop square; the small one is half of it.
    static let stopSquare: CGFloat = 8
}

/// Optical corrections, measured on screen. Zero until a measurement says otherwise.
enum Optical {
    static let playNudge: CGFloat = 0
    /// The red dot set in a smaller size than the clock beside it sits low on the shared baseline; this lifts it to
    /// the digits' middle, as measured on screen.
    static let dotLift: CGFloat = 2.5
    /// How far the progress ring sits below the text's baseline so it centres on the digits beside it.
    static let ringDrop: CGFloat = 3
}

/// The scale as it grows with Dynamic Type, for the gaps inside text.
struct Scaled: DynamicProperty {
    @ScaledMetric(relativeTo: .body) var x4 = Space.x4
    @ScaledMetric(relativeTo: .body) var x8 = Space.x8
    @ScaledMetric(relativeTo: .body) var x12 = Space.x12
    @ScaledMetric(relativeTo: .body) var x16 = Space.x16
    @ScaledMetric(relativeTo: .body) var x24 = Space.x24
    @ScaledMetric(relativeTo: .body) var x32 = Space.x32
    @ScaledMetric(relativeTo: .title2) var recordDisc = Size.recordDisc
    @ScaledMetric(relativeTo: .body) var smallRecordDisc = Size.smallRecordDisc
    @ScaledMetric(relativeTo: .body) var barRecordDisc = Size.barRecordDisc
    @ScaledMetric(relativeTo: .body) var lowBarRecordDisc = Size.lowBarRecordDisc
    @ScaledMetric(relativeTo: .body) var levelBar = Size.levelBar
    @ScaledMetric(relativeTo: .body) var measure = Size.measure
    @ScaledMetric(relativeTo: .title3) var sessionMeasure = Size.measure
}

/// How far things step back that are there but not the point.
enum Emphasis {
    /// Behind words found by a search, while they are marked.
    static let mark = 0.4
    /// Earlier captions, behind the newest.
    static let older: Double = 0.55
    /// The time on the captions screen while its controls are away.
    static let quiet: Double = 0.4
}
