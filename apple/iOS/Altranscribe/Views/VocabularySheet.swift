import SwiftUI
import AltranscribeCore

/// The names and terms the next sessions should hear right, comma-separated as the Mac app keeps them.
struct VocabularySheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var terms = ""
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                TextField(L("Vocabulary"), text: $terms, prompt: Text(L("Names and terms, separated by commas")), axis: .vertical)
                    .lineLimit(4...12)
                    .autocorrectionDisabled()
                    .focused($focused)
            }
            .navigationTitle(L("Vocabulary"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(role: .confirm) {
                        model.settings.vocabulary = terms.trimmingCharacters(in: .whitespacesAndNewlines)
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationSizing(.form)
        .onAppear {
            terms = model.settings.vocabulary
            focused = true
        }
    }
}
