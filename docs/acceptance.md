# Acceptance

SandWork v0.1 is accepted on three layers. The automated layer and the core performance baseline run in CI (`.github/workflows/ci.yml`); the manual checklist covers the UI, voice, and external-app integration that require a real desktop session.

## Layer 1 — Automated verification

Command: `cd Packages/SandWorkKit && swift test`

| Suite | Tests | What it proves |
| --- | --- | --- |
| `WorkspaceManagerTests` | 8 | Import copies into `files/` and leaves the source byte-identical; name collision (`report 2.md`); snapshot dedupe; rollback appends a new version and restores content; diff lines; push default creates `name_v2`/`name_v3` and never touches the original; replace requires confirmation, creates `*.backup-*` and atomically replaces; source deleted before push is recreated without backup; generated files cannot be pushed; removing a workspace file leaves the source intact; workspace CRUD persists across manager instances. |
| `WorkspacePathGuardTests` | 3 | Relative paths resolve inside the root; `..`, absolute outside paths and root itself are rejected; symlinked directories pointing outside are blocked for reads and writes; symlinked files (outside or inside the root) are refused as write targets; plain relative writes are allowed. |
| `RuleGuardTests` | 3 | Baseline → global → session order; disabled and empty rules excluded; baseline always present; deterministic rebuild; `LocalGuard` allows/denies/requires confirmation per the decision table, including deny-even-if-confirmed outside paths. |
| `DocumentHandlerTests` | 9 | ZIP round-trip for Chinese names, compressed and empty entries; corrupt archives rejected; DOCX extraction, single-run replacement, cross-run replacement and paragraph preservation; XLSX sheet/cell extraction, text replacement, cell replacement preserving style, new cell/new row creation, invalid cell references rejected; PPTX numeric slide ordering and replacement across slides; plain text first/all replacement and whole-file write; `DocumentService` capabilities, cache invalidation after same-size/same-stamp rewrite, and read-only rewrite refusal. |
| `AIAgentTests` | 9 | Rule prompt injected on every round alongside tool loop; automatic `aiTurn` version per dirty file with source untouched; per-turn versions across long history with rules still injected; file scope blocks unscoped read/write; traversal, absolute path, symlink escape and traversal writes denied with no secret leakage in tool output or persisted transcript; delete and clear always require confirmation (deny keeps data, approve deletes working copy only, source intact); batch tool calls across two files produce separate versions and search results; new file creation and invalid new-file names; empty scope guidance; max-iteration stop notice. |
| `ProviderTests` | 4 | OpenAI-compatible SSE text/tool-call accumulation, request URL/headers/body encoding (system, assistant tool_calls, tool role, tool specs), HTTP error surfaced with body; Anthropic SSE text + `input_json_delta` tool_use accumulation, system hoisting, role alternation/merging, `tool_result` encoding, `input_schema` tools, `error` event surfaced. Uses an injected `URLSession` with a `URLProtocol` stub — no network. |
| `StoreTests` | 5 | `RuleStore` defaults, add, persist, edit/disable; `ConversationStore` create/save/list ordering/delete and workspace isolation; `SettingsStore` defaults, round-trip, active provider fallback, no secrets in settings file; in-memory secret store and `AIClientFactory` validation (invalid URL, empty model, Anthropic key required, local keyless allowed); `JSONCoding` missing/corrupt handling. |
| `NewFeatureTests` (`ContextCompactionTests` 6 + `HashAndToolExposureTests` 5) | 11 | Tool-result folding never mutates the stored transcript; safe cutoff never separates tool calls from results; structured summary success/empty fallback; Conversation JSON backward compatibility; runner summarizes old turns while keeping the full UI transcript; runner folds old long tool results only in the model window; file tools return SHA-256 short hashes that change after edits; computer tools are exposed only while takeover is active and screenshots are refused without vision; rule-guard prompt includes hash/computer rules; vision inference/overrides and old settings JSON; OpenAI-compatible tool images encode as a follow-up user image part. |

CI jobs:

* **Core library tests** — `swift test`.
* **App build** — `xcodegen generate` then `xcodebuild -project SandWork.xcodeproj -scheme SandWork -configuration Debug CODE_SIGNING_ALLOWED=NO build`.
* **Performance baseline** — `./scripts/benchmark.sh`; report uploaded as an artifact.

Passing criteria: all three jobs succeed on a `macos-26` runner.

## Layer 2 — Performance baseline (“极致基线”)

Method: `./scripts/benchmark.sh` runs `SandWorkBench` (Release) on a 100 MB fixture, measuring clone + streaming SHA-256 + object store, cold workspace open, snapshot after modification, rollback, and process RSS. The script exits non-zero if any threshold is exceeded and saves a timestamped report under `bench-results/`.

| # | Metric | Threshold | Measured on development machine (2026-12-19, macOS 27.0.1, Apple silicon, release) | Status |
| --- | --- | --- | --- | --- |
| 1 | 引用导入（100 MB，拷贝 + 哈希 + 入库） | ≤ 1 s | 0.050 s | ✅ |
| 2 | 启动到可交互 — 核心层：冷启动打开工作区（新实例列出并加载） | ≤ 0.5 s | < 0.001 s | ✅ core; UI launch manual check below |
| 3 | 创建快照（100 MB 新版本） | ≤ 0.5 s | 0.036 s | ✅ |
| 4 | 回滚（100 MB） | ≤ 0.5 s | 0.041 s | ✅ |
| 5 | 进程常驻内存（核心库基准进程 RSS） | ≤ 150 MB | 15.1 MB | ✅ core; app idle memory manual check below |
| 6 | 按键上屏 | < 50 ms | — | ⏳ manual checklist item M7 |
| 7 | 语音首词延迟 | ≤ 300 ms | — | ⏳ manual checklist item M11 |

Notes:

* Numbers are for APFS copy-on-write cloning on the same volume; on non-APFS volumes or across volumes the fallback is a regular copy, so the 1 s budget for import is not guaranteed for very large files on those targets.
* The benchmark also verifies integrity: v1/v2 object hashes differ as expected, the rollback version points back to v1’s hash, the working copy after rollback hashes to v1, and the source file still hashes to v1.

## Layer 3 — Manual acceptance checklist

Run on a Mac with macOS 26+, Xcode 27, and `xcodegen` installed. Build and launch:

```bash
xcodegen generate
open SandWork.xcodeproj      # or build with xcodebuild and open the .app
```

Record the date, macOS version, Mac model, and commit SHA alongside the results.

### A. Safety and source isolation

- [ ] **A1** Create a workspace (sidebar “新建工作区”), click “引用文件…”, reference an `.md`, a `.docx`, an `.xlsx`, a `.pptx` and a `.pdf`. All five appear in the sidebar; the working copies live under `~/Library/Application Support/SandWork/workspaces/<uuid>/files/`.
- [ ] **A2** Before importing, note `shasum -a 256 <source>` of each source file. After import, import again (names dedupe to `… 2.ext`), edit, roll back and push only via 新增版本: confirm every source file’s hash is unchanged.
- [ ] **A3** With a DOCX/XLSX/PPTX/PDF selected, in 预览 mode click “用默认应用打开”, edit and save in the default app. Within ~1 s SandWork reports “检测到 … 在外部应用中保存，已生成 vN”; the source file is still unchanged. The button label and behavior use the system default app, not WPS specifically.
- [ ] **A3b** The 内容区模式 picker shows four icon-only buttons 预览 / 应用窗口 / 并排 / 虚拟界面 of the same size as the “用默认应用打开” icon; 预览 is the default and survives relaunch. 预览 shows a native Quick Look preview and refreshes after AI edits, external saves, and rollbacks.
- [ ] **A3c** With Accessibility permission denied, choosing 应用窗口 or 并排 shows the “打开系统设置” banner; after enabling SandWork in 隐私与安全性 → 辅助功能 and returning, the layout retries automatically. 应用窗口 also requires Screen Recording permission for the live virtual window.
- [ ] **A3d** 应用窗口 minimizes the real default-app window to the Dock and shows an interactive virtual window in the 应用窗口区 (real title bar, toolbar, traffic lights). Clicking, dragging, scrolling, typing (including Chinese IME), and right-click menus operate the real document; modal dialogs such as Save As temporarily restore the real window and return to the virtual window when dismissed. Yellow returns to 预览, green enters real full screen and returns on exit, red shows the closed placeholder with 重新打开. Clicking the app's Dock icon switches that file to 预览 automatically; switching mode/file parks the real window in the Dock and returning reuses it; quitting SandWork restores real windows to their original frame and unminimized state. 并排 tiles SandWork left and the default-app window right, and leaving 并排 restores both windows' previous frames and keeps SandWork's saved launch size.
- [ ] **A4** Trigger an AI delete or empty-content write; the confirmation prompt appears and names the file. Choosing “拒绝” leaves the working copy intact; choosing “允许” removes/empties only the workspace copy.
- [ ] **A5** After `替换原文件`, the source file has the new content and a sibling `<name>.backup-YYYYMMDD-HHMMSS.<ext>` contains the previous bytes.
- [ ] **A6** After `新增版本`, the source directory contains `<name>_v2.<ext>` (then `_v3`), and the original is untouched.
- [ ] **A7** Push a workspace-created file (no source): the option is unavailable with a clear message.

### B. AI and rule guard

- [ ] **B1 (requires a provider)** In “设置 → 模型” add a provider (OpenAI-compatible with a key, Anthropic with a key, or Ollama at `http://localhost:11434/v1` without a key), save, and select it as active. The key is stored in Keychain and does not appear in `config/settings.json`.
- [ ] **B2** With a file ticked in 涉及文件, ask the AI to make a small edit. The reply streams; the working copy changes in the editor/preview; a new version appears labelled `AI 修改：…`.
- [ ] **B3** Ask a batch instruction affecting two ticked files. Both files change and each gets its own new version.
- [ ] **B4** With a file not ticked, ask the AI to read or modify it. The AI reports it is out of scope or cannot find it; the file is untouched.
- [ ] **B5** Add a global rule (规则 tab → 全局规则) such as “回答末尾附一句修改摘要” and a session rule in a conversation such as “不要使用感叹号”. Send messages; the behavior follows the rules. In a long conversation (20+ exchanges), the rules still hold — the re-injection test `testEachTurnCreatesItsOwnVersionAndLongHistoryKeepsRules` covers the mechanism automatically.
- [ ] **B6** Disable a rule; it no longer affects replies. The safety baseline cannot be edited or disabled anywhere in the UI.
- [ ] **B7** Stop generation mid-reply; the UI shows “已停止生成。” and remains usable.

### C. Versions, diff, rollback

- [ ] **C1** Edit a Markdown file in the built-in editor and press ⌘S (or 保存): a `manualSave` version appears; saving again without changes creates no duplicate.
- [ ] **C2** Open 对比 for a historical version: line additions/removals are shown. For a binary-only change the binary summary is shown instead.
- [ ] **C3** 回滚 to v1: the working copy shows v1 content and a new `回滚到 v1` version is appended; older versions remain listed.
- [ ] **C4** Restart the app: workspaces, files, versions, conversations, global rules, and settings are still present.

### D. Interaction and performance (manual measurements)

- [ ] **D1** Launch SandWork with the default workspace; main window is interactive (buttons respond, file list visible) within 0.5 s of the window appearing (screen recording at high frame rate or Instruments “App Launch”).
- [ ] **D2** Type rapidly into a large Markdown document (e.g. 500 KB) in the built-in editor; keystroke-to-glyph latency is under 50 ms (Instruments Time Profiler / HID event timestamps, or visual check at 240 fps).
- [ ] **D3** After launch with a workspace loaded and the AI sidebar idle (no generation, voice off), Activity Monitor “Memory” for SandWork is ≤ 150 MB. Repeat after importing and viewing one 100 MB file.
- [ ] **D4** Switching between files and workspaces feels immediate; scrolling the sidebar has no visible stutter.
- [ ] **D5** Empty states are clear: no workspace, no file selected, no conversation, no provider configured, no file ticked in 涉及文件.

### E. Voice

- [ ] **E1** Press ⌥Space (or the microphone button). macOS asks for microphone and speech-recognition permission once. Speak; text appends to the composer; press again to stop.
- [ ] **E2** With 免提模式 off (default), the microphone is not active on launch (no orange microphone indicator in the menu bar).
- [ ] **E3** Turn on 免提模式: a visible indicator is shown; speaking sends the utterance as a message. While the AI is replying or speaking, speaking again interrupts it (barge-in) and the new utterance is sent.
- [ ] **E4** Turning 免提模式 off releases the microphone (system microphone indicator turns off) and persists the off state across relaunch.
- [ ] **E5** Enable 朗读回复 in Settings (default off); AI replies are spoken. Disable it; replies are silent.
- [ ] **E6** Voice first-word latency ≤ 300 ms (from end of the first word to first partial text appearing). Measure with a high-frame-rate screen recording or by instrumenting a debug build.
- [ ] **E7** Deny microphone permission: SandWork shows a clear error and remains usable with keyboard input.

### F. Distribution

- [ ] **F1** `./scripts/package-dmg.sh` produces `dist/SandWork-0.1.0.dmg` containing `SandWork.app` and an `Applications` symlink.
- [ ] **F2** Mounting the DMG and launching the ad-hoc signed app works on the build machine; document Gatekeeper steps for other machines (right-click → Open, or Developer ID signing + notarization for public builds).

## Sign-off record

| Layer | Owner | Date | Result / evidence |
| --- | --- | --- | --- |
| Automated tests (`swift test`) |  |  | 62 tests, 0 failures (last run 2026-12-19) |
| App build (`xcodebuild`) |  |  | BUILD SUCCEEDED (last run 2026-12-19) |
| Benchmark (`scripts/benchmark.sh`) |  |  | All 5 core thresholds passed (last run 2026-12-19) |
| Manual checklist A–F |  |  | Pending (requires interactive desktop session with AI provider and microphone) |
| Manual checklist G–H (virtual desktop + compaction) |  |  | Partially verified on 2026-12-19: modes/toolbar/panel UI, AX snapshot + click + Unicode typing via controller, and ScreenCaptureKit exclusion of SandWork windows were verified with a controlled TextEdit probe. Full real-provider AI takeover and Screen Recording permission flow still need approval in System Settings. |

## Known limitations in v0.1

* DOCX headers/footers/comments/footnotes are not read or edited; intra-paragraph character formatting is not preserved when a replacement spans multiple runs (see architecture §9.3).
* XLSX formulas are not recalculated; cell styling is preserved only for existing cells; PPTX speaker notes are not extracted; PDF text extraction yields nothing for scanned/image-only PDFs (no OCR).
* OOXML packages and ZIP archives are handled in memory during text operations (fine for typical office files; 100 MB+ files use clone-based versioning, not OOXML string rewriting); ZIP is limited to < 4 GB without ZIP64 or encryption.
* Files created by the AI are not auto-added to the conversation’s 涉及文件 scope; tick them in the sidebar to continue working on them in later turns.
* No App Sandbox; no automatic updates; DMG output uses a temporary signature unless the release maintainer applies Developer ID signing and notarization.
* Real-provider streaming, voice permissions/on-device assets, and the UI flow must be verified on a machine with network, an API key or local model, and a microphone (Layer 3 checklist).

## Latest acceptance additions (AI full-format editing)

- **AI working-copy flow:** ask AI to modify the current document; the preview refreshes in place without jumping back to the top, a brief toast appears top-right, and a new `AI 修改` version is created automatically when the reply finishes. No version switch is required.
- **Full-format editing:** ask AI to add/modify a DOCX table, insert an image or formula, create/update a chart or SmartArt, edit XLSX cells/rows/charts, add a PPTX slide/shape/animation; normal edits run without per-item confirmation. Deleting a file, clearing a whole document/sheet/slide, converting over an existing file, and running a macro still prompt.
- **Conversions:** convert MD→DOCX, DOCX→MD, CSV↔XLSX, PDF→DOCX/MD/TXT; default output is a new workspace file and unmappable objects are reported.
- **Settings:** “最大工具调用轮数” defaults to 999 (1–9999); a long multi-tool request no longer stops at the old limit of 8.
- **Toolbar:** the three 内容区模式 icons and “用默认应用打开” have matching icon sizes; both sidebars can be hidden.

### G. Virtual desktop and computer takeover

- [ ] **G1** The 内容区模式 picker shows four modes with matching icon sizes. Choosing 虚拟界面 without Screen Recording permission shows the permission panel with 屏幕录制 / 辅助功能 badges, “打开屏幕录制设置” and “重新检查”; with permission granted it shows a live desktop mirror that does not include SandWork's own window.
- [ ] **G2** Clicking “接管电脑” next to 免提模式 requests missing permissions once, switches to 虚拟界面, and after permission is granted activates the session automatically on return. The sidebar button changes to “停止接管” (or “等待授权…” while pending).
- [ ] **G3** With a vision-capable provider and permissions granted, ask the AI to open TextEdit and type a sentence: the AI first reads the Accessibility tree, only falls back to a screenshot when the tree is insufficient or two actions leave the fingerprint unchanged, and the typed result appears in TextEdit. With the current non-vision provider, screenshots are refused with a clear hint to enable “支持图片输入（视觉）” or switch models and the AI still operates via the AX tree.
- [ ] **G4** Switching to 预览 or 应用窗口 keeps takeover active; clicking “停止接管”, pressing ⌃⌥⌘., or quitting SandWork immediately stops generation and clears authorization. Next launch requires clicking “接管电脑” again.

### H. Hash incremental reads and context compaction

- [ ] **H1** Read a workspace file: tool output includes `sha256:<12 hex>`; after an edit the returned hash changes. Asking a follow-up question about an unchanged file does not require a full re-read to know its content hash.
- [ ] **H2** In a long conversation with large tool results, old tool outputs collapse to short stubs in the model request, and above the summary threshold the UI shows a brief “context compacted” notice while the chat pane still retains every earlier message. `Conversation.contextSummary` / `contextCompactedCount` persist across relaunch and old conversation JSON without those fields still loads.
