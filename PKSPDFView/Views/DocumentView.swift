import PDFKit
import SwiftUI

struct PDFKitView: NSViewRepresentable {
    let model: ViewerModel

    func makeNSView(context: Context) -> MarkerPDFView { model.pdfView }
    func updateNSView(_ nsView: MarkerPDFView, context: Context) {}
}

struct DocumentView: View {
    @Bindable var model: ViewerModel
    @State private var pageText = ""
    @FocusState private var pageFieldFocused: Bool

    var body: some View {
        ZStack(alignment: .topTrailing) {
            PDFKitView(model: model)
                .ignoresSafeArea(.container, edges: model.viewMode == .continuous ? .top : [])
            if model.findVisible {
                FindBar(model: model)
                    .padding(10)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .frame(minWidth: 400, minHeight: 300)
        .overlay(alignment: .bottom) { toastView }
        .animation(.snappy, value: model.toast)
        .animation(.snappy(duration: 0.2), value: model.findVisible)
        .toolbar { toolbarContent }
        .sheet(item: $model.commentRequest, onDismiss: { model.cancelComment() }) { request in
            CommentSheet(request: request,
                         onSave: { model.finishComment($0) },
                         onCancel: { model.cancelComment() })
        }
        .onChange(of: model.pageIndex, initial: true) { syncPageText() }
        .onChange(of: model.pageCount) { syncPageText() }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            HStack(spacing: 4) {
                Button("Previous Page", systemImage: "chevron.up") { model.previousPage() }
                    .disabled(model.pageIndex == 0)
                TextField("Page", text: $pageText)
                    .frame(width: 36)
                    .multilineTextAlignment(.trailing)
                    .textFieldStyle(.roundedBorder)
                    .focused($pageFieldFocused)
                    .onSubmit {
                        if let n = Int(pageText) { model.goToPage(n - 1) }
                        syncPageText()
                        pageFieldFocused = false
                        model.pdfView.window?.makeFirstResponder(model.pdfView)
                    }
                Text("of \(model.pageCount)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Button("Next Page", systemImage: "chevron.down") { model.nextPage() }
                    .disabled(model.pageIndex >= model.pageCount - 1)
            }
            .labelStyle(.iconOnly)
        }

        ToolbarItem {
            Picker("View Mode", selection: $model.viewMode) {
                ForEach(ViewMode.allCases) { mode in
                    Label(mode.title, systemImage: mode.systemImage).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .help("Single page or continuous scrolling")
        }

        ToolbarItem {
            ControlGroup {
                Button("Zoom Out", systemImage: "minus.magnifyingglass") { model.zoomOut() }
                Button("Zoom In", systemImage: "plus.magnifyingglass") { model.zoomIn() }
            } label: {
                Label("Zoom", systemImage: "magnifyingglass")
            }
            .help("Zoom (\(Int((model.scale * 100).rounded()))%)")
        }

        ToolbarSpacer(.fixed)

        ToolbarItem {
            Toggle(isOn: $model.markerEnabled) {
                Label("Text Marker", systemImage: "highlighter")
            }
            .tint(model.markerColor.color)
            .help("Text marker: selected text is highlighted (⌃⌘H)")
        }

        ToolbarItem {
            Toggle(isOn: $model.commentToolEnabled) {
                Label("Comment", systemImage: "text.bubble")
            }
            .tint(model.markerColor.color)
            .help("Comment tool: selected text is highlighted and gets a comment in the margin (⌃⌘C)")
        }

        ToolbarItem {
            Menu {
                Picker("Marker Color", selection: $model.markerColor) {
                    ForEach(MarkerColor.allCases) { color in
                        Label {
                            Text(color.title)
                        } icon: {
                            Image(nsImage: color.swatch)
                        }
                        .tag(color)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Label("Marker Color", systemImage: "circle.fill")
                    .foregroundStyle(model.markerColor.color)
            }
            .menuIndicator(.hidden)
            .help("Marker color")
        }
    }

    // MARK: Toast

    @ViewBuilder
    private var toastView: some View {
        if let toast = model.toast {
            Text(toast)
                .font(.callout)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: .capsule)
                .padding(.bottom, 18)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func syncPageText() {
        pageText = model.pageCount == 0 ? "" : String(model.pageIndex + 1)
    }
}

/// Floating find bar: Return / ⌘G for the next match, ⇧Return / ⇧⌘G for the previous, Esc closes.
struct FindBar: View {
    @Bindable var model: ViewerModel
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Find", text: $model.findQuery)
                .textFieldStyle(.plain)
                .frame(width: 180)
                .focused($focused)
                .onSubmit {
                    if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                        model.findPrevious()
                    } else {
                        model.findNext()
                    }
                    focused = true
                }
                .onExitCommand { model.hideFind() }
            status
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize()
            Toggle(isOn: $model.findMatchCase) {
                Text("Aa").font(.callout.weight(.medium))
            }
            .toggleStyle(.button)
            .buttonStyle(.borderless)
            .help("Match case")
            Button("Previous Match", systemImage: "chevron.up") { model.findPrevious() }
                .help("Previous match (⇧⌘G)")
            Button("Next Match", systemImage: "chevron.down") { model.findNext() }
                .help("Next match (⌘G)")
            Button("Done", systemImage: "xmark.circle.fill") { model.hideFind() }
                .foregroundStyle(.secondary)
                .help("Close (Esc)")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .glassEffect(.regular, in: .capsule)
        .onAppear { Task { focused = true } }
        .onChange(of: model.findFocusRequest) { focused = true }
    }

    @ViewBuilder
    private var status: some View {
        if model.findQuery.isEmpty {
            EmptyView()
        } else if model.findMatchCount == 0 {
            if model.findSearching {
                ProgressView().controlSize(.small)
            } else {
                Text("Not found")
            }
        } else if let current = model.findCurrentIndex {
            Text("\(current + 1) of \(model.findMatchCount)\(model.findSearching || model.findCapped ? "+" : "")")
        } else {
            Text("\(model.findMatchCount)")
        }
    }
}

/// Writes or edits the comment on a highlight.
struct CommentSheet: View {
    let request: ViewerModel.CommentRequest
    let onSave: (String) -> Void
    let onCancel: () -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(request.isNew ? "Comment" : "Edit Comment")
                .font(.headline)
            Text("“\(request.quote.replacingOccurrences(of: "\n", with: " "))”")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .truncationMode(.middle)
            TextEditor(text: $text)
                .font(.body)
                .frame(minHeight: 90)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(.background.secondary, in: .rect(cornerRadius: 6))
                .focused($focused)
            HStack {
                Text("⌘↩ to save. An empty comment leaves a plain highlight.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { onSave(text) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(width: 420)
        .onAppear {
            text = request.text
            focused = true
        }
    }
}
