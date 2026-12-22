import Foundation
import AltranscribeCore

/// A string of this app, or of the shared core when the app has none of its own, in the interface language.
func T(_ key: String, _ arguments: String...) -> String { T(key, arguments: arguments) }

func T(_ key: String, arguments: [String]) -> String {
    let language = InterfaceLanguage.current
    let missing = "\u{1}"
    if let bundle = AppStrings.bundles[language] {
        let own = bundle.localizedString(forKey: key, value: missing, table: nil)
        if own != missing {
            return arguments.isEmpty ? own : String(format: own, locale: language.locale, arguments: arguments)
        }
    }
    return Localization.text(key, arguments: arguments, language: language)
}

/// A sentence from the core, in the words this app uses for it: the core speaks of a Mac where the app speaks of this
/// device.
func T(_ text: LocalizedText) -> String {
    (text.context.map { T($0) } ?? "") + T(text.key, arguments: text.arguments)
}

private enum AppStrings {
    static let bundles: [InterfaceLanguage: Bundle] = Dictionary(uniqueKeysWithValues:
        [InterfaceLanguage.english, .simplifiedChinese].compactMap { language in
            Bundle.main.url(forResource: language.rawValue, withExtension: "lproj").flatMap(Bundle.init(url:)).map { (language, $0) }
        })
}

/// What a delete's confirmation says becomes of the transcripts: Recently Deleted keeps them, with their recordings.
func deletedNote(count: Int, recording: Bool) -> String {
    switch (count == 1, recording) {
    case (true, true): T("The transcript and its recording stay in Recently Deleted for 30 days.")
    case (true, false): T("The transcript stays in Recently Deleted for 30 days.")
    case (false, true): T("The transcripts and their recordings stay in Recently Deleted for 30 days.")
    case (false, false): T("The transcripts stay in Recently Deleted for 30 days.")
    }
}

/// A running time as a clock shows it: 4:05, or 1:04:05 past the hour.
func clock(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.isFinite ? seconds : 0))
    let hours = total / 3_600, minutes = total / 60 % 60, rest = total % 60
    return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
}

/// A length read out by VoiceOver: "12 minutes, 4 seconds".
func spokenLength(_ seconds: Double) -> String {
    Duration.seconds(max(0, seconds.rounded(.down)))
        .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide).locale(InterfaceLanguage.current.locale))
}

/// A model by its own name, as its maker writes it.
func modelName(_ id: String) -> String { id }

/// An LLM's model the same way; Apple's, which has no such name, as Settings calls it.
func textModelName(_ id: String) -> String { id == NativeAppleText.modelName ? L("Apple Intelligence") : modelName(id) }

/// The locale dates and times are written in: the person's own region and clock when it speaks the interface's
/// language, otherwise the interface language's.
var displayLocale: Locale {
    let interface = InterfaceLanguage.current
    let current = Locale.current
    let speaks = current.language.languageCode?.identifier == (interface == .simplifiedChinese ? "zh" : "en")
    return speaks ? current : interface.locale
}

/// When a transcript was made, as its header says it.
func fullDate(_ date: Date) -> String {
    date.formatted(.dateTime.year().month(.wide).day().hour().minute().locale(displayLocale))
}

/// When a transcript was made, as its row says it: the time today and yesterday, the weekday within a week, else the date.
func rowDate(_ date: Date, now: Date = .now, short: Bool = false) -> String {
    let calendar = Calendar.current
    let locale = displayLocale
    if calendar.isDateInToday(date) || calendar.isDateInYesterday(date) {
        return date.formatted(.dateTime.hour().minute().locale(locale))
    }
    if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day, days < 7 {
        return date.formatted(.dateTime.weekday(short ? .abbreviated : .wide).hour().minute().locale(locale))
    }
    let sameYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
    return sameYear ? date.formatted(.dateTime.month(.abbreviated).day().locale(locale))
                    : date.formatted(.dateTime.year().month(.abbreviated).day().locale(locale))
}

extension TranscriptRecord {
    /// The title as the interface shows it. A session's default name follows the language the app is in now, not the
    /// one it was made in: "New Recording 2" reads "新录音 2" once the app is in Chinese.
    var shownTitle: String {
        guard titleOrigin == .generated else { return title }
        for base in ["New Recording", "新录音"] where title == base || title.hasPrefix(base + " ") {
            let rest = title.dropFirst(base.count).trimmingCharacters(in: .whitespaces)
            guard rest.isEmpty || Int(rest) != nil else { continue }
            return rest.isEmpty ? T("New Recording") : T("New Recording") + " " + rest
        }
        return title
    }
}
