# Changelog

All notable changes to SandWork are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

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
- Test suite, performance benchmark (`scripts/benchmark.sh`) and acceptance checklist.