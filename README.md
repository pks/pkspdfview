# PKS PDF View

A small native macOS PDF viewer (Apple silicon, macOS 26+) with a text marker and SyncTeX.

Built with SwiftUI (window content, toolbar, menus, settings), PDFKit (rendering, selection,
annotations), AppKit `NSDocument` (open/save/autosave/recents, file presenting) and Swift 6
strict concurrency with main-actor default isolation. No third-party dependencies.

![Text marker, the comment tool with notes in the page margins, find, forward search flashing single matrix rows, and a rebuild whose changed lines stay marked until each is clicked](docs/demo.gif)

## Features

- **Single page** (⌘1) and **continuous scroll** (⌘2) views; zoom (⌘+ / ⌘- / ⌘0 actual size / ⌘9 fit).
- **Arrow keys**: in continuous mode ↑/↓ scroll; in single-page mode ↑/↓ scroll within the page
  and turn the page at its top/bottom edge, ←/→ turn pages.
- **Text marker** (⌃⌘H or the highlighter button): every text selection becomes a highlight in
  the chosen color. ⇧⌘H highlights the current selection. Right-click a highlight to remove it or
  change its color. Undo/redo works. Highlights are saved into the PDF (autosave, or ⌘S).
- **Comments** (⌃⌘C or the speech-bubble button): the comment tool turns every text selection
  into a highlight and asks for a comment (⌘↩ saves). ⇧⌘C comments on the current selection;
  right-click a highlight to add, edit or remove its comment. Comments appear as notes in the
  page margin nearer to the highlight, connected by a thin line. Double-click a note to edit it.
  They are saved in the PDF's standard `/Contents` field (shown by other viewers too) and, for
  LaTeX output, in the sidecar below, together with the quoted text and the source line, so an
  LLM can read them.
- **Highlights survive recompiles**: a LaTeX build replaces the PDF and every annotation in it.
  For PDFs with SyncTeX data, each highlight is also anchored to its source line and its text,
  in `<name>.highlights.json` next to the PDF: a [W3C Web Annotation](https://www.w3.org/TR/annotation-model/)
  collection, where each highlight targets the PDF (quote with prefix/suffix, plus an RFC 8118
  `page=…&viewrect=…` fragment) and the TeX source (RFC 5147 `line=…` fragment plus the line's
  text), with its color as a CSS rule and its comment as a `TextualBody`. After a rebuild (or
  when the PDF is opened again) the source line is found again by its content, even if lines
  were added above it. Forward search places it in the new PDF, and the highlight goes on the
  same text there, using the surrounding words to pick the right occurrence. A highlight whose
  text is gone (e.g. commented out) is reported once and kept in the sidecar; it comes back
  when its text does. Renaming the PDF takes the sidecar along.
- **Auto-reload** when the PDF changes on disk (e.g. after `latexmk`), keeping page, zoom and scroll
  position. Text lines that are new or changed since the previous version get a subtle pink, dashed
  highlight that fades after about a second — or, with *Keep change highlights until clicked* in
  Settings, each one stays (following scrolling and zooming) until you click it.
- **Remembers where you were**: reopening a PDF goes back to the page, position and zoom it had
  when it was closed.
- **Multiple PDFs** open side by side, each in its own window (no window tabs).
- **Find** (⌘F): matches are highlighted as you type, the current one in orange. Return / ⌘G for
  the next match, ⇧Return / ⇧⌘G for the previous, ⌘E searches for the selected text, Esc closes.
  Spaces in the query also match line breaks; **Aa** toggles case-sensitive matching. The search
  is re-run after a reload. Stops at 1000 matches.
- **Print** (⌘P).
- **Full screen** hides the toolbar and menu bar; move the pointer to the top edge to reveal them.
- **SyncTeX** (native parser for `.synctex.gz` / `.synctex`; no `synctex` binary needed):
  - *Inverse search*: ⌘-click (or right-click → Show in Source) opens your editor at the line.
    Configure the editor in Settings (⌘,); presets for VS Code, Cursor, Zed, Sublime, BBEdit,
    TextMate, MacVim, Neovim (nvr), Emacs, or any command with `%file` and `%line`. The command is
    split into arguments (quotes are honoured) and run directly, without a shell, so a crafted
    `.synctex` file cannot inject commands; the program is found via your login shell's `PATH`.
  - *Forward search*: `bin/pkspdfview-displayline [-g] LINE PDFFILE [TEXSOURCEFILE]`
    (Skim-compatible arguments) scrolls to and flashes the line. It just opens
    `pkspdfview://forward?pdf=…&source=…&line=…[&background=1]`.


## Build

```sh
xcodebuild -project PKSPDFView.xcodeproj -scheme PKSPDFView -configuration Release \
  -derivedDataPath build/DerivedData build
cp -R build/DerivedData/Build/Products/Release/PKSPDFView.app /Applications/
ln -s "$PWD/bin/pkspdfview-displayline" /usr/local/bin/   # optional, for forward search
```

Or open `PKSPDFView.xcodeproj` in Xcode and run. The app is not sandboxed, because
inverse search has to launch your editor.

### Editor setup examples

- **VS Code (LaTeX Workshop)**: `"latex-workshop.view.pdf.external.synctex.command": "/path/to/pkspdfview-displayline"`,
  `"latex-workshop.view.pdf.external.synctex.args": ["%LINE%", "%PDF%", "%TEX%"]`.
- **Vim (vimtex)**: `let g:vimtex_view_method = 'general'`,
  `let g:vimtex_view_general_viewer = 'pkspdfview-displayline'`,
  `let g:vimtex_view_general_options = '-g @line @pdf @tex'`.
- **latexmk** needs `-synctex=1` (e.g. `$pdflatex = 'pdflatex -synctex=1 %O %S';`).

## Layout

```
PKSPDFView/App        SwiftUI App, app delegate (file + URL opening), menu commands
PKSPDFView/Document   NSDocument subclass, file watcher, per-window view model
PKSPDFView/Views      SwiftUI document view/toolbar, PDFView subclass, settings
PKSPDFView/SyncTeX    gzip reader, SyncTeX parser + forward/inverse search, editor launcher
PKSPDFView/Assets.xcassets  app icon (regenerate with `swift Tools/make-icon.swift icon.png`)
bin/                  pkspdfview-displayline forward-search helper
Tools/                icon generator
Examples/             sample.tex for trying SyncTeX
docs/                 README demo GIF
```
