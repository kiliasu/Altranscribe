import SwiftUI

/// The app as its own pages show it: its name on the library, its icon where there is nothing else to show, both with
/// the version in Settings.
enum AppIdentity {
    /// A name, the same in every language.
    static let name = "Altranscribe"
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
}

/// The app's icon, a picture of its own in the assets cut to the Home Screen's shape. It grows with the text beside it,
/// up to the picture's own size. Its navy is all but lost on the dark appearance's greys, so a hairline keeps its edge
/// there; in the light one the line is as dark as the icon.
struct AppMark: View {
    private let size: CGFloat
    @ScaledMetric private var scaled: CGFloat

    init(size: CGFloat) {
        self.size = size
        _scaled = ScaledMetric(wrappedValue: size, relativeTo: .body)
    }

    var body: some View {
        let side = min(max(size, scaled), Size.appMarkMost)
        let shape = RoundedRectangle(cornerRadius: side * Radius.appMark, style: .continuous)
        Image("AppMark")
            .resizable()
            .interpolation(.high)
            .frame(width: side, height: side)
            .clipShape(shape)
            .overlay { shape.strokeBorder(Color(.tertiaryLabel), lineWidth: Size.hairline) }
            .accessibilityHidden(true)
    }
}
