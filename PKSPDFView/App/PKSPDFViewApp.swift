import SwiftUI

@main
struct PKSPDFViewApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // Document windows are managed by NSDocumentController (see PDFFileDocument);
        // SwiftUI provides the settings window, menus and all window content.
        Settings {
            SettingsView()
        }
        .commands {
            AppCommands()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {

    func applicationWillFinishLaunching(_ notification: Notification) {
        // One window per PDF; no window tabs (also removes the tab menu items).
        NSWindow.allowsAutomaticWindowTabbing = false
        _ = AppState.shared
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.isFileURL {
                NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
                    if let error { NSApp.presentError(error) }
                }
            } else if url.scheme == SyncURLHandler.scheme {
                SyncURLHandler.handle(url)
            }
        }
    }

    // AppKit asks for an "untitled file" only when nothing was opened or restored at launch,
    // and when the Dock icon is clicked with no windows. A viewer shows the Open panel instead.
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { true }

    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        NSDocumentController.shared.openDocument(nil)
        return true
    }
}

/// Handles `pkspdfview://forward?pdf=/abs/file.pdf&source=/abs/file.tex&line=42[&background=1]`.
enum SyncURLHandler {
    static let scheme = "pkspdfview"

    static func handle(_ url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.host == "forward" || components.path.contains("forward") else { return }
        let query = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                               uniquingKeysWith: { _, last in last })
        guard let pdfPath = query["pdf"], !pdfPath.isEmpty else { return }

        let pdfURL = URL(fileURLWithPath: (pdfPath as NSString).expandingTildeInPath).standardizedFileURL
        let source = query["source"].flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
        let line = Int(query["line"] ?? "") ?? 1
        let background = query["background"] == "1"

        NSDocumentController.shared.openDocument(withContentsOf: pdfURL, display: true) { document, alreadyOpen, error in
            guard let document = document as? PDFFileDocument else {
                if let error { NSApp.presentError(error) }
                return
            }
            if alreadyOpen { document.reloadIfChanged() }
            if !background {
                NSApp.activate()
                document.showWindows()
            }
            guard let source else { return }
            Task {
                // Give a freshly opened window a moment to lay out.
                if !alreadyOpen { try? await Task.sleep(for: .milliseconds(200)) }
                await document.model.forwardSearch(file: source, line: line)
            }
        }
    }
}
