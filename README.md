# PKS PDF View

Native macOS PDF viewer with a text marker, comments and SyncTeX. Apple silicon, macOS 26+.
SwiftUI, AppKit and PDFKit; no third-party dependencies.

![Text marker, the comment tool with notes in the page margins, find, forward search flashing single matrix rows, and a rebuild whose changed lines stay marked until each is clicked](docs/demo.gif)

## Features

- **Views**: single page (⌘1), continuous (⌘2). Zoom ⌘+ / ⌘- / ⌘0 actual size / ⌘9 fit.
- **Arrow keys**: ↑/↓ scroll; in single-page mode they turn the page at its edge, ←/→ turn pages.
- **Text marker** (⌃⌘H): selections become highlights in the chosen color. ⇧⌘H highlights the
  current selection. In tables, a click highlights the whole cell; a drag that selects nothing
  highlights the text inside the dragged box (e.g. a column). Works in tables with shaded cells,
  where PDFKit's own selection has no usable shape. Right-click to recolor or remove. Undo works. Saved into the PDF (⌘S or
  autosave).
- **Comments** (⌃⌘C): selections become highlights with a comment (⌘↩ saves). ⇧⌘C comments on
  the current selection; right-click a highlight to add, edit or remove one. Shown as notes in
  the nearer page margin; double-click to edit, right-click to edit or remove the comment or
  the whole highlight. Saved in the PDF's `/Contents`.
- **Highlights survive recompiles** (needs SyncTeX): highlights and comments are anchored to their
  text and source line in `<name>.highlights.json`, a
  [W3C Web Annotation](https://www.w3.org/TR/annotation-model/) collection that an LLM can read.
  After a rebuild they're placed again, even if lines moved. A highlight whose text is gone is
  kept and comes back with the text. Changes other programs make to the sidecar (an editor, an
  LLM) show up at once; annotations in it that are not highlights of this app are kept.
- **Auto-reload** on change (e.g. `latexmk`), keeping page, zoom and position. Changed lines
  flash pink; with *Keep change highlights until clicked* (Settings) each stays until clicked.
- **Remembers** page, position and zoom per file.
- **Find** (⌘F): Return / ⌘G next, ⇧Return / ⇧⌘G previous, ⌘E use selection, Esc closes.
  Spaces match line breaks; **Aa** for case. Re-runs after reload; stops at 1000 matches.
- **Print** (⌘P). **Full screen** hides toolbar and menu bar until the pointer reaches the top.
- **SyncTeX** (native `.synctex(.gz)` parser):
  - *Inverse search*: ⌘-click opens your editor at the line. Set the editor in Settings (⌘,):
    presets for VS Code, Cursor, Zed, Sublime, BBEdit, TextMate, MacVim, Neovim (nvr), Emacs, or
    any command with `%file` and `%line`. Runs without a shell, so a crafted `.synctex` file
    can't inject commands.
  - *Forward search*: `bin/pkspdfview-displayline [-g] LINE PDFFILE [TEXSOURCEFILE]`
    (Skim-compatible) scrolls to and flashes the line, via
    `pkspdfview://forward?pdf=…&source=…&line=…[&background=1]`.

## Build

```sh
xcodebuild -project PKSPDFView.xcodeproj -scheme PKSPDFView -configuration Release \
  -derivedDataPath build/DerivedData build
cp -R build/DerivedData/Build/Products/Release/PKSPDFView.app /Applications/
ln -s "$PWD/bin/pkspdfview-displayline" /usr/local/bin/   # optional, for forward search
```

Not sandboxed, because inverse search launches your editor.

### Editor setup

- **VS Code (LaTeX Workshop)**: `"latex-workshop.view.pdf.external.synctex.command": "/path/to/pkspdfview-displayline"`,
  `"latex-workshop.view.pdf.external.synctex.args": ["%LINE%", "%PDF%", "%TEX%"]`.
- **Vim (vimtex)**: `let g:vimtex_view_method = 'general'`,
  `let g:vimtex_view_general_viewer = 'pkspdfview-displayline'`,
  `let g:vimtex_view_general_options = '-g @line @pdf @tex'`.
- **latexmk** needs `-synctex=1` (e.g. `$pdflatex = 'pdflatex -synctex=1 %O %S';`).

## Layout

```
PKSPDFView/App        app, app delegate, menu commands
PKSPDFView/Document   NSDocument, view model, highlight anchoring
PKSPDFView/Views      window content, PDFView subclass, overlays, settings
PKSPDFView/SyncTeX    SyncTeX parser, gzip reader, editor launcher
bin/                  forward-search helper
Tools/                icon generator
Examples/             sample.tex for trying SyncTeX
docs/                 demo GIF
```
