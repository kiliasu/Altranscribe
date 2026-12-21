import SwiftUI
import AltranscribeCore

/// The app's settings: the text model, each service's key and file model, Apple Speech's languages, the version.
/// Edits apply as they are made; what a session uses — language, speech model — is chosen from the language menu.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// The rows' height with the bar above them, so a form on a wide screen is as tall as what it holds.
    @State private var height: CGFloat = Size.target * 16

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextModelPicker()
                    if model.settings.textService == .custom { CustomServerFields() }
                }
                ServiceSection(service: .openAI) {
                    Picker(T("File Transcription"), selection: openAIFileModel) {
                        ForEach(OpenAITranscriptionModel.allCases) { Text($0.rawValue).tag($0.rawValue) }
                    }
                    .modifier(RoomyPickerStyle())
                }
                ServiceSection(service: .anthropic) {}
                ServiceSection(service: .gemini) {
                    Picker(T("File Transcription"), selection: geminiFileModel) {
                        ForEach(GeminiSpeechModels.file, id: \.self) { Text(modelName($0)).tag($0) }
                    }
                    .modifier(RoomyPickerStyle())
                }
                if model.offersAppleSpeech {
                    Section {
                        NavigationLink(L("Apple Speech")) { AppleSpeechSettings() }
                    }
                }
                Section {
                    NavigationLink(L("Advanced")) { AdvancedSettings() }
                }
                Section {
                    LabeledContent(T("Version"), value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                }
            }
            // The rows and the bar above them; not what is below, where a keyboard would add to it.
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentSize.height + geometry.contentInsets.top
            } action: { _, content in
                if content > .zero { height = content }
            }
            .navigationTitle(T("Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { dismiss() } }
            }
        }
        // As tall as its rows on a wide screen, Version included, as far as the window allows.
        .frame(idealHeight: height)
        .presentationSizing(.form.fitted(horizontal: false, vertical: true))
        .modifier(AlertPresenter(model: model))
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

/// A service: its key, what else it is set with, and Remove once a key is saved.
private struct ServiceSection<Extra: View>: View {
    @Environment(AppModel.self) private var model
    let service: KeyService
    @ViewBuilder let extra: () -> Extra
    @State private var removing = false

    var body: some View {
        Section(service.title) {
            APIKeyField(target: .service(service))
            extra()
            if model.hasKey(service) {
                Button(T("Remove API Key"), role: .destructive) { removing = true }
                    .confirmationDialog(T("Remove the API key?"), isPresented: $removing, titleVisibility: .visible) {
                        Button(L("Remove"), role: .destructive) { Task { await model.removeKey(for: service) } }
                        Button(L("Cancel"), role: .cancel) {}
                    }
            }
        }
    }
}

/// The model that translates lines and writes summaries and titles: one of a service's, a server of one's own, or —
/// last and on its own — Apple Intelligence, on the device.
struct TextModelPicker: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Picker(L("Text Model"), selection: choice) {
            ForEach(KeyService.allCases) { service in
                Section(service.title) {
                    ForEach(models(of: service), id: \.self) { id in Text(id).tag(TextChoice.model(service, id)) }
                }
            }
            Section {
                Text(L("Custom Server")).tag(TextChoice.custom)
            }
            // Offered where the device has it; still shown while chosen, so the picker never stands empty.
            if model.offersAppleIntelligence || model.settings.textProvider == .apple {
                Section(T("Experimental")) {
                    Text(L("Apple Intelligence")).tag(TextChoice.apple)
                }
            }
        }
        .modifier(RoomyPickerStyle())
    }

    /// A service's models, with the one in use kept in the list when it isn't one of them.
    private func models(of service: KeyService) -> [String] {
        let current = model.settings.effectiveTextModel
        guard KeyService.of(text: model.settings) == service, !current.isEmpty, !service.textModels.contains(current) else {
            return service.textModels
        }
        return service.textModels + [current]
    }

    private var choice: Binding<TextChoice> {
        Binding {
            switch model.settings.textService {
            case .appleIntelligence: .apple
            case .custom, .ollama: .custom
            default: KeyService.of(text: model.settings).map { .model($0, model.settings.effectiveTextModel) } ?? .custom
            }
        } set: { choice in
            UserDefaults.standard.set(true, forKey: AppModel.textModelChosenKey)
            switch choice {
            case .model(let service, let id):
                model.settings.switchTextService(to: service.textService)
                model.settings.textModel = id
                model.settings.textModelOverride = nil
            case .custom:
                model.settings.switchTextService(to: .custom)
            case .apple:
                model.settings.switchTextService(to: .appleIntelligence)
            }
            Task { await model.refreshKeys() }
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
            // The server's models, asked for again for another address or once its key is saved.
            .task(id: "\(model.settings.textBaseURL)\n\(model.customKeySaved)") {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                listed = await model.customServerModels()
                // A server with models and none chosen yet: its first.
                if let first = listed?.first, !typingModel, model.settings.textModel.trimmingCharacters(in: .whitespaces).isEmpty {
                    model.settings.textModel = first
                }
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
            .modifier(RoomyPickerStyle())
        } else {
            TextField(L("Model"), text: $model.settings.textModel)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($typingModel)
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
            // No taller than the row's text.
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
    /// The services to choose from, when the key is for a text model not picked yet.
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
                    Picker(L("Text Model"), selection: $chosen) {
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
        // Asked for what is about to happen, it leaves the speech engine as it is.
        let service = chosen, picks = !choices.isEmpty
        Task {
            guard await model.saveKey(value, for: service, makesEngine: false) else { return }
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
        .navigationTitle(L("Apple Speech"))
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

/// A picker as a menu in its row, or at the largest text sizes as a list on a page of its own, where a long name such
/// as a model's has the room it needs instead of spilling out of its row.
private struct RoomyPickerStyle: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        if typeSize.isAccessibilitySize { content.pickerStyle(.navigationLink) } else { content.pickerStyle(.menu) }
    }
}
