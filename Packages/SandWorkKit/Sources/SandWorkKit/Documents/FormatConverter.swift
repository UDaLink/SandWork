import Foundation
import PDFKit

/// Pure-Swift format conversion between supported office/text formats.
enum FormatConverter {
    struct ConversionResult {
        let message: String
        let warnings: [String]
    }

    private enum Block {
        case heading(Int, String)
        case paragraph(String)
        case bullet(String)
        case table([[String]])
        case pageBreak
    }

    static func supportedTargets(for kind: DocumentKind) -> [String] {
        switch kind {
        case .markdown, .plainText:
            return ["txt", "md", "docx"]
        case .csv:
            return ["xlsx", "txt", "md"]
        case .docx:
            return ["txt", "md"]
        case .xlsx:
            return ["csv", "txt", "md", "docx"]
        case .pptx:
            return ["txt", "md", "docx"]
        case .pdf:
            return ["txt", "md", "docx"]
        case .other:
            return []
        }
    }

    static func convert(source: URL, kind: DocumentKind, targetExtension: String, outputURL: URL) throws -> ConversionResult {
        let target = targetExtension.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let allowed = supportedTargets(for: kind)
        guard allowed.contains(target) else {
            throw SandWorkError.unsupportedOperation("不支持从 \(kind.displayName) 转换为 \(target)")
        }
        var warnings: [String] = []
        switch target {
        case "docx":
            let blocks = try blocksForDOCX(source: source, kind: kind, warnings: &warnings)
            try writeDOCX(blocks: blocks, to: outputURL)
            return ConversionResult(message: "已转换为 DOCX：\(outputURL.lastPathComponent)", warnings: warnings)
        case "xlsx":
            guard kind == .csv else {
                throw SandWorkError.unsupportedOperation("当前仅支持 CSV → XLSX 转换")
            }
            let text = try readPlainText(source)
            let rows = CSVCodec.parse(text)
            try writeXLSX(rows: rows, sheetName: "Sheet1", to: outputURL)
            return ConversionResult(message: "已转换为 XLSX：\(outputURL.lastPathComponent)", warnings: warnings)
        case "csv":
            if kind == .csv {
                try writeText(try readPlainText(source), to: outputURL)
                return ConversionResult(message: "已复制为 CSV", warnings: warnings)
            }
            guard kind == .xlsx else {
                throw SandWorkError.unsupportedOperation("当前仅支持 XLSX → CSV 转换")
            }
            let package = try OOXMLPackage(url: source)
            let sheets = try XlsxAccess.sheetInfos(in: package)
            guard let first = sheets.first else {
                throw SandWorkError.documentFormatError("工作簿没有工作表")
            }
            if sheets.count > 1 {
                warnings.append("工作簿包含 \(sheets.count) 个工作表，CSV 仅能保存「\(first.name)」工作表；其余 \(sheets.count - 1) 个工作表未写入。")
            }
            let rows = try XlsxAccess.gridRows(sheetPath: first.path, in: package)
            try writeText(CSVCodec.serialize(rows), to: outputURL)
            return ConversionResult(message: "已转换为 CSV：\(outputURL.lastPathComponent)", warnings: warnings)
        case "txt", "md":
            let text = try convertToText(source: source, kind: kind, target: target, warnings: &warnings)
            try writeText(text, to: outputURL)
            return ConversionResult(message: "已转换为 \(target.uppercased())：\(outputURL.lastPathComponent)", warnings: warnings)
        default:
            throw SandWorkError.unsupportedOperation("不支持的目标格式：\(target)")
        }
    }

    // MARK: - Text targets

    private static func readPlainText(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(decoding: data, as: UTF8.self)
    }

    private static func writeText(_ text: String, to url: URL) throws {
        try FileOperations.atomicWrite(Data(text.utf8), to: url)
    }

    private static func convertToText(source: URL, kind: DocumentKind, target: String, warnings: inout [String]) throws -> String {
        switch kind {
        case .markdown:
            let text = try readPlainText(source)
            return target == "txt" ? markdownToPlainText(text) : text
        case .plainText:
            return try readPlainText(source)
        case .csv:
            let text = try readPlainText(source)
            if target == "md" {
                let rows = CSVCodec.parse(text)
                return markdownTable(rows)
            }
            return text
        case .docx:
            let text = try DocxHandler().extractText(from: source).text
            return text
        case .xlsx:
            let package = try OOXMLPackage(url: source)
            let sheets = try XlsxAccess.sheetInfos(in: package)
            var sections: [String] = []
            for sheet in sheets {
                let rows = try XlsxAccess.gridRows(sheetPath: sheet.path, in: package)
                if target == "md" {
                    sections.append("## \(sheet.name)\n\n" + markdownTable(rows))
                } else {
                    sections.append("[工作表：\(sheet.name)]\n" + rows.map { $0.joined(separator: "\t") }.joined(separator: "\n"))
                }
            }
            return sections.joined(separator: "\n\n")
        case .pptx:
            let package = try OOXMLPackage(url: source)
            let slides = try PptxAccess.slideParts(in: package)
            var sections: [String] = []
            for (offset, part) in slides.enumerated() {
                let xml = package.string(for: part) ?? ""
                let texts = textRuns(in: xml)
                if target == "md" {
                    sections.append("## 幻灯片 \(offset + 1)\n\n" + texts.map { "- \($0)" }.joined(separator: "\n"))
                } else {
                    sections.append("[幻灯片 \(offset + 1)]\n" + texts.joined(separator: "\n"))
                }
            }
            return sections.joined(separator: "\n\n")
        case .pdf:
            guard let document = PDFDocument(url: source) else {
                throw SandWorkError.documentFormatError("无法打开 PDF")
            }
            var pages: [String] = []
            for index in 0..<document.pageCount {
                let text = document.page(at: index)?.string ?? ""
                pages.append(target == "md" ? "## 第 \(index + 1) 页\n\n\(text)" : text)
            }
            return pages.joined(separator: "\n\n")
        case .other:
            throw SandWorkError.unsupportedOperation("不支持解析该文件类型")
        }
    }

    private static func markdownToPlainText(_ text: String) -> String {
        var lines: [String] = []
        for rawLine in text.components(separatedBy: "\n") {
            var line = rawLine
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { continue }
            if line.hasPrefix("#") {
                line = line.drop(while: { $0 == "#" || $0 == " " }).description
            }
            line = line.replacingOccurrences(of: "**", with: "")
            line = line.replacingOccurrences(of: "__", with: "")
            line = line.replacingOccurrences(of: "`", with: "")
            if let regex = try? NSRegularExpression(pattern: "!\\[([^\\]]*)\\]\\([^)]+\\)") {
                line = regex.stringByReplacingMatches(in: line, range: NSRange(location: 0, length: (line as NSString).length), withTemplate: "$1")
            }
            if let regex = try? NSRegularExpression(pattern: "\\[([^\\]]+)\\]\\(([^)]+)\\)") {
                line = regex.stringByReplacingMatches(in: line, range: NSRange(location: 0, length: (line as NSString).length), withTemplate: "$1 ($2)")
            }
            if let range = line.range(of: "^\\s*[-*+]\\s+", options: .regularExpression) {
                line.replaceSubrange(range, with: "• ")
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    private static func markdownTable(_ rows: [[String]]) -> String {
        guard !rows.isEmpty else { return "" }
        let width = rows.map(\.count).max() ?? 0
        func rowLine(_ row: [String]) -> String {
            var cells = row
            while cells.count < width { cells.append("") }
            return "| " + cells.map { $0.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ") }.joined(separator: " | ") + " |"
        }
        var lines = [rowLine(rows[0]), "| " + Array(repeating: "---", count: width).joined(separator: " | ") + " |"]
        for row in rows.dropFirst() { lines.append(rowLine(row)) }
        return lines.joined(separator: "\n")
    }

    private static func textRuns(in xml: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: "<a:p\\b[\\s\\S]*?</a:p>") else { return [] }
        let ns = xml as NSString
        var result: [String] = []
        for match in regex.matches(in: xml, range: NSRange(location: 0, length: ns.length)) {
            let paragraph = ns.substring(with: match.range)
            let text = XMLSupport.allCaptures(pattern: "<a:t\\b[^>]*>([\\s\\S]*?)</a:t>", in: paragraph).map(XMLSupport.unescape).joined()
            if !text.isEmpty { result.append(text) }
        }
        return result
    }

    // MARK: - DOCX target

    private static func blocksForDOCX(source: URL, kind: DocumentKind, warnings: inout [String]) throws -> [Block] {
        switch kind {
        case .markdown:
            return parseMarkdown(try readPlainText(source))
        case .plainText:
            return parsePlainLines(try readPlainText(source))
        case .csv:
            let rows = CSVCodec.parse(try readPlainText(source))
            return rows.isEmpty ? [] : [.table(rows)]
        case .docx:
            let text = try DocxHandler().extractText(from: source).text
            return parsePlainLines(text)
        case .pptx:
            let package = try OOXMLPackage(url: source)
            let slides = try PptxAccess.slideParts(in: package)
            var blocks: [Block] = []
            for (offset, part) in slides.enumerated() {
                if offset > 0 { blocks.append(.pageBreak) }
                blocks.append(.heading(1, "幻灯片 \(offset + 1)"))
                for line in textRuns(in: package.string(for: part) ?? "") {
                    blocks.append(.paragraph(line))
                }
            }
            return blocks
        case .pdf:
            guard let document = PDFDocument(url: source) else {
                throw SandWorkError.documentFormatError("无法打开 PDF")
            }
            var blocks: [Block] = []
            for index in 0..<document.pageCount {
                if index > 0 { blocks.append(.pageBreak) }
                let pageText = document.page(at: index)?.string ?? ""
                let lines = pageText.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                for line in lines { blocks.append(.paragraph(line)) }
            }
            warnings.append("PDF 转 DOCX 为近似还原：仅保留可提取的文字并按行分段，不保证原始版式。")
            return blocks
        case .xlsx:
            let package = try OOXMLPackage(url: source)
            let sheets = try XlsxAccess.sheetInfos(in: package)
            var blocks: [Block] = []
            for sheet in sheets {
                blocks.append(.heading(1, sheet.name))
                let rows = try XlsxAccess.gridRows(sheetPath: sheet.path, in: package)
                if !rows.isEmpty { blocks.append(.table(rows)) }
            }
            warnings.append("XLSX 转 DOCX 仅保留各工作表的单元格文本与表格结构，公式、图表和图片未转换。")
            return blocks
        default:
            throw SandWorkError.unsupportedOperation("不支持转换为 DOCX")
        }
    }

    private static func parsePlainLines(_ text: String) -> [Block] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [Block] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                blocks.append(.paragraph(""))
            } else {
                blocks.append(.paragraph(trimmed))
            }
        }
        return blocks
    }

    private static func parseMarkdown(_ text: String) -> [Block] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [Block] = []
        var index = 0
        var inCode = false
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                inCode.toggle()
                index += 1
                continue
            }
            if inCode {
                blocks.append(.paragraph(line))
                index += 1
                continue
            }
            if trimmed.isEmpty {
                index += 1
                continue
            }
            // Markdown table block
            if trimmed.contains("|"), index + 1 < lines.count {
                let next = lines[index + 1].trimmingCharacters(in: .whitespaces)
                let isSeparator = next.contains("-") && next.contains("|") && next.allSatisfy { "-|: ".contains($0) }
                if isSeparator {
                    var rows: [[String]] = [parsePipeRow(trimmed)]
                    index += 2
                    while index < lines.count {
                        let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                        guard candidate.contains("|"), !candidate.isEmpty else { break }
                        rows.append(parsePipeRow(candidate))
                        index += 1
                    }
                    blocks.append(.table(rows))
                    continue
                }
            }
            // Heading
            if let match = trimmed.range(of: "^#{1,6}\\s+", options: .regularExpression) {
                let level = min(3, trimmed[trimmed.startIndex..<match.upperBound].filter { $0 == "#" }.count)
                let content = String(trimmed[match.upperBound...])
                blocks.append(.heading(max(1, level), content))
                index += 1
                continue
            }
            // Bullet list
            if let match = trimmed.range(of: "^(?:[-*+]|\\d+[.)])\\s+", options: .regularExpression) {
                blocks.append(.bullet(String(trimmed[match.upperBound...])))
                index += 1
                continue
            }
            if trimmed.hasPrefix(">") {
                blocks.append(.paragraph(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)))
            } else {
                blocks.append(.paragraph(trimmed))
            }
            index += 1
        }
        return blocks
    }

    private static func parsePipeRow(_ line: String) -> [String] {
        var trimmed = line
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|") { trimmed.removeLast() }
        return trimmed.components(separatedBy: "|").map {
            $0.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "\\|", with: "|")
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "`", with: "")
        }
    }

    private static func writeDOCX(blocks: [Block], to url: URL) throws {
        let w = OOXMLNamespace.w
        var body = ""
        var pendingTable: [[String]]? = nil
        func flushTable() {
            if let rows = pendingTable, !rows.isEmpty {
                let table = DocxStructuredEditor.makeTableNode(rows: rows, header: true)
                body += table.serialized()
            }
            pendingTable = nil
        }
        for block in blocks {
            switch block {
            case .table(let rows):
                flushTable()
                pendingTable = rows
            case .heading(let level, let text):
                flushTable()
                let style = "Heading\(max(1, min(3, level)))"
                body += "<w:p><w:pPr><w:pStyle w:val=\"\(style)\"/></w:pPr><w:r><w:t xml:space=\"preserve\">\(XMLSupport.escape(text))</w:t></w:r></w:p>"
            case .paragraph(let text):
                flushTable()
                if text.isEmpty {
                    body += "<w:p/>"
                } else {
                    body += "<w:p><w:r><w:t xml:space=\"preserve\">\(XMLSupport.escape(text))</w:t></w:r></w:p>"
                }
            case .bullet(let text):
                flushTable()
                body += "<w:p><w:pPr><w:pStyle w:val=\"ListParagraph\"/><w:ind w:left=\"420\"/></w:pPr><w:r><w:t xml:space=\"preserve\">• \(XMLSupport.escape(text))</w:t></w:r></w:p>"
            case .pageBreak:
                flushTable()
                body += "<w:p><w:r><w:br w:type=\"page\"/></w:r></w:p>"
            }
        }
        flushTable()
        let documentXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="\(w)" xmlns:r="\(OOXMLNamespace.r)"><w:body>\(body)<w:sectPr><w:pgSz w:w="11906" w:h="16838"/><w:pgMar w:top="1440" w:right="1440" w:bottom="1440" w:left="1440" w:header="708" w:footer="708" w:gutter="0"/></w:sectPr></w:body></w:document>
        """
        let stylesXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:styles xmlns:w="\(w)"><w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:eastAsia="宋体"/><w:sz w:val="21"/><w:szCs w:val="21"/></w:rPr></w:rPrDefault><w:pPrDefault><w:pPr><w:spacing w:after="120" w:line="300" w:lineRule="auto"/></w:pPr></w:pPrDefault></w:docDefaults><w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/><w:qFormat/></w:style><w:style w:type="paragraph" w:styleId="Title"><w:name w:val="Title"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:spacing w:after="240"/></w:pPr><w:rPr><w:b/><w:sz w:val="44"/><w:szCs w:val="44"/></w:rPr></w:style><w:style w:type="paragraph" w:styleId="Heading1"><w:name w:val="heading 1"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:keepNext/><w:spacing w:before="240" w:after="120"/><w:outlineLvl w:val="0"/></w:pPr><w:rPr><w:b/><w:sz w:val="36"/><w:szCs w:val="36"/></w:rPr></w:style><w:style w:type="paragraph" w:styleId="Heading2"><w:name w:val="heading 2"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:keepNext/><w:spacing w:before="200" w:after="100"/><w:outlineLvl w:val="1"/></w:pPr><w:rPr><w:b/><w:sz w:val="30"/><w:szCs w:val="30"/></w:rPr></w:style><w:style w:type="paragraph" w:styleId="Heading3"><w:name w:val="heading 3"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:keepNext/><w:spacing w:before="160" w:after="80"/><w:outlineLvl w:val="2"/></w:pPr><w:rPr><w:b/><w:sz w:val="26"/><w:szCs w:val="26"/></w:rPr></w:style><w:style w:type="paragraph" w:styleId="ListParagraph"><w:name w:val="List Paragraph"/><w:basedOn w:val="Normal"/><w:qFormat/><w:pPr><w:ind w:left="720"/></w:pPr></w:style></w:styles>
        """
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="\(OOXMLNamespace.contentTypes)"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/><Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/></Types>
        """
        let rootRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="\(OOXMLNamespace.pkgRel)"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>
        """
        let documentRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="\(OOXMLNamespace.pkgRel)"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>
        """
        let entries: [(name: String, data: Data)] = [
            ("[Content_Types].xml", Data(contentTypes.utf8)),
            ("_rels/.rels", Data(rootRels.utf8)),
            ("word/document.xml", Data(documentXML.utf8)),
            ("word/styles.xml", Data(stylesXML.utf8)),
            ("word/_rels/document.xml.rels", Data(documentRels.utf8))
        ]
        try FileOperations.atomicWrite(ZipArchive.build(entries: entries), to: url)
    }

    // MARK: - XLSX target

    private static func writeXLSX(rows: [[String]], sheetName: String, to url: URL) throws {
        let s = OOXMLNamespace.s
        let columnCount = max(1, rows.map(\.count).max() ?? 1)
        var maxRow = 0
        var sheetRows = ""
        for (rowIndex, row) in rows.enumerated() {
            let r = rowIndex + 1
            maxRow = r
            var cells = ""
            for (colIndex, value) in row.enumerated() {
                let ref = "\(columnName(colIndex + 1))\(r)"
                if value.isEmpty { continue }
                if Double(value) != nil, !value.uppercased().hasPrefix("0X"), value.uppercased() != "TRUE", value.uppercased() != "FALSE" {
                    cells += "<c r=\"\(ref)\"><v>\(value)</v></c>"
                } else {
                    cells += "<c r=\"\(ref)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(XMLSupport.escape(value))</t></is></c>"
                }
            }
            if !cells.isEmpty {
                sheetRows += "<row r=\"\(r)\">\(cells)</row>"
            }
        }
        let dimension = maxRow == 0 ? "A1" : "A1:\(columnName(columnCount))\(maxRow)"
        let sheetXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="\(s)" xmlns:r="\(OOXMLNamespace.r)"><dimension ref="\(dimension)"/><sheetViews><sheetView workbookViewId="0"/></sheetViews><sheetFormatPr defaultRowHeight="15"/><cols><col min="1" max="\(columnCount)" width="18" customWidth="1"/></cols><sheetData>\(sheetRows)</sheetData></worksheet>
        """
        let workbookXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="\(s)" xmlns:r="\(OOXMLNamespace.r)"><bookViews><workbookView/></bookViews><sheets><sheet name="\(XMLSupport.escape(sheetName))" sheetId="1" r:id="rId1"/></sheets><calcPr fullCalcOnLoad="1"/></workbook>
        """
        let workbookRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="\(OOXMLNamespace.pkgRel)"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>
        """
        let stylesXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <styleSheet xmlns="\(s)"><fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/></cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>
        """
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="\(OOXMLNamespace.contentTypes)"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/><Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/></Types>
        """
        let rootRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="\(OOXMLNamespace.pkgRel)"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>
        """
        let entries: [(name: String, data: Data)] = [
            ("[Content_Types].xml", Data(contentTypes.utf8)),
            ("_rels/.rels", Data(rootRels.utf8)),
            ("xl/workbook.xml", Data(workbookXML.utf8)),
            ("xl/worksheets/sheet1.xml", Data(sheetXML.utf8)),
            ("xl/styles.xml", Data(stylesXML.utf8)),
            ("xl/_rels/workbook.xml.rels", Data(workbookRels.utf8))
        ]
        try FileOperations.atomicWrite(ZipArchive.build(entries: entries), to: url)
    }

    private static func columnName(_ index: Int) -> String {
        var value = max(1, index)
        var result = ""
        while value > 0 {
            let remainder = (value - 1) % 26
            result = String(UnicodeScalar(65 + remainder)!) + result
            value = (value - 1) / 26
        }
        return result
    }
}

/// Read-only helpers shared with the XLSX editor.
enum XlsxAccess {
    struct SheetInfo {
        let name: String
        let path: String
    }

    static func sheetInfos(in package: OOXMLPackage) throws -> [SheetInfo] {
        guard let workbook = package.string(for: "xl/workbook.xml") else {
            throw SandWorkError.documentFormatError("工作簿缺少 xl/workbook.xml")
        }
        let rels = package.relationships(for: "xl/workbook.xml")
        let tree = try XMLTree.parse(workbook)
        guard let root = tree.root, let sheetsParent = root.firstChild(localName: "sheets") else {
            throw SandWorkError.documentFormatError("工作簿缺少 sheets")
        }
        var result: [SheetInfo] = []
        for sheet in sheetsParent.childElements(localName: "sheet") {
            guard let name = sheet.attribute("name"), let rid = sheet.attribute("r:id"),
                  let rel = rels.first(where: { $0.id == rid }) else { continue }
            result.append(SheetInfo(name: name, path: OOXMLPackage.resolveTarget(rel.target, relativeTo: "xl/workbook.xml")))
        }
        return result
    }

    static func gridRows(sheetPath: String, in package: OOXMLPackage) throws -> [[String]] {
        guard let xml = package.string(for: sheetPath), let tree = try? XMLTree.parse(xml), let root = tree.root else {
            return []
        }
        let shared = sharedStrings(in: package)
        var maxRow = 0, maxCol = 0
        for cell in root.descendants(localName: "c") {
            guard let ref = cell.attribute("r"), let parsed = parseRef(ref) else { continue }
            maxRow = max(maxRow, parsed.row)
            maxCol = max(maxCol, parsed.col)
        }
        guard maxRow > 0, maxCol > 0 else { return [] }
        var grid = Array(repeating: Array(repeating: "", count: maxCol), count: maxRow)
        for cell in root.descendants(localName: "c") {
            guard let ref = cell.attribute("r"), let parsed = parseRef(ref) else { continue }
            let value = displayValue(cell, sharedStrings: shared)
            if parsed.row - 1 < maxRow, parsed.col - 1 < maxCol {
                grid[parsed.row - 1][parsed.col - 1] = value
            }
        }
        return grid
    }

    private static func sharedStrings(in package: OOXMLPackage) -> [String] {
        guard let xml = package.string(for: "xl/sharedStrings.xml"), let tree = try? XMLTree.parse(xml), let root = tree.root else { return [] }
        return root.childElements(localName: "si").map { $0.descendants(localName: "t").map(\.textContent).joined() }
    }

    private static func displayValue(_ cell: XMLNode, sharedStrings: [String]) -> String {
        let type = cell.attribute("t") ?? ""
        if type == "inlineStr" {
            return cell.firstChild(localName: "is")?.descendants(localName: "t").map(\.textContent).joined() ?? ""
        }
        if type == "s", let raw = cell.firstChild(localName: "v")?.textContent, let idx = Int(raw), sharedStrings.indices.contains(idx) {
            return sharedStrings[idx]
        }
        if type == "b", let raw = cell.firstChild(localName: "v")?.textContent {
            return raw == "1" ? "TRUE" : "FALSE"
        }
        return cell.firstChild(localName: "v")?.textContent ?? ""
    }

    private static func parseRef(_ ref: String) -> (col: Int, row: Int)? {
        var letters = "", digits = ""
        for ch in ref {
            if ch.isLetter { letters.append(ch) } else if ch.isNumber { digits.append(ch) }
        }
        guard !letters.isEmpty, let row = Int(digits), row >= 1 else { return nil }
        var col = 0
        for scalar in letters.uppercased().unicodeScalars {
            guard scalar.value >= 65, scalar.value <= 90 else { return nil }
            col = col * 26 + Int(scalar.value - 64)
        }
        return (col, row)
    }
}

enum PptxAccess {
    static func slideParts(in package: OOXMLPackage) throws -> [String] {
        guard let xml = package.string(for: "ppt/presentation.xml"), let tree = try? XMLTree.parse(xml), let root = tree.root,
              let list = root.firstChild(localName: "sldIdLst") else { return [] }
        let rels = package.relationships(for: "ppt/presentation.xml")
        var parts: [String] = []
        for node in list.childElements(localName: "sldId") {
            guard let rid = node.attribute("r:id"), let rel = rels.first(where: { $0.id == rid }) else { continue }
            parts.append(OOXMLPackage.resolveTarget(rel.target, relativeTo: "ppt/presentation.xml"))
        }
        return parts
    }
}