import Foundation

public struct ToolExecutionResult: Sendable, Equatable {
    public var content: String
    public var modifiedFileIDs: [UUID]
    public var createdFileIDs: [UUID]

    public init(content: String, modifiedFileIDs: [UUID] = [], createdFileIDs: [UUID] = []) {
        self.content = content
        self.modifiedFileIDs = modifiedFileIDs
        self.createdFileIDs = createdFileIDs
    }
}

/// Executes model tool calls against a workspace. Every operation passes the local guard first.
public final class AgentToolbox: @unchecked Sendable {
    public let workspaceID: UUID
    public let manager: WorkspaceManager
    public let scopedFileIDs: Set<UUID>
    public let guardEngine: LocalGuard
    public let confirmationHandler: @Sendable (ConfirmationRequest) async -> Bool

    public init(workspaceID: UUID,
                manager: WorkspaceManager,
                scopedFileIDs: Set<UUID>,
                confirmationHandler: @escaping @Sendable (ConfirmationRequest) async -> Bool) {
        self.workspaceID = workspaceID
        self.manager = manager
        self.scopedFileIDs = scopedFileIDs
        self.guardEngine = LocalGuard(filesRoot: manager.filesRoot(for: workspaceID))
        self.confirmationHandler = confirmationHandler
    }

    public static let tools: [ToolSpec] = [
        ToolSpec(name: "list_files",
                 description: "列出本次对话涉及的文件（文件名、类型、大小、当前版本）。",
                 parametersJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#),
        ToolSpec(name: "read_file",
                 description: "读取一个涉及文件的内容。可指定起始和结束行号（从 1 开始），每次最多返回 400 行。",
                 parametersJSON: #"{"type":"object","properties":{"path":{"type":"string","description":"文件名"},"start_line":{"type":"integer","description":"起始行号，默认 1"},"end_line":{"type":"integer","description":"结束行号（含）"}},"required":["path"],"additionalProperties":false}"#),
        ToolSpec(name: "search_files",
                 description: "在所有涉及文件中进行不区分大小写的文本搜索，返回匹配的文件名、行号和内容片段。",
                 parametersJSON: #"{"type":"object","properties":{"query":{"type":"string","description":"要搜索的文本"}},"required":["query"],"additionalProperties":false}"#),
        ToolSpec(name: "replace_text",
                 description: "把文件中的指定文本替换为新文本，适用于 Markdown/TXT/CSV、DOCX、XLSX、PPTX。默认只替换第一处。",
                 parametersJSON: #"{"type":"object","properties":{"path":{"type":"string","description":"文件名"},"old":{"type":"string","description":"要被替换的原始文本"},"new":{"type":"string","description":"替换后的新文本，可为空字符串"},"all":{"type":"boolean","description":"是否替换全部匹配，默认 false"}},"required":["path","old","new"],"additionalProperties":false}"#),
        ToolSpec(name: "write_file",
                 description: "整文件写入 Markdown/TXT/CSV 内容；路径不存在时新建此类文件。不能用于 DOCX/XLSX/PPTX。",
                 parametersJSON: #"{"type":"object","properties":{"path":{"type":"string","description":"文件名"},"content":{"type":"string","description":"完整的新内容"}},"required":["path","content"],"additionalProperties":false}"#),
        ToolSpec(name: "set_cell",
                 description: "修改 XLSX 工作表中指定单元格的值。sheet 省略时使用第一个工作表。",
                 parametersJSON: #"{"type":"object","properties":{"path":{"type":"string","description":"XLSX 文件名"},"sheet":{"type":"string","description":"工作表名称"},"cell":{"type":"string","description":"单元格引用，如 B2"},"value":{"type":"string","description":"新的单元格文本"}},"required":["path","cell","value"],"additionalProperties":false}"#),
        ToolSpec(name: "delete_file",
                 description: "删除工作区内的涉及文件。该操作必须得到用户确认，否则会被本地守卫拒绝。",
                 parametersJSON: #"{"type":"object","properties":{"path":{"type":"string","description":"文件名"}},"required":["path"],"additionalProperties":false}"#)
    ]

    public var tools: [ToolSpec] { AgentToolbox.tools }

    public func execute(_ call: ToolCall) async -> ToolExecutionResult {
        guard let data = call.argumentsJSON.data(using: .utf8),
              let args = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ToolExecutionResult(content: "工具参数不是有效的 JSON 对象。")
        }
        do {
            switch call.name {
            case "list_files":
                return try listFiles()
            case "read_file":
                return try await readFile(args)
            case "search_files":
                return try await searchFiles(args)
            case "replace_text":
                return try await replaceText(args)
            case "write_file":
                return try await writeFile(args)
            case "set_cell":
                return try await setCell(args)
            case "delete_file":
                return try await deleteFile(args)
            default:
                return ToolExecutionResult(content: "未知工具：\(call.name)")
            }
        } catch {
            return ToolExecutionResult(content: "工具执行失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Tools

    private func listFiles() throws -> ToolExecutionResult {
        let workspace = try manager.workspace(id: workspaceID)
        let files = workspace.files.filter { scopedFileIDs.contains($0.id) }
        if files.isEmpty {
            return ToolExecutionResult(content: "本次对话尚未选择任何文件，请用户在右侧勾选涉及文件。")
        }
        let lines = files.map { file -> String in
            let version = file.currentVersion?.label ?? "v?"
            let purpose = file.isCreatedInWorkspace ? "，工作区内新建" : ""
            return "- \(file.displayName)（\(file.kind.displayName)，\(file.currentVersion?.byteSize ?? 0) 字节，当前 \(version)\(purpose)）"
        }
        return ToolExecutionResult(content: "涉及文件：\n" + lines.joined(separator: "\n"))
    }

    private func readFile(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let path = args["path"] as? String else { return missingArgument("path") }
        guard case .allow = guardEngine.evaluate(.read(path: path)) else {
            return ToolExecutionResult(content: "拒绝：路径不在工作区文件目录内（\(path)）。")
        }
        guard let file = try scopedFile(named: path) else {
            return ToolExecutionResult(content: "文件 \(path) 不存在，或不在本次对话的涉及文件范围内。请先调用 list_files 查看可用文件。")
        }
        let working = manager.workingCopyURL(workspaceID: workspaceID, file: file)
        guard FileManager.default.fileExists(atPath: working.path) else {
            return ToolExecutionResult(content: "文件 \(path) 的工作区副本不存在。")
        }
        guard let handler = manager.documents.handler(for: file.kind), handler.capabilities.canReadText else {
            return ToolExecutionResult(content: "\(file.kind.displayName) 不支持 AI 读取文本内容。")
        }
        let text = try manager.documents.extractTextCached(from: working, kind: file.kind)
        let lines = text.components(separatedBy: "\n")
        let total = lines.count
        let start = max(1, args["start_line"] as? Int ?? 1)
        let requestedEnd = args["end_line"] as? Int ?? min(total, start + 399)
        let end = min(total, max(start, requestedEnd), start + 399)
        guard start <= total else {
            return ToolExecutionResult(content: "文件 \(path) 共 \(total) 行，start_line=\(start) 超出范围。")
        }
        let slice = lines[(start - 1)..<end]
        var output = "文件 \(path)（共 \(total) 行，以下为第 \(start)–\(end) 行）：\n"
        for (offset, line) in slice.enumerated() {
            output += "\(start + offset)\t\(line)\n"
        }
        if end < total {
            output += "（已截断，可指定 start_line=\(end + 1) 继续读取。）"
        }
        return ToolExecutionResult(content: output)
    }

    private func searchFiles(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let query = args["query"] as? String, !query.isEmpty else { return missingArgument("query") }
        let needle = query.lowercased()
        let workspace = try manager.workspace(id: workspaceID)
        let files = workspace.files.filter { scopedFileIDs.contains($0.id) }
        if files.isEmpty {
            return ToolExecutionResult(content: "本次对话尚未选择任何文件。")
        }
        var matches: [String] = []
        for file in files {
            guard let handler = manager.documents.handler(for: file.kind), handler.capabilities.canReadText else { continue }
            let working = manager.workingCopyURL(workspaceID: workspaceID, file: file)
            guard let text = try? manager.documents.extractTextCached(from: working, kind: file.kind) else { continue }
            for (index, line) in text.components(separatedBy: "\n").enumerated() where line.lowercased().contains(needle) {
                let snippet = line.count > 200 ? String(line.prefix(200)) + "…" : line
                matches.append("\(file.displayName):\(index + 1): \(snippet)")
                if matches.count >= 40 { break }
            }
            if matches.count >= 40 { break }
        }
        if matches.isEmpty {
            return ToolExecutionResult(content: "未找到包含“\(query)”的内容。")
        }
        return ToolExecutionResult(content: "找到 \(matches.count) 处匹配\(matches.count >= 40 ? "（仅显示前 40 处）" : "")：\n" + matches.joined(separator: "\n"))
    }

    private func replaceText(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let path = args["path"] as? String else { return missingArgument("path") }
        guard let old = args["old"] as? String, !old.isEmpty else {
            return ToolExecutionResult(content: "参数 old 不能为空。")
        }
        guard let new = args["new"] as? String else { return missingArgument("new") }
        guard case .allow = guardEngine.evaluate(.write(path: path, contentLength: max(1, new.utf8.count))) else {
            return ToolExecutionResult(content: "拒绝：不能修改工作区文件目录以外的路径（\(path)）。")
        }
        guard let file = try scopedFile(named: path) else {
            return ToolExecutionResult(content: "文件 \(path) 不存在，或不在本次对话的涉及文件范围内。")
        }
        if let handler = manager.documents.handler(for: file.kind), handler.capabilities.isReadOnly {
            return ToolExecutionResult(content: "\(file.kind.displayName) 是只读格式，不能修改。")
        }
        let working = manager.workingCopyURL(workspaceID: workspaceID, file: file)
        let replaceAll = args["all"] as? Bool ?? false
        let applied = try manager.documents.replaceText([TextReplacement(oldText: old, newText: new, replaceAll: replaceAll)],
                                                        in: working,
                                                        kind: file.kind)
        if applied == 0 {
            return ToolExecutionResult(content: "未在 \(path) 中找到匹配文本，文件未修改。请先用 read_file 确认确切文本。")
        }
        return ToolExecutionResult(content: "已在 \(path) 中替换 \(applied) 处。", modifiedFileIDs: [file.id])
    }

    private func writeFile(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let path = args["path"] as? String else { return missingArgument("path") }
        guard let content = args["content"] as? String else { return missingArgument("content") }
        guard !path.contains("/"), !path.contains("\\"), path != ".", path != ".." else {
            return ToolExecutionResult(content: "write_file 的 path 只能是工作区内的单个文件名，不能包含路径分隔符。")
        }
        let workspace = try manager.workspace(id: workspaceID)

        if let existing = workspace.file(named: path) {
            guard scopedFileIDs.contains(existing.id) else {
                return ToolExecutionResult(content: "文件 \(path) 不在本次对话的涉及文件范围内。")
            }
            guard existing.kind.isBuiltInEditable else {
                return ToolExecutionResult(content: "\(existing.kind.displayName) 不能用 write_file 整文件重写，请使用 replace_text。")
            }
            if let denial = await authorize(.write(path: path, contentLength: content.utf8.count)) {
                return ToolExecutionResult(content: denial)
            }
            let working = manager.workingCopyURL(workspaceID: workspaceID, file: existing)
            try manager.documents.writePlainText(content, to: working, kind: existing.kind)
            return ToolExecutionResult(content: "已写入 \(path)（\(content.count) 个字符）。", modifiedFileIDs: [existing.id])
        }

        let kind = DocumentKind.from(fileName: path)
        guard kind.isBuiltInEditable else {
            return ToolExecutionResult(content: "只能新建 Markdown、纯文本或 CSV 文件（.md/.txt/.csv）。")
        }
        if let denial = await authorize(.create(path: path)) {
            return ToolExecutionResult(content: denial)
        }
        let created = try manager.createWorkspaceFile(workspaceID: workspaceID, name: path, text: content)
        return ToolExecutionResult(content: "已新建文件 \(path)（\(content.count) 个字符）。", createdFileIDs: [created.id])
    }

    private func setCell(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let path = args["path"] as? String else { return missingArgument("path") }
        guard let cell = args["cell"] as? String else { return missingArgument("cell") }
        guard let value = args["value"] as? String else { return missingArgument("value") }
        guard case .allow = guardEngine.evaluate(.write(path: path, contentLength: max(1, value.utf8.count))) else {
            return ToolExecutionResult(content: "拒绝：不能修改工作区文件目录以外的路径（\(path)）。")
        }
        guard let file = try scopedFile(named: path) else {
            return ToolExecutionResult(content: "文件 \(path) 不存在，或不在本次对话的涉及文件范围内。")
        }
        guard file.kind == .xlsx else {
            return ToolExecutionResult(content: "set_cell 只能用于 XLSX 文件。")
        }
        let working = manager.workingCopyURL(workspaceID: workspaceID, file: file)
        try manager.documents.replaceCell(sheet: args["sheet"] as? String, cell: cell, value: value, in: working)
        return ToolExecutionResult(content: "已将 \(path) 的 \(cell) 设置为“\(value)”。", modifiedFileIDs: [file.id])
    }

    private func deleteFile(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let path = args["path"] as? String else { return missingArgument("path") }
        guard let file = try scopedFile(named: path) else {
            return ToolExecutionResult(content: "文件 \(path) 不存在，或不在本次对话的涉及文件范围内。")
        }
        if let denial = await authorize(.delete(path: path)) {
            return ToolExecutionResult(content: denial)
        }
        _ = try manager.removeFile(workspaceID: workspaceID, fileID: file.id)
        return ToolExecutionResult(content: "已删除工作区文件 \(path)（用户已确认）。")
    }

    // MARK: - Helpers

    private func scopedFile(named name: String) throws -> WorkspaceFile? {
        let workspace = try manager.workspace(id: workspaceID)
        guard let file = workspace.file(named: name), scopedFileIDs.contains(file.id) else { return nil }
        return file
    }

    /// Returns a message to send back to the model when the operation is not permitted, or nil when allowed.
    private func authorize(_ operation: GuardOperation) async -> String? {
        switch guardEngine.evaluate(operation) {
        case .allow:
            return nil
        case .deny(let reason):
            return "本地规则守卫拒绝：\(reason)"
        case .requireConfirmation(let request):
            let approved = await confirmationHandler(request)
            if !approved {
                return "用户拒绝了该操作：\(request.action)（\(request.detail)）。未执行。"
            }
            switch guardEngine.evaluate(operation, confirmed: true) {
            case .allow:
                return nil
            case .deny(let reason):
                return "本地规则守卫拒绝：\(reason)"
            case .requireConfirmation(let again):
                return "操作仍需要确认，未执行：\(again.action)"
            }
        }
    }

    private func missingArgument(_ name: String) -> ToolExecutionResult {
        ToolExecutionResult(content: "缺少参数：\(name)")
    }
}