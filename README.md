# TidyText for Nextpad++ (macOS)

macOS port of the Windows Notepad++ plugin **TidyText** (GPL-2). Highlights and
repairs non-printing and mis-encoded text:

- no-break spaces, soft hyphens, zero-width characters, stray BOMs,
  line/paragraph separators, stray C0/C1 control characters
- chopped-high-byte typography (`It<0x19>s` → `It's` with a curly quote)
- full UTF-8-read-as-Latin-1 mojibake runs (`cafÃ©` → `café`), including
  absorbing the stray space an encoding-damaged apostrophe leaves behind
- **Send Selection to ChatGPT / Claude / Gemini** — copies the selection and
  opens the chat (with the text pre-filled where the site supports `?q=`)
- **Add TidyText to Right-Click Menu** — inserts its commands into
  `contextMenu.xml` (backup kept as `contextMenu.xml.tidytext.bak`)

Menu: Plugins ▸ TidyText — Highlight / Clear / Replace (single undo step),
Next Match (⌘⌥F7) / Previous Match (⌘⌥⇧F7).

## Port notes

- The scan/repair core is byte-level UTF-8 and ports verbatim — buffers are
  always UTF-8 on this host.
- `SCI_GETSELTEXT` returns the length **without** NUL in this Scintilla 5
  (the Windows-era `len <= 1` empty check was adjusted).
- Windows default shortcuts Alt+F7/Alt+Shift+F7 become ⌘⌥F7/⌘⌥⇧F7 (the host
  applies plugin chords only when they carry Cmd or Ctrl).
- Indicator number via `NPPM_ALLOCATEINDICATOR`; style re-applied per editor
  view at use time (views are per tab here).
- No 1.1.5-only API — works on host 1.1.3+.

## Build

```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release
make -C build -j8
make -C build install   # → ~/Library/Application Support/Nextpad++/plugins/TidyText/
```
