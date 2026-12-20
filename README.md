# SandWork

[简体中文](README.zh-CN.md) | English

**SandWork is a local-first macOS workspace for editing documents with AI — without ever touching your source files.**

Reference files from anywhere on your Mac. SandWork copies them into an isolated workspace, lets you and an AI assistant work on the copies side by side, keeps a content-addressed version of every change, and only writes back to the source location when you explicitly choose to push.

## Why SandWork

- **Your source files stay read-only.** Referencing a file copies it into SandWork's own workspace directory. Nothing writes to the original path until you press Push.
- **AI with guardrails that never get forgotten.** A read-only safety baseline, user-editable global rules, and per-conversation rules are injected into every single model request — and enforced again by a local guard engine that the model cannot bypass.
- **Built for real office files.** Built-in editors for Markdown, text and CSV; `.docx`, `.xlsx`, `.pptx` and `.pdf` use the middle-pane 内容区模式 (预览 / 应用窗口 / 并排 / 虚拟界面) plus “用默认应用打开” on the workspace copy — whatever app macOS uses for that file type — while SandWork edits DOCX/XLSX/PPTX directly with a built-in pure-Swift OOXML engine (text, styles, tables, images, formulas, charts, SmartArt, animations, macros) and converts between common formats; PDF is read-only and can be converted to editable formats. AI edits change the current working copy directly and each reply automatically creates a version. Large files (100 MB+, thousands of pages) are handled with copy-on-write clones and content-addressed storage.
- **Fast and native.** SwiftUI + Swift, macOS 26+, no Electron, minimal dependencies.
- **Bring your own model.** OpenAI-compatible endpoints, Anthropic, and local models via Ollama / LM Studio. API keys are stored in the macOS Keychain. No SandWork account or backend.
- **Voice and text.** On-device streaming speech recognition (push-to-talk and an optional hands-free mode you can interrupt), plus optional spoken replies.
- **Virtual desktop + computer takeover.** The 虚拟界面 mode mirrors the real desktop (excluding SandWork's own windows) inside the content pane. Clicking 接管电脑 grants the AI a session-only authorization to operate the whole desktop — Accessibility tree first, screenshots only as a vision fallback. Stop with the button or the global shortcut ⌃⌥⌘.; switching back to 预览 or 应用窗口 never revokes an active takeover.
- **Token-aware context.** File tools return short SHA-256 content hashes so the model re-reads only what changed; older oversized tool results are folded into compact stubs and, above a larger threshold, older turns are replaced in the model window by a structured summary while the full transcript stays visible in the UI.

## Requirements

- macOS 26 or later (Apple silicon recommended)
- Xcode 27 with Swift 6
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) to generate the Xcode project
- No third-party Swift packages are required

## Quick start

```bash
# Generate the Xcode project and open it
xcodegen generate
open SandWork.xcodeproj

# Run the core test suite
cd Packages/SandWorkKit && swift test

# Run the performance benchmark
./scripts/benchmark.sh
```

## Repository layout

```
App/SandWork/                 SwiftUI app target (views, app model, voice/hotkey integration)
Packages/SandWorkKit/         Core library: workspace, versions, guard engine, document handlers, AI client
  Sources/SandWorkKit/
  Tests/SandWorkKitTests/
docs/                         Architecture, rule guard, acceptance criteria, development notes
scripts/                      Benchmark and release helper scripts
project.yml                   XcodeGen project definition
```

## Documentation

- [Architecture](docs/architecture.md)
- [Rule Guard](docs/rules-guard.md)
- [Acceptance Criteria](docs/acceptance.md)
- [Development Guide](docs/development.md)
- [Terminology](docs/terminology.md)
- [Changelog](CHANGELOG.md)

## Contributing

Contributions are welcome. Please read [CONTRIBUTING.md](CONTRIBUTING.md) and our [Code of Conduct](CODE_OF_CONDUCT.md) first. To report a vulnerability, follow [SECURITY.md](SECURITY.md).

## License

Licensed under the [Apache License 2.0](LICENSE).

Copyright 2026 The SandWork Authors.