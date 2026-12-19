import Foundation

public struct XlsxHandler: DocumentHandler {
    public let name = "XLSX"
    public let supportedExtensions: Set<String> = ["xlsx"]
    public let capabilities = FileCapabilities(canReadText: true,
                                               canReplaceText: true,
                                               canRewriteWholeFile: false,
                                               canEditCells: true,
                                               isReadOnly: false)

    public init() {}

    private struct SheetInfo {
        let name: String
        let path: String
    }

    private struct CellMatch {
        let fullRange: NSRange
        let attrs: String
        let ref: String
        let value: String
        let isString: Bool
        let style: String?
    }

    // MARK: - Extraction

    public func extractText(from url: URL) throws -> ExtractedDocument {
        let package = try OOXMLPackage(url: url)
        let shared = XlsxHandler.sharedStrings(in: package)
        var output: [String] = []
        for sheet in XlsxHandler.sheets(in: package) {
            guard let xml = package.string(for: sheet.path) else { continue }
            let header = "[工作表：\(sheet.name)]"
            let cells = XlsxHandler.cells(in: xml, sharedStrings: shared)
            let grouped = Dictionary(grouping: cells.filter { !$0.value.isEmpty }) { XlsxHandler.rowNumber(of: $0.ref) }
            var lines: [String] = [header]
            for row in grouped.keys.sorted() {
                let rowCells = (grouped[row] ?? []).sorted { XlsxHandler.columnIndex(of: $0.ref) < XlsxHandler.columnIndex(of: $1.ref) }
                let joined = rowCells.map { "\($0.ref)=\($0.value)" }.joined(separator: " | ")
                lines.append("行 \(row): \(joined)")
            }
            output.append(lines.joined(separator: "\n"))
        }
        return ExtractedDocument(text: output.joined(separator: "\n\n"), metadata: ["format": "xlsx"])
    }

    // MARK: - Text replacement across cells

    public func replaceText(_ edits: [TextReplacement], in url: URL) throws -> Int {
        var package = try OOXMLPackage(url: url)
        let shared = XlsxHandler.sharedStrings(in: package)
        var applied = 0
        var done = Array(repeating: false, count: edits.count)

        for sheet in XlsxHandler.sheets(in: package) {
            guard let xml = package.string(for: sheet.path) else { continue }
            let cells = XlsxHandler.cells(in: xml, sharedStrings: shared)
            var replacements: [(range: NSRange, newXML: String)] = []

            for cell in cells where cell.isString {
                var value = cell.value
                var changed = false
                for index in edits.indices where !done[index] {
                    let edit = edits[index]
                    guard !edit.oldText.isEmpty, value.contains(edit.oldText) else { continue }
                    if edit.replaceAll {
                        var start = value.startIndex
                        while let r = value.range(of: edit.oldText, range: start..<value.endIndex) {
                            value.replaceSubrange(r, with: edit.newText)
                            applied += 1
                            changed = true
                            start = value.index(r.lowerBound, offsetBy: edit.newText.count)
                            if start > value.endIndex { break }
                        }
                    } else if let r = value.range(of: edit.oldText) {
                        value.replaceSubrange(r, with: edit.newText)
                        applied += 1
                        done[index] = true
                        changed = true
                    }
                }
                if changed {
                    replacements.append((cell.fullRange, XlsxHandler.inlineCellXML(ref: cell.ref, style: cell.style, value: value)))
                }
            }

            if !replacements.isEmpty {
                let updated = XlsxHandler.replacing(xml: xml, ranges: replacements)
                package.setString(updated, for: sheet.path)
            }
        }

        if applied > 0 {
            try package.write(to: url)
        }
        return applied
    }

    // MARK: - Cell editing

    public func replaceCell(sheet: String?, cell: String, value: String, in url: URL) throws {
        let ref = cell.uppercased()
        guard XlsxHandler.isValidReference(ref) else {
            throw SandWorkError.documentFormatError("无效的单元格引用：\(cell)")
        }
        var package = try OOXMLPackage(url: url)
        let sheets = XlsxHandler.sheets(in: package)
        guard let target = sheets.first(where: { sheet == nil || $0.name == sheet }) ?? sheets.first else {
            throw SandWorkError.documentFormatError("工作簿中没有工作表")
        }
        guard let xml = package.string(for: target.path) else {
            throw SandWorkError.documentFormatError("找不到工作表文件：\(target.path)")
        }
        let ns = xml as NSString
        let existing = XlsxHandler.cells(in: xml, sharedStrings: [])
        let newCell = XlsxHandler.inlineCellXML(ref: ref, style: nil, value: value)

        let updated: String
        if let match = existing.first(where: { $0.ref.uppercased() == ref }) {
            let cell = XlsxHandler.inlineCellXML(ref: ref, style: match.style, value: value)
            updated = ns.replacingCharacters(in: match.fullRange, with: cell)
        } else {
            updated = XlsxHandler.insertCell(newCell, ref: ref, into: xml)
        }
        package.setString(updated, for: target.path)
        try package.write(to: url)
    }

    // MARK: - Package helpers

    private static func sheets(in package: OOXMLPackage) -> [SheetInfo] {
        guard let workbook = package.string(for: "xl/workbook.xml") else { return [] }
        var rels: [String: String] = [:]
        if let relsXML = package.string(for: "xl/_rels/workbook.xml.rels") {
            for tag in tags(named: "Relationship", in: relsXML) {
                let attrs = XMLSupport.attributes(inTag: tag)
                if let id = attrs["Id"], let target = attrs["Target"] {
                    rels[id] = target
                }
            }
        }
        var result: [SheetInfo] = []
        for tag in tags(named: "sheet", in: workbook) {
            let attrs = XMLSupport.attributes(inTag: tag)
            guard let name = attrs["name"] else { continue }
            let rid = attrs["r:id"] ?? ""
            var path = rels[rid] ?? ""
            if path.hasPrefix("/") {
                path.removeFirst()
            } else if !path.hasPrefix("xl/") {
                path = "xl/" + path
            }
            if path.isEmpty || !package.names.contains(path) {
                continue
            }
            result.append(SheetInfo(name: name, path: path))
        }
        if result.isEmpty {
            let fallback = package.names
                .filter { $0.hasPrefix("xl/worksheets/sheet") && $0.hasSuffix(".xml") }
                .sorted()
            result = fallback.enumerated().map { SheetInfo(name: "Sheet\($0.offset + 1)", path: $0.element) }
        }
        return result
    }

    private static func tags(named name: String, in xml: String) -> [String] {
        let pattern = "<\(name)\\b[^>]*>"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = xml as NSString
        return regex.matches(in: xml, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    private static func sharedStrings(in package: OOXMLPackage) -> [String] {
        guard let xml = package.string(for: "xl/sharedStrings.xml") else { return [] }
        // Remove phonetic runs so their <t> elements are not counted.
        let cleaned = xml.replacingOccurrences(of: "<rPh\\b[\\s\\S]*?</rPh>", with: "", options: .regularExpression)
        guard let regex = try? NSRegularExpression(pattern: "<si\\b[^>]*>([\\s\\S]*?)</si>") else { return [] }
        let ns = cleaned as NSString
        return regex.matches(in: cleaned, range: NSRange(location: 0, length: ns.length)).map { match in
            let inner = ns.substring(with: match.range(at: 1))
            return XMLSupport.allCaptures(pattern: "<t\\b[^>]*>([\\s\\S]*?)</t>", in: inner)
                .map(XMLSupport.unescape)
                .joined()
        }
    }

    private static func cells(in xml: String, sharedStrings: [String]) -> [CellMatch] {
        guard let regex = try? NSRegularExpression(pattern: "<c\\b([^>]*?)(?:/>|>([\\s\\S]*?)</c>)") else { return [] }
        let ns = xml as NSString
        var matches: [CellMatch] = []
        for match in regex.matches(in: xml, range: NSRange(location: 0, length: ns.length)) {
            let attrsString = ns.substring(with: match.range(at: 1))
            let attrs = XMLSupport.attributes(inTag: "<c \(attrsString)>")
            guard let ref = attrs["r"] else { continue }
            let innerRange = match.range(at: 2)
            let inner = innerRange.location == NSNotFound ? "" : ns.substring(with: innerRange)
            let type = attrs["t"] ?? ""
            let rawValue = XMLSupport.firstCapture(pattern: "<v\\b[^>]*>([\\s\\S]*?)</v>", in: inner) ?? ""
            let value: String
            var isString = false
            switch type {
            case "s":
                let idx = Int(XMLSupport.unescape(rawValue)) ?? -1
                value = sharedStrings.indices.contains(idx) ? sharedStrings[idx] : ""
                isString = true
            case "inlineStr":
                value = XMLSupport.allCaptures(pattern: "<t\\b[^>]*>([\\s\\S]*?)</t>", in: inner)
                    .map(XMLSupport.unescape).joined()
                isString = true
            case "str":
                value = XMLSupport.unescape(rawValue)
                isString = true
            case "b":
                value = rawValue == "1" ? "TRUE" : "FALSE"
            default:
                value = XMLSupport.unescape(rawValue)
            }
            matches.append(CellMatch(fullRange: match.range,
                                     attrs: attrsString,
                                     ref: ref,
                                     value: value,
                                     isString: isString,
                                     style: attrs["s"]))
        }
        return matches
    }

    private static func columnLetters(of ref: String) -> String {
        ref.prefix { $0.isLetter }.uppercased()
    }

    private static func rowNumber(of ref: String) -> Int {
        Int(ref.drop { $0.isLetter }) ?? 0
    }

    private static func columnIndex(of ref: String) -> Int {
        var value = 0
        for ch in columnLetters(of: ref).unicodeScalars {
            value = value * 26 + Int(ch.value - 64)
        }
        return value
    }

    private static func isValidReference(_ ref: String) -> Bool {
        let pattern = "^[A-Z]{1,3}[1-9][0-9]*$"
        return ref.range(of: pattern, options: .regularExpression) != nil
    }

    private static func inlineCellXML(ref: String, style: String?, value: String) -> String {
        var attrs = " r=\"\(ref)\""
        if let style { attrs += " s=\"\(style)\"" }
        return "<c\(attrs) t=\"inlineStr\"><is><t xml:space=\"preserve\">\(XMLSupport.escape(value))</t></is></c>"
    }

    private static func replacing(xml: String, ranges: [(range: NSRange, newXML: String)]) -> String {
        let ns = xml as NSString
        var result = xml
        for item in ranges.sorted(by: { $0.range.location > $1.range.location }) {
            let current = result as NSString
            guard item.range.location + item.range.length <= current.length else { continue }
            result = current.replacingCharacters(in: item.range, with: item.newXML)
        }
        _ = ns
        return result
    }

    private static func insertCell(_ cellXML: String, ref: String, into xml: String) -> String {
        let row = rowNumber(of: ref)
        let rowPattern = "<row\\b[^>]*\\br=\"\(row)\"[^>]*?(?:/>|>[\\s\\S]*?</row>)"
        guard let regex = try? NSRegularExpression(pattern: rowPattern),
              let match = regex.firstMatch(in: xml, range: NSRange(location: 0, length: (xml as NSString).length)) else {
            // Add a brand-new row before </sheetData>
            let newRow = "<row r=\"\(row)\">\(cellXML)</row>"
            if let range = xml.range(of: "</sheetData>") {
                var copy = xml
                copy.replaceSubrange(range, with: newRow + "</sheetData>")
                return copy
            }
            return xml.replacingOccurrences(of: "</worksheet>", with: newRow + "</worksheet>")
        }
        let ns = xml as NSString
        let rowXML = ns.substring(with: match.range)
        let updatedRow: String
        if rowXML.hasSuffix("/>") {
            updatedRow = String(rowXML.dropLast(2)) + ">" + cellXML + "</row>"
        } else if let closing = rowXML.range(of: "</row>", options: .backwards) {
            var copy = rowXML
            copy.replaceSubrange(closing, with: cellXML + "</row>")
            updatedRow = copy
        } else {
            updatedRow = rowXML
        }
        return ns.replacingCharacters(in: match.range, with: updatedRow)
    }
}