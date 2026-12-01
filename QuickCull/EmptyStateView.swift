import SwiftUI
import QuickCullCore
import UniformTypeIdentifiers

struct EmptyStateView: View {
    @Environment(AppState.self) private var appState
    @State private var showImporter = false
    /// A picker failure (panel could not present, item unresolvable) has no
    /// file to name, so it cannot go through the failures banner; dropping it
    /// made the only action on this screen look like it did nothing.
    @State private var pickerError: String?

    var body: some View {
        VStack(spacing: 20) {
            if !appState.importFailures.isEmpty {
                ImportFailuresBanner(failures: appState.importFailures,
                                     notDecoded: appState.importNotDecodedFiles,
                                     onDismiss: { appState.dismissImportFailures() })
            }
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 64))
                .foregroundStyle(.secondary)
            Text("QuickCull")
                .font(.largeTitle.bold())
            Text("Select photos to start culling.")
                .foregroundStyle(.secondary)
            Button("Choose Files…") { showImporter = true }
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            Text("RAW · JPEG · PNG · HEIC — Canon, Nikon, Sony, Fujifilm, Olympus, Panasonic, Leica, Pentax and more")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(48)
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                appState.importFiles(urls: urls)
            case .failure(let error):
                pickerError = error.localizedDescription
            }
        }
        .alert("Could not open the selected files",
               isPresented: Binding(get: { pickerError != nil },
                                    set: { if !$0 { pickerError = nil } })) {
            Button("OK", role: .cancel) { pickerError = nil }
        } message: {
            Text(pickerError ?? "")
        }
    }
}
