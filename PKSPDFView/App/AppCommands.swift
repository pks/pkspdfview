import AppKit
import Observation
import SwiftUI

/// Tracks the frontmost document so menu commands can act on it.
@Observable
final class AppState {
    static let shared = AppState()

    private(set) weak var activeDocument: PDFFileDocument?
    private(set) var recentURLs: [URL] = []

    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification, NSWindow.willCloseNotification,
        ]
        for name in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { AppState.shared.refresh() }
            })
        }
        refresh()
    }

    func refresh() {
        Task { @MainActor in
            // Let AppKit finish updating window state first.
            activeDocument = NSApp.mainWindow?.windowController?.document as? PDFFileDocument
            recentURLs = NSDocumentController.shared.recentDocumentURLs
        }
    }

    var model: ViewerModel? { activeDocument?.model }
}

struct AppCommands: Commands {
    private let state = AppState.shared

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open…") { NSDocumentController.shared.openDocument(nil) }
                .keyboardShortcut("o")

            Menu("Open Recent") {
                ForEach(state.recentURLs, id: \.self) { url in
                    Button(url.lastPathComponent) {
                        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
                            if let error { NSApp.presentError(error) }
                        }
                    }
                }
                Divider()
                Button("Clear Menu") {
                    NSDocumentController.shared.clearRecentDocuments(nil)
                    state.refresh()
                }
                .disabled(state.recentURLs.isEmpty)
            }
        }

        CommandGroup(after: .saveItem) {
            Button("Save") {
                NSApp.sendAction(#selector(NSDocument.save(_:)), to: nil, from: nil)
            }
            .keyboardShortcut("s")
            .disabled(state.activeDocument == nil)

            Button("Print…") { state.model?.printDocument() }
                .keyboardShortcut("p")
                .disabled(state.activeDocument == nil)

            Button("Reload from Disk") {
                state.activeDocument?.reloadIfChanged()
            }
            .keyboardShortcut("r")
            .disabled(state.activeDocument == nil)
        }

        CommandGroup(replacing: .textEditing) {
            Menu("Find") {
                Button("Find…") { state.model?.showFind() }
                    .keyboardShortcut("f")
                Button("Find Next") { state.model?.findNext() }
                    .keyboardShortcut("g")
                Button("Find Previous") { state.model?.findPrevious() }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                Button("Use Selection for Find") { state.model?.useSelectionForFind() }
                    .keyboardShortcut("e")
            }
            .disabled(state.model == nil)
        }

        CommandGroup(before: .toolbar) {
            Toggle("Single Page", isOn: viewModeBinding(.singlePage))
                .keyboardShortcut("1")
                .disabled(state.model == nil)
            Toggle("Continuous Scroll", isOn: viewModeBinding(.continuous))
                .keyboardShortcut("2")
                .disabled(state.model == nil)

            Divider()

            Button("Actual Size") { state.model?.actualSize() }
                .keyboardShortcut("0")
            Button("Zoom to Fit") { state.model?.zoomToFit() }
                .keyboardShortcut("9")
            Button("Zoom In") { state.model?.zoomIn() }
                .keyboardShortcut("+")
            Button("Zoom Out") { state.model?.zoomOut() }
                .keyboardShortcut("-")

            Divider()
        }

        CommandMenu("Go") {
            Button("Previous Page") { state.model?.previousPage() }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            Button("Next Page") { state.model?.nextPage() }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            Divider()
            Button("First Page") { state.model?.firstPage() }
            Button("Last Page") { state.model?.lastPage() }
        }

        CommandMenu("Annotate") {
            Toggle("Text Marker", isOn: markerBinding)
                .keyboardShortcut("h", modifiers: [.command, .control])
            Button("Highlight Selection") { state.model?.markCurrentSelection() }
                .keyboardShortcut("h", modifiers: [.command, .shift])
            Divider()
            Toggle("Comment Tool", isOn: commentToolBinding)
                .keyboardShortcut("c", modifiers: [.command, .control])
            Button("Highlight Selection with Comment…") { state.model?.commentOnCurrentSelection() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
            Divider()
            Picker("Marker Color", selection: colorBinding) {
                ForEach(MarkerColor.allCases) { color in
                    Text(color.title).tag(color)
                }
            }
        }
    }

    private func viewModeBinding(_ mode: ViewMode) -> Binding<Bool> {
        Binding { state.model?.viewMode == mode } set: { _ in state.model?.viewMode = mode }
    }

    private var markerBinding: Binding<Bool> {
        Binding { state.model?.markerEnabled ?? false } set: { state.model?.markerEnabled = $0 }
    }

    private var commentToolBinding: Binding<Bool> {
        Binding { state.model?.commentToolEnabled ?? false } set: { state.model?.commentToolEnabled = $0 }
    }

    private var colorBinding: Binding<MarkerColor> {
        Binding { state.model?.markerColor ?? .yellow } set: { state.model?.markerColor = $0 }
    }
}
