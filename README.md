<p align="center"><img src="docs/images/icon.png" width="128" alt="Marked app icon"></p>

<h1 align="center">Marked</h1>

<p align="center">A small, fast, native Markdown editor for macOS.</p>

<p align="center"><a href="https://github.com/muhleake/marked/releases/latest/download/Marked.dmg"><b>Download Marked for macOS</b></a></p>

Marked is a native Markdown editor for the Mac: your text on the left, a live GitHub-style preview on the right, and a small formatting toolbar on top. It opens in about 0.4 seconds, uses no CPU when idle, and never connects to the network. The whole app is under 3 MB. ([Measurements](docs/REPORT.md))

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/screenshot-dark.png">
  <img src="docs/images/screenshot.png" alt="Marked with the Markdown editor on the left and the rendered preview on the right">
</picture>

## Features

- **Live preview** of tables, task lists, footnotes, code and images, in light or dark mode.
- **Matched scrolling:** scroll either side and the other shows the same place, from top to bottom.
- **Formatting toolbar and [shortcuts](#keyboard-shortcuts)** that toggle on and off, plus lists that continue themselves.
- **A real Mac app:** tabs, autosave, version history, find and replace, spell check and printing.
- **Quick Look:** press Space on a Markdown file in Finder to see it rendered.
- **Export** to PDF, or copy as HTML.

It opens `.md`, `.markdown`, `.mdown` and `.txt` files, and nothing else. There are no accounts, telemetry or cloud sync. The [behavior reference](docs/BEHAVIOR.md) covers the details, including zoom, line numbers, front matter and text encodings.

## Install

1. [Download Marked.dmg](https://github.com/muhleake/marked/releases/latest/download/Marked.dmg), open it, and drag Marked to Applications.
2. Open Marked. macOS says it can't verify the app, because Marked isn't notarized by Apple. Click Done.
3. Open System Settings ▸ Privacy & Security, scroll down, and click **Open Anyway**.

You only need to do this once. Marked needs macOS 14 or later and has only been tested on macOS 27 (most recently 27.3) on Apple silicon. It doesn't update itself, so check [Releases](https://github.com/muhleake/marked/releases) for new versions.

To make Marked the default app for a file type, use Finder: Get Info on a file ▸ Open with: Marked ▸ Change All.

## Keyboard shortcuts

| Action | Shortcut | Action | Shortcut |
| --- | --- | --- | --- |
| Bold | ⌘B | Bulleted list | ⇧⌘8 |
| Italic | ⌘I | Numbered list | ⇧⌘7 |
| Strikethrough | ⇧⌘X | Task list | ⇧⌘T |
| Heading 1–6 | ⌘1–⌘6 | Quote | ⇧⌘. |
| Link | ⌘K | Inline code | ⌥⌘C |
| Image | ⇧⌘I | Code block | ⇧⌘C |
| Table | ⌥⌘T | Horizontal rule | ⇧⌘- |
| Cycle layout | ⌥⌘P | Zoom both panes | ⌘+ / ⌘− / ⌘0 |
| Editor text size | ⌃⌘= / ⌃⌘- / ⌃⌘0 | Zoom preview only | ⌥⌘= / ⌥⌘- / ⌥⌘0 |

The ⇧⌘8, ⇧⌘7, ⇧⌘. and ⇧⌘- shortcuts assume a US keyboard layout.

## Build from source

You only need this to change the code. It requires:

- Xcode (tested with 27.1)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`

```bash
make run
```

| Command | What it does |
| --- | --- |
| `make build` | Builds a debug copy |
| `make run` | Builds it and opens it |
| `make test` | Runs the tests |
| `make install` | Builds a release copy and puts it in `/Applications` |
| `make dmg` | Packages the release build as `build.noindex/Marked.dmg` |
| `make icon` | Redraws the app icon from `assets/AppIcon.svg` |

The Xcode project is generated from `project.yml` and isn't checked in; the Makefile takes care of it. Builds are ad-hoc signed, so you don't need an Apple developer account.

## Project layout

```
Marked/
  App/         App delegate and the main menu (built in code)
  Document/    NSDocument subclass, document controller, file encoding
  Window/      Document window, split view, layouts
  Editor/      Text view, tinting, Markdown commands, list handling, status counts
  Preview/     cmark rendering, WKWebView preview, printing, content blocking
  Toolbar/     NSToolbar setup
  Settings/    Preferences and the Settings window
  Resources/   App icon
MarkedQuickLook/
               Finder Quick Look preview extension
MarkedTests/   Unit and in-app integration tests
assets/        Vector source for the app icon
scripts/       Icon rendering and disk image scripts
docs/          Report, spec, build log and behavior reference
project.yml    XcodeGen project definition
Makefile       Build, test, run and install
```

## Documentation

- [Changelog](CHANGELOG.md)
- [Project and performance report](docs/REPORT.md)
- [Original spec](docs/SPEC.md)
- [Build log and acceptance results](docs/PROGRESS.md)
- [Behavior reference](docs/BEHAVIOR.md)

## Dependencies

The only third-party dependency is [swift-cmark](https://github.com/apple/swift-cmark), Apple's fork of cmark-gfm, which is BSD-2-Clause licensed. It's pinned to a specific revision in `project.yml`.

## Acknowledgments

Some early inspiration came from [MarkEdit](https://github.com/MarkEdit-app/MarkEdit), another Markdown editor for the Mac. Marked's code is its own.

## License

Marked isn't affiliated with the commercial Marked 2 app.

Marked is released under the [MIT License](LICENSE). Versions up to and including 1.1 were released under the Unlicense, and those copies keep that license.

swift-cmark keeps its own BSD-2-Clause license. Its notice is included in the app, at `Contents/Resources/Licenses`, alongside Marked's.
