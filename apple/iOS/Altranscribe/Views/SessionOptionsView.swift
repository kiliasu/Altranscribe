import SwiftUI
import AltranscribeCore

/// What the next session hears, gives and runs on. Changes apply as they are made.
struct SessionOptionsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// The height of the rows, so the sheet or popover is as tall as its content.
    @Binding var contentHeight: CGFloat

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                Section {
                    Picker(L("Translate To"), selection: translation) {
                        Text(L("Off")).tag(String?.none)
                        ForEach(model.translationChoices, id: \.0) { Text($0.1).tag(String?.some($0.0)) }
                    }
                    .pickerStyle(.menu)
                    if model.choosesSpokenLanguage {
                        Picker(L("Language"), selection: $model.spokenLanguage) {
                            ForEach(model.languageChoices, id: \.0) { Text($0.1).tag($0.0) }
                        }
                        .pickerStyle(.menu)
                    }
                }
                if model.choosesSpokenLanguage {
                    Section {
                        Picker(L("Speech Model"), selection: speechChoice) {
                            if model.offersAppleSpeech { Text(L("Apple Speech")).tag(SpeechChoice.appleSpeech) }
                            ForEach(GeminiSpeechModels.liveTranscription, id: \.self) { id in
                                Text(modelName(id)).tag(SpeechChoice.gemini(id))
                            }
                        }
                        .pickerStyle(.menu)
                    }
                }
                Section {
                    Toggle(L("Save Recording"), isOn: saveRecording)
                    Toggle(L("Reduce Background Noise"), isOn: reduceNoise)
                }
                .tint(Color("ControlOn"))
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom
            } action: { _, height in
                if height > .zero { contentHeight = height }
            }
            .animation(.smooth(duration: 0.25), value: model.choosesSpokenLanguage)
            .navigationTitle(L("Options"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { dismiss() }
                }
            }
        }
    }

    /// Choosing a language to translate into picks Gemini's live translation; Off goes back to the engine before it.
    private var translation: Binding<String?> {
        Binding { model.translationTarget } set: { model.translate(to: $0) }
    }

    private var speechChoice: Binding<SpeechChoice> {
        Binding {
            model.settings.speechProvider == .appleSpeech ? .appleSpeech : .gemini(model.settings.liveSpeechModel(direct: false))
        } set: { choice in
            switch choice {
            case .appleSpeech: model.chooseEngine(.appleSpeech)
            case .gemini(let id): model.chooseEngine(.gemini, geminiModel: id)
            }
        }
    }

    private var saveRecording: Binding<Bool> {
        Binding { model.settings.keepsRecording } set: { model.settings.saveRecording = $0 }
    }

    private var reduceNoise: Binding<Bool> {
        Binding { model.settings.microphoneVoiceProcessing == true } set: { model.settings.microphoneVoiceProcessing = $0 ? true : nil }
    }
}

/// The engine a session runs on, as the Speech Model picker offers it.
enum SpeechChoice: Hashable {
    case gemini(String)
    case appleSpeech
}
