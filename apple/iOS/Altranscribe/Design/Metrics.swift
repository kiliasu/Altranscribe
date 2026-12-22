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
    /// Record in the phone's bottom bar: still the largest thing in the row, 54 across with its ring, its foot level
    /// with the row's others so it keeps clear of the Home indicator; as tall as they are when the phone is on its side.
    static let barRecordDisc: CGFloat = 40
    /// What Record's glass ring adds across its disc, the same at every text size: measured.
    static let recordGlass: CGFloat = 14
    static let barRecordLift: CGFloat = 4
    static let lowBarRecordDisc: CGFloat = 33
    /// A bordered button's words, as tall as its target needs inside its capsule.
    static let borderedLabel: CGFloat = 30
    /// How far a phone's bottom bar keeps its controls from the screen's sides.
    static let bottomBarInset: CGFloat = 28
    /// How far inside its glass a phone's bottom bar puts an item's content: measured. An item that draws its own glass
    /// reaches back over it.
    static let barItemInset: CGFloat = 4.7
    /// The height of a phone's bottom bar items, search's glass among them: measured.
    static let barItem: CGFloat = 48
    /// The tallest of the level bars, each bar's width, and how short one is when unlit.
    static let levelBar: CGFloat = 16
    static let levelBarWidth: CGFloat = 3
    static let levelBarRest: CGFloat = 4
    /// The app's icon beside its name and version in Settings, as tall as those two lines, and where a page has nothing
    /// else to show; and how large its picture is, which it never grows past.
    static let rowMark: CGFloat = 48
    static let emptyMark: CGFloat = 72
    static let appMarkMost: CGFloat = 96
    /// The line around the app's icon.
    static let hairline: CGFloat = 0.5
    /// Captions' text before it is pinched: the large title, half as large again.
    static let captionText: CGFloat = 48
    /// The ring of a file being transcribed, beside a line of small text, and its stroke.
    static let progressRing: CGFloat = 16
    static let ringLine: CGFloat = 2
    /// A window this wide has room in its sidebar's bar for Import beside More and search, a window's own controls
    /// included: a full-screen 11-inch iPad is 834 pt across, a window at its first size 740.
    static let roomyWindow: CGFloat = 800
    /// The least of a model's name that still tells which it is, where it is cut short in a bar's second line.
    static let cutName: CGFloat = 48
    /// The longest line of text, about seventy characters of body text. On iPadOS 27 the system's readable width is the
    /// whole column less its margins, so text on a wide window is held to this as well.
    static let measure: CGFloat = 640
}

/// How much smaller words short of room may be set before a part of them goes, a step at a time; and, where they are
/// small already, at the least.
enum Fit {
    static let steps: [CGFloat] = [1, 0.95, 0.9, 0.85, 0.8]
    static let least: CGFloat = 0.85
}

/// Corner radii that are not capsules, circles or the system's.
enum Radius {
    /// Content cards: the problem row, the summary later.
    static let card: CGFloat = 20
    /// The large Stop square; the small one is half of it.
    static let stopSquare: CGFloat = 8
    /// An app icon's corners as a part of its side, continuous: measured on iOS 27's Home Screen.
    static let appMark: CGFloat = 0.26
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
    @ScaledMetric(relativeTo: .caption2) var cutName = Size.cutName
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
