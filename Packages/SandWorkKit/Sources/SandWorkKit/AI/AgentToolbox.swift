import Foundation

public struct ToolExecutionResult: Sendable, Equatable {
    public var content: String
    public var modifiedFileIDs: [UUID]
    public var createdFileIDs: [UUID]
    public var images: [ToolImage]?

    public init(content: String, modifiedFileIDs: [UUID] = [], createdFileIDs: [UUID] = [], images: [ToolImage]? = nil) {
        self.content = content
        self.modifiedFileIDs = modifiedFileIDs
        self.createdFileIDs = createdFileIDs
        self.images = images
    }
}

/// Executes model tool calls against a workspace. Every operation passes the local guard first.
public final class AgentToolbox: @unchecked Sendable {
    public let workspaceID: UUID
    public let manager: WorkspaceManager
    public let scopedFileIDs: Set<UUID>
    public let guardEngine: LocalGuard
    public let confirmationHandler: @Sendable (ConfirmationRequest) async -> Bool
    public let computerController: ComputerUseController?

    public init(workspaceID: UUID,
                manager: WorkspaceManager,
                scopedFileIDs: Set<UUID>,
                computerController: ComputerUseController? = nil,
                confirmationHandler: @escaping @Sendable (ConfirmationRequest) async -> Bool) {
        self.workspaceID = workspaceID
        self.manager = manager
        self.scopedFileIDs = scopedFileIDs
        self.guardEngine = LocalGuard(filesRoot: manager.filesRoot(for: workspaceID))
        self.confirmationHandler = confirmationHandler
        self.computerController = computerController
    }

    private static let structuredOperationsDescription = """
    操作数组，每个元素形如 {"op":"操作名", ...参数}。先用 inspect_document 查看结构。可用操作：
    - DOCX：docx_replace_text(old,new,replace_all?,paragraph?)、docx_set_paragraph_text(paragraph,text)、docx_insert_paragraph(text,after_paragraph?,style?,list?,alignment?,bold?,font_size?,color?)、docx_delete_paragraph(paragraph)、docx_format_paragraph(paragraph,...)、docx_create_table(rows,after_paragraph?,header?)、docx_set_cell(table,row,column,text)、docx_insert_row(table,after_row,values?)、docx_delete_row(table,row)、docx_insert_column(table,after_column,values?)、docx_delete_column(table,column)、docx_merge_cells(table,row1,column1,row2,column2,text?)、docx_unmerge_cells(table,row,column)、docx_delete_table(table)、docx_insert_image(source,width?,height?,after_paragraph?)、docx_replace_image(image,source,width?,height?)、docx_delete_image(image)、docx_insert_formula(omml,after_paragraph?)、docx_update_formula(formula,omml)、docx_delete_formula(formula)、docx_create_chart(chart_type,title?,categories?,series,after_paragraph?,width?,height?)、docx_update_chart(chart,title?,categories?,series?)、docx_delete_chart(chart)、docx_create_smartart(nodes,after_paragraph?,width?,height?)、docx_update_smartart(smartart,node?,text?,add_node?,delete_node?)、docx_set_header(text)、docx_set_footer(text)、docx_insert_page_break(after_paragraph?)、docx_insert_section_break(after_paragraph?)、docx_clear_document。
    - XLSX：xlsx_set_cell(sheet?,cell,value,style?)、xlsx_set_formula(sheet?,cell,formula)、xlsx_clear_cell(sheet?,cell)、xlsx_clear_range(sheet?,range)、xlsx_insert_row(sheet?,row,values?)、xlsx_delete_row(sheet?,row)、xlsx_insert_column(sheet?,column)（column 可为数字列号或列字母）、xlsx_delete_column(sheet?,column)（column 可为数字列号或列字母）、xlsx_merge_cells(sheet?,range)、xlsx_unmerge_cells(sheet?,range)、xlsx_add_sheet(name)、xlsx_delete_sheet(sheet)、xlsx_rename_sheet(sheet,new_name)、xlsx_set_column_width(sheet?,column,width)（column 可为数字列号或列字母如 A）、xlsx_set_row_height(sheet?,row,height)、xlsx_set_number_format(sheet?,cell,format)、xlsx_insert_image(sheet?,cell,source,width?,height?)、xlsx_add_chart(sheet?,cell,chart_type,title?,categories?,series,width?,height?)、xlsx_update_chart(sheet?,chart,...)、xlsx_delete_chart(sheet?,chart)、xlsx_create_table(sheet?,range,name?)、xlsx_delete_table(sheet?,table)、xlsx_clear_sheet(sheet)、xlsx_freeze_pane(sheet?,row,column)。
    - PPTX：pptx_set_text(slide,shape,text)、pptx_format_text(slide,shape,paragraph?,bold?,italic?,underline?,font_size?,font_color?,font_name?,align?)、pptx_add_text_box(slide,text,x?,y?,width?,height?)、pptx_add_shape(slide,preset,x?,y?,width?,height?,fill_color?,line_color?,text?)、pptx_delete_shape(slide,shape)、pptx_set_shape_position(slide,shape,x?,y?,width?,height?)、pptx_add_picture(slide,source,x?,y?,width?,height?)、pptx_replace_picture(slide,image,source)、pptx_delete_picture(slide,image)、pptx_add_slide(position?)、pptx_delete_slide(slide)、pptx_move_slide(from,to)、pptx_duplicate_slide(slide)、pptx_add_table(slide,rows,x?,y?,width?,height?)、pptx_set_cell(slide,table?,row,column,text)、pptx_insert_table_row(slide,table?,after_row,values?)、pptx_delete_table_row(slide,table?,row)、pptx_insert_table_column(slide,table?,after_column,values?)、pptx_delete_table_column(slide,table?,column)、pptx_add_chart(slide,chart_type,title?,categories?,series,x?,y?,width?,height?)、pptx_update_chart(slide,chart,...)、pptx_delete_chart(slide,chart)、pptx_add_smartart(slide,nodes,x?,y?,width?,height?)、pptx_update_smartart(slide,smartart,node?,text?,add_node?,delete_node?)、pptx_set_transition(slide,effect,speed?)、pptx_set_animation(slide,shape,effect?,duration?,start?)、pptx_clear_animations(slide)、pptx_set_notes(slide,text)、pptx_clear_slide(slide)、pptx_set_background(slide,color)。
    - MD/TXT：text_replace(old,new,replace_all?)、text_set_content(text)、text_append(text)、text_insert_line(line,text)、text_set_line(line,text)、text_delete_lines(line,count?)、text_clear。
    - CSV：csv_set_cell(row,column,value)、csv_insert_row(row,values)、csv_append_rows(rows)、csv_delete_row(row)、csv_insert_column(column,values?)、csv_delete_column(column)。
    chart 的 series 形如 [{"name":"系列1","values":[1,2,3]}]；表格 rows 为二维字符串数组；图片 source 必须是工作区内已有图片文件名。
    """

    public static let tools: [ToolSpec] = [
        ToolSpec(name: "list_files",
                 description: "列出当前工作区的全部文件（名称、类型、大小、当前版本、内容短哈希 sha256 前 12 位）。带 ★ 的是本轮对话勾选的重点文件；所有工作区文件都可读写。后续 read_file / inspect_document 若返回相同哈希，说明文件未变，可复用本轮已读到的内容，不必重复读取整个文件。",
                 parametersJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#),
        ToolSpec(name: "read_file",
                 description: "读取工作区内任意文件的内容，并返回当前内容短哈希。可指定起始和结束行号（从 1 开始），每次最多返回 400 行。增量原则：本轮对话里已经读过的内容，只要 list_files/工具结果里的哈希没变，不要重复整篇读取；只需按行号读取要修改的片段，编辑后以返回的新哈希确认。DOCX/XLSX/PPTX 返回提取文本，精确结构请用 inspect_document。",
                 parametersJSON: #"{"type":"object","properties":{"path":{"type":"string","description":"文件名"},"start_line":{"type":"integer","description":"起始行号，默认 1"},"end_line":{"type":"integer","description":"结束行号（含）"}},"required":["path"],"additionalProperties":false}"#),
        ToolSpec(name: "search_files",
                 description: "在工作区文件中进行不区分大小写的文本搜索，返回匹配的文件名、行号和内容片段。可选 only_focus=true 只搜本轮重点文件。",
                 parametersJSON: #"{"type":"object","properties":{"query":{"type":"string","description":"要搜索的文本"},"only_focus":{"type":"boolean","description":"是否只搜索勾选的重点文件，默认 false"}},"required":["query"],"additionalProperties":false}"#),
        ToolSpec(name: "inspect_document",
                 description: "查看工作区文件的结构化信息（JSON），并返回当前内容短哈希：DOCX 段落/表格/图片/公式/图表/SmartArt/页眉页脚；XLSX 工作表/单元格预览/合并/图片/图表/表格对象；PPTX 幻灯片/形状/表格/图表/SmartArt/切换/动画/备注；MD/TXT/CSV 行列概览。编辑前先调用本工具获取准确索引；本轮已看过且哈希未变时不要重复 inspect 整个文件。",
                 parametersJSON: #"{"type":"object","properties":{"path":{"type":"string","description":"文件名"}},"required":["path"],"additionalProperties":false}"#),
        ToolSpec(name: "edit_document",
                 description: "对 DOCX/XLSX/PPTX/MD/TXT/CSV 执行结构化批量编辑。普通修改直接执行并在回复结束后自动生成版本；只有清空整个文档/整张工作表/整页幻灯片会弹窗确认。\n" + AgentToolbox.structuredOperationsDescription,
                 parametersJSON: #"{"type":"object","properties":{"path":{"type":"string","description":"文件名"},"operations":{"type":"array","description":"操作对象数组","items":{"type":"object"}}},"required":["path","operations"],"additionalProperties":false}"#),
        ToolSpec(name: "convert_file",
                 description: "转换工作区文件格式并生成新文件（默认不覆盖原文件）。支持：MD/TXT↔DOCX；CSV↔XLSX；DOCX/XLSX/PPTX/PDF→TXT/MD；XLSX→CSV；PPTX/PDF→DOCX 等。目标文件已存在时必须设置 overwrite=true，并会弹窗确认。",
                 parametersJSON: #"{"type":"object","properties":{"path":{"type":"string","description":"源文件名"},"target_format":{"type":"string","description":"目标扩展名，如 txt、md、docx、xlsx、csv"},"output_path":{"type":"string","description":"输出文件名，省略则为同名的目标格式文件"},"overwrite":{"type":"boolean","description":"目标已存在时是否覆盖，默认 false"}},"required":["path","target_format"],"additionalProperties":false}"#),
        ToolSpec(name: "rename_file",
                 description: "重命名工作区文件（只改工作区副本名称，不移动或改名源文件）。",
                 parametersJSON: #"{"type":"object","properties":{"path":{"type":"string","description":"原文件名"},"new_name":{"type":"string","description":"新文件名（含扩展名）"}},"required":["path","new_name"],"additionalProperties":false}"#),
        ToolSpec(name: "replace_text",
                 description: "把文件中的指定文本替换为新文本，适用于 MD/TXT/CSV、DOCX、XLSX、PPTX。默认只替换第一处。",
                 parametersJSON: #"{"type":"object","properties":{"path":{"type":"string","description":"文件名"},"old":{"type":"string","description":"要被替换的原始文本"},"new":{"type":"string","description":"替换后的新文本，可为空字符串"},"all":{"type":"boolean","description":"是否替换全部匹配，默认 false"}},"required":["path","old","new"],"additionalProperties":false}"#),
        ToolSpec(name: "write_file",
                 description: "整文件写入 Markdown/TXT/CSV 内容；路径不存在时新建此类文件。不能用于 DOCX/XLSX/PPTX，这些格式请用 inspect_document + edit_document。",
                 parametersJSON: #"{"type":"object","properties":{"path":{"type":"string","description":"文件名"},"content":{"type":"string","description":"完整的新内容"}},"required":["path","content"],"additionalProperties":false}"#),
        ToolSpec(name: "set_cell",
                 description: "修改 XLSX 工作表中指定单元格的值（等价于 edit_document 的 xlsx_set_cell）。sheet 省略时使用第一个工作表。",
                 parametersJSON: #"{"type":"object","properties":{"path":{"type":"string","description":"XLSX 文件名"},"sheet":{"type":"string","description":"工作表名称"},"cell":{"type":"string","description":"单元格引用，如 B2"},"value":{"type":"string","description":"新的单元格文本"}},"required":["path","cell","value"],"additionalProperties":false}"#),
        ToolSpec(name: "edit_macro",
                 description: "管理 DOCX/XLSX/PPTX 中的宏代码：action=list/get/set/delete。set 会创建或更新宏源码；delete 删除宏；宏代码保存在工作副本的宏库中。",
                 parametersJSON: #"{"type":"object","properties":{"path":{"type":"string","description":"文件名"},"action":{"type":"string","enum":["list","get","set","delete"],"description":"操作"},"name":{"type":"string","description":"宏名称"},"code":{"type":"string","description":"VBA 宏代码（set 时必填）"}},"required":["path","action"],"additionalProperties":false}"#),
        ToolSpec(name: "run_macro",
                 description: "运行工作区文档中的宏：先弹窗说明目标文件、宏名和执行应用，用户确认后复制工作副本到临时目录，调用本机 Microsoft Office（优先）或 WPS Office 执行并回写结果。宏在外部应用权限下运行，不是强沙箱；无可用应用或失败会明确报错。",
                 parametersJSON: #"{"type":"object","properties":{"path":{"type":"string","description":"文件名"},"name":{"type":"string","description":"宏名称"}},"required":["path","name"],"additionalProperties":false}"#),
        ToolSpec(name: "delete_file",
                 description: "删除工作区内的任意文件。该操作必须得到用户确认，否则会被本地守卫拒绝。",
                 parametersJSON: #"{"type":"object","properties":{"path":{"type":"string","description":"文件名"}},"required":["path"],"additionalProperties":false}"#)
    ]

    /// Tools exposed only while the user has an active "take over computer" session.
    public static let computerTools: [ToolSpec] = [
        ToolSpec(name: "computer_snapshot",
                 description: "【电脑接管首选观察方式】读取电脑当前（或指定 app）应用的辅助功能控件树：角色、标题、值、坐标和可点击编号。默认目标是前台的非 SandWork 应用。操作前先快照，点击时优先传 element 编号。只有控件树缺失、不确定布局或连续操作后界面没有变化时，才改用 computer_screenshot。",
                 parametersJSON: #"{"type":"object","properties":{"app":{"type":"string","description":"可选：应用名称或 bundle id；省略表示当前前台的非 SandWork 应用"}},"additionalProperties":false}"#),
        ToolSpec(name: "computer_screenshot",
                 description: "【兜底观察方式】截取当前桌面画面并作为图片返回（已排除 SandWork 自身窗口）。仅当 computer_snapshot 控件树缺失或异常、需要看界面布局/图标/画布、或你连续操作后界面没有变化时调用。若当前模型不支持图片输入会返回说明，此时不要反复调用。",
                 parametersJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#),
        ToolSpec(name: "computer_list_apps",
                 description: "列出电脑上正在运行的常规应用（名称、bundle id、是否当前活动），用于确认要操作哪个应用。",
                 parametersJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#),
        ToolSpec(name: "computer_open_app",
                 description: "打开或激活一个应用（传应用名称或 bundle id，例如 Safari、WPS Office、com.apple.finder），并返回该应用的控件树。如果应用在后台，会先把它激活。",
                 parametersJSON: #"{"type":"object","properties":{"app":{"type":"string","description":"应用名称或 bundle id"}},"required":["app"],"additionalProperties":false}"#),
        ToolSpec(name: "computer_click",
                 description: "在电脑上模拟鼠标点击。优先传 element（来自最近一次 computer_snapshot 的方括号编号），也可以传屏幕坐标 x/y（左上角为原点，单位为点）。界面变化后旧 element 编号会失效，需要重新 computer_snapshot。",
                 parametersJSON: #"{"type":"object","properties":{"element":{"type":"integer","description":"computer_snapshot 返回的控件编号"},"x":{"type":"number","description":"屏幕坐标 X（点），与 element 二选一"},"y":{"type":"number","description":"屏幕坐标 Y（点），与 element 二选一"},"button":{"type":"string","enum":["left","right","middle"],"description":"鼠标按键，默认 left"},"clicks":{"type":"integer","description":"点击次数 1–3，默认 1"}},"additionalProperties":false}"#),
        ToolSpec(name: "computer_drag",
                 description: "模拟鼠标拖拽：从 element（控件中心）或 from_x/from_y 拖到 to_x/to_y。适合拖动滚动条、滑块、选中文本或移动窗口。",
                 parametersJSON: #"{"type":"object","properties":{"element":{"type":"integer","description":"拖拽起点控件编号（与 from_x/from_y 二选一）"},"from_x":{"type":"number","description":"起点屏幕坐标 X"},"from_y":{"type":"number","description":"起点屏幕坐标 Y"},"to_x":{"type":"number","description":"终点屏幕坐标 X"},"to_y":{"type":"number","description":"终点屏幕坐标 Y"},"duration":{"type":"number","description":"拖拽持续秒数，默认 0.35"}},"required":["to_x","to_y"],"additionalProperties":false}"#),
        ToolSpec(name: "computer_scroll",
                 description: "在目标窗口内滚动鼠标滚轮。",
                 parametersJSON: #"{"type":"object","properties":{"direction":{"type":"string","enum":["up","down","left","right"],"description":"滚动方向"},"amount":{"type":"integer","description":"滚动像素数，默认 500"}},"required":["direction"],"additionalProperties":false}"#),
        ToolSpec(name: "computer_type",
                 description: "向当前聚焦的输入框/文本区输入文字（支持中文和 Unicode）。输入前确保已点击目标输入框。",
                 parametersJSON: #"{"type":"object","properties":{"text":{"type":"string","description":"要输入的文字"}},"required":["text"],"additionalProperties":false}"#),
        ToolSpec(name: "computer_key",
                 description: "发送键盘按键或快捷键组合，例如 return、escape、tab、cmd+s、cmd+shift+t、cmd+c、cmd+v、alt+tab。修饰键用 cmd/shift/alt/ctrl 加号连接。",
                 parametersJSON: #"{"type":"object","properties":{"combo":{"type":"string","description":"按键组合，如 cmd+s 或 return"}},"required":["combo"],"additionalProperties":false}"#),
        ToolSpec(name: "computer_wait",
                 description: "等待指定秒数（0.2–10 秒）让应用加载或动画完成，然后返回当前控件树。",
                 parametersJSON: #"{"type":"object","properties":{"seconds":{"type":"number","description":"等待秒数"}},"required":["seconds"],"additionalProperties":false}"#)
    ]

    public var tools: [ToolSpec] { AgentToolbox.tools + (computerToolsEnabled ? AgentToolbox.computerTools : []) }

    public var computerToolsEnabled: Bool {
        computerController?.isActive == true
    }

    public var computerVisionEnabled: Bool {
        computerController?.isVisionEnabled == true
    }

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
            case "inspect_document":
                return try inspectDocument(args)
            case "edit_document":
                return try await editDocument(args)
            case "convert_file":
                return try await convertFile(args)
            case "rename_file":
                return try renameFile(args)
            case "replace_text":
                return try await replaceText(args)
            case "write_file":
                return try await writeFile(args)
            case "set_cell":
                return try await setCell(args)
            case "edit_macro":
                return try editMacro(args)
            case "run_macro":
                return try await runMacro(args)
            case "delete_file":
                return try await deleteFile(args)
            case "computer_snapshot":
                return try await computerSnapshot(args)
            case "computer_screenshot":
                return try await computerScreenshot()
            case "computer_list_apps":
                return try computerListApps()
            case "computer_open_app":
                return try await computerOpenApp(args)
            case "computer_click":
                return try await computerClick(args)
            case "computer_drag":
                return try await computerDrag(args)
            case "computer_scroll":
                return try await computerScroll(args)
            case "computer_type":
                return try await computerType(args)
            case "computer_key":
                return try await computerKey(args)
            case "computer_wait":
                return try await computerWait(args)
            default:
                return ToolExecutionResult(content: "未知工具：\(call.name)")
            }
        } catch {
            return ToolExecutionResult(content: "工具执行失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Listing & reading

    private func listFiles() throws -> ToolExecutionResult {
        let workspace = try manager.workspace(id: workspaceID)
        if workspace.files.isEmpty {
            return ToolExecutionResult(content: "工作区还没有文件。")
        }
        let lines = workspace.files.map { file -> String in
            let version = file.currentVersion?.label ?? "v?"
            let purpose = file.isCreatedInWorkspace ? "，工作区内新建" : ""
            let focus = scopedFileIDs.contains(file.id) ? "★ " : "- "
            return "\(focus)\(file.displayName)（\(file.kind.displayName)，\(file.currentVersion?.byteSize ?? 0) 字节，当前 \(version)，sha256:\(fileHash(file))\(purpose)）"
        }
        return ToolExecutionResult(content: "工作区文件（★ 为本轮重点文件；全部文件都可读取和编辑）：\n" + lines.joined(separator: "\n"))
    }

    private func readFile(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let path = args["path"] as? String else { return missingArgument("path") }
        guard case .allow = guardEngine.evaluate(.read(path: path)) else {
            return ToolExecutionResult(content: "拒绝：路径不在工作区文件目录内（\(path)）。")
        }
        guard let file = try workspaceFile(named: path) else {
            return ToolExecutionResult(content: "文件 \(path) 不存在。请先调用 list_files 查看可用文件。")
        }
        let working = manager.workingCopyURL(workspaceID: workspaceID, file: file)
        guard FileManager.default.fileExists(atPath: working.path) else {
            return ToolExecutionResult(content: "文件 \(path) 的工作区副本不存在。")
        }

        var text: String?
        var note = ""
        if let handler = manager.documents.handler(for: file.kind), handler.capabilities.canReadText {
            text = try manager.documents.extractTextCached(from: working, kind: file.kind)
            if [.docx, .xlsx, .pptx].contains(file.kind) {
                note = "\n提示：以上为提取文本；结构和精确索引请调用 inspect_document。"
            }
        } else if file.kind == .other {
            let data = try Data(contentsOf: working)
            if !data.contains(0), let decoded = String(data: data, encoding: .utf8), !decoded.isEmpty {
                text = decoded
            } else {
                return ToolExecutionResult(content: "文件 \(path) 是二进制或暂不支持直接读取的类型（\(data.count) 字节）。可尝试 convert_file 转换，或重命名/删除该文件。")
            }
        }
        guard let text else {
            return ToolExecutionResult(content: "\(file.kind.displayName) 暂不支持读取文本内容。")
        }
        let lines = text.components(separatedBy: "\n")
        let total = lines.count
        let start = max(1, args["start_line"] as? Int ?? 1)
        let requestedEnd = args["end_line"] as? Int ?? min(total, start + 399)
        let end = min(total, max(start, requestedEnd), start + 399)
        guard start <= total else {
            return ToolExecutionResult(content: "文件 \(path) 共 \(total) 行，start_line=\(start) 超出范围。")
        }
        let slice = lines[(start - 1)..<end]
        let hash = fileHash(file)
        var output = "文件 \(path)（共 \(total) 行，内容 sha256:\(hash)，以下为第 \(start)–\(end) 行）：\n"
        for (offset, line) in slice.enumerated() {
            output += "\(start + offset)\t\(line)\n"
        }
        if end < total {
            output += "（已截断，可指定 start_line=\(end + 1) 继续读取。）"
        }
        return ToolExecutionResult(content: output + note)
    }

    private func searchFiles(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let query = args["query"] as? String, !query.isEmpty else { return missingArgument("query") }
        let needle = query.lowercased()
        let onlyFocus = args["only_focus"] as? Bool ?? false
        let workspace = try manager.workspace(id: workspaceID)
        let files = onlyFocus ? workspace.files.filter { scopedFileIDs.contains($0.id) } : workspace.files
        if files.isEmpty {
            return ToolExecutionResult(content: onlyFocus ? "本轮对话没有勾选重点文件。" : "工作区还没有文件。")
        }
        var matches: [String] = []
        for file in files {
            let working = manager.workingCopyURL(workspaceID: workspaceID, file: file)
            var text: String?
            if let handler = manager.documents.handler(for: file.kind), handler.capabilities.canReadText {
                text = try? manager.documents.extractTextCached(from: working, kind: file.kind)
            } else if file.kind == .other, let data = try? Data(contentsOf: working), !data.contains(0) {
                text = String(data: data, encoding: .utf8)
            }
            guard let text else { continue }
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

    private func inspectDocument(_ args: [String: Any]) throws -> ToolExecutionResult {
        guard let path = args["path"] as? String else { return missingArgument("path") }
        guard case .allow = guardEngine.evaluate(.read(path: path)) else {
            return ToolExecutionResult(content: "拒绝：路径不在工作区文件目录内（\(path)）。")
        }
        guard let file = try workspaceFile(named: path) else {
            return ToolExecutionResult(content: "文件 \(path) 不存在。")
        }
        let working = manager.workingCopyURL(workspaceID: workspaceID, file: file)
        guard FileManager.default.fileExists(atPath: working.path) else {
            return ToolExecutionResult(content: "文件 \(path) 的工作区副本不存在。")
        }
        if file.kind == .pdf {
            let extracted = try manager.documents.extractText(from: working, kind: .pdf)
            return ToolExecutionResult(content: "PDF 为只读格式（\(extracted.metadata["pages"] ?? "?") 页，内容 sha256:\(fileHash(file))）。可用 convert_file 转换为 DOCX/MD/TXT；文本前 200 行：\n" + extracted.text.components(separatedBy: "\n").prefix(200).joined(separator: "\n"))
        }
        if file.kind == .other {
            let attrs = try? FileManager.default.attributesOfItem(atPath: working.path)
            let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
            return ToolExecutionResult(content: "其他类型文件，暂不支持结构化查看（\(size) 字节，sha256:\(fileHash(file))）。可尝试 convert_file 转换、rename_file 重命名或 delete_file 删除。")
        }
        let output = try manager.documents.inspectStructured(from: working, kind: file.kind)
        return ToolExecutionResult(content: "文件 \(path) 的结构信息（内容 sha256:\(fileHash(file))）：\n\(output)")
    }

    // MARK: - Structured editing

    private func editDocument(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let path = args["path"] as? String else { return missingArgument("path") }
        guard let rawOperations = args["operations"] as? [[String: Any]], !rawOperations.isEmpty else {
            return ToolExecutionResult(content: "缺少参数：operations（非空操作对象数组）")
        }
        guard case .allow = guardEngine.evaluate(.write(path: path, contentLength: 1)) else {
            return ToolExecutionResult(content: "拒绝：不能修改工作区文件目录以外的路径（\(path)）。")
        }
        guard let file = try workspaceFile(named: path) else {
            return ToolExecutionResult(content: "文件 \(path) 不存在。")
        }
        switch file.kind {
        case .pdf:
            return ToolExecutionResult(content: "PDF 是只读格式，不能直接修改。请用 convert_file 转换为 DOCX/MD/TXT 后编辑。")
        case .other:
            return ToolExecutionResult(content: "该文件类型暂不支持结构化编辑。可尝试 convert_file 转换。")
        default:
            break
        }
        if let denial = await authorizeStructuredHighRisk(operations: rawOperations, path: path) {
            return ToolExecutionResult(content: denial)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rawOperations),
              let json = String(data: data, encoding: .utf8) else {
            return ToolExecutionResult(content: "operations 无法序列化为 JSON。")
        }
        let working = manager.workingCopyURL(workspaceID: workspaceID, file: file)
        let summary = try manager.documents.applyStructured(operationsJSON: json, to: working, kind: file.kind)
        return ToolExecutionResult(content: "已编辑 \(path)（新 sha256:\(fileHash(file))）：\n\(summary)", modifiedFileIDs: [file.id])
    }

    private func authorizeStructuredHighRisk(operations: [[String: Any]], path: String) async -> String? {
        for operation in operations {
            guard let op = operation["op"] as? String else { continue }
            let scope: String?
            switch op {
            case "docx_clear_document": scope = "整个文档"
            case "xlsx_clear_sheet": scope = "整张工作表"
            case "pptx_clear_slide": scope = "整页幻灯片"
            case "text_clear": scope = "整个文档"
            default: scope = nil
            }
            if let scope {
                if let denial = await authorize(.clearScope(path: path, scope: scope)) {
                    return denial
                }
            }
        }
        return nil
    }

    // MARK: - Conversion & rename

    private func convertFile(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let path = args["path"] as? String else { return missingArgument("path") }
        guard let rawTarget = args["target_format"] as? String, !rawTarget.isEmpty else {
            return missingArgument("target_format")
        }
        let target = rawTarget.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard case .allow = guardEngine.evaluate(.read(path: path)) else {
            return ToolExecutionResult(content: "拒绝：路径不在工作区文件目录内（\(path)）。")
        }
        guard let source = try workspaceFile(named: path) else {
            return ToolExecutionResult(content: "文件 \(path) 不存在。")
        }
        let supported = manager.documents.supportedConversionTargets(for: source.kind)
        guard supported.contains(target) else {
            let options = supported.isEmpty ? "无" : supported.joined(separator: "、")
            return ToolExecutionResult(content: "不支持从 \(source.kind.displayName) 转换为 \(target)。当前支持的目标：\(options)。")
        }
        let base = (path as NSString).deletingPathExtension
        let defaultOutput = "\(base).\(target)"
        let outputPath = ((args["output_path"] as? String) ?? defaultOutput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !outputPath.isEmpty, !outputPath.contains("/"), !outputPath.contains("\\"), outputPath != ".", outputPath != ".." else {
            return ToolExecutionResult(content: "output_path 只能是工作区内的单个文件名。")
        }
        guard (outputPath as NSString).pathExtension.lowercased() == target else {
            return ToolExecutionResult(content: "output_path 的扩展名必须与 target_format（.\(target)）一致。")
        }
        guard outputPath != path else {
            return ToolExecutionResult(content: "输出文件名不能与源文件相同，请换一个 output_path。")
        }
        guard case .allow = guardEngine.evaluate(.write(path: outputPath, contentLength: 1)) else {
            return ToolExecutionResult(content: "拒绝：输出路径不在工作区文件目录内（\(outputPath)）。")
        }
        let workspace = try manager.workspace(id: workspaceID)
        let existingTarget = workspace.file(named: outputPath)
        var overwriteTarget = false
        if let existingTarget {
            let wantsOverwrite = args["overwrite"] as? Bool ?? false
            guard wantsOverwrite else {
                return ToolExecutionResult(content: "目标文件 \(outputPath) 已存在。如确认覆盖，请设置 overwrite=true（覆盖前会弹出确认）。")
            }
            if let denial = await authorize(.clearScope(path: outputPath, scope: "已有文件（格式转换覆盖）")) {
                return ToolExecutionResult(content: denial)
            }
            overwriteTarget = true
            _ = existingTarget
        }

        let working = manager.workingCopyURL(workspaceID: workspaceID, file: source)
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("SandWorkConvert-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let tempURL = tempDir.appendingPathComponent(outputPath)
        let result = try manager.documents.convert(source: working, kind: source.kind, toExtension: target, outputURL: tempURL)
        let data = try Data(contentsOf: tempURL)
        var message = result.message
        if !result.warnings.isEmpty {
            message += "\n注意：\n" + result.warnings.map { "- \($0)" }.joined(separator: "\n")
        }
        if overwriteTarget, let existingTarget {
            _ = try manager.writeWorkingData(workspaceID: workspaceID, fileID: existingTarget.id, data: data)
            return ToolExecutionResult(content: message + "\n已覆盖工作区文件 \(outputPath)。", modifiedFileIDs: [existingTarget.id])
        }
        let created = try manager.createWorkspaceFile(workspaceID: workspaceID, name: outputPath, data: data)
        return ToolExecutionResult(content: message + "\n已新建工作区文件 \(outputPath)。", createdFileIDs: [created.id])
    }

    private func renameFile(_ args: [String: Any]) throws -> ToolExecutionResult {
        guard let path = args["path"] as? String else { return missingArgument("path") }
        guard let newName = args["new_name"] as? String else { return missingArgument("new_name") }
        guard case .allow = guardEngine.evaluate(.write(path: newName, contentLength: 1)) else {
            return ToolExecutionResult(content: "拒绝：新文件名不能包含路径分隔符或指向工作区之外（\(newName)）。")
        }
        guard let file = try workspaceFile(named: path) else {
            return ToolExecutionResult(content: "文件 \(path) 不存在。")
        }
        let renamed = try manager.renameFile(workspaceID: workspaceID, fileID: file.id, newName: newName)
        return ToolExecutionResult(content: "已将 \(path) 重命名为 \(renamed.displayName)。", modifiedFileIDs: [renamed.id])
    }

    // MARK: - Legacy simple tools (still supported)

    private func replaceText(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let path = args["path"] as? String else { return missingArgument("path") }
        guard let old = args["old"] as? String, !old.isEmpty else {
            return ToolExecutionResult(content: "参数 old 不能为空。")
        }
        guard let new = args["new"] as? String else { return missingArgument("new") }
        guard case .allow = guardEngine.evaluate(.write(path: path, contentLength: max(1, new.utf8.count))) else {
            return ToolExecutionResult(content: "拒绝：不能修改工作区文件目录以外的路径（\(path)）。")
        }
        guard let file = try workspaceFile(named: path) else {
            return ToolExecutionResult(content: "文件 \(path) 不存在。")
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
        return ToolExecutionResult(content: "已在 \(path) 中替换 \(applied) 处（新 sha256:\(fileHash(file))）。", modifiedFileIDs: [file.id])
    }

    private func writeFile(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let path = args["path"] as? String else { return missingArgument("path") }
        guard let content = args["content"] as? String else { return missingArgument("content") }
        guard !path.contains("/"), !path.contains("\\"), path != ".", path != ".." else {
            return ToolExecutionResult(content: "write_file 的 path 只能是工作区内的单个文件名，不能包含路径分隔符。")
        }
        let workspace = try manager.workspace(id: workspaceID)

        if let existing = workspace.file(named: path) {
            guard existing.kind.isBuiltInEditable else {
                return ToolExecutionResult(content: "\(existing.kind.displayName) 不能用 write_file 整文件重写，请使用 inspect_document + edit_document。")
            }
            if let denial = await authorize(.write(path: path, contentLength: content.utf8.count)) {
                return ToolExecutionResult(content: denial)
            }
            let working = manager.workingCopyURL(workspaceID: workspaceID, file: existing)
            try manager.documents.writePlainText(content, to: working, kind: existing.kind)
            return ToolExecutionResult(content: "已写入 \(path)（\(content.count) 个字符，新 sha256:\(fileHash(existing))）。", modifiedFileIDs: [existing.id])
        }

        let kind = DocumentKind.from(fileName: path)
        guard kind.isBuiltInEditable else {
            return ToolExecutionResult(content: "只能新建 Markdown、纯文本或 CSV 文件（.md/.txt/.csv）。")
        }
        if let denial = await authorize(.create(path: path)) {
            return ToolExecutionResult(content: denial)
        }
        let created = try manager.createWorkspaceFile(workspaceID: workspaceID, name: path, text: content)
        return ToolExecutionResult(content: "已新建文件 \(path)（\(content.count) 个字符，sha256:\(fileHash(created))）。", createdFileIDs: [created.id])
    }

    private func setCell(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let path = args["path"] as? String else { return missingArgument("path") }
        guard let cell = args["cell"] as? String else { return missingArgument("cell") }
        guard let value = args["value"] as? String else { return missingArgument("value") }
        guard case .allow = guardEngine.evaluate(.write(path: path, contentLength: max(1, value.utf8.count))) else {
            return ToolExecutionResult(content: "拒绝：不能修改工作区文件目录以外的路径（\(path)）。")
        }
        guard let file = try workspaceFile(named: path) else {
            return ToolExecutionResult(content: "文件 \(path) 不存在。")
        }
        guard file.kind == .xlsx else {
            return ToolExecutionResult(content: "set_cell 只能用于 XLSX 文件。")
        }
        let working = manager.workingCopyURL(workspaceID: workspaceID, file: file)
        try manager.documents.replaceCell(sheet: args["sheet"] as? String, cell: cell, value: value, in: working)
        return ToolExecutionResult(content: "已将 \(path) 的 \(cell) 设置为“\(value)”（新 sha256:\(fileHash(file))）。", modifiedFileIDs: [file.id])
    }

    // MARK: - Macros

    private func editMacro(_ args: [String: Any]) throws -> ToolExecutionResult {
        guard let path = args["path"] as? String else { return missingArgument("path") }
        guard let action = args["action"] as? String else { return missingArgument("action") }
        guard case .allow = guardEngine.evaluate(.write(path: path, contentLength: 1)) else {
            return ToolExecutionResult(content: "拒绝：不能修改工作区文件目录以外的路径（\(path)）。")
        }
        guard let file = try workspaceFile(named: path) else {
            return ToolExecutionResult(content: "文件 \(path) 不存在。")
        }
        guard MacroSupport.mainPart(for: file.kind) != nil else {
            return ToolExecutionResult(content: "只有 DOCX/XLSX/PPTX 支持宏操作。")
        }
        let working = manager.workingCopyURL(workspaceID: workspaceID, file: file)
        switch action.lowercased() {
        case "list":
            let macros = try MacroSupport.list(in: working, kind: file.kind)
            if macros.isEmpty { return ToolExecutionResult(content: "文件 \(path) 中尚无宏。") }
            let lines = macros.map { "- \($0.name)（\($0.language)，\($0.code.count) 字符）" }
            return ToolExecutionResult(content: "文件 \(path) 的宏：\n" + lines.joined(separator: "\n"))
        case "get":
            guard let name = args["name"] as? String else { return missingArgument("name") }
            guard let macro = try MacroSupport.list(in: working, kind: file.kind).first(where: { $0.name.lowercased() == name.lowercased() }) else {
                return ToolExecutionResult(content: "找不到宏 \(name)。")
            }
            return ToolExecutionResult(content: "宏 \(macro.name) 的代码：\n\(macro.code)")
        case "set":
            guard let name = args["name"] as? String else { return missingArgument("name") }
            guard let code = args["code"] as? String else { return missingArgument("code") }
            let definition = try MacroSupport.set(in: working, kind: file.kind, name: name, code: code)
            return ToolExecutionResult(content: "已保存宏 \(definition.name)（\(definition.code.count) 字符）。", modifiedFileIDs: [file.id])
        case "delete":
            guard let name = args["name"] as? String else { return missingArgument("name") }
            let deleted = try MacroSupport.delete(in: working, kind: file.kind, name: name)
            if !deleted { return ToolExecutionResult(content: "找不到宏 \(name)，未删除。") }
            return ToolExecutionResult(content: "已删除宏 \(name)。", modifiedFileIDs: [file.id])
        default:
            return ToolExecutionResult(content: "edit_macro 的 action 必须是 list/get/set/delete。")
        }
    }

    private func runMacro(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let path = args["path"] as? String else { return missingArgument("path") }
        guard let name = args["name"] as? String else { return missingArgument("name") }
        guard case .allow = guardEngine.evaluate(.read(path: path)) else {
            return ToolExecutionResult(content: "拒绝：路径不在工作区文件目录内（\(path)）。")
        }
        guard let file = try workspaceFile(named: path) else {
            return ToolExecutionResult(content: "文件 \(path) 不存在。")
        }
        guard MacroSupport.mainPart(for: file.kind) != nil else {
            return ToolExecutionResult(content: "只有 DOCX/XLSX/PPTX 支持运行宏。")
        }
        let working = manager.workingCopyURL(workspaceID: workspaceID, file: file)
        let macros = try MacroSupport.list(in: working, kind: file.kind)
        guard let macro = macros.first(where: { $0.name.lowercased() == name.lowercased() }) else {
            let names = macros.isEmpty ? "无" : macros.map(\.name).joined(separator: "、")
            return ToolExecutionResult(content: "找不到宏 \(name)。当前可用宏：\(names)。")
        }
        guard let app = MacroRunner.detectApp(for: file.kind) else {
            return ToolExecutionResult(content: "未找到可用的 Microsoft Office 或 WPS Office，无法运行宏。请先安装对应办公应用，或改用纯 Swift 结构化编辑完成普通修改。")
        }
        if let denial = await authorize(.runMacro(path: path, macro: macro.name, app: app.name)) {
            return ToolExecutionResult(content: denial)
        }
        let message = try MacroRunner.run(documentURL: working, kind: file.kind, macro: macro, app: app)
        return ToolExecutionResult(content: message + "\n运行后 sha256:\(fileHash(file))", modifiedFileIDs: [file.id])
    }

    // MARK: - Delete

    private func deleteFile(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let path = args["path"] as? String else { return missingArgument("path") }
        guard let file = try workspaceFile(named: path) else {
            return ToolExecutionResult(content: "文件 \(path) 不存在。")
        }
        if let denial = await authorize(.delete(path: path)) {
            return ToolExecutionResult(content: denial)
        }
        _ = try manager.removeFile(workspaceID: workspaceID, fileID: file.id)
        return ToolExecutionResult(content: "已删除工作区文件 \(path)（用户已确认）。")
    }

    // MARK: - Computer takeover tools

    private var computerInactiveResult: ToolExecutionResult {
        ToolExecutionResult(content: "电脑接管尚未开启或已停止。请让用户在对话框下方点击“接管电脑”后再调用电脑工具。")
    }

    private func availableComputerController() -> ComputerUseController? {
        guard let controller = computerController, controller.isActive else { return nil }
        return controller
    }

    private func computerResult(_ outcome: ComputerActionOutcome) -> ToolExecutionResult {
        ToolExecutionResult(content: outcome.text, images: outcome.images)
    }

    private func computerSnapshot(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let controller = availableComputerController() else { return computerInactiveResult }
        let outcome = await controller.snapshot(appName: args["app"] as? String)
        return computerResult(outcome)
    }

    private func computerScreenshot() async throws -> ToolExecutionResult {
        guard let controller = availableComputerController() else { return computerInactiveResult }
        return computerResult(await controller.screenshot())
    }

    private func computerListApps() throws -> ToolExecutionResult {
        guard let controller = availableComputerController() else { return computerInactiveResult }
        return computerResult(controller.listApps())
    }

    private func computerOpenApp(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let controller = availableComputerController() else { return computerInactiveResult }
        guard let app = args["app"] as? String, !app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return missingArgument("app")
        }
        return computerResult(await controller.openApp(name: app))
    }

    private func computerClick(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let controller = availableComputerController() else { return computerInactiveResult }
        let element = (args["element"] as? NSNumber)?.intValue
        let x = (args["x"] as? NSNumber)?.doubleValue
        let y = (args["y"] as? NSNumber)?.doubleValue
        let button = args["button"] as? String ?? "left"
        let clicks = (args["clicks"] as? NSNumber)?.intValue ?? 1
        return computerResult(await controller.click(element: element, x: x, y: y, button: button, clicks: clicks))
    }

    private func computerDrag(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let controller = availableComputerController() else { return computerInactiveResult }
        guard let toX = (args["to_x"] as? NSNumber)?.doubleValue,
              let toY = (args["to_y"] as? NSNumber)?.doubleValue else {
            return ToolExecutionResult(content: "缺少参数：to_x 与 to_y。")
        }
        let element = (args["element"] as? NSNumber)?.intValue
        let fromX = (args["from_x"] as? NSNumber)?.doubleValue
        let fromY = (args["from_y"] as? NSNumber)?.doubleValue
        let duration = (args["duration"] as? NSNumber)?.doubleValue ?? 0.35
        return computerResult(await controller.drag(startElement: element, fromX: fromX, fromY: fromY, toX: toX, toY: toY, duration: duration))
    }

    private func computerScroll(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let controller = availableComputerController() else { return computerInactiveResult }
        guard let direction = args["direction"] as? String, !direction.isEmpty else { return missingArgument("direction") }
        let amount = (args["amount"] as? NSNumber)?.intValue ?? 500
        return computerResult(await controller.scroll(direction: direction, amount: amount))
    }

    private func computerType(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let controller = availableComputerController() else { return computerInactiveResult }
        guard let text = args["text"] as? String else { return missingArgument("text") }
        return computerResult(await controller.type(text: text))
    }

    private func computerKey(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let controller = availableComputerController() else { return computerInactiveResult }
        guard let combo = args["combo"] as? String, !combo.isEmpty else { return missingArgument("combo") }
        return computerResult(await controller.key(combo: combo))
    }

    private func computerWait(_ args: [String: Any]) async throws -> ToolExecutionResult {
        guard let controller = availableComputerController() else { return computerInactiveResult }
        let seconds = (args["seconds"] as? NSNumber)?.doubleValue ?? 1.0
        return computerResult(await controller.wait(seconds: seconds))
    }

    // MARK: - Helpers

    private func fileHash(_ file: WorkspaceFile) -> String {
        let working = manager.workingCopyURL(workspaceID: workspaceID, file: file)
        guard let full = try? Hashing.sha256Hex(ofFileAt: working), !full.isEmpty else { return "未知" }
        return String(full.prefix(12))
    }

    /// Every file in the workspace is accessible; scopedFileIDs is only a focus hint for prompts.
    private func workspaceFile(named name: String) throws -> WorkspaceFile? {
        let workspace = try manager.workspace(id: workspaceID)
        return workspace.file(named: name)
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