# Changelog

All notable changes to SandWork are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - 2026-12-20

### Added

- Initial repository structure, Apache-2.0 license, contribution guide, security policy and CI.
- Core library (`SandWorkKit`) with:
  - Multiple workspaces and content-addressed object storage with per-change version snapshots, rollback and diff.
  - Workspace path guard and local rule guard engine (safety baseline + global rules + session rules).
  - Document handlers for Markdown/TXT/CSV, DOCX, XLSX, PPTX and read-only PDF.
  - Bring-your-own-key AI providers (OpenAI-compatible, Anthropic, Ollama/LM Studio), streaming chat and tool-calling agent loop.
  - Push to source with "new version" default and confirmed "replace original" with automatic backup.
  - On-device voice input (push-to-talk and hands-free mode) with optional spoken replies.
- SwiftUI macOS app with three-pane workspace, AI sidebar, rules editor, version history and settings.
- **应用窗口 (App window) mode:** the former 停靠 mode is now a true virtual app window — the real default-app window is minimized to the Dock while the content pane's 应用窗口区 presents an interactive live copy with the real title bar, toolbar, and traffic lights; clicks, drags, scroll, keyboard shortcuts, and Chinese IME input are forwarded to the real window; modal dialogs temporarily restore the real window; Dock restore returns the file to 预览; quitting SandWork restores all managed windows.
- **Virtual desktop & computer takeover:** fourth content mode 虚拟界面 mirroring the real desktop (SandWork windows excluded) via ScreenCaptureKit; session-only 接管电脑 authorization with Accessibility-tree-first computer tools (10 tools), vision-screenshot fallback, floating click-through window handling, sidebar toggle, and global stop shortcut ⌃⌥⌘. .
- **Hash-aware incremental reads & context compaction:** file tools return SHA-256 short content hashes; `ContextCompactor` folds older long tool results and, above a larger threshold, replaces older turns in the model request with a structured rolling summary while keeping the full stored/displayed transcript.
- Test suite, performance benchmark (`scripts/benchmark.sh`) and acceptance checklist.