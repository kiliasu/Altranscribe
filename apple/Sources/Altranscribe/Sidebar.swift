import SwiftUI
import AltranscribeCore

/// The two capture pages, then the transcripts by day. A selected row is a quiet fill of the text colour rather than
/// the accent. The list is one stop for the keyboard: the arrows move the selection, letters find a title, Delete
/// deletes the selected transcript.
struct Sidebar: View {
    @Bindable var model: AppModel
    @FocusState private var focused: Bool
    @State private var typed = TypedPrefix()

    var body: some View {
        let groups = RecordGroup.make(model.filteredRecords, now: model.today)
        let items = groups.flatMap { group in
            [SidebarItem.header(group.kind, group.title)] + group.records.map { SidebarItem.record($0, group.kind) }
        }
        let capturing = model.isCapturing || model.phase == .finishing
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    SidebarRow(destination: .live, selection: $model.destination, focus: focus) { selected, _ in
                        LiveRow(model: model, selected: selected)
                    }
                    .id(SidebarItem.ID.row(.live))
                    SidebarRow(destination: .files, selection: $model.destination, focus: focus) { selected, _ in
                        FilesRow(model: model, selected: selected)
                    }
                    .id(SidebarItem.ID.row(.files))
                    // One flat list: a lazy stack finds a row it has not built yet only by the list's own identity.
                    ForEach(items) { item in
                        switch item {
                        case .header(_, let title):
                            SidebarHeader(title: title)
                        case .record(let record, let kind):
                            SidebarRow(destination: .transcript(record.id), selection: $model.destination, failed: record.status == .failed,
                                       focus: focus) { _, hovering in
                                RecordRow(record: record, kind: kind, isLive: capturing && record.id == model.activeRecordID, hovering: hovering)
                                    .equatable()
                            } actions: {
                                RecordActions(model: model, record: record)
                            }
                            .contextMenu { RecordActions(model: model, record: record) }
                            .accessibilityAction(named: L("Delete")) { if !model.busy { model.pendingDeletion = record.id } }
                            .transition(.rise)
                        }
                    }
                    if groups.isEmpty {
                        Text(model.search.isEmpty ? L("No Transcripts") : L("No Results"))
                            .font(.callout)
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 8)
                            .padding(.top, 18)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
                // Transcripts slide into and out of the list as they are recorded, deleted or filtered.
                .animation(Motion.content, value: model.filteredRecords.map(\.id))
            }
            .focusable(interactions: .edit)
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(keys: [.upArrow, .downArrow, .home, .end, .pageUp, .pageDown]) { move($0) }
            .onKeyPress(phases: .down) { find($0) }
            .onDeleteCommand {
                if case .transcript(let id) = model.destination, !model.busy { model.pendingDeletion = id }
            }
            // A selection made with the keyboard, or by a new recording, is brought into view; one already in view stays.
            .onChange(of: model.destination) { _, destination in
                if let destination { proxy.scrollTo(SidebarItem.ID.row(destination)) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(L("Transcripts"))
        }
        .searchable(text: $model.search, placement: .sidebar, prompt: Text(L("Search")))
        .onSubmit(of: .search) {
            if let first = model.filteredRecords.first { model.destination = .transcript(first.id) }
            focused = true
        }
        .onAppear {
            model.refreshDay()
            focused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
            .merge(with: NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange),
                   NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification),
                   NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification))) { _ in
            model.refreshDay()
        }
    }

    private func focus() { focused = true }

    /// The arrows step through the rows in the order they are shown; with Option or Command, and Home and End, they go
    /// to the first or the last; Page Up and Page Down go ten rows at a time.
    private func move(_ press: KeyPress) -> KeyPress.Result {
        let order: [Destination] = [.live, .files] + model.filteredRecords.map { .transcript($0.id) }
        let current = model.destination.flatMap { order.firstIndex(of: $0) }
        let far = !press.modifiers.isDisjoint(with: [.option, .command])
        let target: Int
        switch press.key {
        case .upArrow: target = far ? 0 : (current ?? 1) - 1
        case .downArrow: target = far ? order.count - 1 : (current ?? -1) + 1
        case .home: target = 0
        case .end: target = order.count - 1
        case .pageUp: target = (current ?? 0) - 10
        case .pageDown: target = (current ?? 0) + 10
        default: return .ignored
        }
        model.destination = order[min(order.count - 1, max(0, target))]
        return .handled
    }

    /// Letters and digits typed in quick succession select the first transcript whose title starts with them.
    private func find(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.subtracting(.shift).isEmpty, !press.characters.isEmpty,
              press.characters.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || ($0 == " " && !typed.text.isEmpty) })
        else { return .ignored }
        let prefix = typed.add(press.characters)
        let options: String.CompareOptions = [.anchored, .caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        if let record = model.filteredRecords.first(where: { $0.title.range(of: prefix, options: options) != nil }) {
            model.destination = .transcript(record.id)
        }
        return .handled
    }
}

/// A row of the list under the two pages: the day a group was made, or one of its transcripts.
private enum SidebarItem: Identifiable {
    enum ID: Hashable { case header(RecordGroup.Kind), row(Destination) }
    case header(RecordGroup.Kind, String)
    case record(TranscriptRecord, RecordGroup.Kind)
    var id: ID {
        switch self {
        case .header(let kind, _): .header(kind)
        case .record(let record, _): .row(.transcript(record.id))
        }
    }
}

/// What has been typed to find a title. A reference, so typing redraws nothing.
private final class TypedPrefix {
    private(set) var text = ""
    private var time = Date.distantPast
    /// Adds what was typed; a pause of a second starts over.
    func add(_ characters: String) -> String {
        text = Date.now.timeIntervalSince(time) > 1 ? characters : text + characters
        time = .now
        return text
    }
}

/// A row of the sidebar: the whole row is a button that selects its page, filled while selected and veiled while the
/// pointer is on it. A transcript's row also offers its commands on a button that takes the place of its length.
private struct SidebarRow<Label: View, Actions: View>: View {
    let destination: Destination
    @Binding var selection: Destination?
    var failed = false
    let focus: () -> Void
    @ViewBuilder let label: (_ selected: Bool, _ hovering: Bool) -> Label
    let actions: (() -> Actions)?
    @State private var hovering = false

    init(destination: Destination, selection: Binding<Destination?>, failed: Bool = false, focus: @escaping () -> Void,
         @ViewBuilder label: @escaping (_ selected: Bool, _ hovering: Bool) -> Label, @ViewBuilder actions: @escaping () -> Actions) {
        self.destination = destination; _selection = selection; self.failed = failed; self.focus = focus; self.label = label
        self.actions = actions
    }

    var body: some View {
        let selected = selection == destination
        Button {
            selection = destination
            focus()
        } label: {
            label(selected, hovering)
        }
        .buttonStyle(SidebarRowStyle(selected: selected, hovering: hovering, failed: failed))
        .focusable(false)
        .overlay(alignment: .trailing) {
            if hovering, let actions {
                Menu(content: actions) {
                    Image(systemName: "ellipsis")
                        .frame(width: 24, height: 24)
                        .contentShape(.rect)
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .menuIndicator(.hidden)
                .fixedSize()
                .focusable(false)
                .foregroundStyle(.secondary)
                .padding(.trailing, 4)
                .help(L("More"))
                .accessibilityLabel(L("More"))
            }
        }
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension SidebarRow where Actions == EmptyView {
    init(destination: Destination, selection: Binding<Destination?>, focus: @escaping () -> Void,
         @ViewBuilder label: @escaping (_ selected: Bool, _ hovering: Bool) -> Label) {
        self.destination = destination; _selection = selection; self.focus = focus; self.label = label; actions = nil
    }
}

private struct SidebarRowStyle: ButtonStyle {
    let selected: Bool
    let hovering: Bool
    let failed: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        let fill = SidebarRowFill(failed: failed, selected: selected, hovering: hovering, pressed: configuration.isPressed)
        let shape = RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
        configuration.label
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .contentShape(.rect)
            .background {
                ZStack {
                    if let wash = fill.wash { shape.fill(wash) }
                    shape.fill(fill.veil)
                        // The veil comes at once under the pointer and fades as the pointer leaves.
                        .animation(hovering || selected ? nil : .easeOut(duration: 0.15), value: fill.veil)
                }
            }
            .overlay {
                if contrast == .increased && (selected || failed) {
                    shape.strokeBorder(selected ? Color.primary.opacity(0.5) : Color(nsColor: .systemRed).opacity(0.6), lineWidth: 1)
                }
            }
    }
}

/// A sidebar row's fills, bottom to top: the red wash of a transcript that failed, then the veil of the selection, a
/// press or the pointer. The wash stays under every veil, so a failure still shows on the selected row.
struct SidebarRowFill: Equatable {
    let wash: Color?
    let veil: Color

    init(failed: Bool, selected: Bool, hovering: Bool, pressed: Bool) {
        wash = failed ? .rowFailed : nil
        veil = selected ? .rowSelected : pressed ? .rowPressed : hovering ? .rowHover : .clear
    }
}

/// The day a group of transcripts was made, over the group.
private struct SidebarHeader: View {
    let title: String
    var body: some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.tertiary)
            .padding(.leading, 8)
            .padding(.top, 18)
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A capture page's symbol, in a box of its own so the titles beside it start on one edge.
private struct PageIcon: View {
    let name: String
    let selected: Bool
    var body: some View {
        Image(systemName: name)
            .font(.system(size: 14))
            .frame(width: 20)
            .foregroundStyle(selected ? .primary : .secondary)
    }
}

private struct LiveRow: View {
    let model: AppModel
    let selected: Bool
    var body: some View {
        let active = model.isCapturing || model.phase == .finishing
        HStack(spacing: 8) {
            PageIcon(name: "waveform", selected: selected)
            Text(L("Live"))
            Spacer(minLength: 4)
            if active {
                HStack(spacing: 6) {
                    // The clock ticks like the one in the bar. Rolling its digits redrew them on every
                    // frame of the roll: a third of a processor core for as long as a session lasted.
                    Text(timestamp(model.elapsed))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    PulsingDot(color: model.phase == .recording ? .systemRed : .systemOrange,
                               pulsing: model.phase == .recording, diameter: 7)
                }
                .transition(.opacity)
            }
        }
        .animation(Motion.quick, value: active)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("Live"))
        .accessibilityValue(active ? timestamp(model.elapsed) : "")
    }
}

private struct FilesRow: View {
    let model: AppModel
    let selected: Bool
    var body: some View {
        let pending = model.queue.filter { $0.status == .waiting || $0.status == .processing }.count
        HStack(spacing: 8) {
            PageIcon(name: "tray.and.arrow.down", selected: selected)
            Text(L("Files"))
            Spacer(minLength: 4)
            if let current = model.queue.first(where: { $0.status == .processing }) {
                ProgressView(value: current.progress)
                    .progressViewStyle(.circular)
                    .controlSize(.mini)
                    .animation(Motion.content, value: current.progress)
                    .transition(.opacity)
            }
            if pending > 0 {
                Text(String(pending))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
        }
        .animation(Motion.quick, value: model.queue.contains { $0.status == .processing })
        .animation(Motion.quick, value: pending)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("Files"))
        .accessibilityValue(pending > 0 ? L("%@ waiting", String(pending)) : "")
    }
}

/// One transcript in the sidebar: its title, and its length or the mark of what went wrong. The day is the header's and the rest
/// is the page's. It keeps only what it shows and compares by that, so the words a running session adds to its
/// transcript do not redraw the row.
private struct RecordRow: View, Equatable {
    let title: String
    let createdAt: Date
    let duration: Int
    let status: RecordStatus
    let kind: RecordGroup.Kind
    let isLive: Bool
    let hovering: Bool

    init(record: TranscriptRecord, kind: RecordGroup.Kind, isLive: Bool, hovering: Bool) {
        title = record.title; createdAt = record.createdAt; status = record.status
        // The Live row's clock already counts a running session.
        duration = isLive ? 0 : Int(record.duration)
        self.kind = kind; self.isLive = isLive; self.hovering = hovering
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            trailing
                // The commands' button takes this place while the pointer is on the row.
                .opacity(hovering ? 0 : 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(detail)
    }

    @ViewBuilder private var trailing: some View {
        if status == .interrupted || status == .failed {
            // Round and red means recording, in the Live row; a failure is a triangle on its own wash.
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color(nsColor: status == .failed ? .systemRed : .systemOrange))
                .help(status.title)
        } else if duration > 0 {
            Text(durationText(Double(duration)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
        }
    }

    private var detail: String {
        let locale = InterfaceLanguage.current.locale
        let date: String = switch kind {
        case .today, .yesterday: createdAt.formatted(.dateTime.hour().minute().locale(locale))
        case .week: createdAt.formatted(.dateTime.weekday(.wide).locale(locale))
        case .month, .earlier: createdAt.formatted(.dateTime.month(.abbreviated).day().locale(locale))
        }
        var parts = [date]
        if duration > 0 { parts.append(durationText(Double(duration))) }
        if status == .interrupted || status == .failed { parts.insert(status.title, at: 0) }
        return parts.joined(separator: ", ")
    }
}

/// Transcripts grouped the way Notes groups notes: today, yesterday, the past week and month, then by month.
struct RecordGroup: Identifiable {
    enum Kind: Hashable { case today, yesterday, week, month, earlier(Date) }
    let kind: Kind
    var records: [TranscriptRecord]
    var id: Kind { kind }

    var title: String {
        switch kind {
        case .today: L("Today")
        case .yesterday: L("Yesterday")
        case .week: L("Previous 7 Days")
        case .month: L("Previous 30 Days")
        case .earlier(let month): month.formatted(.dateTime.year().month(.wide).locale(InterfaceLanguage.current.locale))
        }
    }

    static func make(_ records: [TranscriptRecord], now: Date = .now, calendar: Calendar = .current) -> [RecordGroup] {
        let today = calendar.startOfDay(for: now)
        var groups: [RecordGroup] = []
        for record in records {
            let day = calendar.startOfDay(for: record.createdAt)
            let age = calendar.dateComponents([.day], from: day, to: today).day ?? 0
            let kind: Kind = switch age {
            case ...0: .today
            case 1: .yesterday
            case 2..<7: .week
            case 7..<30: .month
            default: .earlier(calendar.dateInterval(of: .month, for: day)?.start ?? day)
            }
            if groups.last?.kind == kind { groups[groups.count - 1].records.append(record) }
            else { groups.append(RecordGroup(kind: kind, records: [record])) }
        }
        return groups
    }
}
