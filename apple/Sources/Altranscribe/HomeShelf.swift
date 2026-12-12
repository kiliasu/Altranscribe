import SwiftUI
import AltranscribeCore

/// A transcript as a card on a start page: its title, a few lines of what was said, where it came from, when and how
/// long. It keeps only what it shows, so a library that changes elsewhere redraws no card.
struct RecentCard: Equatable, Identifiable {
    let id: UUID
    let title: String
    let excerpt: String
    let source: AudioSource
    let createdAt: Date
    let duration: Int
    let status: RecordStatus

    init(_ record: TranscriptRecord) {
        id = record.id; title = record.title; excerpt = Self.excerpt(record); source = record.source
        createdAt = record.createdAt; duration = Int(record.duration); status = record.status
    }

    /// The newest finished transcripts of one kind, live sessions or files. The library is newest first, and this stops
    /// at `limit`: it never walks the rest.
    static func make(_ records: [TranscriptRecord], files: Bool, limit: Int) -> [RecentCard] {
        var cards: [RecentCard] = []
        guard limit > 0 else { return cards }
        for record in records where (record.source == .file) == files && record.status != .inProgress {
            cards.append(RecentCard(record))
            if cards.count == limit { break }
        }
        return cards
    }

    /// At most 240 characters on one line: the summary when there is one, otherwise the first lines of the text.
    static func excerpt(_ record: TranscriptRecord) -> String {
        if let summary = record.summary, !summary.isEmpty { return flat(summary.prefix(240)) }
        var text = ""
        for segment in record.segments {
            text += (text.isEmpty ? "" : " ") + segment.text
            if text.utf16.count >= 240 { break }
        }
        return flat(text.prefix(240))
    }

    private static func flat(_ text: Substring) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }
}

/// How many rows of cards a start page shows: as many whole rows, up to three, as fit above the bar, so the page never
/// scrolls. `fixed` is the height of everything above the cards and the air under them.
enum ShelfRows {
    static let card: CGFloat = 128, gap: CGFloat = 12
    static func count(height: CGFloat, fixed: CGFloat) -> Int {
        (1...3).last { fixed + card * CGFloat($0) + gap * CGFloat($0 - 1) <= height } ?? 1
    }
}

/// When a transcript was made, as briefly as its age allows: the time today, "Yesterday", the weekday this week, the
/// day this year, and the full date before that.
func shortDate(_ date: Date, today: Date, calendar: Calendar = .current) -> String {
    let locale = InterfaceLanguage.current.locale
    let age = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: today).day ?? 0
    switch age {
    case ...0: return date.formatted(.dateTime.hour().minute().locale(locale))
    case 1: return L("Yesterday")
    case 2..<7: return date.formatted(.dateTime.weekday(.wide).locale(locale))
    default:
        let thisYear = calendar.component(.year, from: date) == calendar.component(.year, from: today)
        return date.formatted((thisYear ? Date.FormatStyle.dateTime : .dateTime.year()).month(.abbreviated).day().locale(locale))
    }
}

/// A start page's title, where a transcript's title stands.
struct PageTitle: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.largeTitle.weight(.bold))
            // A large title's first stroke starts inside its box: line the stroke up with the edge below.
            .padding(.leading, -1.5)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The newest transcripts of one kind as cards, two to a row. With none, a live page lists its main shortcuts instead.
struct RecentShelf: View {
    let model: AppModel
    let files: Bool
    let rows: Int

    var body: some View {
        let cards = RecentCard.make(model.records, files: files, limit: rows * 2)
        ZStack(alignment: .topLeading) {
            if !cards.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L("Recent"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: ShelfRows.gap), GridItem(.flexible())], spacing: ShelfRows.gap) {
                        ForEach(cards) { card in
                            ShelfCard(card: card, today: model.today) { model.destination = .transcript(card.id) }
                                .equatable()
                                .contextMenu { CardMenu(model: model, id: card.id) }
                                .transition(.rise)
                        }
                    }
                    .animation(Motion.content, value: cards.map(\.id))
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(L("Recent"))
                .transition(.opacity)
            } else if !files {
                ShortcutList().transition(.opacity)
            }
        }
        .animation(Motion.content, value: cards.isEmpty)
    }
}

/// A card's commands, the same as its transcript's row in the sidebar.
private struct CardMenu: View {
    let model: AppModel
    let id: UUID
    var body: some View {
        if let record = model.records.first(where: { $0.id == id }) { RecordActions(model: model, record: record) }
    }
}

/// One transcript on a start page. Clicking it opens the transcript.
struct ShelfCard: View, Equatable {
    let card: RecentCard
    let today: Date
    let open: () -> Void
    @State private var hovering = false
    @Environment(\.colorSchemeContrast) private var contrast

    nonisolated static func == (a: ShelfCard, b: ShelfCard) -> Bool { a.card == b.card && a.today == b.today }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.group, style: .continuous)
        Button(action: open) {
            VStack(alignment: .leading, spacing: 6) {
                Text(card.title)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                Text(card.excerpt)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .lineSpacing(2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                HStack(spacing: 6) {
                    Image(systemName: card.source.symbol)
                    Text(shortDate(card.createdAt, today: today))
                    Spacer(minLength: 8)
                    if card.status == .failed || card.status == .interrupted {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                            Text(card.status.title)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(nsColor: card.status == .failed ? .systemRed : .systemOrange))
                    } else if card.duration > 0 {
                        Text(durationText(Double(card.duration))).monospacedDigit()
                    }
                }
                .font(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: ShelfRows.card, maxHeight: ShelfRows.card, alignment: .topLeading)
            .contentShape(shape)
        }
        .buttonStyle(ShelfCardStyle(hovering: hovering, shape: shape, contrast: contrast))
        .contentShape(.focusEffect, shape)
        .onHover { hovering = $0 }
        // The button stays the one element VoiceOver presses; only what it reads is replaced.
        .accessibilityLabel(card.title)
        .accessibilityValue(accessibilityValue)
    }

    private var accessibilityValue: String {
        var parts: [String] = []
        if card.status == .failed || card.status == .interrupted { parts.append(card.status.title) }
        parts.append(shortDate(card.createdAt, today: today))
        if card.duration > 0 { parts.append(durationText(Double(card.duration))) }
        if !card.excerpt.isEmpty { parts.append(card.excerpt) }
        return parts.joined(separator: ", ")
    }
}

/// The card's surface, the summary card's fill, with the sidebar's veils for the pointer and a press on top.
private struct ShelfCardStyle: ButtonStyle {
    let hovering: Bool
    let shape: RoundedRectangle
    let contrast: ColorSchemeContrast

    func makeBody(configuration: Configuration) -> some View {
        let veil: Color = configuration.isPressed ? .rowPressed : hovering ? .rowHover : .clear
        configuration.label
            .background {
                ZStack {
                    shape.fill(.fill.quaternary)
                    shape.fill(veil)
                        // The veil comes at once under the pointer and fades as the pointer leaves.
                        .animation(hovering ? nil : .easeOut(duration: 0.15), value: veil)
                }
            }
            .overlay {
                if contrast == .increased { shape.strokeBorder(Color.primary.opacity(0.3), lineWidth: 1) }
            }
    }
}

/// What a live page shows before there is anything recent: its main keys, one per line.
private struct ShortcutList: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            row(L("Start"), keys: ["⇧", "⌘", "R"], spoken: "Shift Command R")
            row(L("Captions"), keys: ["⇧", "⌘", "C"], spoken: "Shift Command C")
            row(L("Options"), keys: ["⇧", "⌘", "O"], spoken: "Shift Command O")
        }
        .frame(width: 260, alignment: .leading)
    }

    private func row(_ title: String, keys: [String], spoken: String) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 12)
            HStack(spacing: 4) {
                ForEach(keys, id: \.self) { key in
                    Text(key)
                        .frame(minWidth: 22, minHeight: 22)
                        .background(.fill.quaternary, in: .rect(cornerRadius: 6))
                }
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(height: 30)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(spoken)
    }
}

/// The live page before a session: its title, then the newest live transcripts.
struct LiveHome: View {
    let model: AppModel
    /// The rows the page last had room for: it is built anew each time it is shown, and starts from them.
    @MainActor private static var lastRows = 3
    @State private var rows = LiveHome.lastRows

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            PageTitle(text: L("Live"))
            RecentShelf(model: model, files: false, rows: rows)
        }
        .homeColumn()
        // The page's own height, which comes from the window and never from the cards.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            // Title, the gap, the label over the cards and the air above the bar.
            let count = ShelfRows.count(height: height, fixed: 136)
            LiveHome.lastRows = count
            settle { rows = count }
        }
    }
}

/// The files page with an empty queue: its title, a well that takes files or opens them, then the newest files.
struct FilesHome: View {
    let model: AppModel
    @MainActor private static var lastRows = 2
    @State private var rows = FilesHome.lastRows
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            PageTitle(text: L("Files"))
            Button { model.chooseFiles() } label: {
                Text(L("Drop Audio or Video"))
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 112)
                    .contentShape(.rect(cornerRadius: Radius.region))
            }
            .buttonStyle(ShelfCardStyle(hovering: hovering, shape: RoundedRectangle(cornerRadius: Radius.region, style: .continuous),
                                        contrast: .standard))
            .contentShape(.focusEffect, RoundedRectangle(cornerRadius: Radius.region, style: .continuous))
            .onHover { hovering = $0 }
            .help(L("Add Files…") + " ⌘O")
            .accessibilityLabel(L("Add Files…"))
            RecentShelf(model: model, files: true, rows: rows)
                .padding(.top, 4)
        }
        .homeColumn()
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            // As on the live page, and the well with the gaps around it.
            let count = ShelfRows.count(height: height, fixed: 136 + 140)
            FilesHome.lastRows = count
            settle { rows = count }
        }
    }
}

private extension View {
    /// The edges of a transcript, so a start page's title stands where the transcript's title will. The page asks the
    /// window for no height: how many rows it shows follows from the height it is given.
    func homeColumn() -> some View {
        frame(maxWidth: Measure.column, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.top, 28)
            .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
    }
}

/// A change that follows the window's size, made at once rather than animated.
@MainActor private func settle(_ change: () -> Void) {
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction, change)
}
