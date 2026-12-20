# Terminology

The same feature uses one name in menus, settings, documentation, and code. This table is the single source of truth.

| Chinese UI / docs | English docs / code | Notes |
| --- | --- | --- |
| 工作区 | Workspace | An isolated copy of referenced files under the app data directory. Never called "project" or "sandbox" in UI. |
| 引用文件 | Reference file / Import | The user action that copies a file into a workspace. UI button: “引用文件”. |
| 文件 | File (`WorkspaceFile`) | A file inside a workspace. |
| 副本 | Working copy | The editable file inside the workspace. Code: `workingCopyURL`. |
| 版本 | Version (`FileVersion`) | An immutable content-addressed snapshot of a file. |
| 快照 | Snapshot | The act of creating a version (`snapshot`). |
| 回滚 | Rollback | Restoring a version into the working copy as a new version. |
| 对比 | Compare / Diff | Comparing two versions or a working copy with its source. |
| 推送 | Push | Writing a workspace file back toward its source location. |
| 新增版本 | New version | Default push mode: writes `name_v2.ext` next to the source. |
| 替换原文件 | Replace original | Non-default push mode: requires explicit confirmation and creates a backup first. |
| 规则守卫 | Rule Guard (`RuleGuard`) | The guard subsystem. Never called "policy" or "filter" in UI. |
| 安全底线 | Safety Baseline | Built-in, read-only rules that cannot be disabled. |
| 全局规则 | Global Rules | Persistent, user-editable rules across workspaces. |
| 会话规则 | Session Rules | Per-conversation rules, editable and toggleable. |
| 对话 | Conversation | An AI chat thread inside a workspace. |
| 涉及文件 | File scope | The files selected for a conversation. |
| 修改提案 | Edit proposal | Reserved for future review-before-apply mode; current mode applies automatically with versions. Not shown in v0.1 UI. |
| 语音输入 | Voice input | On-device speech-to-text. |
| 免提模式 | Hands-free mode | Opt-in continuous listening with barge-in. |
| 朗读回复 | Read replies aloud | Optional TTS playback. |
| 批量处理 | Batch processing | One instruction applied across multiple files in scope. |
| 内容区模式 | Content mode (`EditorMode`) | How the middle pane presents the workspace: 预览 / 应用窗口 / 并排 / 虚拟界面. Default: 预览. |
| 预览 | Preview (`EditorMode.preview`) | Built-in read-only Quick Look preview of the working copy, with “用默认应用打开”. |
| 应用窗口 | App window (`EditorMode.appWindow`, legacy raw value `dock`) | Minimizes the real default-app window to the Dock and presents an interactive live virtual copy (title bar, toolbar, traffic lights) inside the content pane. Input is forwarded to the real window; dialogs temporarily restore it. |
| 应用窗口区 | App window area | The content-pane area that hosts the virtual app window in 应用窗口 mode. No longer called 停靠区. |
| 并排 | Side by side (`EditorMode.sideBySide`) | Tiles the SandWork window and the default-app window left/right on the current screen. |
| 虚拟界面 | Virtual desktop (`EditorMode.virtual`) | Live mirror of the real desktop inside the middle pane, with SandWork's own windows excluded. |
| 接管电脑 | Computer takeover (`requestComputerTakeover`) | Session-only authorization for the AI to inspect and operate the real desktop. Stops on the button, ⌃⌥⌘., or app quit; switching content modes keeps it active. |
| 用默认应用打开 | Open in default app (`openInDefaultApp`) | Opens the working copy in whatever app macOS uses for that file type — never hard-coded to WPS. |
| 上下文压缩 | Context compaction (`ContextCompactor`) | Folds old tool results and summarizes older turns only in the model request window; the stored/displayed transcript stays complete. |

## Code naming rules

- Core types live in `SandWorkKit` with no UI dependencies.
- Persisted JSON keys use the English terms above (`workspace`, `versions`, `sessionRules`, `globalRules`).
- Chinese appears only in user-facing strings, prompts, and documentation.