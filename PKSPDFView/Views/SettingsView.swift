import SwiftUI

struct SettingsView: View {
    @AppStorage(EditorLauncher.commandKey) private var editorCommand = EditorLauncher.defaultCommand
    @AppStorage("viewMode") private var viewMode: ViewMode = .continuous
    @AppStorage(ViewerModel.keepChangeHighlightsKey) private var keepChangeHighlights = false

    var body: some View {
        Form {
            Section("Inverse Search (PDF → Source)") {
                Picker("Editor", selection: presetBinding) {
                    ForEach(EditorLauncher.presets) { preset in
                        Text(preset.name).tag(Optional(preset))
                    }
                    Text("Custom").tag(EditorLauncher.Preset?.none)
                }
                TextField("Command", text: $editorCommand, prompt: Text(EditorLauncher.defaultCommand))
                    .font(.body.monospaced())
                Text("⌘-click in a PDF to open the source location. **%file** is replaced with the source path and **%line** with the line number. The program is looked up in your login shell's PATH; shell syntax such as pipes or `&&` is not supported.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Forward Search (Source → PDF)") {
                Text(verbatim: "pkspdfview-displayline [-g] LINE PDFFILE [TEXSOURCEFILE]")
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                Text("Call the bundled script from your editor, or open the URL **pkspdfview://forward?pdf=…&source=…&line=…** directly. **-g** keeps the viewer in the background.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Viewing") {
                Picker("Default view", selection: $viewMode) {
                    ForEach(ViewMode.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Keep change highlights until clicked", isOn: $keepChangeHighlights)
                Text("After the PDF is reloaded (e.g. by a LaTeX run), changed lines are highlighted in blue. When this is on, the highlights stay until you click in the document instead of fading after a second.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var presetBinding: Binding<EditorLauncher.Preset?> {
        Binding {
            EditorLauncher.presets.first { $0.command == editorCommand }
        } set: { preset in
            if let preset { editorCommand = preset.command }
        }
    }
}
