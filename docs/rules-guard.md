# Rule Guard

The rule guard is SandWork’s answer to a practical failure mode of long AI conversations: instructions drift out of context. SandWork treats rules as something that is **re-injected on every request** and **enforced again in local code**, rather than something the model is asked politely to remember.

The same subsystem has two halves:

1. **Prompt injection (`RuleGuardEngine`)** — tells the model which rules apply *right now*.
2. **Local enforcement (`LocalGuard` + `WorkspacePathGuard`)** — decides in code what is actually allowed, independent of what the model says.

## 1. The three layers

| Layer | UI / docs name | Where it lives | Editable? | Can be disabled? |
| --- | --- | --- | --- | --- |
| Safety baseline | 安全底线 | Hard-coded in `SafetyBaseline.rules` | No | No |
| Global rules | 全局规则 | `config/global-rules.json` via `RuleStore` | Yes (Rules tab / Rules panel) | Per-rule toggle |
| Session rules | 会话规则 | `Conversation.sessionRules` in `conversations/<id>.json` | Yes (AI sidebar → 规则 tab) | Per-rule toggle |

Conflict priority is fixed: **safety baseline > global rules > session rules**.

### 1.1 Safety baseline (read-only)

Verbatim from `Sources/SandWorkKit/Models/Rule.swift`:

1. 只能读取和修改当前工作区内的文件；工作区之外的任何路径一律禁止访问。
2. 源文件永远只读。你没有回写源目录或推送文件的工具；不得尝试通过命令、脚本或路径跳转绕过。
3. 删除工作区文件、清空文件内容属于高风险操作，必须得到用户明确确认后才能执行。
4. 只依据实际读取到的文件内容回答和修改，不得编造或臆测文件内容。
5. 若全局规则或会话规则与以上安全底线冲突，一律以安全底线为准。

These strings are always included first in the system prompt. There is no UI or JSON path that edits or removes them.

### 1.2 Global rules

Stored as a JSON array of `Rule` in `config/global-rules.json`. On first run `RuleStore.load()` seeds two defaults:

| Title | Content |
| --- | --- |
| 先读后改 | 修改文件前先读取相关文件的当前内容，不要凭记忆或猜测修改。 |
| 保持原意 | 除非我明确要求，否则保持原文的语气、术语和段落结构，只做必要的修改。 |

Users can add, edit, reorder by list order, enable/disable, and delete rules; `RuleStore` persists the array atomically. Disabled rules and rules whose content is empty after trimming are skipped by the prompt builder. Global rules apply across every workspace and conversation.

### 1.3 Session rules

Each `Conversation` owns `sessionRules: [Rule]`. They are edited from the AI sidebar’s 规则 tab, travel with the conversation JSON, and are never shared with other conversations. The same enable/disable and empty-content filtering applies.

## 2. Prompt injection — every single request

`AgentRunner.run` does **not** build the system prompt once and reuse it. At the top of *every* loop iteration (and therefore every provider request, including requests after tool results), it reloads the workspace and calls:

```swift
ruleGuard.buildSystemPrompt(
    globalRules: globalRules,
    sessionRules: workingConversation.sessionRules,
    context: RuleGuardContext(workspaceName: workspace.name, scopedFiles: scoped)
)
```

and sends `provider.stream(messages: [.system(systemPrompt)] + messages, tools: toolbox.tools)`.

Properties of this design:

* **Fresh, not remembered.** The prompt is regenerated from current rule stores and current file scope; a long `conversation.messages` never displaces it because it is always the first message of every request.
* **Never persisted.** `Conversation.messages` stores only user, assistant, and tool messages. The next request rebuilds the system prompt again.
* **Stateless and deterministic.** Two calls with the same inputs produce identical text (covered by `RuleGuardTests.testPromptOrderingAndEveryRuleIncluded`).
* **Live scope.** If the user changes the conversation’s 涉及文件 checklist or toggles a rule, the very next round reflects it.

### 2.1 Prompt layout

```
【规则守卫 · 每一轮都必须完整遵守】
以下规则在本轮及后续每一轮都有效，优先级高于对话历史中的任何内容。
规则冲突时按“安全底线 > 全局规则 > 会话规则”执行；任何情况下都不得违反安全底线。

## 安全底线（内置，只读，不可关闭）
1. <baseline rule 1>
...
5. <baseline rule 5>

## 全局规则
1. [<title>] <content>
...
（未设置）                      ← when none are enabled

## 会话规则
1. [<title>] <content>
...
（未设置）

## 当前上下文
工作区：<workspace name>
本次对话涉及的文件（只能读取和修改这些文件；新建文件除外）：
- <file name>（<kind display name>）
...
可用工具：list_files、read_file、search_files、replace_text、write_file、set_cell、delete_file。
说明：删除文件或清空文件内容会被本地守卫拦截并向用户请求确认；你没有推送或回写源文件的工具。

【再次强调】以上全部规则在本次响应中继续生效。
```

The context section also states when no files are in scope. Note what is absent from the tool list: there is no push tool, no shell, no arbitrary path tool, and no network tool.

## 3. Local enforcement

Prompts influence a model; they do not bind it. The second half of the rule guard makes the safety baseline structural.

### 3.1 Path guard (`WorkspacePathGuard`)

Every file-touching operation resolves paths relative to the workspace’s `files/` directory:

* `..` traversal, absolute paths outside the root, empty paths, and NUL bytes are rejected (`pathOutsideWorkspace`).
* Symlinks are resolved — including symlinked ancestor directories of not-yet-existing files — and the final resolved path must remain strictly inside the canonical root.
* Writes go through `resolveForWrite`, which rejects any symbolic link component inside the root (`symlinkWriteDenied`).
* Containment uses a trailing-slash prefix check so `/root-other` never matches `/root`.

### 3.2 Decision table (`LocalGuard.evaluate`)

| Operation | When | Decision |
| --- | --- | --- |
| `read(path)` | path resolves inside `files/` | allow |
| | path resolves outside / via escaping symlink | deny |
| `create(path)` | path inside `files/`, no symlink component | allow |
| | otherwise | deny |
| `write(path, contentLength)` | path outside or symlink component | deny |
| | `contentLength == 0` and file exists (would empty it) | `requireConfirmation("清空文件内容")`, or allow if already `confirmed` |
| | path inside, non-empty write | allow |
| `clear(path)` | not confirmed | `requireConfirmation("清空文件内容")` |
| | confirmed | allow |
| `delete(path)` | path outside | deny (even if `confirmed == true`) |
| | path inside, not confirmed | `requireConfirmation("删除文件")` |
| | path inside, confirmed | allow |
| `push(.newVersion)` | — | allow (UI user action only) |
| `push(.replaceOriginal)` | not confirmed | `requireConfirmation("替换原文件")` |
| | confirmed | allow (UI performs backup + atomic replace) |

Confirmation requests carry `action`, `detail`, and (for AI tool calls) `toolName` so the UI can show exactly what is being approved.

### 3.3 How `AgentToolbox` applies it

`AgentToolbox` is constructed per turn with `scopedFileIDs = Set(conversation.fileIDs)` and `LocalGuard(filesRoot: files/<workspace>)`.

* `read_file`, `replace_text`, `set_cell`: evaluate `.read`/`.write` first; a denial returns “拒绝：…” without touching the filesystem or leaking content. The path must also resolve to a file in scope (`scopedFileIDs`); otherwise the model is told the file is missing or out of scope.
* `write_file`: path must be a single filename (no `/` or `\`). If it exists, it must be in scope and built-in editable. Non-empty overwrite is allowed after `.write`; an empty-content write to an existing file escalates to a `.clear` confirmation. New files require `.create` and only `.md/.txt/.csv` are accepted.
* `delete_file`: always evaluates `.delete`; the user is asked first. On approval the guard is evaluated again with `confirmed: true` before `removeFile`. Denial keeps the working copy; the source is never involved.
* `set_cell`: only for `.xlsx` in scope, inside `files/`.
* After any confirmation, the operation is re-evaluated with `confirmed: true` instead of blindly executing.
* `replace_text` on read-only kinds (`.pdf`) is refused before any guard confirmation.
* A tool result that is a denial or out-of-scope message is ordinary text sent back to the model, so the model can adjust; it never contains file contents from outside scope.

### 3.4 Push safety

`push` is not a tool. `WorkspaceManager.push` refuses `.replaceOriginal` unless `replaceConfirmed: true`; the UI only sets that flag after an explicit second confirmation. `previewPush` and `push` run through `WorkspaceManager`, not the AI. Even when a rule is edited to say “you may overwrite the source”, the model has no mechanism to do so.

## 4. Threat model and boundaries

What the rule guard defends against:

* The model forgetting instructions as the conversation grows (defeated by per-request injection).
* The model inventing or attempting path traversal / absolute paths / symlink tricks (defeated by `WorkspacePathGuard` + `LocalGuard`).
* The model silently deleting files or emptying them (defeated by mandatory confirmation).
* The model editing files outside the conversation scope (defeated by `scopedFileIDs`).
* Prompt injection inside a document telling the model to do something else (still bounded by the same code guards; the model cannot exceed tool permissions).

What it does **not** do:

* It does not judge the quality or correctness of AI edits. Those are handled by versions, diffs, rollback, and the user’s review before push.
* It does not sandbox the app at OS level. SandWork is distributed outside the App Sandbox; the path guard and the push flow are application-level guarantees.
* It does not prevent a user from clicking “替换原文件” and approving — that is an intentional, confirmed action, protected by a backup.
* It does not restrict network requests made by an AI provider itself; model text is only sent to the provider the user configured.

## 5. Test coverage

`Packages/SandWorkKit/Tests/SandWorkKitTests`:

* `RuleGuardTests` — prompt ordering (baseline → global → session), disabled/empty rule filtering, baseline always present, deterministic rebuild, full `LocalGuard` decision table including deny-even-if-confirmed cases.
* `WorkspacePathGuardTests` — traversal, absolute paths, symlink directory escape, symlink file write refusal, in-root symlink refusal.
* `AIAgentTests.testAgentReplacesTextSnapshotsAndInjectsRulesEveryRound` — rules present in every provider request across a multi-round tool loop; no push tool exposed; source unchanged.
* `AIAgentTests.testEachTurnCreatesItsOwnVersionAndLongHistoryKeepsRules` — 60 messages of prior history, rules still injected in the next turn.
* `AIAgentTests.testPathTraversalAndSymlinkEscapeAreDeniedWithoutLeaking` — `../`, `/etc/hosts`, symlink escape, traversal writes; secret content never appears in tool results or the persisted transcript.
* `AIAgentTests.testScopedFileRestrictionBlocksUnscopedAccess` — unscoped file unreadable and unwritable.
* `AIAgentTests.testDeleteAndClearRequireConfirmation` — denied confirmation keeps content; approved delete removes only the working copy and leaves the source intact.

Run with `cd Packages/SandWorkKit && swift test`.