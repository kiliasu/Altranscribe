import SwiftUI
import AltranscribeCore

/// The app's settings: the text model, each service's key and file model, Apple Speech's languages, the version.
/// Edits apply as they are made; what a session uses — language, speech model — is chosen from the language menu.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextModelPicker()
                    if model.settings.textService == .custom { CustomServerFields() }
                }
                ServiceSection(service: .openAI) {
                    Picker(T("File Model"), selection: openAIFileModel) {
                        ForEach(OpenAITranscriptionModel.allCases) { Text($0.rawValue).tag($0.rawValue) }
                    }
                    .pickerStyle(.menu)
                }
                ServiceSection(service: .anthropic) {}
                ServiceSection(service: .gemini) {
                    Picker(T("File Model"), selection: geminiFileModel) {
                        ForEach(GeminiSpeechModels.file, id: \.self) { Text(modelName($0)).tag($0) }
                    }
                    .pickerStyle(.menu)
                }
                if model.offersAppleSpeech {
                    Section {
                        NavigationLink(L("Apple Speech")) { AppleSpeechSettings() }
                    }
                }
                Section {
                    LabeledContent(T("Version"), value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                }
            }
            .navigationTitle(T("Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { dismiss() } }
            }
        }
        .presentationSizing(.form)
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
                Button(L("Remove"), role: .destructive) { removing = true }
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
        .pickerStyle(.menu)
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

    var body: some View {
        @Bindable var model = model
        TextField(T("Server Address"), text: $model.settings.textBaseURL, prompt: Text(verbatim: "https://example.com/v1"))
            .keyboardType(.URL)
            .textContentType(.URL)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            // The key is kept under the address: another address has its own, or none.
            .task(id: model.settings.textBaseURL) {
                try? await Task.sleep(for: .milliseconds(400))
                if !Task.isCancelled { await model.refreshKeys() }
            }
        TextField(L("Model"), text: $model.settings.textModel)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
        // Kept under the server's address, so the address comes first.
        APIKeyField(target: .custom)
            .disabled(model.customAddress.isEmpty)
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

    var body: some View {
        HStack(spacing: Space.x12) {
            SecureField(L("API Key"), text: $key, prompt: Text(saved ? "••••••••••••••••" : L("API Key")))
                .textContentType(.password)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($focused)
                .submitLabel(.done)
                .onSubmit(save)
            if saved && key.isEmpty {
                Image(systemName: "checkmark")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(L("Saved"))
            }
            PasteButton(payloadType: String.self) { strings in
                guard let pasted = strings.first?.trimmingCharacters(in: .whitespacesAndNewlines), !pasted.isEmpty else { return }
                Task { @MainActor in key = pasted; save() }
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.capsule)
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
    let service: KeyService
    let done: () -> Void

    var body: some View {
        NavigationStack {
            Form {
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
            .navigationTitle(service.title)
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
        Task { if await model.saveKey(value, for: service, makesEngine: false) { done() } }
    }
}

/// The languages Apple Speech can hear on this device, each downloaded once.
struct AppleSpeechSettings: View {
    @Environment(AppModel.self) private var model
    @State private var states: [String: AppleSpeechStatus] = [:]
    @State private var installing: Set<String> = []

    var body: some View {
        Form {
            ForEach(AppSettings.languages.filter { $0.0 != "auto" }, id: \.0) { code, name in
                let locale = AppModel.appleLocale(forLanguage: code)
                if let state = states[locale], state != .unsupported, state != .unavailable {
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
        .navigationTitle(L("Apple Speech"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
    }

    private func refresh() async {
        var next: [String: AppleSpeechStatus] = [:]
        for code in AppSettings.languages.map(\.0) where code != "auto" {
            let locale = AppModel.appleLocale(forLanguage: code)
            next[locale] = await NativeAppleSpeech.status(locale: locale)
        }
        states = next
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
