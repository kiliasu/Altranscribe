import SwiftUI
import AltranscribeCore

/// The engine a session runs on, as the Speech Model picker offers it.
enum SpeechChoice: Hashable {
    case gemini(String)
    case appleSpeech
}

/// The section of engines that run on this device, named after it.
var onThisDevice: String { UIDevice.current.userInterfaceIdiom == .pad ? T("On This iPad") : T("On This iPhone") }

/// What the next session uses. Changes apply as they are made.
struct SessionOptionsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// On a wide screen the options are a form sheet; on a narrow one a sheet that opens at half height.
    var regular = false

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                Picker(L("Language"), selection: $model.spokenLanguage) {
                    ForEach(model.languageChoices, id: \.0) { Text($0.1).tag($0.0) }
                }
                .pickerStyle(.navigationLink)
                Picker(L("Speech Model"), selection: speechChoice) {
                    Section(L("Online")) {
                        ForEach(GeminiSpeechModels.liveTranscription, id: \.self) { id in
                            Text(modelName(id)).tag(SpeechChoice.gemini(id))
                        }
                    }
                    if model.offersAppleSpeech {
                        Section(onThisDevice) {
                            Text(L("Apple Speech")).tag(SpeechChoice.appleSpeech)
                        }
                    }
                }
                .pickerStyle(.navigationLink)
                Section {
                    Toggle(L("Save Recording"), isOn: saveRecording)
                    Toggle(L("Reduce Background Noise"), isOn: reduceNoise)
                }
                .tint(Color("ControlOn"))
            }
            .navigationTitle(L("Options"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { dismiss() }
                }
            }
        }
        .modifier(SheetDetents(regular: regular))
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

/// A sheet opens at half height and can be pulled up; on a wide screen it is a form.
private struct SheetDetents: ViewModifier {
    let regular: Bool
    func body(content: Content) -> some View {
        if regular {
            content.presentationSizing(.form)
        } else {
            content.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        }
    }
}
