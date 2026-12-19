# Architecture

SandWork is a native macOS document workbench. You reference files from anywhere on disk; SandWork copies them into an isolated workspace, you and the AI edit the copies, every change becomes an immutable version, and results only travel back to the source location through an explicit **Push**.

This document describes the design as implemented in `Packages/SandWorkKit` (core library) and `App/SandWork` (SwiftUI app).

## 1. Design goals and non-goals

Goals, in priority order:

1. **Source safety.** Referenced source files are never opened for writing by the core library except in `WorkspaceManager.push(mode:replaceConfirmed:)`. Every other file operation is confined to a workspace root and checked by `WorkspacePathGuard`.
2. **Speed on the working copy.** Imports, snapshots, rollbacks, and pushes use APFS copy-on-write (`clonefile(2)`) whenever possible, so a 100 MB file costs milliseconds rather than a full copy. SHA-256 is streamed in 4 MB chunks.
3. **Rules that cannot be forgotten.** The rule-guard system prompt is rebuilt from scratch before *every* model request, and the same rules are enforced in code by `LocalGuard` regardless of what the model says.
4. **Real office files.** Markdown/TXT/CSV are edited in-app; DOCX/XLSX/PPTX are opened in their default macOS app via working-copy hand-off while SandWork parses OOXML directly for AI reads/writes; PDF is read-only text extraction.
5. **Zero third-party dependencies.** ZIP reading/writing, OOXML text editing, diffing, SSE parsing, and key import all live in the repository.
6. **Extensibility through protocols and configuration.** Document formats, AI providers, secret stores, and rules are protocols or plain JSON configuration. A plugin runtime is intentionally out of scope for v0.1.

Non-goals for v0.1: Windows/Linux, cloud sync, accounts or an official backend, Word track-changes integration, OCR for scanned PDFs, real-time collaboration.

## 2. Module layout

```
App/SandWork/                     SwiftUI app target (macOS 26+)
  SandWorkApp.swift               @main, WindowGroup, menu commands, Settings scene
  AppModel.swift                  @MainActor ObservableObject: all UI state and coordination
  Services/
    HotKeyManager.swift           Carbon global hotkey (⌥Space toggles voice input)
    VoiceInputService.swift       SpeechAnalyzer / SpeechTranscriber on-device streaming STT
    SpeechReader.swift            AVSpeechSynthesizer spoken replies
  Views/                          MainView, SidebarView, EditorPaneView, AISidebarView,
                                  RulesPanelView, PushSheet, DiffSheet, SettingsView, Components
Packages/SandWorkKit/             Core library (no UI, no AppKit/SwiftUI)
  Support/                        AppPaths, SandWorkError, Hashing, FileOperations, JSONCoding
  Models/                         DocumentKind, Workspace/FileVersion/Push*, Rule, AppSettings, Conversation
  Workspace/                      WorkspacePathGuard, DiffEngine (Myers), WorkspaceManager
  Guard/                          RuleStore, LocalGuard, RuleGuardEngine
  Documents/                      DocumentHandler, DocumentService, ZipArchive, XMLSupport,
                                  OOXMLHandlers (DOCX/PPTX), XlsxHandler, PdfHandler
  AI/                             AIMessage/AIProvider, OpenAICompatibleProvider, AnthropicProvider,
                                  SecretStore, SettingsStore, AgentToolbox, AgentRunner, MockAIProvider
  Sources/SandWorkBench/          Release-mode performance baseline executable
  Tests/SandWorkKitTests/         Unit and integration tests (scripted MockAIProvider + URLProtocol stubs)
```

Dependency direction: `App → SandWorkKit`. `SandWorkKit` has no UI or AppKit dependency (it uses Foundation, CryptoKit, Compression, PDFKit, Security only).

## 3. On-disk layout

All mutable state lives under `~/Library/Application Support/SandWork` (`AppPaths`):

```
workspaces/
  <workspace-uuid>/
    workspace.json                 Workspace metadata (files, versions, push history)
    files/                         Working copies; names equal `displayName`
    conversations/
      <conversation-uuid>.json     Conversation: file scope, session rules, message history
objects/
  <first2>/<sha256>                Content-addressed immutable version objects
derived/                           Optional extraction cache
config/
  global-rules.json                User-editable global rules
  settings.json                    Providers (no secrets), active provider, voice settings
```

Referenced files are copied into `files/` on import; the original path is stored only as `WorkspaceFile.originalPath` (a string). Nothing in the app data directory ever links back to the source for writing.

Secrets are **not** in `settings.json`: API keys live in the macOS Keychain (`KeychainSecretStore`, service `dev.sandwork.SandWork`, account `provider-<uuid>`), referenced by `AIProviderConfig.secretID`.

## 4. Core data model

| Type | Key fields | Notes |
| --- | --- | --- |
| `Workspace` | `id`, `name`, `files`, timestamps | One workspace per isolated copy set. |
| `WorkspaceFile` | `id`, `displayName`, `originalPath?`, `kind`, `versions`, `currentVersionID`, `pushHistory` | `originalPath == nil` means the file was created inside the workspace and cannot be pushed. |
| `FileVersion` | `id`, `number`, `objectHash`, `byteSize`, `reason`, `actor`, `summary`, `createdAt` | Immutable snapshot pointer into `objects/`. |
| `VersionReason` | `imported`, `manualSave`, `aiTurn`, `externalSave`, `rollback`, `prePush` | Why a snapshot exists. |
| `VersionActor` | `user`, `ai`, `system` | Who triggered it. |
| `PushRecord` | `mode`, `destinationPath`, `backupPath?`, `createdAt` | Append-only push audit trail per file. |
| `Conversation` | `id`, `workspaceID`, `title`, `fileIDs`, `sessionRules`, `messages` | `messages` never contains the rule-guard system message; it is rebuilt per request. |
| `Rule` | `id`, `title`, `content`, `isEnabled` | Used for global and session rules. |

`workspace.json` is loaded and saved under an `NSRecursiveLock` for every mutation (`WorkspaceManager` serializes all metadata access), which keeps concurrent UI tasks and AI turns consistent without a database.

## 5. Source isolation and versioning

### 5.1 Import (`WorkspaceManager.importFiles`)

1. Resolve symlinks and require a regular file.
2. Pick a collision-free `displayName` inside `files/` (`report.md`, `report 2.md`, …).
3. Clone the source into `files/<displayName>` (`FileOperations.cloneOrCopy`: `clonefile`, falling back to `FileManager.copyItem` across volumes).
4. Hash the working copy with streaming SHA-256.
5. Store the object at `objects/<xx>/<hash>` by cloning to a temp file in the same directory and `rename(2)`-ing it into place; if the object already exists, reuse it.
6. Append version 1 with reason `imported` and save workspace metadata.

The source is only read by `clonefile(2)`/copy input; it is never opened for writing.

### 5.2 Snapshot (`WorkspaceManager.snapshot`)

* Hash the working copy.
* If the hash equals the current version's hash and `force == false`, return `nil` (no duplicate version).
* Otherwise ensure the object exists (same temp + rename), append a `FileVersion` with `number = versions.count + 1`, set `currentVersionID`, save.

Snapshots are created in these situations:

| Trigger | Reason | Actor |
| --- | --- | --- |
| Import | `imported` | `system` |
| Manual save in the built-in editor / “创建快照” | `manualSave` | `user` |
| End of an AI turn that dirtied the file | `aiTurn` | `ai` |
| Office working copy saved by the default external app (polled every second) | `externalSave` | `system` |
| Rollback | `rollback` | `user` |
| Immediately before any push | `prePush` | `user` |

### 5.3 Rollback

`rollback(workspaceID:fileID:to:)` verifies the target object exists, atomically replaces the working copy with a clone of that object (`replaceAtomically`: clone to `.sandwork-tmp-<uuid>` in the destination directory, then `rename`), and immediately records a **new** version with reason `rollback` and `force: true`. History is append-only; a rollback never deletes versions. Rollback only affects the workspace copy — the source file is untouched.

### 5.4 Diff

`DiffEngine` implements a Myers line diff. `WorkspaceManager.diff` produces a line-level diff between two versions using `text(for:kind:)` (plain text decoded as UTF-8, OOXML/PDF through `DocumentService` extraction). When either side cannot be extracted as text, the result is a `isBinary` diff with a byte-size summary.

## 6. Push

Push is deliberately **not** available as an AI tool. It is only reachable from the UI (`PushSheet`) and `WorkspaceManager.push`.

### 6.1 Preview (`previewPush`)

Returns `PushPreview`: original path, whether the original still exists, whether contents differ (SHA-256 comparison), a diff summary produced by `DiffEngine`, the next free `新增版本` name (`name_v2.ext`, incrementing), and the candidate backup filename. If the working copy matches the original, `sourceChanged == false` and the UI tells the user there is nothing to push.

### 6.2 Push modes

* **新增版本 (`PushMode.newVersion`, default).** Clone the working copy into the source directory under `FileOperations.uniqueVersionName` (`base_v2.ext`, `base_v3.ext`, …). The original file is never touched — even if its content differs from the base snapshot.
* **替换原文件 (`PushMode.replaceOriginal`).** Requires `replaceConfirmed: true`; without it the call throws `SandWorkError.confirmationRequired("替换原文件")`. The UI’s `PushSheet` only passes `true` after the user explicitly confirms in a second step. The sequence is:
  1. If the source directory is missing → `sourceNotFound`.
  2. If the original exists → clone it to `<base>.backup-yyyyMMdd-HHmmss.ext` in the same directory (collision suffix `-2`, `-3`, …).
  3. Clone the working copy to a hidden temp file in the source directory and `rename(2)` it over the original (atomic replacement).
  4. If the original did not exist, push recreates it with no backup.

Every push first takes a `prePush` snapshot so the pushed state is reproducible inside the workspace, then appends a `PushRecord` to the file's history. Generated files (`originalPath == nil`) cannot be pushed.

### 6.3 What "source safety" covers — and does not

* Core guarantee: no code path in `SandWorkKit` writes to a source path except `push` (clone into source dir for `newVersion`; backup + atomic replace for `replaceOriginal`).
* The AI has no push tool and no shell; its tools are confined to `files/` by `LocalGuard` and the file scope.
* SandWork is distributed outside the App Sandbox (DMG, ad-hoc/Developer ID signing), so the OS does not enforce the boundary — SandWork’s own path guard does. Users are expected to review the confirmed push dialog, especially `替换原文件`.

## 7. Path guard and local guard

`WorkspacePathGuard` (in `Workspace/WorkspacePathGuard.swift`):

* `canonical(root)` resolves symlinks in the root once.
* `resolve(rawPath, inside:)` rejects empty strings and NUL bytes, builds a candidate relative to the canonical root (or accepts an absolute path inside the root), resolves symlinks even for not-yet-existing leaf paths (`resolvingSymlinksForPossiblyMissing` resolves the deepest existing ancestor and re-appends missing components), then requires the result to be strictly inside the root. Existing symlinks inside the root that point outside fail containment.
* `resolveForWrite(rawPath, inside:)` additionally walks every relative path component from the root with `lstat(2)` and throws `symlinkWriteDenied` if any component is a symbolic link — so a write never follows a link to another file inside or outside the root.
* `isInside` compares path-prefix with a trailing `/` guard so `/root-other` is not considered inside `/root`.

`LocalGuard` (see [rules-guard.md](rules-guard.md) for the full table) turns these path checks into per-operation decisions (`allow`, `requireConfirmation`, `deny`). `AgentToolbox` calls it before every read/write/create/delete and also re-evaluates after a confirmation to close the “confirmed a different path” gap. All tool calls operate on `files/` (`LocalGuard.filesRoot`).

## 8. Rule guard

`RuleGuardEngine.buildSystemPrompt(globalRules:sessionRules:context:)` produces the system message in this fixed order:

1. Safety baseline (5 built-in rules, read-only, always present).
2. Global rules (enabled, non-empty).
3. Session rules (enabled, non-empty).
4. Current context: workspace name, scoped files for this conversation, available tools, and a reminder that there is no push tool.

`AgentRunner` calls it at the top of **every** loop iteration, so it is injected fresh on every provider request no matter how long `conversation.messages` has grown. The system prompt is never persisted in conversation history. Conflict priority: safety baseline > global rules > session rules.

See [rules-guard.md](rules-guard.md) for the prompt format, defaults, and the local enforcement matrix.

## 9. AI agent loop

`AgentRunner.run(workspaceID:conversation:globalRules:provider:confirmationHandler:)` returns an `AsyncThrowingStream<AgentEvent, Error>` and runs on a background `Task`:

```
messages = conversation.messages
for iteration in 0..<maxIterations (default 8):
    prompt = ruleGuard.buildSystemPrompt(live workspace + conversation.fileIDs + sessionRules)
    stream provider.stream(messages: [.system(prompt)] + messages, tools: toolbox.tools)
        .textDelta  → forward text to UI
        .completed  → collect round text and tool calls
    append assistant message (text + toolCalls)
    if no tool calls → finished
    for each tool call:
        emit toolStarted; result = await toolbox.execute(call); append tool message; emit toolFinished
        accumulate modifiedFileIDs
if not finished: append stop notice ("已达到单次回复的最大工具调用轮数…")
finalize:
    for each dirty fileID: snapshot(reason: .aiTurn, actor: .ai, summary: "AI 修改：…")
    conversation.messages = messages; auto-title from first user line if title is "新对话"
    emit .turnCompleted(AgentTurnResult)
```

Errors (provider HTTP errors, cancellation) are caught inside the task, stored in `AgentTurnResult.errorMessage`, and still produce `.turnCompleted` so the UI can restore state; cancellation reports `已停止生成。`.

### 9.1 Tools (`AgentToolbox`)

| Tool | Behavior | Guard / confirmation |
| --- | --- | --- |
| `list_files` | Lists files in the conversation scope with kind, size, current version. | Scope only. |
| `read_file` | Returns up to 400 numbered lines, optional `start_line`/`end_line`, truncation hint. | `LocalGuard.read` + scope. |
| `search_files` | Case-insensitive substring search across scoped files (max 40 matches). | Scope only. |
| `replace_text` | Replaces first/all matches via the document handler; rejects read-only kinds. | `LocalGuard.write` + scope. Only matching-scope files. |
| `write_file` | Whole-file write for MD/TXT/CSV. If the name exists in the workspace it must be scoped and editable; if it does not exist, creates a workspace file (single filename only, `.md/.txt/.csv`). | Existing non-empty file: guard allow. Existing file with empty content → `clear` → confirmation. New file → `create`. |
| `set_cell` | Sets one XLSX cell (`sheet` optional, defaults to the first sheet). | `LocalGuard.write` + scope + kind `.xlsx`. |
| `delete_file` | Removes the working copy from `files/` and metadata. Source file untouched. | `LocalGuard.delete` → **always** asks user confirmation. |

Design notes:

* Every tool result is plain text and is appended as a `.tool` message with the tool call ID. Denials and missing-scope messages are written in Chinese so the model can recover gracefully.
* Path arguments are resolved against `files/` only; messages never include the contents of files outside the root or outside scope.
* New files created by `write_file` get a version 1 (`imported`); they are not automatically added to the conversation’s `fileIDs`, so the user ticks them in **涉及文件** if the AI should keep working on them in later turns.
* `AgentRunner` snapshots dirty files once at the end of a turn. If several tool calls touch the same file, they fold into one `aiTurn` version.

### 9.2 Providers

`AIProvider` is a single method protocol: `stream(messages:tools:) -> AsyncThrowingStream<AIStreamEvent, Error>`.

* **`OpenAICompatibleProvider`** — POST `{baseURL}/chat/completions` (or the exact URL if it already ends with `/chat/completions`), `stream: true`, `Authorization: Bearer <key>` when a key exists, optional extra headers. Encodes assistant `tool_calls` and `tool` messages, sends `tools` + `tool_choice: "auto"`. Parses SSE `data:` lines, accumulates `delta.content` and streamed `tool_calls` by `index`, stops at `[DONE]`. Covers OpenAI, Ollama, LM Studio and other compatible servers.
* **`AnthropicProvider`** — POST `{baseURL}/v1/messages`, headers `x-api-key`, `anthropic-version: 2023-06-01`. System messages are hoisted into the top-level `system` string; consecutive same-role messages are merged; assistant tool calls become `tool_use` blocks, tool results become user-role `tool_result` blocks. Parses `content_block_start` / `content_block_delta` (`text_delta`, `input_json_delta`) / `message_stop` / `error`.
* **`AIClientFactory`** validates URLs (`http`/`https`) and model names, requires a key for Anthropic, and allows keyless OpenAI-compatible endpoints for local servers.
* **`MockAIProvider`** is scripted or handler-based for tests and previews; it records every request it receives.

### 9.3 Documents

`DocumentHandler` protocol: `extractText`, `replaceText`, `writePlainText`, `replaceCell`, `capabilities`. `DocumentService` is the registry + cache (8-entry in-memory LRU keyed by path + `mtime_ms-size`, plus optional disk cache). Writes invalidate both memory and disk cache entries for the current key (an atomic rewrite within the same millisecond and same size would otherwise hit a stale on-disk entry).

| Kind | Handler | Extract | Replace text | Whole-file write | Cells | Open in default app |
| --- | --- | --- | --- | --- | --- | --- |
| `.md`, `.plainText`, `.csv` | `PlainTextHandler` | Raw UTF-8 text | Yes (first/all) | Yes | — | No (built-in editor) |
| `.docx` | `DocxHandler` | Paragraph text from `word/document.xml` (`w:p` / `w:t`) | Yes | No | — | Yes |
| `.xlsx` | `XlsxHandler` | Sheet-by-sheet rows (`A1=value \| B1=value`) using `sharedStrings.xml`, inline strings, numbers, booleans | Yes (string cells; changed cells rewritten as `inlineStr`) | No | Yes (`set_cell`) | Yes |
| `.pptx` | `PptxHandler` | Text per slide, numerically ordered (`[幻灯片 N]`) | Yes | No | — | Yes |
| `.pdf` | `PdfHandler` | Page text via PDFKit | No (read-only) | No | — | Yes |
| `.other` | — | Unsupported message | — | — | — | Yes |

OOXML is handled by `OOXMLPackage`, which loads ZIP entries into memory, edits the relevant XML parts as strings, and rewrites the archive. `OOXMLParagraphEditor`:

* **Pass 1** replaces matches contained in a single text node, keeping each run's formatting and ensuring `xml:space="preserve"` on modified nodes.
* **Pass 2** handles matches spanning multiple runs by collapsing the paragraph's text into its first text node. Paragraph-level formatting survives, but intra-paragraph character formatting across the collapsed text is not preserved. This trade-off is intentional so cross-run replacements (very common in Word) work at all.

`ZipArchive` is an in-house reader/writer: stored (0) and deflate (8) via `Compression` (`COMPRESSION_ZLIB` raw deflate), CRC-32, UTF-8 names, archives below 4 GB (no ZIP64, no encryption). It builds archives with deflate only when that shrinks an entry.

PDF handling depends on PDFKit text extraction; scanned/image-only PDFs yield no text (no OCR). DOCX headers/footers/comments/footnotes are not extracted or edited; XLSX formulas are preserved in untouched cells but not recalculated, and cell styles are kept for existing cells only; PPTX notes are not extracted.

## 10. App layer

`AppModel` is a `@MainActor ObservableObject` that owns all published UI state and orchestrates the core library. Long operations (import, snapshot, push, workspace reload) run in `Task.detached` and hop back to the main actor.

* **Windows/panes:** `MainView` hosts a three-pane layout — workspace/file sidebar, editor/preview pane, AI sidebar. `AISidebarView` has tabs for chat (`对话`) and rules (`规则`).
* **Built-in editor:** `EditorPaneView` shows a `TextEditor` for MD/TXT/CSV, saving through `saveWorkingText` (⌘S posts `.sandWorkSave`). For office/PDF files it shows an extracted-text preview (truncated for very large files) with an “在默认应用中打开” button.
* **External edit round-trip:** opening a DOCX/XLSX/PPTX working copy in Word/Keynote/Numbers/WPS uses `NSWorkspace.open` on the working copy in `files/`. `AppModel.monitorExternalChanges` polls the selected file's `modificationStamp` every second while the AI is idle; a change creates an `externalSave` snapshot (`外部应用保存`) and refreshes the preview. The source file is never opened.
* **AI sidebar:** conversation picker, per-conversation **涉及文件** checklist, rule tab, streaming reply text, tool activity line, stop button, and a confirmation sheet/alert driven by `pendingConfirmation`. The AI always sees the live conversation file scope; changing the scope while idle updates `conversation.fileIDs`.
* **Push sheet:** shows source path, diff summary, existing-or-not, new-version filename and backup name; radio choice `新增版本` (default) / `替换原文件`; choosing `替换原文件` reveals a second confirmation before `performPush(mode:.replaceOriginal, replaceConfirmed:true)`.
* **Diff sheet:** compares the working copy against a selected historical version (or two versions) and shows line-level additions/removals.
* **Settings:** providers list (OpenAI-compatible / Anthropic presets: OpenAI, Anthropic, Ollama), API key field persisted to Keychain, active provider picker, voice options (`朗读回复` off by default, locale, hands-free mode).
* **Voice:** `VoiceInputService` uses the macOS 26 `SpeechAnalyzer` + `SpeechTranscriber` on-device stack with a fallback locale (`en-US`) when the requested locale is unsupported; it requests microphone and speech-recognition authorization lazily. `HotKeyManager` registers Carbon hotkey ⌥Space to toggle voice input. In normal mode, final transcripts append to the composer. `免提模式` (`toggleHandsFree`) must be turned on manually; it persists in settings, shows a visible state indicator, starts continuous transcription, interrupts TTS/AI generation on any volatile speech (barge-in), and releases the microphone when switched off. `SpeechReader` (`AVSpeechSynthesizer`) only speaks replies when `朗读回复` is enabled.
* **App lifecycle:** window restoration is not customized; the last workspace ID is persisted in settings. `SandWorkApp` defines menu commands: 引用文件… (⌘O), 保存 (⌘S), 新工作区/重命名/推送当前文件, and the Settings scene.

## 11. Concurrency model

* `WorkspaceManager` is `@unchecked Sendable` with an internal `NSRecursiveLock`. All metadata mutations are serialized. The recursive lock allows public methods such as `saveWorkingText`, `rollback`, and `push` to call `snapshot(...)` while already holding the lock, and also allows `snapshot` to be called directly. Avoid introducing long-running work (network, UI waits) inside the lock.
* `DocumentService` guards its caches with `NSLock` and is `@unchecked Sendable`.
* `AgentRunner` and `AgentToolbox` run on a detached task; the toolbox never touches UI. Confirmation is bridged to the main actor through an async closure supplied by `AppModel` (`withCheckedContinuation`).
* `AppModel` is `@MainActor`; it mutates published state on the main actor and awaits detached work for heavy I/O.
* Swift language mode: Swift 5 with minimal strict concurrency in the app target; tools version 6.2 in the package manifest.

## 12. Performance design

* **APFS clonefile:** `FileOperations.cloneOrCopy` uses `clonefile(2)` for imports, object storage, rollbacks, and pushes; it falls back to a copy across volumes. Clones are near-instant and share blocks copy-on-write.
* **Content addressing:** snapshots of unchanged content are skipped; identical content across versions or files shares one object.
* **Streaming hashes:** `Hashing.sha256Hex(ofFileAt:)` reads 4 MB chunks inside `autoreleasepool` blocks so memory stays flat while hashing 100 MB+ files.
* **Metadata:** one small JSON file per workspace, loaded under lock; persistent workspace open is a single `JSONDecoder` pass.
* **Extraction cache:** `DocumentService` keeps the last 8 extracted texts in memory and can persist extracted text under `derived/`; cache key uses path + modification stamp.
* **Lazy imports of heavy work:** the app runs imports/snapshots/pushes off the main thread.

Measured baseline on the development machine (macOS 27.0.1, Apple silicon, Release, 100 MB file; see [acceptance.md](acceptance.md)):

| Metric | Threshold | Measured |
| --- | --- | --- |
| 引用导入（100 MB，克隆 + 哈希 + 入库） | ≤ 1 s | ~0.05–0.06 s |
| 冷启动打开工作区 | ≤ 0.5 s | < 0.001 s (core); UI launch is measured manually |
| 创建快照（100 MB 新版本） | ≤ 0.5 s | ~0.04 s |
| 回滚到 v1（100 MB） | ≤ 0.5 s | ~0.04 s |
| 进程常驻内存（核心库基准） | ≤ 150 MB | ~15 MB |

## 13. Extensibility

* **New document formats:** implement `DocumentHandler` and pass it via `DocumentService(cacheDirectory:extraHandlers:)`, or register it in the default handler list. Capabilities drive which tools/UI paths are offered.
* **New AI providers:** conform a type to `AIProvider` and map `AIProviderKind`/`AIClientFactory`; conversation encoding is isolated in each provider.
* **New secret storage:** implement `SecretStore`.
* **Rules:** global rules and session rules are plain JSON arrays; the prompt builder is a pure function.
* **Configuration:** providers and voice settings are `AppSettings` JSON. A plugin runtime (discovery, sandboxed extensions, IPC) is explicitly deferred; the protocol seams above are the intended extension points.

## 14. Build and distribution

* `project.yml` (XcodeGen) generates `SandWork.xcodeproj` — the `.xcodeproj` and generated `Info.plist` are ignored by git.
* Deployment target macOS 26.0; bundle ID `dev.sandwork.SandWork`; version 0.1.0; Hardened Runtime enabled; manual signing with ad-hoc `-` identity for local builds.
* `scripts/benchmark.sh` runs `SandWorkBench` in release and stores reports under `bench-results/` (ignored).
* `scripts/package-dmg.sh` builds Release and packages `dist/SandWork-<version>.dmg` (ignored). Public distribution requires Developer ID signing and notarization on top of this script; the app is not sandboxed.
* CI (`.github/workflows/ci.yml`) runs core tests, app build, and the benchmark on `macos-26` runners.