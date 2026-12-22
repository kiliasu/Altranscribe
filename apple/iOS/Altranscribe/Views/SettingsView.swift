import SwiftUI
import AltranscribeCore

/// The app's settings: the speech model and the LLM, the two parts everything rests on, each a page where one service
/// is chosen and only that service's key and models follow; then Advanced, and the app with its version. Edits apply as they are
/// made; what one session uses — its languages, summary, recording — is chosen from the language menu.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink { SpeechModelSettings() } label: {
                        LabeledContent(T("Speech Model"), value: speechServiceName(model.settings.speechProvider))
                    }
                    NavigationLink { LLMSettings() } label: {
                        LabeledContent(T("LLM"), value: LLMChoice(model.settings).name)
                    }
                }
                Section {
                    NavigationLink(L("Advanced")) { AdvancedSettings() }
                }
                Section { AppRow() }
            }
            .navigationTitle(T("Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { dismiss() }.keyboardShortcut(.cancelAction) }
            }
        }
        // One size for every page, the way a form sheet keeps it, so a page pushed in never makes it jump.
        .presentationSizing(.form)
        .modifier(AlertPresenter(model: model))
    }
}

/// The app and its version, read as one: the icon beside the two lines, above them when the text is too large for that.
private struct AppRow: View {
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.x12) { AppMark(size: Size.rowMark); words }
            VStack(alignment: .leading, spacing: Space.x12) { AppMark(size: Size.rowMark); words }
        }
        .accessibilityElement(children: .combine)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: Space.x4) {
            // One word: at the largest sizes a narrow row takes it smaller rather than cut in two.
            Text(AppIdentity.name).font(.headline).lineLimit(1).minimumScaleFactor(0.5)
            Text(T("Version %@", AppIdentity.version)).font(.subheadline).foregroundStyle(.secondary)
        }
    }
}

/// A speech model by the service that runs it.
func speechServiceName(_ provider: SpeechProvider) -> String {
    provider == .appleSpeech ? L("Apple Speech") : KeyService.of(speech: provider)?.title ?? KeyService.openAI.title
}

/// The speech model: OpenAI, Gemini or Apple Speech, and under it what only the one chosen is set with — a service's
/// key and its models for live sessions, live translation and files; Apple Speech's languages.
private struct SpeechModelSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Section {
                Picker(T("Speech Model"), selection: engine) {
                    ForEach(model.speechEngines, id: \.self) { Text(speechServiceName($0)).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Section {
                switch model.settings.speechProvider {
                case .appleSpeech:
                    NavigationLink(T("Languages")) { AppleSpeechSettings() }
                case .gemini:
                    APIKeyField(target: .service(.gemini))
                    Picker(T("Live Transcription"), selection: geminiLiveModel(direct: false)) {
                        ForEach(model.settings.liveSpeechModelChoices(direct: false), id: \.self) { Text(modelName($0)).tag($0) }
                    }
                    .modifier(ModelRow())
                    Picker(T("Live Translation"), selection: geminiLiveModel(direct: true)) {
                        ForEach(model.settings.liveSpeechModelChoices(direct: true), id: \.self) { Text(modelName($0)).tag($0) }
                    }
                    .modifier(ModelRow())
                    Picker(T("File Transcription"), selection: geminiFileModel) {
                        ForEach(GeminiSpeechModels.file, id: \.self) { Text(modelName($0)).tag($0) }
                    }
                    .modifier(ModelRow())
                    RemoveKeyButton(service: .gemini)
                default:
                    APIKeyField(target: .service(.openAI))
                    // One model each: said, not offered.
                    LabeledContent(T("Live Transcription"), value: modelName(model.settings.liveSpeechModel(direct: false)))
                    LabeledContent(T("Live Translation"), value: modelName(model.settings.liveSpeechModel(direct: true)))
                    Picker(T("File Transcription"), selection: openAIFileModel) {
                        ForEach(OpenAITranscriptionModel.allCases) { Text(modelName($0.rawValue)).tag($0.rawValue) }
                    }
                    .modifier(ModelRow())
                    RemoveKeyButton(service: .openAI)
                }
            }
        }
        .navigationTitle(T("Speech Model"))
        .navigationBarTitleDisplayMode(.inline)
    }


    /// The group below changes in place with the service.
    private var engine: Binding<SpeechProvider> {
        Binding { model.settings.speechProvider } set: { model.chooseEngine($0) }.animation(.smooth(duration: 0.25))
    }

    /// Gemini's model for live sessions, or for live translation; the first is the default and is not written down.
    private func geminiLiveModel(direct: Bool) -> Binding<String> {
        Binding { model.settings.liveSpeechModel(direct: direct) } set: { id in
            let first = (direct ? GeminiSpeechModels.liveTranslation : GeminiSpeechModels.liveTranscription)[0]
            if direct { model.settings.geminiLiveTranslationModel = id == first ? nil : id } else {
                model.settings.geminiLiveModel = id == first ? nil : id
            }
        }
    }

    /// The model Gemini transcribes files with; the first is the default and is not written down.
    private var geminiFileModel: Binding<String> {
        Binding { model.settings.effectiveGeminiSpeechModel } set: { id in
            model.settings.geminiFileModel = id == GeminiSpeechModels.file[0] ? nil : id
        }
    }

    /// The model OpenAI transcribes files, and a live session's missing stretches, with.
    private var openAIFileModel: Binding<String> {
        Binding {
            OpenAITranscriptionModel(rawValue: model.settings.speechModel)?.rawValue ?? OpenAITranscriptionModel.transcribe.rawValue
        } set: { model.settings.speechModel = $0 }
    }
}

/// The LLM, which translates lines and writes summaries and titles: a service's, a server of one's own, or — last and
/// on its own — Apple Intelligence, on the device. Under it, only what the one chosen is set with.
private struct LLMSettings: View {
    @Environment(AppModel.self) private var model
    /// The models the service lists that write text, once asked, after the app's own.
    @State private var listed: [String] = []

    var body: some View {
        let chosen = LLMChoice(model.settings)
        Form {
            Section {
                Picker(T("LLM"), selection: choice(among: .online)) {
                    ForEach(KeyService.allCases) { Text(verbatim: $0.title).tag(LLMChoice?.some(.service($0))) }
                    Text(L("Custom Server")).tag(LLMChoice?.some(.custom))
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            // Offered where the device has it, last and on its own; still shown while chosen, so the choice never
            // stands empty.
            if model.offersAppleIntelligence || chosen == .apple {
                Section(T("Experimental")) {
                    Picker(T("LLM"), selection: choice(among: .onDevice)) {
                        Text(L("Apple Intelligence")).tag(LLMChoice?.some(.apple))
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            }
            switch chosen {
            case .service(let service):
                Section {
                    // A field of each service's own: what is typed under one is saved, as it goes, to that one.
                    APIKeyField(target: .service(service)).id(service)
                    Picker(L("Model"), selection: textModel) {
                        ForEach(models(of: service), id: \.self) { Text($0).tag($0) }
                    }
                    .modifier(ModelRow())
                    RemoveKeyButton(service: service)
                }
            case .custom:
                Section { CustomServerFields() }
            case .apple:
                EmptyView()
            }
        }
        .navigationTitle(T("LLM"))
        .navigationBarTitleDisplayMode(.inline)
        // Asked again for another service, and whenever a key is saved or removed.
        .task(id: chosen) {
            listed = []
            guard case .service(let service) = chosen else { return }
            // Listened for from the start, so a key saved while the first answer is on its way asks again.
            var changes = NotificationCenter.default.notifications(named: KeychainStore.changed).makeAsyncIterator()
            await list(service)
            while await changes.next() != nil { await list(service) }
        }
    }

    /// The service's list, unless another service was chosen while it was on its way.
    private func list(_ service: KeyService) async {
        let names = await model.serviceTextModels(of: service)
        if !Task.isCancelled { listed = names }
    }

    /// The app's models for the service, the ones it lists after them, and the one in use kept when it is neither.
    private func models(of service: KeyService) -> [String] {
        let current = model.settings.effectiveTextModel
        let all = service.textModels + listed.filter { !service.textModels.contains($0) }
        return current.isEmpty || all.contains(current) ? all : all + [current]
    }

    private var textModel: Binding<String> {
        Binding { model.settings.effectiveTextModel } set: { id in
            UserDefaults.standard.set(true, forKey: AppModel.textModelChosenKey)
            model.settings.textModel = id
            model.settings.textModelOverride = nil
        }
    }

    /// The two groups the choice is made in: the services and a server of one's own, and Apple Intelligence.
    private enum Group { case online, onDevice }

    /// One group's part of the choice: the one chosen when it is in the group, and nothing checked when it is in the
    /// other. The group below changes in place with it; a choice made here is never again followed by the keys.
    private func choice(among group: Group) -> Binding<LLMChoice?> {
        Binding {
            let chosen = LLMChoice(model.settings)
            return (chosen == .apple) == (group == .onDevice) ? chosen : nil
        } set: { choice in
            guard let choice else { return }
            UserDefaults.standard.set(true, forKey: AppModel.textModelChosenKey)
            switch choice {
            case .service(let service): model.settings.switchTextService(to: service.textService)
            case .custom: model.settings.switchTextService(to: .custom)
            case .apple: model.settings.switchTextService(to: .appleIntelligence)
            }
            Task { await model.refreshKeys() }
        }
        .animation(.smooth(duration: 0.25))
    }
}

/// The last row of a service's group once its key is saved, on either page: Remove, after asking.
private struct RemoveKeyButton: View {
    @Environment(AppModel.self) private var model
    let service: KeyService
    @State private var removing = false

    var body: some View {
        if model.hasKey(service) {
            Button(T("Remove API Key"), role: .destructive) { removing = true }
                .confirmationDialog(T("Remove the %@ API key?", service.title), isPresented: $removing, titleVisibility: .visible) {
                    Button(L("Remove"), role: .destructive) { Task { await model.removeKey(for: service) } }
                    Button(L("Cancel"), role: .cancel) {}
                }
        }
    }
}

/// A server of one's own that speaks OpenAI's API: where it is, the model it runs, and a key if it asks for one.
private struct CustomServerFields: View {
    @Environment(AppModel.self) private var model
    @State private var removing = false
    /// The address as typed; it becomes the server's once it is a whole address the app may use.
    @State private var address = ""
    @FocusState private var editing: Bool
    /// The models the server lists, once asked; nil while it can't be, and the model is typed.
    @State private var listed: [String]?
    @FocusState private var typingModel: Bool

    var body: some View {
        @Bindable var model = model
        TextField(T("Server Address"), text: $address, prompt: Text(verbatim: "https://example.com/v1"))
            .keyboardType(.URL)
            .textContentType(.URL)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .focused($editing)
            .submitLabel(.done)
            .onSubmit(commit)
            .onChange(of: editing) { _, now in if !now { commit() } }
            // Taken as it is typed once it is a whole address the app may use, so the key below opens at once.
            .onChange(of: address) { _, typed in
                let completed = APIEndpoint.completed(typed)
                if !completed.isEmpty, (try? APIEndpoint(completed)) != nil { model.settings.textBaseURL = completed }
            }
            .onAppear { address = model.settings.textBaseURL }
            .onDisappear(perform: commit)
            // The server's models, asked for again for another address and whenever a key is saved or removed.
            .task(id: model.settings.textBaseURL) {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                var changes = NotificationCenter.default.notifications(named: KeychainStore.changed).makeAsyncIterator()
                await list()
                while await changes.next() != nil { await list() }
            }
            // The key is kept under the address: another address has its own, or none.
            .task(id: model.settings.textBaseURL) {
                try? await Task.sleep(for: .milliseconds(400))
                if !Task.isCancelled { await model.refreshKeys() }
            }
        // A name being typed stays a field until it is left, whatever the server says meanwhile.
        if let listed, !typingModel {
            Picker(L("Model"), selection: $model.settings.textModel) {
                ForEach(choices(listed), id: \.self) { Text($0).tag($0) }
            }
            .modifier(ModelRow())
        } else {
            // Titled like the menu it stands in for, the name typed on the trailing side.
            LabeledContent(L("Model")) {
                TextField(L("Model"), text: $model.settings.textModel, prompt: Text(verbatim: "llama3.2"))
                    .multilineTextAlignment(.trailing)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($typingModel)
            }
        }
        // Kept under the server's address, so the address comes first. A server may want no key at all.
        APIKeyField(target: .custom)
            .disabled(model.customAddress.isEmpty)
        if model.customKeySaved {
            Button(T("Remove API Key"), role: .destructive) { removing = true }
                .confirmationDialog(T("Remove the API key?"), isPresented: $removing, titleVisibility: .visible) {
                    Button(L("Remove"), role: .destructive) { Task { await model.saveCustomKey("") } }
                    Button(L("Cancel"), role: .cancel) {}
                }
        }
    }

    /// Asks the server for its models, unless the address changed while it was on its way. A server with models and
    /// none chosen yet: its first.
    private func list() async {
        let names = await model.customServerModels()
        guard !Task.isCancelled else { return }
        listed = names
        if let first = names?.first, !typingModel, model.settings.textModel.trimmingCharacters(in: .whitespaces).isEmpty {
            model.settings.textModel = first
        }
    }

    /// The server's models, with the one chosen kept among them when the server no longer lists it.
    private func choices(_ listed: [String]) -> [String] {
        let current = model.settings.textModel
        return current.isEmpty || listed.contains(current) ? listed : [current] + listed
    }

    /// Takes the address when it can be used — https, or http on a local network or Tailscale — and otherwise says
    /// why and puts back the one before.
    private func commit() {
        // Gone because another text model was chosen: its address is that model's now.
        guard model.settings.textService == .custom else { return }
        // A server named without a path gets the one OpenAI-compatible servers answer at, shown as it is kept.
        let typed = APIEndpoint.completed(address)
        guard typed != model.settings.textBaseURL else { address = typed; return }
        if !typed.isEmpty {
            do { _ = try APIEndpoint(typed) } catch {
                model.alert = .problem(LocalizedText(error: error))
                address = model.settings.textBaseURL
                return
            }
        }
        model.settings.textBaseURL = typed
        address = typed
    }
}

/// A key: typed or pasted, kept in the Keychain once it is entered or the field is left.
struct APIKeyField: View {
    enum Target: Equatable { case service(KeyService), custom }
    @Environment(AppModel.self) private var model
    let target: Target
    @State private var key = ""
    @FocusState private var focused: Bool

    private var saved: Bool {
        switch target {
        case .service(let service): model.hasKey(service)
        case .custom: model.customKeySaved
        }
    }

    private var spokenLabel: String {
        switch target {
        case .service(let service): service.title + ", " + L("API Key")
        case .custom: L("API Key")
        }
    }

    var body: some View {
        HStack(spacing: Space.x12) {
            SecureField(L("API Key"), text: $key, prompt: Text(saved ? "••••••••••••••••" : L("API Key")))
                .textContentType(.password)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($focused)
                .submitLabel(.done)
                .onSubmit(save)
                // Read as the service's key, and as saved rather than as a row of dots.
                .accessibilityLabel(spokenLabel)
                .accessibilityValue(saved && key.isEmpty ? L("Saved") : "")
            if saved && key.isEmpty {
                Image(systemName: "checkmark")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            PasteButton(payloadType: String.self) { strings in
                guard let pasted = strings.first?.trimmingCharacters(in: .whitespacesAndNewlines), !pasted.isEmpty else { return }
                Task { @MainActor in key = pasted; save() }
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.capsule)
            // No taller than the row's text. The system draws this control at its own size and takes taps only on
            // what it draws: a frame or a larger control size around it changes neither.
            .controlSize(.small)
        }
        .onChange(of: focused) { _, focused in if !focused { save() } }
        .onDisappear(perform: save)
    }

    private func save() {
        let value = key
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        key = ""
        switch target {
        case .service(let service): Task { if !(await model.saveKey(value, for: service)) { key = value } }
        case .custom: Task { await model.saveCustomKey(value) }
        }
    }
}

/// Asked for when what was asked for needs a service's key that isn't saved; Done saves it and goes on.
struct APIKeySheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @FocusState private var focused: Bool
    @State private var chosen: KeyService
    let service: KeyService
    /// The services to choose from, when the key is for an LLM not picked yet.
    let choices: [KeyService]
    let done: () -> Void

    init(service: KeyService, choices: [KeyService] = [], done: @escaping () -> Void) {
        self.service = service; self.choices = choices; self.done = done
        _chosen = State(initialValue: service)
    }

    var body: some View {
        NavigationStack {
            Form {
                if !choices.isEmpty {
                    Picker(T("LLM"), selection: $chosen) {
                        ForEach(choices) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
                HStack(spacing: Space.x12) {
                    SecureField(L("API Key"), text: $key)
                        .textContentType(.password)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .focused($focused)
                        .submitLabel(.done)
                        .onSubmit(save)
                    PasteButton(payloadType: String.self) { strings in
                        Task { @MainActor in key = strings.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? key }
                    }
                    .labelStyle(.iconOnly)
                    .buttonBorderShape(.capsule)
                }
            }
            .navigationTitle(chosen.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(role: .confirm, action: save)
                        .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium])
        .modifier(AlertPresenter(model: model))
    }

    private func save() {
        let value = key
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let service = chosen, picks = !choices.isEmpty
        Task {
            guard await model.saveKey(value, for: service) else { return }
            if picks { model.pickTextService(service) }
            done()
        }
    }
}

/// What most never change: plain HTTP to Tailscale's numbered addresses, not only to their ts.net names.
private struct AdvancedSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Toggle(T("Allow HTTP to Tailscale IPs"), isOn: allowed)
        }
        .navigationTitle(L("Advanced"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var allowed: Binding<Bool> {
        Binding { model.settings.allowsTailscaleHTTP == true } set: { model.settings.allowsTailscaleHTTP = $0 ? true : nil }
    }
}

/// The languages Apple Speech can hear on this device, each downloaded once.
struct AppleSpeechSettings: View {
    @Environment(AppModel.self) private var model
    @State private var states: [String: AppleSpeechStatus]?
    @State private var installing: Set<String> = []

    var body: some View {
        Form {
            ForEach(AppSettings.languages.filter { $0.0 != "auto" }, id: \.0) { code, name in
                let locale = AppModel.appleLocale(forLanguage: code)
                if let state = states?[locale], state != .unsupported, state != .unavailable {
                    LabeledContent(name) {
                        if state == .installed {
                            Text(L("Installed"))
                        } else if state == .downloading || installing.contains(locale) {
                            ProgressView()
                        } else {
                            Button(L("Download")) { install(locale) }
                        }
                    }
                }
            }
        }
        .overlay {
            if let states {
                if !states.values.contains(where: { $0 != .unsupported && $0 != .unavailable }) {
                    ContentUnavailableView(T("Apple SpeechTranscriber is unavailable on this Mac."),
                                           systemImage: "waveform")
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(T("Languages"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
    }

    /// Every language's state, asked for all at once.
    private func refresh() async {
        let locales = AppSettings.languages.map(\.0).filter { $0 != "auto" }.map(AppModel.appleLocale(forLanguage:))
        states = await withTaskGroup(of: (String, AppleSpeechStatus).self) { group in
            for locale in Set(locales) { group.addTask { (locale, await NativeAppleSpeech.status(locale: locale)) } }
            var next: [String: AppleSpeechStatus] = [:]
            for await (locale, state) in group { next[locale] = state }
            return next
        }
    }

    private func install(_ locale: String) {
        installing.insert(locale)
        Task {
            do { try await NativeAppleSpeech.install(locale: locale) } catch {
                if !(error is CancellationError) { model.alert = .problem(LocalizedText(error: error)) }
            }
            installing.remove(locale)
            // Every language is looked at again: the app keeps one Apple language at a time.
            await refresh()
            await model.refreshAppleSpeech()
        }
    }
}

/// A model's row: its name on one line, cut short in its middle when it is too long — its start and its end are where
/// models of one family differ, and the page it opens has it whole — and at the largest text sizes taking the lines it
/// needs.
private struct ModelRow: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        content.pickerStyle(.navigationLink).lineLimit(typeSize.isAccessibilitySize ? nil : 1).truncationMode(.middle)
    }
}
