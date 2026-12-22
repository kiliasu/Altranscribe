import SwiftUI
import NaturalLanguage
import AltranscribeCore

/// The running session as captions: its newest sentences large on black, for a phone propped in front of a speaker or
/// turned toward someone. A touch brings the controls and they go after a few seconds; the time stays, quietly. Shown
/// by the root in the one full-screen cover, so turning the phone or resizing the window keeps them up.
struct CaptionsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutMetrics) private var metrics
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    let close: () -> Void
    @AppStorage("captionScale") private var scale = 1.0
    @AppStorage("captionSentences") private var sentences = 3
    @AppStorage("captionTranslationOnly") private var translationOnly = false
    @State private var controls = true
    /// Pause and Stop answer only once they have faded in, so a double tap can't reveal Stop and press it.
    @State private var controlsReady = true
    @State private var hiding: Task<Void, Never>?
    /// The captions' width, for how many words of a line still waiting fit in its two lines.
    @State private var width: CGFloat = .zero
    @GestureState private var pinch = 1.0
    @ScaledMetric(relativeTo: .largeTitle) private var base = Size.captionText
    private var s = Scaled()

    private static let smallest = 0.6, largest = 3.0
    /// The sizes the newest sentence is tried at, after its own without the original, when it doesn't fit.
    private static let fits: [Double] = [1, 0.85, 0.7, 0.55]
    /// One press of Bigger or Smaller, and how large the original stands beside its translation.
    private static let step = 1.2, originalScale = 0.55

    init(close: @escaping () -> Void) { self.close = close }

    /// What a sentence is on screen: the one that leads, an earlier one, or one still waiting for its translation.
    private enum Role { case lead, older, waiting }

    var body: some View {
        let record = model.activeRecord
        let translated = record?.targetLanguage != nil
        let lines = Self.lines(record?.segments ?? [], translated: translated, offline: model.translationOffline,
                               count: sentences, translationOnly: translationOnly)
        let size = base * min(Self.largest, max(Self.smallest, scale * pinch))
        ZStack {
            Color.black.ignoresSafeArea()
            captions(lines, translated: translated, size: size)
                .allowsHitTesting(false)
        }
        // Above the captions rather than over their room: they keep the height when the controls come.
        .overlay(alignment: .top) { topBar(translated: translated) }
        .safeAreaBar(edge: .bottom) { bottomBar }
        // The whole screen, bars and all, takes the touch that brings the controls and the pinch that sizes the text;
        // a control that shows answers its own touch first.
        .contentShape(.rect)
        .onTapGesture(perform: showControls)
        .gesture(
            MagnifyGesture()
                .updating($pinch) { value, state, _ in state = value.magnification }
                .onEnded { value in scale = min(Self.largest, max(Self.smallest, scale * value.magnification)) }
        )
        .onChange(of: sentences) { showControls() }
        .onChange(of: translationOnly) { showControls() }
        .animation(.smooth(duration: 0.25), value: controls)
        .statusBarHidden(!controls)
        .persistentSystemOverlays(controls ? .automatic : .hidden)
        .onAppear(perform: showControls)
        .onChange(of: voiceOver || switchControl) { _, assisted in if assisted { showControls() } }
        .accessibilityAction(.escape, close)
    }

    // MARK: The sentences

    /// The sentences to show and how. With a translation, the newest translated one leads — or one whose translation
    /// failed, shown as spoken — with those still waiting below it, small, unless only translations show; the count
    /// is up to and with the lead.
    private static func lines(_ segments: [TranscriptSegment], translated: Bool, offline: Bool, count: Int,
                              translationOnly: Bool) -> [(segment: TranscriptSegment, role: Role)] {
        // Only the newest lines show: those of a long session before them are looked at only when the newest don't
        // tell enough, as when its translations stopped coming a while ago.
        var take = count + 16
        while true {
            let tail = segments.suffix(take)
            let visible = tail.filter { $0.text.contains { !$0.isWhitespace } || hasTranslation($0) }
            if let lines = lines(visible: visible, whole: tail.count == segments.count, translated: translated,
                                 offline: offline, count: count, translationOnly: translationOnly) { return lines }
            take *= 4
        }
    }

    /// The lines among the newest visible ones; nil when there are too few of them to tell, without the ones before.
    private static func lines(visible: [TranscriptSegment], whole: Bool, translated: Bool, offline: Bool, count: Int,
                              translationOnly: Bool) -> [(segment: TranscriptSegment, role: Role)]? {
        guard translated else {
            guard whole || visible.count >= count else { return nil }
            let shown = visible.suffix(count)
            return shown.enumerated().map { ($0.element, $0.offset == shown.count - 1 ? .lead : .older) }
        }
        func settled(_ segment: TranscriptSegment) -> Bool {
            hasTranslation(segment) || segment.translationError != nil || (offline && segment.id != visible.last?.id)
        }
        guard let lead = visible.lastIndex(where: settled) else {
            guard whole else { return nil }
            return translationOnly ? [] : visible.suffix(2).map { ($0, .waiting) }
        }
        guard whole || lead + 1 >= count else { return nil }
        let leading = visible[...lead].suffix(count)
        let waiting = translationOnly ? [] : visible[(lead + 1)...].suffix(2)
        return leading.enumerated().map { ($0.element, $0.offset == leading.count - 1 ? .lead : .older) }
            + waiting.map { ($0, .waiting) }
    }

    private static func hasTranslation(_ segment: TranscriptSegment) -> Bool {
        segment.translation?.contains { !$0.isWhitespace } == true
    }

    @ViewBuilder private func captions(_ lines: [(segment: TranscriptSegment, role: Role)], translated: Bool,
                                       size: CGFloat) -> some View {
        if lines.isEmpty {
            Text(L("Listening"))
                .font(.system(size: size * Self.originalScale, weight: .medium))
                .foregroundStyle(.white.opacity(Emphasis.quiet))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .padding(.horizontal, metrics.margin)
                .padding(.bottom, s.x24)
        } else {
            // From the bottom up: the lines still waiting, then the newest settled one — smaller, and without its
            // original, when that is what it takes to show it whole — then earlier ones, fading out at the top.
            CaptionStack(spacing: s.x24, lead: lines.firstIndex { $0.role == .lead }) {
                ForEach(lines, id: \.segment.id) { line in
                    Group {
                        if line.role == .lead {
                            ViewThatFits(in: .vertical) {
                                caption(line.segment, role: .lead, original: true, size: size)
                                ForEach(Self.fits, id: \.self) { fit in
                                    caption(line.segment, role: .lead, original: false, size: size * fit)
                                }
                            }
                        } else {
                            caption(line.segment, role: line.role, original: true, size: size)
                        }
                    }
                    .opacity(line.role == .older ? Emphasis.older : 1)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: Space.x16)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .mask {
                VStack(spacing: .zero) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: Space.x44)
                    Rectangle()
                }
            }
            .padding(.horizontal, metrics.margin)
            .padding(.bottom, s.x24)
            // With Reduce Motion the captions change in place rather than slide up.
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: lines.map(\.segment.id))
        }
    }

    /// A sentence as a caption: with a translation, the original small above it, or the translation alone; as spoken
    /// when it has none; small, and only its latest words, while its translation is on its way.
    @ViewBuilder private func caption(_ segment: TranscriptSegment, role: Role, original: Bool, size: CGFloat) -> some View {
        // Said in the target language already, it is there once: all that was heard, while its translation is coming in.
        let translation = !Self.hasTranslation(segment) ? nil : segment.repeatsItself ? segment.shown.text : segment.translation
        let spoken = model.activeRecord?.language, target = model.activeRecord?.targetLanguage
        VStack(alignment: .leading, spacing: s.x8) {
            if role == .waiting {
                // Its latest whole words: it gives way to the sentences that are settled.
                let latest = Self.latestWords(segment.text, fitting: Self.room(width: width, size: size * Self.originalScale))
                Text(Self.keepingWords(latest, language: spoken))
                    // Read as written: the marks that hold its words together are for the eye.
                    .accessibilityLabel(latest)
                    .typeset(spoken)
                    .font(.system(size: size * Self.originalScale, weight: .medium))
                    .foregroundStyle(.white.opacity(Emphasis.older))
                    .lineLimit(2)
                    // Should the guess at their width fall short, it is still the newest words that show.
                    .truncationMode(.head)
            } else if let translation {
                if original && !translationOnly && !segment.repeatsItself && segment.text.contains(where: { !$0.isWhitespace }) {
                    Text(Self.keepingWords(segment.text, language: spoken))
                        .accessibilityLabel(segment.text)
                        .typeset(spoken)
                        .font(.system(size: size * Self.originalScale, weight: .medium))
                        // Dimmed once, by the caption's own strength when it is an older one.
                        .foregroundStyle(.white.opacity(role == .lead ? Emphasis.older : 1))
                }
                Text(Self.keepingWords(translation, language: target))
                    .accessibilityLabel(translation)
                    .typeset(target)
                    .font(.system(size: size, weight: .semibold))
                    .foregroundStyle(.white)
            } else {
                Text(Self.keepingWords(segment.text, language: spoken))
                    .accessibilityLabel(segment.text)
                    .typeset(spoken)
                    .font(.system(size: size, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .lineSpacing(Space.x4)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Chinese and Japanese with no break inside a word. Set this large, a word split over two lines reads as two, and
    /// the system may break between any two of their characters: the words are found as the language divides them,
    /// and a word joiner holds each one's characters together.
    static func keepingWords(_ text: String, language: String?) -> String {
        func ideographic(_ scalar: Unicode.Scalar) -> Bool {
            (0x3040...0x30FF).contains(scalar.value) || (0x3400...0x9FFF).contains(scalar.value) || (0xF900...0xFAFF).contains(scalar.value)
        }
        guard text.unicodeScalars.contains(where: ideographic) else { return text }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        // Told only when it is Chinese or Japanese; with Chinese in a line of another language it finds the words itself.
        if language == "zh" { tokenizer.setLanguage(.simplifiedChinese) } else if language == "ja" { tokenizer.setLanguage(.japanese) }
        var kept = ""
        var last = text.startIndex
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            kept += text[last..<range.lowerBound]
            let word = text[range]
            if word.count > 1, word.unicodeScalars.contains(where: ideographic) {
                kept += word.map(String.init).joined(separator: "\u{2060}")
            } else {
                kept += word
            }
            last = range.upperBound
            return true
        }
        return kept + text[last...]
    }

    /// How much text two lines hold, in half-widths — a Chinese or Japanese character takes two — with some to spare.
    private nonisolated static func room(width: CGFloat, size: CGFloat) -> Int {
        guard width > .zero, size > .zero else { return .max }
        return Int(2 * width / (size * 0.55) * 0.85)
    }

    private nonisolated static func halfWidths(_ text: Substring) -> Int { text.reduce(0) { $0 + ($1.utf8.count >= 3 ? 2 : 1) } }

    /// The last whole words that fit, after an ellipsis when some went: a word is never cut.
    nonisolated static func latestWords(_ text: String, fitting room: Int) -> String {
        latestWords(text) { halfWidths($0) <= room }
    }

    /// The last whole words for which `fits` holds, after an ellipsis when some went.
    nonisolated static func latestWords(_ text: String, fits: (Substring) -> Bool) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fits(text[...]) else { return text }
        var start = text.endIndex
        withoutActuallyEscaping(fits) { fits in
            text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .reverse, .substringNotRequired]) { _, word, _, stop in
                if fits(text[word.lowerBound...]) { start = word.lowerBound } else { stop = true }
            }
        }
        guard start < text.endIndex else {
            // One word longer than both lines: it shows from its start.
            return String(text.split(whereSeparator: \.isWhitespace).last ?? text[...])
        }
        return "…" + text[start...]
    }

    // MARK: Controls

    private func topBar(translated: Bool) -> some View {
        GlassEffectContainer {
            HStack(spacing: Space.x12) {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .frame(width: Size.glassLabel, height: Size.glassLabel)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel(T("Close"))
                // Esc on a keyboard, also while the controls are away.
                .keyboardShortcut(.cancelAction)
                Spacer(minLength: .zero)
                Menu {
                    Section(T("Size")) {
                        // The menu stays open for the next press, and the controls behind it with it.
                        // Words alone: the group's title says what they change.
                        Button(T("Bigger")) {
                            scale = min(Self.largest, scale * Self.step)
                            showControls(for: .seconds(10))
                        }
                        Button(T("Smaller")) {
                            scale = max(Self.smallest, scale / Self.step)
                            showControls(for: .seconds(10))
                        }
                    }
                    .menuActionDismissBehavior(.disabled)
                    // A submenu that says how many, as Translate To says its language.
                    Menu {
                        Picker(T("Sentences"), selection: $sentences) {
                            ForEach([1, 2, 3, 5], id: \.self) { Text($0.formatted()).tag($0) }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    } label: {
                        Text(T("Sentences"))
                        Text(sentences.formatted())
                    }
                    if translated { Toggle(T("Translation Only"), isOn: $translationOnly) }
                } label: {
                    Label(T("Caption Options"), systemImage: "textformat.size")
                        .labelStyle(.iconOnly)
                        .frame(width: Size.glassLabel, height: Size.glassLabel)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                // Its menu stays open a while: the controls behind it stay too.
                .simultaneousGesture(TapGesture().onEnded { showControls(for: .seconds(10)) })
            }
        }
        .padding(.horizontal, metrics.margin)
        // Faded rather than taken away, so a menu open from it is never torn down.
        .opacity(controls ? 1 : .zero)
        .allowsHitTesting(controls)
        .accessibilityHidden(!controls)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    /// The time, always there but quiet; Pause and Stop beside it while the controls show. They fade rather than leave,
    /// so the captions above never move.
    private var bottomBar: some View {
        HStack(spacing: Space.x16) {
            PauseButton(model: model)
                .opacity(controls ? 1 : .zero)
                .allowsHitTesting(controls && controlsReady)
                .accessibilityHidden(!controls)
            Spacer(minLength: .zero)
            RecordButton(kind: .small, model: model)
                .opacity(controls ? 1 : .zero)
                .allowsHitTesting(controls && controlsReady)
                .accessibilityHidden(!controls)
        }
        // The time in the middle of the screen, whatever the width of the controls beside it.
        .overlay {
            SessionStatus(model: model, quiet: !controls)
                .opacity(controls ? 1 : Emphasis.quiet)
        }
        .padding(.horizontal, metrics.margin)
        .padding(.bottom, s.x8)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    /// Brings the controls and takes them away again after three seconds without a touch — never while VoiceOver or
    /// Switch Control is on, which have to reach them.
    private func showControls() { showControls(for: .seconds(3)) }

    private func showControls(for time: Duration) {
        if !controls {
            controlsReady = false
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                controlsReady = true
            }
        }
        controls = true
        hiding?.cancel()
        hiding = Task {
            guard !voiceOver, !switchControl else { return }
            try? await Task.sleep(for: time)
            if !Task.isCancelled { controls = false }
        }
    }
}

/// The captions from the bottom up: the lines still waiting with the room they need, the newest settled one with
/// what is left — it picks a size that fits — then the earlier ones above, as far as they go; past the top they are
/// cut by the fade.
private struct CaptionStack: Layout {
    let spacing: CGFloat
    let lead: Int?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? .zero, height: proposal.height ?? .zero)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var bottom = bounds.maxY
        func place(_ index: Int, room: CGFloat? = nil) {
            let size = subviews[index].sizeThatFits(ProposedViewSize(width: bounds.width, height: room))
            bottom -= size.height
            subviews[index].place(at: CGPoint(x: bounds.minX, y: bottom), anchor: .topLeading,
                                  proposal: ProposedViewSize(width: bounds.width, height: size.height))
            bottom -= spacing
        }
        let lead = lead ?? -1
        for index in subviews.indices.reversed() where index > lead { place(index) }
        if subviews.indices.contains(lead) { place(lead, room: max(.zero, bottom - bounds.minY)) }
        for index in subviews.indices.reversed() where index < lead { place(index) }
    }
}
