import SwiftUI
import UniformTypeIdentifiers
import AltranscribeCore

/// The Settings window holds what is set up once: the app's language and look, its folders, the models on this
/// Mac and the keys of online services. Choices about a session live in the main window's inspector.
struct SettingsView: View {
    @Bindable var model: AppModel

    var body: some View {
        TabView(selection: $model.settingsPage) {
            Tab(L("General"), systemImage: "gearshape", value: SettingsPage.general) {
                GeneralSettings(model: model)
            }
            Tab(L("Speech"), systemImage: "waveform", value: SettingsPage.speech) {
                SpeechSettings(model: model)
            }
            Tab(L("Text"), systemImage: "translate", value: SettingsPage.text) {
                TextSettings(model: model)
            }
        }
        .tint(Color.ink)
        .frame(width: 560)
        .modifier(ErrorAlert(model: model))
        .onChange(of: model.settings) { _, _ in model.saveSettings() }
    }
}

/// While a session runs, the engines and services it uses stay as they are.
private struct LockedNotice: View {
    var body: some View {
        Section {
            Label(L("Stop the session to change these settings."), systemImage: "lock.fill")
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - General

private struct GeneralSettings: View {
    @Bindable var model: AppModel
    @AppStorage("interfaceLanguage") private var language = "system"
    @AppStorage("appearance") private var appearance = "system"

    var body: some View {
        Form {
            Section {
                Picker(L("Language"), selection: $language) {
                    Text(L("System")).tag("system")
                    Text("简体中文").tag("zh-Hans")
                    Text("English").tag("en")
                }
                Picker(L("Appearance"), selection: $appearance) {
                    Text(L("System")).tag("system")
                    Text(L("Light")).tag("light")
                    Text(L("Dark")).tag("dark")
                }
            }
            Section {
                LabeledContent(L("Recordings")) {
                    Menu {
                        Button(L("Choose Folder…")) { model.chooseRecordingFolder() }
                            .disabled(model.busy)
                        Button(L("Show in Finder")) { reveal(model.recordingFolder) }
                        Divider()
                        Button(L("Use Default Folder")) { model.settings.recordingDirectory = nil }
                            .disabled(model.busy || model.settings.recordingDirectory == nil)
                    } label: {
                        Label(FileManager.default.displayName(atPath: model.recordingFolder.path), systemImage: "folder")
                    }
                    .fixedSize()
                    .help(model.recordingFolder.path)
                }
                LabeledContent(L("Transcripts")) {
                    Button(L("Show in Finder")) {
                        do { try model.paths.prepare(); NSWorkspace.shared.open(model.paths.root) }
                        catch { model.error = LocalizedText(error: error) }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func reveal(_ folder: URL) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        } catch { model.error = LocalizedText(error: error) }
    }
}

// MARK: - Speech

/// Every engine with what it needs before it can be used: models to download, or a key. The engine in use,
/// or the one the main window asked about, starts open.
private struct SpeechSettings: View {
    @Bindable var model: AppModel
    @State private var expanded: Set<SpeechProvider> = []
    @State private var keys: [String: Bool] = [:]
    @State private var deletion: ModelDeletion?

    private struct ModelDeletion: Identifiable {
        let url: URL
        let engine: SpeechProvider
        var id: String { url.path }
    }

    var body: some View {
        Form {
            if model.busy { LockedNotice() }
            Section(L("On This Mac")) {
                engine(.nemotron) {
                    ForEach(NemotronModel.catalog) { item in
                        ModelRow(title: item.shortTitle, fact: Localization.byteCount(item.bytes), card: item.modelCard,
                                 state: state(id: item.id, installed: installed(item)), model: model,
                                 download: { model.download(item) },
                                 delete: { deletion = ModelDeletion(url: item.directory(in: model.paths.models), engine: .nemotron) })
                    }
                }
                engine(.fluidAudio) {
                    ForEach(FluidAudioModel.allCases) { item in
                        ModelRow(title: item.shortTitle, fact: item.languages, card: item.modelCard,
                                 state: state(id: item.id, installed: installed(item)), model: model,
                                 download: { model.download(item) },
                                 delete: { deletion = ModelDeletion(url: item.directory(in: model.paths.models), engine: .fluidAudio) })
                    }
                }
                engine(.whisper) {
                    ForEach(WhisperModel.catalog) { item in
                        ModelRow(title: item.title, fact: Localization.byteCount(item.bytes), card: nil,
                                 state: state(id: item.id, installed: installed(item)), model: model,
                                 download: { model.download(item) },
                                 delete: { deletion = ModelDeletion(url: model.paths.models.appendingPathComponent(item.filename), engine: .whisper) })
                    }
                    Toggle(L("Use GPU"), isOn: $model.settings.useGPU)
                        .padding(.top, 8)
                    Button(L("Choose Model File…"), action: chooseWhisperFile)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                engine(.cohere) {
                    ModelRow(title: CohereModel.title,
                             fact: Localization.byteCount(CohereModel.pinned.bytes), card: CohereModel.modelCard,
                             state: state(id: CohereModel.id, installed: cohereInstalled), model: model,
                             download: { model.downloadCohere() },
                             delete: { deletion = ModelDeletion(url: CohereModel.pinned.directory(in: model.paths.models), engine: .cohere) })
                }
            }
            Section(L("Online")) {
                engine(.compatible) {
                    APIKeyRow(endpoint: model.settings.speechEndpoint(for: .compatible))
                        .id(model.settings.speechEndpoint(for: .compatible))
                    DisclosureGroup(L("Advanced")) {
                        SettingsTextField(L("Server"), text: Binding(
                            get: { model.settings.speechBaseURL == TextService.openAIAddress ? "" : model.settings.speechBaseURL },
                            set: { value in
                                let address = value.trimmingCharacters(in: .whitespacesAndNewlines)
                                model.settings.speechBaseURL = address.isEmpty ? TextService.openAIAddress : address
                            }), prompt: TextService.openAIAddress)
                        SettingsTextField(L("Custom Model"), text: Binding(
                            get: { model.settings.speechModelOverride ?? "" },
                            set: { model.settings.speechModelOverride = $0.isEmpty ? nil : $0 }), prompt: L("None"))
                    }
                }
                engine(.gemini) {
                    APIKeyRow(endpoint: model.settings.speechEndpoint(for: .gemini))
                }
            }
        }
        .formStyle(.grouped)
        .disabled(model.busy)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // A download belongs to the app, independent of the session locking these settings.
            if let title = model.downloadingModelTitle {
                HStack(spacing: 10) {
                    if let progress = model.downloadProgress {
                        ProgressView(value: progress).progressViewStyle(.circular).controlSize(.small)
                    } else { ProgressView().controlSize(.small) }
                    Text(title).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button(L("Stop Download"), action: model.cancelDownload)
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
                .background(.bar)
            }
        }
        .frame(height: 560)
        .animation(Motion.quick, value: model.downloadID)
        .animation(Motion.quick, value: model.modelRevision)
        .onAppear { open(model.settingsFocus ?? model.settings.speechProvider) }
        .onChange(of: model.settingsFocus) { _, engine in if let engine { open(engine) } }
        .task {
            await refreshKeys()
            for await _ in NotificationCenter.default.notifications(named: KeychainStore.changed) { await refreshKeys() }
        }
        .confirmationDialog(L("Delete this model?"), isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
                            presenting: deletion) { item in
            Button(L("Delete"), role: .destructive) { model.deleteModel(at: item.url, of: item.engine) }
        }
    }

    /// One engine's group. Its label says whether the engine can be used.
    private func engine<Content: View>(_ engine: SpeechProvider, @ViewBuilder content: () -> Content) -> some View {
        let rows = content()
        return DisclosureGroup(isExpanded: Binding(get: { expanded.contains(engine) }, set: { open in
            if open { expanded.insert(engine) } else { expanded.remove(engine) }
        })) {
            // The engine's rows start where its name does, not under the disclosure arrow.
            Group { rows }.padding(.leading, 12)
        } label: {
            HStack(spacing: 8) {
                Text(engine.title)
                Spacer(minLength: 8)
                if usable(engine) {
                    // In the same column as the models' marks below it.
                    Image(systemName: "checkmark")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28)
                        .accessibilityLabel(L("Ready"))
                }
            }
        }
    }

    private func open(_ engine: SpeechProvider) {
        if engine != .appleSpeech { expanded.insert(engine) }
        model.settingsFocus = nil
    }

    private func usable(_ engine: SpeechProvider) -> Bool {
        _ = model.modelRevision
        let models = model.paths.models
        switch engine {
        case .nemotron: return NemotronModel.catalog.contains { $0.isInstalled(in: models) }
        case .fluidAudio: return FluidAudioModel.allCases.contains { $0.isInstalled(in: models) }
        case .whisper: return WhisperModel.catalog.contains { installed($0) } || FileManager.default.fileExists(atPath: model.settings.modelPath)
        case .cohere: return cohereInstalled
        case .appleSpeech: return true
        case .compatible, .gemini:
            let endpoint = model.settings.speechEndpoint(for: engine)
            return (try? APIEndpoint(endpoint).isLoopback) == true || keys[endpoint] == true
                || (engine == .compatible && model.settings.speechKeyOptional)
        }
    }

    private func refreshKeys() async {
        var found: [String: Bool] = [:]
        for engine in SpeechProvider.online {
            let endpoint = model.settings.speechEndpoint(for: engine)
            found[endpoint] = (try? await model.serviceKeys.contains(endpoint)) ?? false
        }
        keys = found
    }

    private func state(id: String, installed: Bool) -> ModelRow.State {
        if model.downloadID == id { return .downloading(model.downloadProgress) }
        return installed ? .installed : .available
    }
    private func installed(_ item: WhisperModel) -> Bool {
        _ = model.modelRevision
        return FileManager.default.fileExists(atPath: model.paths.models.appendingPathComponent(item.filename).path)
    }
    private func installed(_ item: NemotronModel) -> Bool {
        _ = model.modelRevision
        return item.isInstalled(in: model.paths.models)
    }
    private func installed(_ item: FluidAudioModel) -> Bool {
        _ = model.modelRevision
        return item.isInstalled(in: model.paths.models)
    }
    private var cohereInstalled: Bool {
        _ = model.modelRevision
        return CohereModel.pinned.isInstalled(in: model.paths.models)
    }
    private func chooseWhisperFile() {
        let panel = NSOpenPanel()
        panel.title = L("Choose Model File…")
        panel.prompt = L("Choose")
        panel.allowedContentTypes = [.data]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            model.settings.modelPath = url.path
            model.modelRevision += 1
        }
    }
}

/// One downloadable model: its name, one fact about it, and a fixed place on the right for its state, so a
/// download, its progress and the installed mark appear in the same spot. The model card and Delete appear
/// on hover and in the row's menu.
private struct ModelRow: View {
    enum State: Equatable { case available, downloading(Double?), installed }
    let title: String
    let fact: String
    let card: URL?
    let state: State
    let model: AppModel
    let download: () -> Void
    let delete: () -> Void
    @SwiftUI.State private var hovering = false
    @SwiftUI.State private var initiallyInstalled: Bool

    init(title: String, fact: String, card: URL?, state: State, model: AppModel,
         download: @escaping () -> Void, delete: @escaping () -> Void) {
        self.title = title; self.fact = fact; self.card = card; self.state = state; self.model = model
        self.download = download; self.delete = delete
        _initiallyInstalled = SwiftUI.State(initialValue: state == .installed)
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(fact).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            HStack(spacing: 4) {
                slot {
                    if let card {
                        Link(destination: card) { Image(systemName: "info.circle") }
                            .help(L("Model Card & License"))
                            .accessibilityLabel(L("Model Card & License"))
                            .opacity(hovering ? 1 : 0)
                            .allowsHitTesting(hovering)
                    }
                }
                slot {
                    switch state {
                    case .downloading(let fraction):
                        if let fraction { ProgressView(value: fraction).progressViewStyle(.circular).controlSize(.small) }
                        else { ProgressView().controlSize(.small) }
                    case .installed:
                        Button(role: .destructive, action: delete) { Image(systemName: "trash") }
                            .help(L("Delete Model…"))
                            .accessibilityLabel(L("Delete Model…"))
                            .opacity(hovering ? 1 : 0)
                            .allowsHitTesting(hovering)
                    case .available:
                        EmptyView()
                    }
                }
                slot {
                    switch state {
                    case .available:
                        Button(action: download) { Image(systemName: "arrow.down.circle") }
                            .foregroundStyle(.primary)
                            .help(L("Download"))
                            .accessibilityLabel(L("Download"))
                            .disabled(model.downloadID != nil)
                    case .downloading:
                        if !model.busy {
                            Button(action: model.cancelDownload) { Image(systemName: "stop.circle") }
                                .help(L("Stop"))
                                .accessibilityLabel(L("Stop"))
                        }
                    case .installed:
                        DrawnCheckmark(animated: !initiallyInstalled)
                            .foregroundStyle(.tint)
                            .accessibilityLabel(L("Installed"))
                    }
                }
            }
            .font(.title3)
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 2)
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .contextMenu {
            if let card { Link(L("Model Card & License"), destination: card) }
            if state == .installed { Button(L("Delete Model…"), role: .destructive, action: delete) }
        }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.quick, value: state)
    }

    private func slot<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content().frame(width: 28, height: 28)
    }
}

// MARK: - Text

/// The service that translates and summarizes, its model and its key.
private struct TextSettings: View {
    @Bindable var model: AppModel
    @State private var fetched: [String] = []
    @State private var loading = false
    @State private var failure: LocalizedText?
    /// The latest request for the model list; only its answer is shown.
    @State private var request = 0

    var body: some View {
        let service = model.settings.textService
        Form {
            if model.busy { LockedNotice() }
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Picker(L("Service"), selection: Binding(get: { service }, set: { choose($0) })) {
                        Section(L("On This Mac")) { ForEach(TextService.onThisMac) { Text($0.title).tag($0) } }
                        Section(L("Online")) { ForEach(TextService.online) { Text($0.title).tag($0) } }
                        Divider()
                        Text(TextService.custom.title).tag(TextService.custom)
                    }
                    if service == .appleIntelligence, let issue = NativeAppleText.availabilityIssue {
                        Text(issue.text).font(.caption).foregroundStyle(.orange)
                    }
                }
                if service != .appleIntelligence {
                    if service == .custom {
                        SettingsTextField(L("Server"), text: Binding(
                            get: { model.settings.textBaseURL },
                            set: { address in
                                model.settings.switchTextService(baseURL: address)
                                invalidateModels()
                            }), prompt: "https://example.com/v1")
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent(L("Model")) {
                            // The picker's arrows line up with the Service picker's above it.
                            HStack(spacing: 8) {
                                ZStack {
                                    if loading {
                                        ProgressView().controlSize(.small).transition(.opacity)
                                    } else {
                                        Button { fetch() } label: { Image(systemName: "arrow.clockwise") }
                                            .buttonStyle(.borderless)
                                            .help(L("Refresh Models"))
                                            .accessibilityLabel(L("Refresh Models"))
                                            .transition(.opacity)
                                    }
                                }
                                .frame(width: 20)
                                modelPicker
                            }
                        }
                        if let failure {
                            Text(failure.text).font(.caption).foregroundStyle(.orange).transition(.opacity)
                        }
                    }
                    if service.takesKey, (try? APIEndpoint(model.settings.textEndpoint)) != nil {
                        APIKeyRow(endpoint: model.settings.textEndpoint).id(model.settings.textEndpoint)
                    }
                }
                // Shown for every text service: the switch also reaches a speech server of one's own.
                DisclosureGroup(L("Advanced")) {
                    if service != .appleIntelligence {
                        SettingsTextField(L("Custom Model"), text: Binding(
                            get: { model.settings.textModelOverride ?? "" },
                            set: { model.settings.textModelOverride = $0.isEmpty ? nil : $0 }), prompt: L("None"))
                    }
                    if service == .anthropic {
                        SettingsTextField(L("Workspace ID"), text: Binding(
                            get: { model.settings.anthropicWorkspaceID ?? "" },
                            set: { model.settings.anthropicWorkspaceID = $0.isEmpty ? nil : $0 }), prompt: "wrkspc_…")
                    }
                    Toggle(L("Allow HTTP to Tailscale IPs"), isOn: Binding(
                        get: { model.settings.allowsTailscaleHTTP == true },
                        set: { model.settings.allowsTailscaleHTTP = $0 ? true : nil }))
                }
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(model.busy)
        .animation(Motion.content, value: service)
        .animation(Motion.quick, value: loading)
        .animation(Motion.quick, value: failure)
        // The list is asked for whenever the service or its address changes, and again when a key is saved. An
        // address being typed is asked about once the typing pauses.
        .task(id: model.settings.textEndpoint + service.rawValue + String(model.settings.allowsTailscaleHTTP == true)) {
            // Another service or address: what was listed, or is still on its way, belongs to the one before.
            invalidateModels()
            if service == .custom {
                try? await Task.sleep(for: .milliseconds(700))
                guard !Task.isCancelled else { return }
            }
            fetch()
            for await _ in NotificationCenter.default.notifications(named: KeychainStore.changed) { fetch() }
        }
    }

    private var modelPicker: some View {
        let settings = model.settings
        let current = settings.effectiveTextModel
        let options = settings.textModelPresets + fetched.filter { !settings.textModelPresets.contains($0) }
        return Picker(L("Model"), selection: Binding(get: { current }, set: { value in
            model.settings.textModel = value
            model.settings.textModelOverride = nil
        })) {
            if current.isEmpty { Text(L("Choose…")).tag("") }
            else if !options.contains(current) { Text(current).tag(current) }
            ForEach(options, id: \.self) { Text($0).tag($0) }
        }
        .labelsHidden()
        .fixedSize()
    }

    private func choose(_ service: TextService) {
        model.settings.switchTextService(to: service)
        invalidateModels()
    }

    private func invalidateModels() {
        request += 1; fetched = []; failure = nil; loading = false
    }

    /// Lists the service's models. A service without a saved key is not asked; a failure is said under the row.
    /// A new request replaces one still on its way, so the list always belongs to the service shown.
    private func fetch() {
        let settings = model.settings
        request += 1
        let current = request
        guard settings.textService != .appleIntelligence else { loading = false; failure = nil; return }
        let endpoint = settings.textEndpoint
        let address: APIEndpoint
        do { address = try APIEndpoint(endpoint) } catch {
            // An address not yet typed is not wrong; any other says what to change.
            loading = false
            failure = endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : LocalizedText(error: error)
            return
        }
        let provider = settings.textProvider
        let workspace = settings.anthropicWorkspaceID
        loading = true
        Task {
            defer { if current == request { loading = false } }
            do {
                let key = try await model.serviceKeys.read(endpoint)
                // A server of one's own may want no key; the other services are asked once one is saved.
                let keyless = provider == .compatible && address.base.host?.lowercased() != "api.openai.com"
                guard !key.isEmpty || address.isLoopback || keyless else { if current == request { failure = nil }; return }
                guard current == request else { return }
                let models = try await model.api.models(endpoint: endpoint, provider: provider, key: key, workspace: workspace)
                guard current == request else { return }
                fetched = models; failure = nil
            } catch is CancellationError {
            } catch {
                guard current == request else { return }
                failure = LocalizedText(error: error)
            }
        }
    }
}

// MARK: - Shared rows

/// A labelled row with a visible, bordered field, so the prompt reads as a placeholder and never as the row's title.
struct SettingsTextField: View {
    let title: String
    @Binding var text: String
    var prompt: String

    init(_ title: String, text: Binding<String>, prompt: String) {
        self.title = title; _text = text; self.prompt = prompt
    }

    var body: some View {
        // A row of its own rather than LabeledContent, which sets the title on the field's first baseline and so
        // a few points above the middle of the bordered field.
        HStack(spacing: 12) {
            Text(title)
            Spacer(minLength: 8)
            TextField(title, text: $text, prompt: Text(prompt))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: 300)
        }
    }
}

/// One service's API key. A saved key is never shown again: the row says it is there and offers to remove it.
struct APIKeyRow: View {
    let endpoint: String
    @State private var key = ""
    @State private var saved: Bool?
    @State private var working = false
    @State private var failure: LocalizedText?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Text(L("API Key"))
                Spacer(minLength: 8)
                ZStack(alignment: .trailing) {
                    if saved == true {
                        HStack(spacing: 8) {
                            Text("••••••••").foregroundStyle(.secondary).accessibilityLabel(L("Saved"))
                            Button(L("Remove")) { update("") }
                        }
                        .transition(.swap)
                    } else if saved == false {
                        HStack(spacing: 8) {
                            SecureField(L("API Key"), text: $key, prompt: Text(L("Paste Key")))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: 220)
                                .onSubmit(save)
                            Button(L("Save"), action: save)
                                .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        .transition(.swap)
                    }
                }
            }
            .disabled(working)
            if let failure {
                Text(failure.text).font(.caption).foregroundStyle(.orange)
            }
        }
        .animation(Motion.quick, value: saved)
        .task(id: endpoint) {
            do { saved = try await KeychainStore.contains(endpoint: endpoint) }
            catch is CancellationError { }
            catch { saved = false; failure = LocalizedText(error: error) }
        }
    }

    private func save() {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        update(value)
    }
    private func update(_ value: String) {
        guard !working else { return }
        working = true
        Task {
            defer { working = false }
            do {
                try await KeychainStore.save(value, endpoint: endpoint)
                key = ""; saved = !value.isEmpty; failure = nil
            } catch { failure = LocalizedText(error: error) }
        }
    }
}
