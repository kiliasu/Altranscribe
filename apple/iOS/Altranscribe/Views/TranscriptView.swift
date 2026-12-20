import SwiftUI
import AltranscribeCore

/// A transcript, finished or still being written: the same page. While the session runs it follows the newest words
/// until the reader scrolls away; Jump to Latest brings it back.
struct TranscriptView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    let id: UUID
    /// Whether the library is on screen beside this page, carrying the capture controls.
    let libraryVisible: Bool
    let start: () -> Void
    let openActive: () -> Void
    let close: () -> Void

    @State private var position = ScrollPosition(edge: .top)
    @State private var following = true
    @State private var userScrolling = false
    @State private var headerHidden = false
    @State private var renaming = false
    @State private var renameText = ""
    @State private var deleting = false
    @State private var discarding = false

    private var record: TranscriptRecord? { model.records.first { $0.id == id } }
    private var live: Bool { id == model.activeRecordID }

    var body: some View {
        if let record {
            content(record)
        }
    }

    private func content(_ record: TranscriptRecord) -> some View {
        let gutter = sizeClass == .regular && !typeSize.isAccessibilitySize
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                header(record)
                ForEach(record.segments) { segment in
                    SentenceRow(segment: segment, gutter: gutter)
                        .transition(.opacity.combined(with: .offset(y: 8)))
                }
                if let error = record.error, !live {
                    ProblemRow(text: T(error))
                }
            }
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 24)
            .animation(.smooth(duration: 0.25), value: record.segments.count)
        }
        .scrollPosition($position)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
        .onScrollPhaseChange { _, phase in userScrolling = phase == .interacting || phase == .decelerating }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.containerSize.height - geometry.contentInsets.bottom >= geometry.contentSize.height - 32
        } action: { _, atBottom in
            if atBottom { following = true } else if userScrolling { following = false }
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > 56
        } action: { _, hidden in headerHidden = hidden }
        .onChange(of: record.segments.last?.text) {
            if live && following { withAnimation(.smooth(duration: 0.25)) { position.scrollTo(edge: .bottom) } }
        }
        .onAppear { if live { position.scrollTo(edge: .bottom) } }
        .overlay {
            if record.segments.isEmpty { emptyText(record).allowsHitTesting(false) }
        }
        .overlay(alignment: .bottomTrailing) {
            if live && !following && !record.segments.isEmpty {
                Button {
                    following = true
                    withAnimation(.smooth) { position.scrollTo(edge: .bottom) }
                } label: {
                    Label(L("Jump to Latest"), systemImage: "arrow.down")
                        .labelStyle(.iconOnly)
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .padding(.trailing, 16)
                .padding(.bottom, 12)
                .transition(.opacity.combined(with: .scale(scale: 0.85)))
            }
        }
        .animation(.smooth(duration: 0.2), value: following)
        .navigationTitle(headerHidden ? record.title : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !live {
                ToolbarItem(placement: .topBarTrailing) { ShareMenu(record: record) }
            }
            ToolbarOverflowMenu {
                if live {
                    Button(L("Discard Recording…"), systemImage: "trash", role: .destructive) { discarding = true }
                } else {
                    Button(L("Rename…")) { renameText = record.title; renaming = true }
                    Button(L("Delete Transcript…"), systemImage: "trash", role: .destructive) { deleting = true }
                }
            }
            // A running session's controls are within reach on every page the library isn't beside.
            if model.busy && !libraryVisible {
                CaptureToolbar(model: model, start: start, open: openActive)
            }
        }
        .alert(T("Rename"), isPresented: $renaming) {
            TextField(L("Title"), text: $renameText)
            Button(L("Cancel"), role: .cancel) {}
            Button(L("Done")) { model.rename(record.id, title: renameText) }
        }
        // Asked from the overflow menu, which has no button to point at once it closes: an alert, centred.
        .alert(L("Delete this transcript?"), isPresented: $deleting) {
            Button(L("Delete"), role: .destructive) {
                close()
                model.delete(record.id)
            }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(record.hasRecording == true ? L("This deletes the transcript and its saved audio.") : L("This deletes the transcript."))
        }
        .alert(T("Discard this recording?"), isPresented: $discarding) {
            Button(T("Discard"), role: .destructive) { model.discard() }
            Button(L("Cancel"), role: .cancel) {}
        }
    }

    private func header(_ record: TranscriptRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(record.title)
                .font(.title2.bold())
                .textSelection(.enabled)
            Text(fullDate(record.createdAt))
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.bottom, 4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func emptyText(_ record: TranscriptRecord) -> some View {
        let text = !live ? L("No Speech") : model.phase == .preparing ? T("Starting…") : L("Listening")
        Text(text)
            .font(.title3)
            .foregroundStyle(.tertiary)
            .contentTransition(.opacity)
            .accessibilityAddTraits(.updatesFrequently)
    }
}

/// One sentence: its time, then the words. On a wide page the time stands in a column of its own.
struct SentenceRow: View {
    let segment: TranscriptSegment
    let gutter: Bool

    var body: some View {
        Group {
            if gutter {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    time.frame(width: 64, alignment: .leading)
                    words
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    time
                    words
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var time: some View {
        Text(clock(segment.start))
            .font(.caption.monospacedDigit())
            .foregroundStyle(.tertiary)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(segment.text)
                .font(.body)
                .lineSpacing(2)
            if let translation = segment.translation, !translation.isEmpty {
                Text(translation)
                    .font(.body)
                    .lineSpacing(2)
                    .foregroundStyle(.secondary)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A problem at the point it happened, in one sentence.
struct ProblemRow: View {
    let text: String

    var body: some View {
        Label {
            Text(text).font(.subheadline)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 20, style: .continuous))
    }
}

/// Copy the transcript, or share it as a file in one of the export formats.
struct ShareMenu: View {
    let record: TranscriptRecord

    var body: some View {
        Menu {
            Button(L("Copy Transcript"), systemImage: "doc.on.doc") {
                UIPasteboard.general.string = TranscriptExport.render(record, as: .text)
            }
            Divider()
            ForEach(ExportFormat.allCases) { format in
                ShareLink(item: ExportedTranscript(record: record, format: format), preview: SharePreview(record.title)) {
                    Text(format.title)
                }
            }
        } label: {
            Label(T("Share"), systemImage: "square.and.arrow.up")
        }
    }
}
