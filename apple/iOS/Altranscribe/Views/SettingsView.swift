import SwiftUI
import AltranscribeCore

/// The app's settings: the Gemini key, Apple Speech's languages, the version. Edits apply as they are made; what a
/// session uses — language, model — is chosen in Options.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var removing = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Gemini") {
                    APIKeyField()
                    if model.hasGeminiKey == true {
                        Button(L("Remove"), role: .destructive) { removing = true }
                            .confirmationDialog(T("Remove the API key?"), isPresented: $removing, titleVisibility: .visible) {
                                Button(L("Remove"), role: .destructive) { Task { await model.removeGeminiKey() } }
                                Button(L("Cancel"), role: .cancel) {}
                            }
                    }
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
}

/// The Gemini key: typed or pasted, kept in the Keychain once it is entered or the field is left.
struct APIKeyField: View {
    @Environment(AppModel.self) private var model
    @State private var key = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: Space.x12) {
            SecureField(L("API Key"), text: $key, prompt: Text(model.hasGeminiKey == true ? "••••••••••••••••" : L("API Key")))
                .textContentType(.password)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($focused)
                .submitLabel(.done)
                .onSubmit(save)
            if model.hasGeminiKey == true && key.isEmpty {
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
        Task { if !(await model.saveGeminiKey(value)) { key = value } }
    }
}

/// Asked for when a session needs a Gemini key that isn't saved; Done saves it and starts the session.
struct APIKeySheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @FocusState private var focused: Bool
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
            .navigationTitle("Gemini")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L("Cancel"), role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("Done"), role: .confirm, action: save)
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
        Task { if await model.saveGeminiKey(value) { done() } }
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
