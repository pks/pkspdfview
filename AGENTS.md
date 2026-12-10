# AGENTS.md

Notes for coding agents working on PKS PDF View. Read `README.md` for the feature list.

## Build

```sh
xcodebuild -project PKSPDFView.xcodeproj -scheme PKSPDFView -configuration Debug \
  -derivedDataPath build/DerivedData build
```

- Use `-configuration Release` for the build to install. Output:
  `build/DerivedData/Build/Products/<Config>/PKSPDFView.app`.
- The build must finish with no errors and no warnings. You can ignore the
  `appintentsmetadataprocessor` line.
- Build only with xcodebuild. Don't build the app bundle by hand with `swiftc`. The only `swiftc`
  use is a throwaway test harness (see Testing).
- `build/` is git-ignored and holds only `DerivedData`.

## Targets and settings

- Apple silicon only (`ARCHS = arm64`). macOS 26 deployment target. Swift 6.
- `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` and approachable concurrency are on, so every type is
  main-actor isolated unless marked otherwise:
  - Put background work in `@concurrent` functions.
  - Mark pure value types and parsers `nonisolated` (for example `SyncTeXIndex`).
  - `NSDocument` overrides that AppKit calls off the main thread are `nonisolated`:
    `read(from:ofType:)`, `presentedItemDidChange`, `presentedItemDidMove(to:)` and
    `autosavesInPlace`. They hop back to the main actor with `MainActor.assumeIsolated` or
    `Task { @MainActor in … }`.
- The project file is hand-written and uses `PBXFileSystemSynchronizedRootGroup`. A new `.swift`
  file under `PKSPDFView/` is part of the target automatically, so don't edit `project.pbxproj` to
  add files.
- `Config/Info.plist` is merged with the generated plist. It declares the PDF document type
  (`NSDocumentClass = $(PRODUCT_MODULE_NAME).PDFFileDocument`) and the `pkspdfview` URL scheme.
- The app is not sandboxed, because inverse search must start the user's editor. Hardened runtime
  is on, with ad-hoc signing.
- No third-party dependencies. Use only Apple frameworks: SwiftUI, AppKit, PDFKit, Observation and
  Foundation.

## Architecture

- **`App/PKSPDFViewApp.swift`**:
  - The SwiftUI `App` has only a `Settings` scene and `.commands`. Document windows come from
    `NSDocumentController`, not from SwiftUI scenes.
  - `AppDelegate` opens files and `pkspdfview://` URLs, and shows the Open panel when the app starts
    with no document.
  - `SyncURLHandler` handles `pkspdfview://forward?...` URLs (forward search).
- **`App/AppCommands.swift`**:
  - `AppState` tracks the main window's document.
  - Menu commands call `AppState.shared.model?…`. To add a command, give it a model method and a
    menu item here.
- **`Document/PDFFileDocument.swift`**:
  - The `NSDocument` subclass. It creates one window per document: an `NSHostingController` with
    `sceneBridgingOptions = [.toolbars]`, and window tabbing disabled.
  - It watches the file with `FileWatcher` (a vnode `DispatchSource`) and reloads after a debounce.
    `reloadIfChanged()` rejects files that don't end with `%%EOF`.
- **`Document/ViewerModel.swift`**:
  - The `@Observable` model for one window. It owns the `MarkerPDFView` and the logic for view
    mode, zoom, text-marker annotations with undo, highlights for changed lines after a reload,
    find, and SyncTeX forward/inverse search.
  - It stores state that is not UI in `@ObservationIgnored` properties.
- **`Document/HighlightAnchors.swift`**:
  - `HighlightAnchor` stores a highlight's text, the text around it, its SyncTeX source line and
    that line's content. `HighlightStore` reads and writes the `<name>.highlights.json` sidecar.
  - The sidecar is a W3C Web Annotation `AnnotationCollection`. Keep it standard: no custom
    fields. The PDF target uses `TextQuoteSelector` and an RFC 8118 `FragmentSelector`. The
    source target uses an RFC 5147 `FragmentSelector` and a `TextQuoteSelector`. The color is a
    `CssStylesheet` rule.
  - Decoding is lenient, because other programs edit the sidecar: properties with a default may
    be left out, and `body`, `target` and `selector` may be single objects. Each annotation is
    decoded on its own. One the app cannot map to a highlight is kept as raw JSON
    (`ViewerModel.sidecarUnmapped`) and written back on every save.
  - `PDFFileDocument` watches the sidecar, also for a file that appears later.
    `ViewerModel.sidecarData` holds the bytes the window last read or wrote; any other content
    is an external change, and `sidecarDidChange` replaces the shown highlights with the file's.
    A missing sidecar is ignored. One that doesn't parse (`sidecarUnparsed`) is ignored too and
    not touched until there are anchors to save; then it is first copied to
    `<name>.highlights.json.invalid`.
  - `HighlightAnchoring` makes anchors and places them in a new build of the PDF.
    `ViewerModel.restoreHighlights` runs after every load and reload of a PDF with SyncTeX data.
- **`Views/CommentOverlay.swift`**: a `PDFPageOverlayViewProvider` that draws highlight comments
  as notes in the nearer page margin, and the kept change highlights of the last reload. Each kept
  change highlight fades out when it is clicked. Its views take clicks only on notes and change
  highlights, so other clicks reach the PDF.
- **`Views/MarkerPDFView.swift`**:
  - The `PDFView` subclass. It handles marker mouse handling, ⌘-click inverse search, page turns
    with the arrow keys in single-page mode, and the context menu.
  - Its local event monitors react only to clicks that hit the document. Hit-testing excludes
    overlays such as the find bar.
  - With the marker on, `finishMarking` turns a drag into a highlight. It falls back in steps:
    PDFKit's selection, the same selection on the layout page, the text inside the dragged box,
    and for a plain click the table cell at that point (`HighlightAnchoring.cellSelection`,
    which finds shaded cells with `shadedArea`). A press on a scroller or a margin note, or with
    ⌘ held, marks nothing.
- **`Views/DocumentView.swift`**: the SwiftUI window content, the toolbar, `FindBar` and toasts.
- **`SyncTeX/`**: a native `.synctex(.gz)` parser (`SyncTeX.swift`), a gzip reader (`Gzip.swift`)
  and `EditorLauncher`.

## Rules that must stay in place

- **No shell in `EditorLauncher`.** Source paths come from the `.synctex` file, which is untrusted
  input. The command template is split into argv by `splitArguments`. `%file` and `%line` are
  replaced inside each argument, and the program runs through `/usr/bin/env` with the PATH of the
  user's login shell. Never pass a string that contains a path to `sh -c`.
- **Editor stderr goes to a temporary file, not a pipe.** Editors that start a GUI app keep the
  pipe open, and the app hangs.
- **Change detection compares only the changed middle.** It diffs the lines between the common
  prefix and suffix, with limits (`changedLines`). A full diff blocks the main thread on large
  changes.
- **Find yields between pages and stops at `maxFindMatches`.** Keep searches responsive on long
  documents.
- **Draw overlays later.** PDFKit replaces its `documentView` after `pdfView.document` changes, so
  wait about 60 ms before adding overlay views (see `flashChanges`).
- **Keep comments out of `/Contents` while a PDF is open.** PDFView draws a note badge on every
  markup annotation with contents. Use `PDFAnnotation.comment` (a private key). Opening moves
  `/Contents` to it, and `PDFFileDocument.data(ofType:)` writes it back with
  `withCommentsInContents`.
- **Wait for the new SyncTeX file before restoring highlights.** LaTeX writes the `.synctex` file
  after the PDF. `waitForFreshSyncTeX` waits until it is at least as new as the PDF, so forward
  search doesn't use the previous build's positions.
- **Never drop an anchor from the sidecar on your own.** The sidecar holds
  `ViewerModel.sidecarAnchors()`: the placed highlights, the ones still being placed
  (`pendingAnchors`) and the ones that couldn't be placed (`orphanAnchors`, tried again on every
  reload). Only the user removes a highlight. A rename moves the sidecar (`fileDidMove`).
- **Build highlights from `HighlightAnchoring.lines(of:)`, not `selectionsByLine()`.** In some
  tables (shaded cells), PDFKit's drag selections have the right text but lines with null bounds;
  `lines(of:)` selects such text again by its rectangle.
- **Measure text on the layout document, not on the shown one.** Some time after PDFView shows a
  page, PDFKit can extract its text again; then the lines of some tables (shaded cells) have no
  bounds, and text offsets read earlier no longer fit. `PDFFileDocument.loadPDF` makes a second
  `PDFDocument` from the same data that is never displayed (`ViewerModel.layoutPDF`,
  `MarkerPDFView.layoutDocument`). Find text, place anchors and build highlight rectangles on its
  pages; add the annotation to the shown page with the same index (`shownPage`). Both have the
  same page coordinates.
- **`PDFPage.document` is weak.** After a reload the old document is gone unless something holds
  it. Keep a strong reference when you need the old document later (see `CommentTarget.new`).
- **Reload keeps the position.** Reload keeps the page, the zoom and the scroll origin of the clip
  view. Find runs again from the current match.

## Testing

There is no XCTest target. To check behavior, write a throwaway harness in the scratchpad, not in
the repo. Compile it together with the app sources, leaving out `PKSPDFViewApp.swift` because it
contains `@main`:

```sh
swiftc -target arm64-apple-macos26.0 -swift-version 6 -default-isolation MainActor \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  -enable-upcoming-feature InferIsolatedConformances \
  -enable-upcoming-feature MemberImportVisibility -module-name PKSPDFView \
  -o "$SCRATCH/harness" $(find PKSPDFView -name '*.swift' ! -name PKSPDFViewApp.swift) "$SCRATCH/main.swift"
```

- In the harness, create a `ViewerModel`, call `show(_:url:)` with a `PDFDocument`, and host
  `DocumentView(model:)` in an `NSWindow`. Then call model methods and run the run loop
  (`RunLoop.main.run(until:)`).
- `Examples/sample.tex` has a SyncTeX build (`sample.pdf`, `sample.synctex.gz`). To check SyncTeX
  results, compare them with the `synctex view` and `synctex edit` commands.
- For screenshots, use `screencapture -l <windowNumber>`. Don't capture the full screen, because it
  includes the user's other windows. `cacheDisplay` doesn't draw PDF pages or glass effects.
- Limits of the test environment:
  - Synthetic mouse drags don't select text in PDFKit. Set the selection in code instead.
  - Without Accessibility permission, you can't send key presses or open menus. Tell the user what
    you couldn't verify.
- Never test against the user's own documents or sidecars. Copy the PDF (and its `.synctex.gz`
  and `.highlights.json`) into the scratchpad and open the copy. A model that is shown a PDF
  writes the sidecar next to it.
- When you start a built app for a test, pass `-ApplePersistenceIgnoreState YES`. Otherwise
  macOS reopens the user's last documents in it.
- Remove any `UserDefaults` you set during tests (`defaults delete com.pks.pkspdfview <key>`).

## Conventions

- Use the modern APIs: Observation (not `ObservableObject`), Swift concurrency (not GCD, except the
  vnode source), `Task.sleep(for:)`, and `glassEffect` for floating UI.
- When a feature or shortcut changes, update the feature list in `README.md`.
- To regenerate the app icon, run `swift Tools/make-icon.swift icon.png` to render it at
  1024×1024. Then resize it with `sips -z` into each file listed in
  `Assets.xcassets/AppIcon.appiconset/Contents.json` (16 to 512 pt, at 1× and 2×).
