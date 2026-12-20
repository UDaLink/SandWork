import Foundation

/// Structured editor for Markdown, plain text and CSV working copies.
struct PlainTextStructuredEditor {
    let url: URL
    let kind: DocumentKind

    init(url: URL, kind: DocumentKind) {
        self.url = url
        self.kind = kind
    }

    private func readText() throws -> String {
        let data = try Data(contentsOf: url)
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(decoding: data, as: UTF8.self)
    }

    private func writeText(_ text: String) throws {
        try FileOperations.atomicWrite(Data(text.utf8), to: url)
    }

    private var isCSV: Bool { url.pathExtension.lowercased() == "csv" }

    func inspect() throws -> String {
        let text = try readText()
        if isCSV {
            let rows = CSVCodec.parse(text)
            let header = rows.first ?? []
            let width = rows.map(\.count).max() ?? 0
            var preview: [[String: Any]] = []
            for (rowIndex, row) in rows.prefix(50).enumerated() {
                var item: [String: Any] = ["row": rowIndex + 1]
                item["values"] = row
                preview.append(item)
            }
            return JSONOutput.string([
                "format": "csv",
                "row_count": rows.count,
                "column_count": width,
                "header": header,
                "rows": preview
            ])
        }
        let lines = text.components(separatedBy: "\n")
        var preview: [String] = Array(lines.prefix(40))
        if lines.count > 40 { preview.append("…") }
        return JSONOutput.string([
            "format": kind.displayName,
            "line_count": lines.count,
            "character_count": text.count,
            "preview_lines": preview
        ])
    }

    func apply(operationsJSON: String) throws -> String {
        let operations = try StructuredOperations.parse(operationsJSON)
        guard !operations.isEmpty else { return "没有可执行的文本操作。" }
        var results: [String] = []
        var text = try readText()
        var rows = isCSV ? CSVCodec.parse(text) : []
        var rowsChanged = false
        var textChanged = false
        for args in operations {
            let op = try args.requiredString("op")
            if isCSV {
                switch op {
                case "csv_set_cell":
                    let row = try args.requiredInt("row")
                    let column = try args.requiredInt("column")
                    let value = try args.requiredString("value")
                    guard row >= 1, column >= 1 else { throw SandWorkError.documentFormatError("行号和列号必须从 1 开始") }
                    while rows.count < row { rows.append([]) }
                    while rows[row - 1].count < column { rows[row - 1].append("") }
                    rows[row - 1][column - 1] = value
                    rowsChanged = true
                    results.append("已设置 CSV 第 \(row) 行第 \(column) 列为 \(value)")
                case "csv_insert_row":
                    let row = args.int("row") ?? (rows.count + 1)
                    let values = args.stringArray("values") ?? []
                    let index = max(0, min(rows.count, row - 1))
                    rows.insert(values, at: index)
                    rowsChanged = true
                    results.append("已在 CSV 第 \(index + 1) 行插入一行")
                case "csv_append_rows":
                    let newRows = args.stringMatrix("rows") ?? []
                    guard !newRows.isEmpty else { throw SandWorkError.documentFormatError("csv_append_rows 需要 rows") }
                    rows.append(contentsOf: newRows)
                    rowsChanged = true
                    results.append("已向 CSV 追加 \(newRows.count) 行")
                case "csv_delete_row":
                    let row = try args.requiredInt("row")
                    guard row >= 1, row <= rows.count else { throw SandWorkError.documentFormatError("行号 \(row) 超出范围") }
                    rows.remove(at: row - 1)
                    rowsChanged = true
                    results.append("已删除 CSV 第 \(row) 行")
                case "csv_insert_column":
                    let column = args.int("column") ?? 1
                    let values = args.stringArray("values") ?? []
                    let insertIndex = max(0, column - 1)
                    for index in rows.indices {
                        while rows[index].count < insertIndex { rows[index].append("") }
                        let value = values.element(at: index) ?? ""
                        if insertIndex <= rows[index].count {
                            rows[index].insert(value, at: min(insertIndex, rows[index].count))
                        } else {
                            rows[index].append(value)
                        }
                    }
                    rowsChanged = true
                    results.append("已在 CSV 第 \(max(1, column)) 列插入一列")
                case "csv_delete_column":
                    let column = try args.requiredInt("column")
                    guard column >= 1 else { throw SandWorkError.documentFormatError("列号必须从 1 开始") }
                    if rows.allSatisfy({ column > $0.count }) {
                        throw SandWorkError.documentFormatError("列号 \(column) 超出范围")
                    }
                    for index in rows.indices where column <= rows[index].count {
                        rows[index].remove(at: column - 1)
                    }
                    rowsChanged = true
                    results.append("已删除 CSV 第 \(column) 列")
                case "text_replace", "text_set_content", "text_append", "text_insert_line", "text_set_line", "text_delete_lines", "text_clear":
                    throw SandWorkError.documentFormatError("CSV 文件请使用 csv_* 操作；如需整体重写请使用写文件工具")
                default:
                    throw SandWorkError.documentFormatError("不支持的 CSV 操作：\(op)")
                }
            } else {
                switch op {
                case "text_replace":
                    let old = try args.requiredString("old")
                    let new = try args.requiredString("new")
                    guard !old.isEmpty else { throw SandWorkError.documentFormatError("old 不能为空") }
                    let replaceAll = args.bool("replace_all", default: true)
                    if replaceAll {
                        let count = text.components(separatedBy: old).count - 1
                        text = text.replacingOccurrences(of: old, with: new)
                        textChanged = textChanged || count > 0
                        results.append("已替换 \(count) 处文本")
                    } else if let range = text.range(of: old) {
                        text.replaceSubrange(range, with: new)
                        textChanged = true
                        results.append("已替换 1 处文本")
                    } else {
                        results.append("未找到要替换的文本")
                    }
                case "text_set_content":
                    text = try args.requiredString("text")
                    textChanged = true
                    results.append("已重写文本内容")
                case "text_append":
                    var addition = try args.requiredString("text")
                    if !text.isEmpty, !text.hasSuffix("\n") { addition = "\n" + addition }
                    text += addition
                    textChanged = true
                    results.append("已追加文本")
                case "text_insert_line":
                    let line = try args.requiredInt("line")
                    let content = try args.requiredString("text")
                    var lines = text.components(separatedBy: "\n")
                    let index = max(0, min(lines.count, line - 1))
                    lines.insert(contentsOf: content.components(separatedBy: "\n"), at: index)
                    text = lines.joined(separator: "\n")
                    textChanged = true
                    results.append("已在第 \(line) 行插入内容")
                case "text_set_line":
                    let line = try args.requiredInt("line")
                    let content = try args.requiredString("text")
                    var lines = text.components(separatedBy: "\n")
                    guard line >= 1, line <= lines.count else {
                        throw SandWorkError.documentFormatError("行号 \(line) 超出范围（共 \(lines.count) 行）")
                    }
                    lines[line - 1] = content
                    text = lines.joined(separator: "\n")
                    textChanged = true
                    results.append("已设置第 \(line) 行内容")
                case "text_delete_lines":
                    let line = try args.requiredInt("line")
                    let count = args.int("count") ?? 1
                    var lines = text.components(separatedBy: "\n")
                    guard line >= 1, line <= lines.count else {
                        throw SandWorkError.documentFormatError("行号 \(line) 超出范围（共 \(lines.count) 行）")
                    }
                    let upper = min(lines.count, line - 1 + max(1, count))
                    lines.removeSubrange((line - 1)..<upper)
                    text = lines.joined(separator: "\n")
                    textChanged = true
                    results.append("已删除第 \(line) 行起的 \(upper - line + 1) 行")
                case "text_clear":
                    text = ""
                    textChanged = true
                    results.append("已清空文本内容")
                default:
                    throw SandWorkError.documentFormatError("不支持的文本操作：\(op)")
                }
            }
        }
        if isCSV, rowsChanged {
            text = CSVCodec.serialize(rows)
            textChanged = true
        }
        if textChanged {
            try writeText(text)
        }
        return results.joined(separator: "\n")
    }
}

enum CSVCodec {
    static func parse(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            let ch = characters[index]
            if inQuotes {
                if ch == "\"" {
                    if index + 1 < characters.count, characters[index + 1] == "\"" {
                        field.append("\"")
                        index += 1
                    } else {
                        inQuotes = false
                    }
                } else {
                    field.append(ch)
                }
            } else if ch == "\"" {
                inQuotes = true
            } else if ch == "," {
                row.append(field)
                field = ""
            } else if ch == "\n" {
                row.append(field)
                field = ""
                rows.append(row)
                row = []
            } else if ch == "\r" {
                // Skip CR; CRLF is handled by the LF branch.
            } else {
                field.append(ch)
            }
            index += 1
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }

    static func serialize(_ rows: [[String]]) -> String {
        rows.map { row in
            row.map { value -> String in
                if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
                    return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                }
                return value
            }.joined(separator: ",")
        }.joined(separator: "\n")
    }
}

extension PlainTextHandler {
    public func inspectStructured(from url: URL) throws -> String {
        try PlainTextStructuredEditor(url: url, kind: .plainText).inspect()
    }

    public func applyStructured(operationsJSON: String, to url: URL) throws -> String {
        try PlainTextStructuredEditor(url: url, kind: .plainText).apply(operationsJSON: operationsJSON)
    }
}