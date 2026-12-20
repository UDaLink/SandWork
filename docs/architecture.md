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
    HotKeyManager.swift           Carbon global hotkeys (⌥Space voice, ⌃⌥⌘. stop computer takeover)
    VoiceInputService.swift       SpeechAnalyzer / SpeechTranscriber on-device streaming STT
    SpeechReader.swift            AVSpeechSynthesizer spoken replies
    DefaultAppWindowController.swift  应用窗口区虚拟窗口 / 并排窗口编排（Accessibility）
  Views/                          MainView, SidebarView, EditorPaneView, AISidebarView, VirtualDesktopView,
                                  RulesPanelView, PushSheet, DiffSheet, SettingsView, Components
Packages/SandWorkKit/             Core library (no UI)
  Support/                        AppPaths, SandWorkError, Hashing, FileOperations, JSONCoding
  Models/                         DocumentKind, Workspace/FileVersion/Push*, Rule, AppSettings, Conversation
  Workspace/                      WorkspacePathGuard, DiffEngine (Myers), WorkspaceManager
  Guard/                          RuleStore, LocalGuard, RuleGuardEngine
  Documents/                      DocumentHandler, DocumentService, ZipArchive, XMLSupport,
                                  OOXMLHandlers (DOCX/PPTX), XlsxHandler, PdfHandler
  ComputerUse/                    ComputerAccessibility (AX tree), ComputerInput (CGEvent),
                                  ScreenCaptureService (ScreenCaptureKit), ComputerUseController
  AI/                             AIMessage/AIProvider, OpenAICompatibleProvider, AnthropicProvider,
                                  SecretStore, SettingsStore, AgentToolbox, AgentRunner, ContextCompactor, MockAIProvider
  Sources/SandWorkBench/          Release-mode performance baseline executable
  Tests/SandWorkKitTests/         Unit and integration tests (scripted MockAIProvider + URLProtocol stubs)
```

Dependency direction: `App → SandWorkKit`. `SandWorkKit` has no UI layer; most modules use Foundation, CryptoKit, Compression, PDFKit and Security, while `ComputerUse` additionally uses AppKit, Accessibility and ScreenCaptureKit.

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
| `Conversation` | `id`, `workspaceID`, `title`, `fileIDs`, `sessionRules`, `messages`, `contextSummary?`, `contextCompactedCount?` | `messages` never contains the rule-guard system message; it is rebuilt per request. `contextSummary` caches the rolling summary of later-compacted turns; `contextCompactedCount` is how many leading `messages` the model window omits. UI transcript remains complete. |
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
compactedCount = conversation.contextCompactedCount ?? 0
contextSummary = conversation.contextSummary ?? ""
for iteration in 0..<maxIterations (default 999, configurable in Settings 1–9999):
    prompt = ruleGuard.buildSystemPrompt(live workspace + conversation.fileIDs + sessionRules)
    modelWindow = foldOlderToolResults(modelMessages) if estimated > foldTriggerTokens
    if estimated > summaryTriggerTokens: summarize older turns, replace them in modelMessages with contextSummary
    stream provider.stream(messages: [.system(prompt)] + summary + modelMessages, tools: toolbox.tools)
        .textDelta  → forward text to UI
        .completed  → collect round text and tool calls
    append assistant message (text + toolCalls) to modelMessages and transcript
    if no tool calls → finished
    for each tool call:
        emit toolStarted; result = await toolbox.execute(call); append tool message; emit toolFinished
        accumulate modifiedFileIDs
if not finished: append stop notice ("已达到单次回复的最大工具调用轮数…")
finalize:
    for each dirty fileID: snapshot(reason: .aiTurn, actor: .ai, summary: "AI 修改：…")
    conversation.messages = transcript (full, images stripped); save contextSummary + contextCompactedCount
    auto-title from first user line if title is "新对话"; emit .turnCompleted(AgentTurnResult)
```

Errors (provider HTTP errors, cancellation) are caught inside the task, stored in `AgentTurnResult.errorMessage`, and still produce `.turnCompleted` so the UI can restore state; cancellation reports `已停止生成。`.

### 9.1 Tools (`AgentToolbox`)

| Tool | Behavior | Guard / confirmation |
| --- | --- | --- |
| `list_files` | Lists every file in the current workspace with kind, size, current version. | Workspace read only. |
| `read_file` | Returns numbered lines of any workspace file (optional `start_line`/`end_line`). | Workspace read only. |
| `search_files` | Case-insensitive substring search across workspace files (max 40 matches). | Workspace read only. |
| `inspect_document` | Structured overview (paragraphs, styles, tables/cells, images, charts, SmartArt, formulas, sheets, slides, shapes, animations). | Workspace read only. |
| `edit_document` | Structured edits for MD/TXT/CSV/DOCX/XLSX/PPTX: text/styles, tables/rows/columns/merges, images, formulas, charts and data, SmartArt, shapes, animations/transitions, sheets/slides. Normal edits run directly on the working copy. | `LocalGuard.write`; clear-document / clear-sheet / clear-slide / clear-text → `clearScope` confirmation. |
| `convert_file` | Converts between text formats, CSV↔XLSX, MD/TXT↔DOCX, Office→text/CSV, PDF→DOCX/MD/TXT; unmappable objects are reported or embedded, never silently dropped. Defaults to a new workspace file. | Writing a new file is allowed; overwriting an existing target requires `clearScope` confirmation. |
| `replace_text` | Simple first/all text replacement. | `LocalGuard.write`. |
| `write_file` | Whole-file write for MD/TXT/CSV; creates a new workspace file when absent. | Existing empty file → `clearScope` confirmation. |
| `set_cell` | Sets one XLSX cell (`sheet` optional). | `LocalGuard.write`. |
| `rename_file` | Renames a workspace working copy. | `LocalGuard.write`. |
| `edit_macro` | Reads/writes/adds/deletes macro source stored in a workspace sidecar (`customXml/sandworkMacros.xml`). | `LocalGuard.write`. |
| `run_macro` | Runs a workspace macro in the local default Office app (Microsoft Office preferred, otherwise WPS) on a temporary copy and writes results back. | `runMacro` confirmation naming file, macro and app; dialog states macros run under the external app's permissions and are not a strong sandbox. |
| `delete_file` | Removes the working copy from `files/` and metadata; source untouched. | `LocalGuard.delete` → **always** asks confirmation. |

Design notes:

* All workspace files are readable and writable by the AI; **涉及文件** is only a focus/context hint, not an access gate. Source files are never modified — every edit lands on the working copy in `files/`.
* Every tool result is plain text and is appended as a `.tool` message with the tool call ID. Denials are written in Chinese so the model can recover gracefully.
* Path arguments are resolved against `files/` only; tools reject traversal and symlink escapes.
* Only three high-risk classes prompt the user: deleting a whole file, clearing an entire document/sheet/slide, and converting over an existing file. Running a macro also prompts because it executes outside the app.
* `AgentRunner` snapshots dirty files once at the end of each assistant turn into an automatic `aiTurn` version. The working copy stays current — no version switch is required after an edit, and the preview refreshes in place while preserving scroll position.
* **Hash-aware incremental reads:** `list_files`, `read_file`, `inspect_document`, `edit_document`, `replace_text`, `write_file`, `set_cell` and `run_macro` append a short `sha256:<12 hex>` content hash to their results. The system prompt instructs the model to compare hashes and only re-read files that changed, using targeted `start_line`/`end_line` or structured inspect on large files. Hashes are change detectors, not a substitute for context compaction.
* **Automatic context compaction (`ContextCompactor`):** runs before every model call inside the agent loop (including mid-task tool loops). Defaults: fold tool results older than the last 2,500 tokens and longer than 600 characters once the request exceeds 6,000 estimated tokens; above 12,000 tokens summarize all but the last 3,000 tokens through one structured summary call (sections: 用户目标, 关键决定与结论, 文件与改动, 重要工具结果, 下一步) and keep the most recent turns verbatim. The cutoff logic never separates an assistant `tool_calls` message from its `tool` results. Summaries are incremental (existing summary + newly older turns), capped at 20,000 input characters, and safely skipped if the provider returns an empty summary. Only the model request window shrinks — the stored and displayed transcript stays complete.
* **Computer tools (only exposed while 接管电脑 is active):** `computer_snapshot`, `computer_screenshot`, `computer_list_apps`, `computer_open_app`, `computer_click`, `computer_drag`, `computer_scroll`, `computer_type`, `computer_key`, `computer_wait`. Accessibility-tree-first; a screenshot is attached automatically after two unchanged AX fingerprints or an almost-empty actionable tree, and only when the active provider supports vision and Screen Capture permission is granted. Tool images are encoded as a follow-up user image block for OpenAI-compatible APIs (Anthropic encodes them inside `tool_result`).

### 9.2 Providers

`AIProvider` is a single method protocol: `stream(messages:tools:) -> AsyncThrowingStream<AIStreamEvent, Error>`.

* **`OpenAICompatibleProvider`** — POST `{baseURL}/chat/completions` (or the exact URL if it already ends with `/chat/completions`), `stream: true`, `Authorization: Bearer <key>` when a key exists, optional extra headers. Encodes assistant `tool_calls` and `tool` messages, sends `tools` + `tool_choice: "auto"`. Parses SSE `data:` lines, accumulates `delta.content` and streamed `tool_calls` by `index`, stops at `[DONE]`. Covers OpenAI, Ollama, LM Studio and other compatible servers.
* **`AnthropicProvider`** — POST `{baseURL}/v1/messages`, headers `x-api-key`, `anthropic-version: 2023-06-01`. System messages are hoisted into the top-level `system` string; consecutive same-role messages are merged; assistant tool calls become `tool_use` blocks, tool results become user-role `tool_result` blocks. Parses `content_block_start` / `content_block_delta` (`text_delta`, `input_json_delta`) / `message_stop` / `error`.
* **`AIClientFactory`** validates URLs (`http`/`https`) and model names, requires a key for Anthropic, and allows keyless OpenAI-compatible endpoints for local servers.
* **`MockAIProvider`** is scripted or handler-based for tests and previews; it records every request it receives.

### 9.3 Documents

`DocumentHandler` protocol: `extractText`, `replaceText`, `writePlainText`, `replaceCell`, `capabilities`, plus structured `inspectStructured` / `applyStructured` entry points used by the AI toolbox. `DocumentService` is the registry + cache (8-entry in-memory LRU keyed by path + `mtime_ms-size`, plus optional disk cache). Writes invalidate both memory and disk cache entries for the current key.

| Kind | Handler / structured editor | Structured editing | Conversion | Open in default app |
| --- | --- | --- | --- | --- |
| `.md`, `.plainText`, `.csv` | `PlainTextHandler` + `PlainTextStructuredEditor` | Paragraph/line edits, CSV rows/columns/cells, append, clear | MD/TXT/CSV ↔ DOCX, CSV↔XLSX | No (built-in editor) |
| `.docx` | `DocxHandler` + `DocxStructuredEditor` | Paragraphs, styles, tables/rows/columns/merges, images, formulas (OMML), charts, SmartArt, headers/footers, page breaks, clear | DOCX→text/MD/CSV | Yes |
| `.xlsx` | `XlsxHandler` + `XlsxStructuredEditor` | Sheets, cells (values/formulas/styles), rows/columns, merges, column widths, images, charts, clear sheet | XLSX→CSV/text | Yes |
| `.pptx` | `PptxHandler` + `PptxStructuredEditor` | Slides, text boxes/shapes, tables, images, charts, SmartArt, animations/transitions, notes, clear slide | PPTX→text | Yes |
| `.pdf` | `PdfHandler` | Read-only text extraction; AI can convert PDF→DOCX/MD/TXT (approximate layout, no pixel-level guarantee) | PDF→DOCX/MD/TXT | Yes |
| `.other` | — | AI can read/rename/delete or attempt conversion; no built-in preview | Best-effort | Yes |

All OOXML editing is pure Swift and in-process — no dependency on Microsoft Office, WPS or LibreOffice (the sole exception is `run_macro`, which invokes an installed Office app). `OOXMLPackage` loads ZIP entries into memory, edits only the targeted XML parts, and preserves every untouched part byte-for-byte. Charts created in DOCX/XLSX/PPTX embed a small source-data workbook (`<root>/embeddings/Microsoft_Excel_WorksheetN.xlsx` + `<c:externalData>`), so “edit data” works in Office apps and Quick Look can render the chart. DOCX charts and SmartArt are stored as native OOXML inside `mc:AlternateContent` with a generated PNG `mc:Fallback`, which keeps them fully editable in Office/WPS while preventing macOS Quick Look from hanging or dropping them. Unknown OOXML parts are left untouched; if an object cannot be edited, the tool reports it explicitly instead of corrupting it.

`OOXMLParagraphEditor`:

* **Pass 1** replaces matches contained in a single text node, keeping each run's formatting and ensuring `xml:space="preserve"` on modified nodes.
* **Pass 2** handles matches spanning multiple runs by collapsing the paragraph's text into its first text node. Paragraph-level formatting survives, but intra-paragraph character formatting across the collapsed text is not preserved. This trade-off is intentional so cross-run replacements (very common in Word) work at all.

`ZipArchive` is an in-house reader/writer: stored (0) and deflate (8) via `Compression` (`COMPRESSION_ZLIB` raw deflate), CRC-32, UTF-8 names, archives below 4 GB (no ZIP64, no encryption). It builds archives with deflate only when that shrinks an entry.

PDF handling depends on PDFKit text extraction; scanned/image-only PDFs yield no text (no OCR). DOCX headers/footers are readable and editable; comments and footnotes are not extracted or edited. XLSX formulas are preserved in untouched cells but not recalculated; PPTX notes are readable/editable.

## 10. App layer

`AppModel` is a `@MainActor ObservableObject` that owns all published UI state and orchestrates the core library. Long operations (import, snapshot, push, workspace reload) run in `Task.detached` and hop back to the main actor.

* **Windows/panes:** `MainView` hosts a three-pane layout — workspace/file sidebar, editor/preview pane, AI sidebar. `AISidebarView` has tabs for chat (`对话`) and rules (`规则`).
* **Built-in editor and 内容区模式:** `EditorPaneView` shows a `TextEditor` for MD/TXT/CSV, saving through `saveWorkingText` (⌘S posts `.sandWorkSave`). DOCX/XLSX/PPTX/PDF use a four-way `内容区模式` picker (`EditorMode`, persisted in `AppSettings.editorMode`, default `预览`) plus a “用默认应用打开” button that targets the system default app for that file type (never hard-coded to WPS). Both sidebars are collapsible from the window toolbar; the middle content pane adapts to the remaining width. The mode picker icons and the “用默认应用打开” icon share the same 15 pt glyph size. After an AI edit the working copy is refreshed in place with a brief toast in the top-right instead of a dialog.
  * `预览`: `QuickLookPreviewView` (`QLPreviewView`) shows a read-only native preview of the working copy; `AppModel.previewRefreshToken` refreshes it after AI edits, external saves, and rollbacks. `refreshPreservingScroll` saves the current scroll offset / PDF destination before reloading and restores it at several settle points so the page stays where the user was.
  * `应用窗口`: `DefaultAppWindowController` opens the working copy in the default app, then minimizes the real window to the Dock and presents a live 1:1 virtual copy inside the content pane's 应用窗口区 (`VirtualAppWindowCapture` polls a single-window ScreenCaptureKit stream at ~70 ms; `VirtualAppWindowView` renders the captured frame with the real title bar, toolbar, and traffic lights). Clicks, drags, scrolling, keyboard shortcuts, and IME text (including Chinese composition) are forwarded to the minimized real window; the controller temporarily parks the real window under the virtual frame and posts marked real HID events while SandWork ignores mouse events, so the system routes them to the default app rather than SandWork. Red closes the document (placeholder “已关闭 · 重新打开”), yellow collapses the virtual window back to 预览 while the real window stays in the Dock, green enters real full screen and returns to the virtual window on exit. Modal dialogs/sheets (save panels, confirmations) temporarily restore and raise the real window, then re-minimize it when dismissed. If the user clicks the app's Dock icon to restore the real window to the desktop, SandWork switches that file back to 预览 automatically; the file's real window is re-minimized when returning to 应用窗口. Switching to another file or another mode parks the real window in the Dock; quitting SandWork restores every managed real window to its original frame and unminimizes it.
  * `并排`: the same controller tiles the SandWork window on the left half and the default-app window on the right half of the current screen, restoring both windows' previous frames when leaving the mode.
  * `应用窗口` and `并排` request Accessibility permission on first use (`AXIsProcessTrustedWithOptions`); without it SandWork shows the “打开系统设置” banner in place of the arranged layout (the preview stays available in `预览` mode) and retries on return. Screen Recording permission is also required for the 应用窗口 virtual capture. The AI sidebar and versioning stay unchanged.
  * `虚拟界面`: `VirtualDesktopView` mirrors the desktop into the content pane with ScreenCaptureKit (`SCContentFilter(display:excludingWindows:)` excludes every window owned by SandWork's PID/bundle), refreshing about every 0.52 s. It shows a status capsule with the current target app and an “AI 操作记录” panel. The AI sidebar composer places a “接管电脑” button next to 免提模式. Clicking it checks Accessibility + Screen Recording (prompting once if missing), switches to 虚拟界面, and activates the session; if a permission is still missing, `pendingComputerTakeover` keeps the intent and `didBecomeActive` auto-activates after returning from System Settings. While active in 虚拟界面 mode, the SandWork window is raised to `.floating` + `.canJoinAllSpaces`; immediately before and after each synthesized input it sets `ignoresMouseEvents = true` so clicks/keys land on the real app behind the mirror, then restores normal mouse handling. Switching to 预览/应用窗口 keeps the session active; clicking “停止接管”, pressing ⌃⌥⌘., or quitting stops the agent turn and clears the controller. Permission requirements are shown as badges with buttons to open the relevant System Settings page.
* **External edit round-trip:** “用默认应用打开” (also in the sidebar context menu) opens the working copy in `files/` with the system default app (`NSWorkspace.open([:], withApplicationAt:)` for 应用窗口/并排, `NSWorkspace.shared.open` otherwise). `AppModel.monitorExternalChanges` polls the selected file's `modificationStamp` every second while the AI is idle; a change creates an `externalSave` snapshot (`外部应用保存`) and refreshes the preview. The source file is never opened.
* **AI sidebar:** conversation picker, per-conversation **涉及文件** checklist, rule tab, streaming reply text, tool activity line, stop button, and a confirmation sheet/alert driven by `pendingConfirmation`. The AI always sees the live conversation file scope; changing the scope while idle updates `conversation.fileIDs`.
* **Push sheet:** shows source path, diff summary, existing-or-not, new-version filename and backup name; radio choice `新增版本` (default) / `替换原文件`; choosing `替换原文件` reveals a second confirmation before `performPush(mode:.replaceOriginal, replaceConfirmed:true)`.
* **Diff sheet:** compares the working copy against a selected historical version (or two versions) and shows line-level additions/removals.
* **Settings:** providers list (OpenAI-compatible / Anthropic presets: OpenAI, Anthropic, Ollama), API key field persisted to Keychain, active provider picker, per-provider “支持图片输入（视觉）” override (`AIProviderConfig.supportsVision`; nil infers from the model name, e.g. gpt-4o/4.1, Claude, Gemini, *-vl are vision-capable while deepseek-chat/qwen3:8b are not), max tool-call iterations per reply (`maxToolIterations`, default 999, configurable 1–9999), voice options (`朗读回复` off by default, locale, hands-free mode).
* **Voice:** `VoiceInputService` uses the macOS 26 `SpeechAnalyzer` + `SpeechTranscriber` on-device stack with a fallback locale (`en-US`) when the requested locale is unsupported; it requests microphone and speech-recognition authorization lazily. `HotKeyManager` registers Carbon hotkey ⌥Space to toggle voice input. In normal mode, final transcripts append to the composer. `免提模式` (`toggleHandsFree`) must be turned on manually; it persists in settings, shows a visible state indicator, starts continuous transcription, interrupts TTS/AI generation on any volatile speech (barge-in), and releases the microphone when switched off. `SpeechReader` (`AVSpeechSynthesizer`) only speaks replies when `朗读回复` is enabled.
* **App lifecycle:** window restoration is not customized; the last workspace ID is persisted in settings. `SandWorkApp` defines menu commands: 引用文件… (⌘O), 保存 (⌘S), 新工作区/重命名/推送当前文件, and the Settings scene.

## 11. Concurrency model

* `WorkspaceManager` is `@unchecked Sendable` with an internal `NSRecursiveLock`. All metadata mutations are serialized. The recursive lock allows public methods such as `saveWorkingText`, `rollback`, and `push` to call `snapshot(...)` while already holding the lock, and also allows `snapshot` to be called directly. Avoid introducing long-running work (network, UI waits) inside the lock.
* `DocumentService` guards its caches with `NSLock` and is `@unchecked Sendable`.
* `AgentRunner` and `AgentToolbox` run on a detached task; the toolbox never touches UI. Confirmation is bridged to the main actor through an async closure supplied by `AppModel` (`withCheckedContinuation`).
* `AppModel` is `@MainActor`; it mutates published state on the main actor and awaits detached work for heavy I/O.
* `ComputerUseController` is `@unchecked Sendable` and guards its session state with an `NSRecursiveLock`. Synthetic input runs in async methods; `beforeSyntheticInput`/`afterSyntheticInput` hooks are synchronous and bridge to the main actor (`DispatchQueue.main.sync` or `MainActor.assumeIsolated`) so the floating window's click-through state changes in lockstep with event posting.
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