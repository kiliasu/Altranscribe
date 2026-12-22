import NaturalLanguage
import SwiftUI
import AltranscribeCore

/// A transcript's particulars: when and how long, how many words, what was heard and given, by which engine.
struct TranscriptInfo: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let id: UUID
    /// The window is narrow — an iPhone, or an iPad in Slide Over or a small window: a sheet at the rows' height.
    var compact = true
    @State private var words: Int?
    /// The rows' height, so the sheet is as tall as its content.
    @State private var height: CGFloat = Size.target * 11

    var body: some View {
        NavigationStack {
            Form {
                if let record = model.records.first(where: { $0.id == id }) {
                    Section {
                        LabeledContent(L("Created"), value: fullDate(record.createdAt))
                        if let recorded = record.recordedAt {
                            LabeledContent(T("Recorded"), value: fullDate(recorded))
                        }
                        if record.duration >= 1 {
                            LabeledContent(L("Duration"), value: clock(record.duration))
                                .accessibilityValue(spokenLength(record.duration))
                        }
                        LabeledContent(T("Words")) {
                            if let words { Text(words.formatted()) } else { ProgressView().controlSize(.small) }
                        }
                    }
                    Section {
                        LabeledContent(L("Language"), value: Self.language(record.language))
                        if let target = record.targetLanguage {
                            LabeledContent(L("Translate To"), value: AppModel.languageName(target))
                        }
                        LabeledContent(L("Speech Model"), value: Self.engine(record.speechModel))
                        if let translator = record.translationModel {
                            LabeledContent(T("Translation Model"), value: textModelName(translator))
                        }
                        LabeledContent(L("Source"), value: record.source == .file ? L("File") : L("Microphone"))
                        if record.hasRecording == true { LabeledContent(L("Recording"), value: L("Saved")) }
                    }
                }
            }
            // The rows and the bar above them; the sheet adds the screen's bottom edge itself.
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentSize.height + geometry.contentInsets.top
            } action: { _, content in
                if content > .zero { height = content }
            }
            .navigationTitle(L("Info"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { dismiss() }.keyboardShortcut(.cancelAction) }
            }
        }
        // As tall as the rows: on iPhone a sheet at that height, on iPad a form fitted to it in the middle.
        .frame(idealHeight: height)
        .modifier(CompactDetents(height: height, compact: compact))
        .presentationSizing(.form.fitted(horizontal: false, vertical: true))
        .task(id: model.records.first { $0.id == id }?.segments.count) {
            guard let text = model.records.first(where: { $0.id == id })?.fullText else { return }
            words = await Task.detached(priority: .utility) { Self.count(text) }.value
        }
    }

    /// On a narrow screen a sheet as tall as the rows, standing on the grouped rows' own colour rather than glass:
    /// the page behind would show through between them.
    private struct CompactDetents: ViewModifier {
        let height: CGFloat
        let compact: Bool
        func body(content: Content) -> some View {
            if compact {
                content
                    .presentationDetents([.height(height), .large])
                    .presentationBackground(Color(.systemGroupedBackground))
            } else {
                content
            }
        }
    }

    /// Words as a reader counts them: each Chinese character and Japanese kana counts as one, as 字数 does; other
    /// languages by their words.
    nonisolated static func count(_ text: String) -> Int {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        return tokenizer.tokens(for: text.startIndex..<text.endIndex).reduce(0) { total, range in
            let ideographs = text[range].unicodeScalars.filter(Self.countsAlone).count
            return total + (ideographs > 0 ? ideographs : 1)
        }
    }

    /// Han characters and kana, each a word on its own.
    private nonisolated static func countsAlone(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F: true
        default: false
        }
    }

    private static func language(_ code: String) -> String {
        code == "auto" ? L("Detect Automatically") : AppModel.languageName(code)
    }

    private static func engine(_ stored: String) -> String {
        stored.hasPrefix(AppSettings.appleSpeechModelPrefix) ? L("Apple Speech") : modelName(AppSettings.speechModelDisplayName(stored))
    }
}
