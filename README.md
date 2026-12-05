# PKS PDF View

A small native macOS PDF viewer (Apple silicon, macOS 26+) with a text marker and SyncTeX.

Built with SwiftUI (window content, toolbar, menus, settings), PDFKit (rendering, selection,
annotations), AppKit `NSDocument` (open/save/autosave/recents, file presenting) and Swift 6
strict concurrency with main-actor default isolation. No third-party dependencies.

## Features

- **Single page** (⌘1) and **continuous scroll** (⌘2) views; zoom (⌘+ / ⌘- / ⌘0 actual size / ⌘9 fit).
- **Arrow keys**: in continuous mode ↑/↓ scroll; in single-page mode ↑/↓ scroll within the page
  and turn the page at its top/bottom edge, ←/→ turn pages.
- **Text marker** (⌃⌘H or the highlighter button): every text selection becomes a highlight in
  the chosen color. ⇧⌘H highlights the current selection. Right-click a highlight to remove it or
  change its color. Undo/redo works. Highlights are saved into the PDF (autosave, or ⌘S).
- **Auto-reload** when the PDF changes on disk (e.g. after `latexmk`), keeping page, zoom and scroll
  position. Text lines that are new or changed since the previous version get a subtle pink, dashed
  highlight that fades after about a second — or, with *Keep change highlights until clicked* in
  Settings, stays until you click in the document.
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

Note: a LaTeX recompile rewrites the PDF, so highlights made on a LaTeX output are lost on the
next build. That is inherent to storing them in the PDF.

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
```
