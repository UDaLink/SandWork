import Foundation

/// Structured editor for XLSX workbooks with lossless XML round-tripping.
struct XlsxStructuredEditor {
    let url: URL
    var package: OOXMLPackage
    private var styleManager: XlsxStyleManager

    init(url: URL) throws {
        self.url = url
        self.package = try OOXMLPackage(url: url)
        if let stylesXML = package.string(for: "xl/styles.xml"), let tree = try? XMLTree.parse(stylesXML) {
            self.styleManager = XlsxStyleManager(tree: tree)
        } else {
            let fallback = "<styleSheet xmlns=\"\(OOXMLNamespace.s)\"><fonts count=\"1\"><font><sz val=\"11\"/><name val=\"Calibri\"/></font></fonts><fills count=\"2\"><fill><patternFill patternType=\"none\"/></fill><fill><patternFill patternType=\"gray125\"/></fill></fills><borders count=\"1\"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count=\"1\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\"/></cellStyleXfs><cellXfs count=\"1\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\" xfId=\"0\"/></cellXfs><cellStyles count=\"1\"><cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/></cellStyles></styleSheet>"
            self.styleManager = XlsxStyleManager(tree: try XMLTree.parse(fallback))
        }
    }

    // MARK: - Inspect

    func inspect() throws -> String {
        let sheets = try sheetInfos()
        var sheetReports: [[String: Any]] = []
        for sheet in sheets {
            guard let xml = package.string(for: sheet.path), let tree = try? XMLTree.parse(xml), let root = tree.root else { continue }
            let cells = root.descendants(localName: "c")
            let dimension = root.firstChild(localName: "dimension")?.attribute("ref") ?? ""
            let merged = root.firstChild(localName: "mergeCells")?.childElements(localName: "mergeCell").compactMap { $0.attribute("ref") } ?? []
            var imagesCount = root.descendants(localName: "blip").count
            var chartsCount = root.descendants(localName: "chart").count
            if let drawingNode = root.firstChild(localName: "drawing"),
               let rid = drawingNode.attribute("r:id"),
               let rel = package.relationships(for: sheet.path).first(where: { $0.id == rid }) {
                let drawingPart = OOXMLPackage.resolveTarget(rel.target, relativeTo: sheet.path)
                if let drawingXML = package.string(for: drawingPart), let drawingTree = try? XMLTree.parse(drawingXML), let drawingRoot = drawingTree.root {
                    imagesCount += drawingRoot.descendants(localName: "blip").count
                    chartsCount += drawingRoot.descendants(localName: "chart").count
                }
            }
            let tablesCount = root.firstChild(localName: "tableParts")?.childElements(localName: "tablePart").count ?? 0
            let shared = sharedStrings()
            let preview = cellPreview(in: root, sharedStrings: shared, limit: 60)
            var info: [String: Any] = [
                "name": sheet.name,
                "dimension": dimension,
                "cell_count": cells.count,
                "merged_cells": merged,
                "images": imagesCount,
                "charts": chartsCount,
                "table_objects": tablesCount,
                "preview": preview
            ]
            let cols = root.firstChild(localName: "cols")?.childElements(localName: "col").map { col -> [String: Any] in
                var item: [String: Any] = [:]
                if let min = col.attribute("min") { item["min"] = min }
                if let max = col.attribute("max") { item["max"] = max }
                if let width = col.attribute("width") { item["width"] = width }
                return item
            } ?? []
            info["columns"] = cols
            sheetReports.append(info)
        }
        return JSONOutput.string(["format": "xlsx", "sheets": sheetReports])
    }

    private func cellPreview(in root: XMLNode, sharedStrings: [String], limit: Int) -> [[String: Any]] {
        let cells = root.descendants(localName: "c")
        var result: [[String: Any]] = []
        for cell in cells.prefix(limit) {
            guard let ref = cell.attribute("r") else { continue }
            let value = cellDisplayValue(cell, sharedStrings: sharedStrings)
            let formula = cell.firstChild(localName: "f")?.textContent
            let hasFormula = !(formula ?? "").isEmpty
            if value.isEmpty && !hasFormula { continue }
            var item: [String: Any] = ["ref": ref, "value": value]
            if hasFormula, let formula { item["formula"] = formula }
            if let style = cell.attribute("s") { item["style"] = style }
            result.append(item)
        }
        return result
    }

    // MARK: - Apply

    mutating func apply(operationsJSON: String) throws -> String {
        let operations = try StructuredOperations.parse(operationsJSON)
        guard !operations.isEmpty else { return "没有可执行的表格操作。" }
        var results: [String] = []
        for operation in operations {
            let message = try apply(operation)
            results.append(message)
        }
        package.setXML(styleManager.tree, for: "xl/styles.xml")
        try package.write(to: url)
        return results.joined(separator: "\n")
    }

    private mutating func apply(_ args: OperationArguments) throws -> String {
        let op = try args.requiredString("op")
        switch op {
        case "xlsx_set_cell": return try setCell(args)
        case "xlsx_set_formula": return try setFormula(args)
        case "xlsx_clear_cell": return try clearCell(args, range: false)
        case "xlsx_clear_range": return try clearCell(args, range: true)
        case "xlsx_insert_row": return try insertRow(args)
        case "xlsx_delete_row": return try deleteRow(args)
        case "xlsx_insert_column": return try insertColumn(args)
        case "xlsx_delete_column": return try deleteColumn(args)
        case "xlsx_merge_cells": return try mergeCells(args)
        case "xlsx_unmerge_cells": return try unmergeCells(args)
        case "xlsx_add_sheet": return try addSheet(args)
        case "xlsx_delete_sheet": return try deleteSheet(args)
        case "xlsx_rename_sheet": return try renameSheet(args)
        case "xlsx_set_column_width": return try setColumnWidth(args)
        case "xlsx_set_row_height": return try setRowHeight(args)
        case "xlsx_set_number_format": return try setNumberFormat(args)
        case "xlsx_insert_image": return try insertImage(args)
        case "xlsx_add_chart": return try addChart(args)
        case "xlsx_update_chart": return try updateChart(args)
        case "xlsx_delete_chart": return try deleteChart(args)
        case "xlsx_create_table": return try createTableObject(args)
        case "xlsx_delete_table": return try deleteTableObject(args)
        case "xlsx_clear_sheet": return try clearSheet(args)
        case "xlsx_freeze_pane": return try freezePane(args)
        default:
            throw SandWorkError.documentFormatError("不支持的 XLSX 操作：\(op)")
        }
    }

    // MARK: - Workbook / sheet access

    private struct SheetInfo {
        let name: String
        let sheetID: String
        let relationshipID: String
        let path: String
    }

    private func sheetInfos() throws -> [SheetInfo] {
        guard let workbookXML = package.string(for: "xl/workbook.xml"), let tree = try? XMLTree.parse(workbookXML), let root = tree.root,
              let sheetsParent = root.firstChild(localName: "sheets") else {
            throw SandWorkError.documentFormatError("工作簿缺少 xl/workbook.xml")
        }
        let rels = package.relationships(for: "xl/workbook.xml")
        var result: [SheetInfo] = []
        for sheet in sheetsParent.childElements(localName: "sheet") {
            guard let name = sheet.attribute("name"), let rid = sheet.attribute("r:id") else { continue }
            guard let rel = rels.first(where: { $0.id == rid }) else { continue }
            let path = OOXMLPackage.resolveTarget(rel.target, relativeTo: "xl/workbook.xml")
            result.append(SheetInfo(name: name, sheetID: sheet.attribute("sheetId") ?? "", relationshipID: rid, path: path))
        }
        return result
    }

    private func resolveSheet(_ args: OperationArguments) throws -> SheetInfo {
        let sheets = try sheetInfos()
        guard !sheets.isEmpty else { throw SandWorkError.documentFormatError("工作簿中没有工作表") }
        if let name = args.string("sheet"), !name.isEmpty {
            if let found = sheets.first(where: { $0.name == name }) { return found }
            if let index = Int(name), index >= 1, index <= sheets.count { return sheets[index - 1] }
            throw SandWorkError.documentFormatError("找不到工作表：\(name)")
        }
        if let index = args.int("sheet") {
            guard index >= 1, index <= sheets.count else {
                throw SandWorkError.documentFormatError("工作表索引 \(index) 超出范围（共 \(sheets.count) 个工作表）")
            }
            return sheets[index - 1]
        }
        return sheets[0]
    }

    private func loadSheet(_ info: SheetInfo) throws -> XMLTree {
        guard let xml = package.string(for: info.path) else {
            throw SandWorkError.documentFormatError("找不到工作表文件：\(info.path)")
        }
        return try XMLTree.parse(xml)
    }

    private func worksheetRoot(_ tree: XMLTree) throws -> XMLNode {
        guard let root = tree.root else { throw SandWorkError.documentFormatError("工作表 XML 为空") }
        return root
    }

    private func sharedStrings() -> [String] {
        guard let xml = package.string(for: "xl/sharedStrings.xml") else { return [] }
        guard let tree = try? XMLTree.parse(xml), let root = tree.root else { return [] }
        return root.childElements(localName: "si").map { si in
            si.descendants(localName: "t").map(\.textContent).joined()
        }
    }

    private func cellDisplayValue(_ cell: XMLNode, sharedStrings: [String]) -> String {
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

    // MARK: - Cells & formulas

    private mutating func setCell(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let ref = (try args.requiredString("cell")).uppercased()
        let (col, row) = try parseReference(ref)
        let tree = try loadSheet(sheet)
        let root = try worksheetRoot(tree)
        let shared = sharedStrings()
        let existing = findCell(in: root, ref: ref)
        var style: String? = existing?.attribute("s")
        if args.raw["style"] != nil || args.raw["bold"] != nil || args.raw["font_size"] != nil || args.raw["fill_color"] != nil || args.raw["font_color"] != nil || args.raw["alignment"] != nil || args.raw["number_format"] != nil {
            style = try styleManager.styleIndex(baseStyleIndex: style, args: args, package: &package)
        }
        let value: String
        if let text = args.raw["value"] {
            value = JSONOutput.scalar(text)
        } else if let number = args.raw["number"] {
            value = JSONOutput.scalar(number)
        } else if let boolean = args.raw["bool"] {
            value = (boolean as? Bool) == true ? "TRUE" : "FALSE"
        } else {
            value = ""
        }
        let numeric = Double(value) != nil && !isBooleanLiteral(value)
        let node: XMLNode
        if numeric {
            node = XMLNode(name: "c", attributes: [("r", ref)])
            if value != cellDisplayValue(existing ?? XMLNode(name: "c"), sharedStrings: shared) || existing == nil {
                node.append(XMLNode(name: "v", text: value))
            }
        } else if isBooleanLiteral(value) {
            node = XMLNode(name: "c", attributes: [("r", ref), ("t", "b")])
            node.append(XMLNode(name: "v", text: value.uppercased() == "TRUE" ? "1" : "0"))
        } else {
            node = XMLNode(name: "c", attributes: [("r", ref), ("t", "inlineStr")])
            let isNode = XMLNode(name: "is")
            let t = XMLNode(name: "t", text: value)
            t.setAttribute("xml:space", "preserve")
            isNode.append(t)
            node.append(isNode)
        }
        if let style { node.setAttribute("s", style) }
        upsert(cell: node, ref: ref, row: row, col: col, in: root)
        updateDimension(in: root)
        package.setXML(tree, for: sheet.path)
        return "已设置 \(sheet.name)!\(ref) = \(value)"
    }

    private func isBooleanLiteral(_ value: String) -> Bool {
        let upper = value.uppercased()
        return upper == "TRUE" || upper == "FALSE"
    }

    private mutating func setFormula(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let ref = (try args.requiredString("cell")).uppercased()
        let (col, row) = try parseReference(ref)
        var formula = try args.requiredString("formula")
        if formula.hasPrefix("=") { formula.removeFirst() }
        let tree = try loadSheet(sheet)
        let root = try worksheetRoot(tree)
        let existing = findCell(in: root, ref: ref)
        var style: String? = existing?.attribute("s")
        if args.raw["style"] != nil || args.raw["number_format"] != nil {
            style = try styleManager.styleIndex(baseStyleIndex: style, args: args, package: &package)
        }
        let cell = XMLNode(name: "c", attributes: [("r", ref)])
        if let style { cell.setAttribute("s", style) }
        cell.append(XMLNode(name: "f", text: formula))
        if let cached = args.raw["value"] {
            cell.append(XMLNode(name: "v", text: JSONOutput.scalar(cached)))
        }
        upsert(cell: cell, ref: ref, row: row, col: col, in: root)
        updateDimension(in: root)
        package.setXML(tree, for: sheet.path)
        return "已设置 \(sheet.name)!\(ref) 公式 =\(formula)"
    }

    private mutating func clearCell(_ args: OperationArguments, range: Bool) throws -> String {
        let sheet = try resolveSheet(args)
        let tree = try loadSheet(sheet)
        let root = try worksheetRoot(tree)
        var refs: [String] = []
        if range {
            let bounds = try parseRange((try args.requiredString("range")).uppercased())
            for row in bounds.minRow...bounds.maxRow {
                for col in bounds.minCol...bounds.maxCol {
                    refs.append(columnName(for: col) + "\(row)")
                }
            }
            let refSet = Set(refs)
            for rowNode in root.descendants(localName: "row") {
                for cell in rowNode.childElements(localName: "c") {
                    if let ref = cell.attribute("r"), refSet.contains(ref) {
                        rowNode.removeChild(cell)
                    }
                }
            }
        } else {
            let ref = (try args.requiredString("cell")).uppercased()
            if let cell = findCell(in: root, ref: ref), let parent = root.parent(of: cell) {
                parent.removeChild(cell)
            }
            refs = [ref]
        }
        package.setXML(tree, for: sheet.path)
        return "已清除 \(sheet.name)!\(range ? (args.string("range") ?? "") : refs.first ?? "") 内容"
    }

    private func findCell(in root: XMLNode, ref: String) -> XMLNode? {
        for row in root.descendants(localName: "row") {
            if let cell = row.childElements(localName: "c").first(where: { $0.attribute("r") == ref }) {
                return cell
            }
        }
        return nil
    }

    private func upsert(cell: XMLNode, ref: String, row: Int, col: Int, in root: XMLNode) {
        let sheetData = root.firstChild(localName: "sheetData") ?? {
            let node = XMLNode(name: "sheetData")
            root.append(node)
            return node
        }()
        var rowNode = sheetData.childElements(localName: "row").first(where: { $0.attribute("r") == "\(row)" })
        if rowNode == nil {
            let created = XMLNode(name: "row", attributes: [("r", "\(row)")])
            let rows = sheetData.childElements(localName: "row")
            let index = rows.firstIndex(where: { (Int($0.attribute("r") ?? "") ?? 0) > row }) ?? rows.count
            if index < rows.count, let targetIndex = sheetData.indexOfChild(rows[index]) {
                sheetData.insert(created, at: targetIndex)
            } else {
                sheetData.append(created)
            }
            rowNode = created
        }
        guard let rowNode else { return }
        if let existing = rowNode.childElements(localName: "c").first(where: { $0.attribute("r") == ref }) {
            if let index = rowNode.indexOfChild(existing) {
                rowNode.children[index] = .element(cell)
            }
        } else {
            let cells = rowNode.childElements(localName: "c")
            let index = cells.firstIndex(where: { cellColumnIndex($0.attribute("r") ?? "") > col }) ?? cells.count
            if index < cells.count, let targetIndex = rowNode.indexOfChild(cells[index]) {
                rowNode.insert(cell, at: targetIndex)
            } else {
                rowNode.append(cell)
            }
        }
    }

    private func updateDimension(in root: XMLNode) {
        var maxCol = 0, maxRow = 0, minCol = Int.max, minRow = Int.max
        for cell in root.descendants(localName: "c") {
            guard let ref = cell.attribute("r"), let (c, r) = try? parseReference(ref) else { continue }
            maxCol = max(maxCol, c); maxRow = max(maxRow, r)
            minCol = min(minCol, c); minRow = min(minRow, r)
        }
        let ref = maxCol == 0 ? "A1" : "\(columnName(for: minCol))\(minRow):\(columnName(for: maxCol))\(maxRow)"
        if let dimension = root.firstChild(localName: "dimension") {
            dimension.setAttribute("ref", ref)
        } else {
            let node = XMLNode(name: "dimension", attributes: [("ref", ref)], selfClosing: true)
            let insertIndex = root.firstChild(localName: "sheetViews").flatMap { root.indexOfChild($0) } ?? 0
            root.insert(node, at: insertIndex)
        }
    }

    // MARK: - Rows & columns

    private mutating func insertRow(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let rowIndex = try args.requiredInt("row")
        guard rowIndex >= 1 else { throw SandWorkError.documentFormatError("行号必须 >= 1") }
        let tree = try loadSheet(sheet)
        let root = try worksheetRoot(tree)
        let sheetData = root.firstChild(localName: "sheetData") ?? {
            let node = XMLNode(name: "sheetData"); root.append(node); return node
        }()
        for row in sheetData.childElements(localName: "row") {
            guard let oldR = Int(row.attribute("r") ?? "") else { continue }
            if oldR >= rowIndex {
                let newR = oldR + 1
                row.setAttribute("r", "\(newR)")
                for cell in row.childElements(localName: "c") {
                    if let ref = cell.attribute("r"), let (col, _) = try? parseReference(ref) {
                        cell.setAttribute("r", "\(columnName(for: col))\(newR)")
                    }
                }
            }
        }
        let values = args.stringArray("values") ?? []
        let newRow = XMLNode(name: "row", attributes: [("r", "\(rowIndex)")])
        let shared = sharedStrings()
        _ = shared
        for (offset, value) in values.enumerated() {
            let ref = "\(columnName(for: offset + 1))\(rowIndex)"
            let cell = makeCellNode(ref: ref, value: value, style: nil)
            newRow.append(cell)
        }
        let rows = sheetData.childElements(localName: "row")
        let insertIndex = rows.firstIndex(where: { (Int($0.attribute("r") ?? "") ?? 0) > rowIndex }).flatMap { sheetData.indexOfChild(rows[$0]) } ?? sheetData.children.count
        sheetData.insert(newRow, at: insertIndex)
        updateMergedCellsForInsertRow(in: root, at: rowIndex)
        updateDimension(in: root)
        package.setXML(tree, for: sheet.path)
        return "已在 \(sheet.name) 第 \(rowIndex) 行插入新行"
    }

    private mutating func deleteRow(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let rowIndex = try args.requiredInt("row")
        let tree = try loadSheet(sheet)
        let root = try worksheetRoot(tree)
        guard let sheetData = root.firstChild(localName: "sheetData") else {
            throw SandWorkError.documentFormatError("工作表为空")
        }
        if let target = sheetData.childElements(localName: "row").first(where: { $0.attribute("r") == "\(rowIndex)" }) {
            sheetData.removeChild(target)
        }
        for row in sheetData.childElements(localName: "row") {
            guard let oldR = Int(row.attribute("r") ?? ""), oldR > rowIndex else { continue }
            let newR = oldR - 1
            row.setAttribute("r", "\(newR)")
            for cell in row.childElements(localName: "c") {
                if let ref = cell.attribute("r"), let (col, _) = try? parseReference(ref) {
                    cell.setAttribute("r", "\(columnName(for: col))\(newR)")
                }
            }
        }
        updateMergedCellsForDeleteRow(in: root, at: rowIndex)
        updateDimension(in: root)
        package.setXML(tree, for: sheet.path)
        return "已删除 \(sheet.name) 第 \(rowIndex) 行"
    }

    /// Accepts either a 1-based integer column index or a letter name such as "A".
    private func columnArgument(_ args: OperationArguments, key: String = "column") throws -> Int {
        if let intValue = args.int(key) { return intValue }
        if let raw = args.string(key) {
            let letters = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().prefix { $0.isLetter }
            if letters.isEmpty { return try args.requiredInt(key) }
            var value = 0
            for scalar in letters.unicodeScalars {
                guard scalar.value >= 65, scalar.value <= 90 else { break }
                value = value * 26 + Int(scalar.value - 64)
            }
            if value > 0 { return value }
        }
        return try args.requiredInt(key)
    }

    private mutating func insertColumn(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let colIndex = try columnArgument(args)
        guard colIndex >= 1 else { throw SandWorkError.documentFormatError("列号必须 >= 1") }
        let tree = try loadSheet(sheet)
        let root = try worksheetRoot(tree)
        for cell in root.descendants(localName: "c") {
            guard let ref = cell.attribute("r"), let (col, row) = try? parseReference(ref), col >= colIndex else { continue }
            cell.setAttribute("r", "\(columnName(for: col + 1))\(row)")
        }
        for row in root.descendants(localName: "row") {
            row.removeAttribute("spans")
        }
        updateMergedCellsForInsertColumn(in: root, at: colIndex)
        updateColumnsForInsert(in: root, at: colIndex)
        updateDimension(in: root)
        package.setXML(tree, for: sheet.path)
        return "已在 \(sheet.name) 第 \(columnName(for: colIndex)) 列前插入新列"
    }

    private mutating func deleteColumn(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let colIndex = try columnArgument(args)
        let tree = try loadSheet(sheet)
        let root = try worksheetRoot(tree)
        for row in root.descendants(localName: "row") {
            for cell in row.childElements(localName: "c") {
                guard let ref = cell.attribute("r"), let (col, _) = try? parseReference(ref) else { continue }
                if col == colIndex {
                    row.removeChild(cell)
                } else if col > colIndex {
                    let rowNumber = Int(ref.drop { $0.isLetter }) ?? 0
                    cell.setAttribute("r", "\(columnName(for: col - 1))\(rowNumber)")
                }
            }
            row.removeAttribute("spans")
        }
        updateMergedCellsForDeleteColumn(in: root, at: colIndex)
        updateDimension(in: root)
        package.setXML(tree, for: sheet.path)
        return "已删除 \(sheet.name) 第 \(columnName(for: colIndex)) 列"
    }

    private mutating func mergeCells(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let range = (try args.requiredString("range")).uppercased()
        let bounds = try parseRange(range)
        let tree = try loadSheet(sheet)
        let root = try worksheetRoot(tree)
        let mergeNode = ensureMergeCells(in: root)
        mergeNode.append(XMLNode(name: "mergeCell", attributes: [("ref", range)], selfClosing: true))
        mergeNode.setAttribute("count", "\(mergeNode.childElements(localName: "mergeCell").count)")
        _ = bounds
        package.setXML(tree, for: sheet.path)
        return "已合并 \(sheet.name)!\(range)"
    }

    private mutating func unmergeCells(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let range = (try args.requiredString("range")).uppercased()
        let tree = try loadSheet(sheet)
        let root = try worksheetRoot(tree)
        guard let mergeNode = root.firstChild(localName: "mergeCells") else {
            throw SandWorkError.documentFormatError("没有合并单元格")
        }
        if let target = mergeNode.childElements(localName: "mergeCell").first(where: { $0.attribute("ref") == range }) {
            mergeNode.removeChild(target)
        }
        mergeNode.setAttribute("count", "\(mergeNode.childElements(localName: "mergeCell").count)")
        package.setXML(tree, for: sheet.path)
        return "已取消合并 \(sheet.name)!\(range)"
    }

    private func ensureMergeCells(in root: XMLNode) -> XMLNode {
        if let existing = root.firstChild(localName: "mergeCells") { return existing }
        let node = XMLNode(name: "mergeCells", attributes: [("count", "0")])
        let ordering = ["phoneticPr", "conditionalFormatting", "dataValidations", "hyperlinks", "printOptions", "pageMargins", "pageSetup", "headerFooter", "rowBreaks", "colBreaks", "customProperties", "cellWatches", "ignoredErrors", "smartTags", "drawing", "legacyDrawing", "legacyDrawingHF", "picture", "oleObjects", "controls", "webPublishItems", "tableParts", "extLst"]
        if let child = root.childElements.first(where: { ordering.contains($0.localName) }), let index = root.indexOfChild(child) {
            root.insert(node, at: index)
        } else {
            root.append(node)
        }
        return node
    }

    private func updateMergedCellsForInsertRow(in root: XMLNode, at rowIndex: Int) {
        guard let mergeNode = root.firstChild(localName: "mergeCells") else { return }
        for merge in mergeNode.childElements(localName: "mergeCell") {
            guard let ref = merge.attribute("ref"), let bounds = try? parseRange(ref) else { continue }
            if bounds.minRow >= rowIndex {
                merge.setAttribute("ref", "\(columnName(for: bounds.minCol))\(bounds.minRow + 1):\(columnName(for: bounds.maxCol))\(bounds.maxRow + 1)")
            } else if bounds.maxRow >= rowIndex {
                merge.setAttribute("ref", "\(columnName(for: bounds.minCol))\(bounds.minRow):\(columnName(for: bounds.maxCol))\(bounds.maxRow + 1)")
            }
        }
    }

    private func updateMergedCellsForDeleteRow(in root: XMLNode, at rowIndex: Int) {
        guard let mergeNode = root.firstChild(localName: "mergeCells") else { return }
        for merge in mergeNode.childElements(localName: "mergeCell") {
            guard let ref = merge.attribute("ref"), let bounds = try? parseRange(ref) else { continue }
            if bounds.minRow == bounds.maxRow && bounds.minRow == rowIndex {
                mergeNode.removeChild(merge)
            } else if bounds.minRow > rowIndex {
                merge.setAttribute("ref", "\(columnName(for: bounds.minCol))\(bounds.minRow - 1):\(columnName(for: bounds.maxCol))\(bounds.maxRow - 1)")
            } else if bounds.maxRow >= rowIndex {
                merge.setAttribute("ref", "\(columnName(for: bounds.minCol))\(bounds.minRow):\(columnName(for: bounds.maxCol))\(max(bounds.minRow, bounds.maxRow - 1))")
            }
        }
        mergeNode.setAttribute("count", "\(mergeNode.childElements(localName: "mergeCell").count)")
    }

    private func updateMergedCellsForInsertColumn(in root: XMLNode, at colIndex: Int) {
        guard let mergeNode = root.firstChild(localName: "mergeCells") else { return }
        for merge in mergeNode.childElements(localName: "mergeCell") {
            guard let ref = merge.attribute("ref"), let bounds = try? parseRange(ref) else { continue }
            if bounds.minCol >= colIndex {
                merge.setAttribute("ref", "\(columnName(for: bounds.minCol + 1))\(bounds.minRow):\(columnName(for: bounds.maxCol + 1))\(bounds.maxRow)")
            } else if bounds.maxCol >= colIndex {
                merge.setAttribute("ref", "\(columnName(for: bounds.minCol))\(bounds.minRow):\(columnName(for: bounds.maxCol + 1))\(bounds.maxRow)")
            }
        }
    }

    private func updateMergedCellsForDeleteColumn(in root: XMLNode, at colIndex: Int) {
        guard let mergeNode = root.firstChild(localName: "mergeCells") else { return }
        for merge in mergeNode.childElements(localName: "mergeCell") {
            guard let ref = merge.attribute("ref"), let bounds = try? parseRange(ref) else { continue }
            if bounds.minCol == bounds.maxCol && bounds.minCol == colIndex {
                mergeNode.removeChild(merge)
            } else if bounds.minCol > colIndex {
                merge.setAttribute("ref", "\(columnName(for: bounds.minCol - 1))\(bounds.minRow):\(columnName(for: bounds.maxCol - 1))\(bounds.maxRow)")
            } else if bounds.maxCol >= colIndex {
                merge.setAttribute("ref", "\(columnName(for: bounds.minCol))\(bounds.minRow):\(columnName(for: max(bounds.minCol, bounds.maxCol - 1)))\(bounds.maxRow)")
            }
        }
        mergeNode.setAttribute("count", "\(mergeNode.childElements(localName: "mergeCell").count)")
    }

    private func updateColumnsForInsert(in root: XMLNode, at colIndex: Int) {
        guard let cols = root.firstChild(localName: "cols") else { return }
        for col in cols.childElements(localName: "col") {
            guard let minV = Int(col.attribute("min") ?? ""), let maxV = Int(col.attribute("max") ?? "") else { continue }
            if minV >= colIndex {
                col.setAttribute("min", "\(minV + 1)"); col.setAttribute("max", "\(maxV + 1)")
            } else if maxV >= colIndex {
                col.setAttribute("max", "\(maxV + 1)")
            }
        }
    }

    // MARK: - Sheets

    private mutating func addSheet(_ args: OperationArguments) throws -> String {
        let existing = try sheetInfos()
        let requested = args.string("name") ?? "Sheet\(existing.count + 1)"
        var name = requested
        var suffix = 2
        while existing.contains(where: { $0.name == name }) {
            name = "\(requested)\(suffix)"
            suffix += 1
        }
        let partName = package.nextPartName(prefix: "xl/worksheets/sheet", suffix: ".xml")
        let sheetXML = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<worksheet xmlns=\"\(OOXMLNamespace.s)\" xmlns:r=\"\(OOXMLNamespace.r)\"><dimension ref=\"A1\"/><sheetViews><sheetView workbookViewId=\"0\"/></sheetViews><sheetFormatPr defaultRowHeight=\"15\"/><sheetData/></worksheet>"
        package.setString(sheetXML, for: partName)
        package.ensureOverrideContentType(partName: partName, contentType: "application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml")
        let basename = (partName as NSString).lastPathComponent
        let rid = try package.addRelationship(from: "xl/workbook.xml", type: "http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet", target: "worksheets/\(basename)")
        let workbookTree = try package.xml(for: "xl/workbook.xml")
        guard let root = workbookTree.root, let sheetsParent = root.firstChild(localName: "sheets") else {
            throw SandWorkError.documentFormatError("工作簿结构异常")
        }
        let maxSheetID = sheetsParent.childElements(localName: "sheet").compactMap { Int($0.attribute("sheetId") ?? "") }.max() ?? 0
        let sheetNode = XMLNode(name: "sheet", attributes: [("name", name), ("sheetId", "\(maxSheetID + 1)"), ("r:id", rid)], selfClosing: true)
        root.ensureNamespace(prefix: "r", uri: OOXMLNamespace.r)
        sheetsParent.append(sheetNode)
        package.setXML(workbookTree, for: "xl/workbook.xml")
        return "已新增工作表「\(name)」"
    }

    private mutating func deleteSheet(_ args: OperationArguments) throws -> String {
        let sheets = try sheetInfos()
        guard sheets.count > 1 else { throw SandWorkError.documentFormatError("工作簿至少需要保留一个工作表") }
        let target = try resolveSheet(args)
        let workbookTree = try package.xml(for: "xl/workbook.xml")
        guard let root = workbookTree.root, let sheetsParent = root.firstChild(localName: "sheets"),
              let node = sheetsParent.childElements(localName: "sheet").first(where: { $0.attribute("name") == target.name }) else {
            throw SandWorkError.documentFormatError("找不到工作表：\(target.name)")
        }
        sheetsParent.removeChild(node)
        package.removeRelationship(from: "xl/workbook.xml", id: target.relationshipID)
        package.remove(target.path)
        package.remove(OOXMLPackage.relationshipsName(for: target.path))
        package.setXML(workbookTree, for: "xl/workbook.xml")
        return "已删除工作表「\(target.name)」"
    }

    private mutating func renameSheet(_ args: OperationArguments) throws -> String {
        let target = try resolveSheet(args)
        let newName = try args.requiredString("new_name")
        let sheets = try sheetInfos()
        guard !sheets.contains(where: { $0.name == newName && $0.name != target.name }) else {
            throw SandWorkError.documentFormatError("已存在同名工作表：\(newName)")
        }
        let workbookTree = try package.xml(for: "xl/workbook.xml")
        guard let sheetsParent = workbookTree.root?.firstChild(localName: "sheets"),
              let node = sheetsParent.childElements(localName: "sheet").first(where: { $0.attribute("name") == target.name }) else {
            throw SandWorkError.documentFormatError("找不到工作表：\(target.name)")
        }
        node.setAttribute("name", newName)
        package.setXML(workbookTree, for: "xl/workbook.xml")
        return "已将工作表「\(target.name)」重命名为「\(newName)」"
    }

    private mutating func clearSheet(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let tree = try loadSheet(sheet)
        let root = try worksheetRoot(tree)
        guard let sheetData = root.firstChild(localName: "sheetData") else { return "工作表本来就是空的" }
        sheetData.children = []
        if let mergeNode = root.firstChild(localName: "mergeCells") { mergeNode.children = [] }
        updateDimension(in: root)
        package.setXML(tree, for: sheet.path)
        return "已清空工作表「\(sheet.name)」的全部内容"
    }

    private mutating func freezePane(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let tree = try loadSheet(sheet)
        let root = try worksheetRoot(tree)
        let sheetViews = root.firstChild(localName: "sheetViews") ?? {
            let node = XMLNode(name: "sheetViews"); root.insert(node, at: 0); return node
        }()
        let sheetView = sheetViews.firstChild(localName: "sheetView") ?? {
            let node = XMLNode(name: "sheetView", attributes: [("workbookViewId", "0")]); sheetViews.append(node); return node
        }()
        sheetView.removeAllChildren(localName: "pane")
        sheetView.removeAllChildren(localName: "selection")
        let row = args.int("row") ?? 1
        let column = args.int("column") ?? 0
        let topLeft = columnName(for: column + 1) + "\(row + 1)"
        let pane = XMLNode(name: "pane", attributes: [("xSplit", "\(column)"), ("ySplit", "\(row)"), ("topLeftCell", topLeft), ("activePane", "bottomRight"), ("state", "frozen")], selfClosing: true)
        sheetView.insert(pane, at: 0)
        sheetView.append(XMLNode(name: "selection", attributes: [("pane", "bottomRight"), ("activeCell", topLeft), ("sqref", topLeft)], selfClosing: true))
        package.setXML(tree, for: sheet.path)
        return "已冻结 \(sheet.name) 前 \(row) 行、前 \(column) 列"
    }

    // MARK: - Layout & styles

    private mutating func setColumnWidth(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let column = try columnArgument(args)
        let width = try args.double("width") ?? 10
        let tree = try loadSheet(sheet)
        let root = try worksheetRoot(tree)
        let cols = root.firstChild(localName: "cols") ?? {
            let node = XMLNode(name: "cols")
            if let sheetData = root.firstChild(localName: "sheetData"), let index = root.indexOfChild(sheetData) {
                root.insert(node, at: index)
            } else { root.append(node) }
            return node
        }()
        for col in cols.childElements(localName: "col") {
            if Int(col.attribute("min") ?? "") == column && Int(col.attribute("max") ?? "") == column {
                cols.removeChild(col)
            }
        }
        cols.append(XMLNode(name: "col", attributes: [("min", "\(column)"), ("max", "\(column)"), ("width", "\(width)"), ("customWidth", "1")], selfClosing: true))
        package.setXML(tree, for: sheet.path)
        return "已设置 \(sheet.name) 第 \(columnName(for: column)) 列宽为 \(width)"
    }

    private mutating func setRowHeight(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let rowIndex = try args.requiredInt("row")
        let height = try args.double("height") ?? 15
        let tree = try loadSheet(sheet)
        let root = try worksheetRoot(tree)
        guard let sheetData = root.firstChild(localName: "sheetData") else {
            throw SandWorkError.documentFormatError("工作表为空")
        }
        if let row = sheetData.childElements(localName: "row").first(where: { $0.attribute("r") == "\(rowIndex)" }) {
            row.setAttribute("ht", "\(height)")
            row.setAttribute("customHeight", "1")
        } else {
            let row = XMLNode(name: "row", attributes: [("r", "\(rowIndex)"), ("ht", "\(height)"), ("customHeight", "1")])
            let rows = sheetData.childElements(localName: "row")
            let index = rows.firstIndex(where: { (Int($0.attribute("r") ?? "") ?? 0) > rowIndex }) ?? rows.count
            if index < rows.count, let targetIndex = sheetData.indexOfChild(rows[index]) {
                sheetData.insert(row, at: targetIndex)
            } else { sheetData.append(row) }
        }
        package.setXML(tree, for: sheet.path)
        return "已设置 \(sheet.name) 第 \(rowIndex) 行高为 \(height)"
    }

    private mutating func setNumberFormat(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let ref = (try args.requiredString("cell")).uppercased()
        let (col, row) = try parseReference(ref)
        let format = try args.requiredString("format")
        let tree = try loadSheet(sheet)
        let root = try worksheetRoot(tree)
        let existing = findCell(in: root, ref: ref)
        let base = existing?.attribute("s")
        let style = try styleManager.styleIndex(baseStyleIndex: base, args: OperationArguments(raw: ["number_format": format]), package: &package)
        let value = existing.map { cellDisplayValue($0, sharedStrings: sharedStrings()) } ?? ""
        let cell = makeCellNode(ref: ref, value: value, style: style)
        // Preserve formulas when only changing the format.
        if let old = existing, let f = old.firstChild(localName: "f")?.deepCopy() {
            cell.children.insert(.element(f), at: 0)
            cell.removeAttribute("t")
        }
        upsert(cell: cell, ref: ref, row: row, col: col, in: root)
        package.setXML(tree, for: sheet.path)
        return "已设置 \(sheet.name)!\(ref) 数字格式为 \(format)"
    }

    // MARK: - Drawings, images, charts

    private struct DrawingContext {
        let part: String
        let tree: XMLTree
        let root: XMLNode
        let relationshipID: String
    }

    private mutating func ensureDrawing(on sheet: SheetInfo, sheetRoot: XMLNode) throws -> DrawingContext {
        let sheetXML = sheetRoot
        if let existingDrawing = sheetXML.firstChild(localName: "drawing"),
           let rid = existingDrawing.attribute("r:id"),
           let rel = package.relationships(for: sheet.path).first(where: { $0.id == rid }) {
            let part = OOXMLPackage.resolveTarget(rel.target, relativeTo: sheet.path)
            if let xml = package.string(for: part) {
                let tree = try XMLTree.parse(xml)
                guard let root = tree.root else { throw SandWorkError.documentFormatError("绘图部件为空") }
                return DrawingContext(part: part, tree: tree, root: root, relationshipID: rid)
            }
        }
        let drawingPart = package.nextPartName(prefix: "xl/drawings/drawing", suffix: ".xml")
        let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<xdr:wsDr xmlns:xdr=\"\(OOXMLNamespace.xdr)\" xmlns:a=\"\(OOXMLNamespace.a)\"></xdr:wsDr>"
        package.setString(xml, for: drawingPart)
        package.ensureOverrideContentType(partName: drawingPart, contentType: "application/vnd.openxmlformats-officedocument.drawing+xml")
        let target = "../drawings/\((drawingPart as NSString).lastPathComponent)"
        let rid = try package.addRelationship(from: sheet.path, type: "http://schemas.openxmlformats.org/officeDocument/2006/relationships/drawing", target: target)
        let drawingNode = XMLNode(name: "drawing", attributes: [("r:id", rid)], selfClosing: true)
        sheetRoot.ensureNamespace(prefix: "r", uri: OOXMLNamespace.r)
        let ordering = ["legacyDrawing", "legacyDrawingHF", "picture", "oleObjects", "controls", "webPublishItems", "tableParts", "extLst"]
        if let child = sheetRoot.childElements.first(where: { ordering.contains($0.localName) }), let index = sheetRoot.indexOfChild(child) {
            sheetRoot.insert(drawingNode, at: index)
        } else {
            sheetRoot.append(drawingNode)
        }
        let tree = try XMLTree.parse(xml)
        return DrawingContext(part: drawingPart, tree: tree, root: tree.root!, relationshipID: rid)
    }

    private mutating func insertImage(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let source = try args.requiredString("source")
        let info = try ImageSupport.loadSource(named: source, beside: url)
        let mediaPart = package.nextPartName(prefix: "xl/media/image", suffix: ".\(info.ext)")
        package.setData(info.data, for: mediaPart)
        package.ensureDefaultContentType(extension: info.ext, contentType: info.contentType)
        let sheetTree = try loadSheet(sheet)
        let sheetRoot = try worksheetRoot(sheetTree)
        let anchorCell = (args.string("cell") ?? "A1").uppercased()
        let (startCol, startRow) = try parseReference(anchorCell)
        let natural = info.resolvedSize(widthPoints: nil, heightPoints: nil)
        let widthPt = args.double("width") ?? natural.width
        let heightPt = args.double("height") ?? natural.height
        let widthPx = max(20, widthPt * 96 / 72)
        let heightPx = max(20, heightPt * 96 / 72)
        let endCol = startCol + Int(ceil(widthPx / 64.0))
        let endRow = startRow + Int(ceil(heightPx / 20.0))

        var drawing = try ensureDrawing(on: sheet, sheetRoot: sheetRoot)
        let basename = (mediaPart as NSString).lastPathComponent
        let rid = try package.addRelationship(from: drawing.part, type: OOXMLNamespace.imageRel, target: "../media/\(basename)")
        let name = "图片 \(drawing.root.childElements(localName: "twoCellAnchor").count + 1)"
        let anchorXML = """
        <xdr:twoCellAnchor editAs="oneCell"><xdr:from><xdr:col>\(startCol - 1)</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>\(startRow - 1)</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:from><xdr:to><xdr:col>\(endCol - 1)</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>\(endRow - 1)</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:to><xdr:pic><xdr:nvPicPr><xdr:cNvPr id="\(drawing.root.childElements(localName: "twoCellAnchor").count + 2)" name="\(XMLSupport.escape(name))"/><xdr:cNvPicPr><a:picLocks noChangeAspect="1"/></xdr:cNvPicPr></xdr:nvPicPr><xdr:blipFill><a:blip r:embed="\(rid)"/><a:stretch><a:fillRect/></a:stretch></xdr:blipFill><xdr:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="\(ImageSupport.emu(points: widthPt))" cy="\(ImageSupport.emu(points: heightPt))"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></xdr:spPr></xdr:pic><xdr:clientData/></xdr:twoCellAnchor>
        """
        try appendAnchor(anchorXML, to: &drawing)
        package.setXML(drawing.tree, for: drawing.part)
        package.setXML(sheetTree, for: sheet.path)
        return "已在 \(sheet.name)!\(anchorCell) 插入图片 \(source)"
    }

    private func appendAnchor(_ xml: String, to drawing: inout DrawingContext) throws {
        drawing.root.ensureNamespace(prefix: "xdr", uri: OOXMLNamespace.xdr)
        drawing.root.ensureNamespace(prefix: "a", uri: OOXMLNamespace.a)
        drawing.root.ensureNamespace(prefix: "r", uri: OOXMLNamespace.r)
        drawing.root.ensureNamespace(prefix: "c", uri: OOXMLNamespace.c)
        let wrapper = "<root xmlns:xdr=\"\(OOXMLNamespace.xdr)\" xmlns:a=\"\(OOXMLNamespace.a)\" xmlns:r=\"\(OOXMLNamespace.r)\" xmlns:c=\"\(OOXMLNamespace.c)\">\(xml)</root>"
        let parsed = try XMLTree.parse(wrapper)
        guard let anchor = parsed.root?.childElements.first else {
            throw SandWorkError.documentFormatError("无法解析绘图锚点")
        }
        drawing.root.append(anchor)
    }

    private mutating func addChart(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let spec = try ChartSpec.from(args)
        let chartPart = package.nextPartName(prefix: "xl/charts/chart", suffix: ".xml")
        package.ensureOverrideContentType(partName: chartPart, contentType: OOXMLNamespace.chartContentType)
        let externalDataID = try ChartSupport.embedWorkbook(in: &package, chartPart: chartPart, spec: spec)
        package.setString(ChartSupport.makeChartXML(spec: spec, externalDataID: externalDataID), for: chartPart)

        let sheetTree = try loadSheet(sheet)
        let sheetRoot = try worksheetRoot(sheetTree)
        var drawing = try ensureDrawing(on: sheet, sheetRoot: sheetRoot)
        let rid = try package.addRelationship(from: drawing.part, type: OOXMLNamespace.chartRel, target: "../charts/\((chartPart as NSString).lastPathComponent)")
        let anchorCell = (args.string("cell") ?? "A1").uppercased()
        let (startCol, startRow) = try parseReference(anchorCell)
        let widthPt = args.double("width") ?? 480
        let heightPt = args.double("height") ?? 300
        let widthPx = widthPt * 96 / 72
        let heightPx = heightPt * 96 / 72
        let endCol = startCol + Int(ceil(widthPx / 64.0))
        let endRow = startRow + Int(ceil(heightPx / 20.0))
        let anchorIndex = drawing.root.childElements(localName: "twoCellAnchor").count
        let anchorXML = """
        <xdr:twoCellAnchor><xdr:from><xdr:col>\(startCol - 1)</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>\(startRow - 1)</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:from><xdr:to><xdr:col>\(endCol - 1)</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>\(endRow - 1)</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:to><xdr:graphicFrame macro=""><xdr:nvGraphicFramePr><xdr:cNvPr id="\(anchorIndex + 2)" name="图表 \(anchorIndex + 1)"/><xdr:cNvGraphicFramePr/></xdr:nvGraphicFramePr><xdr:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/></xdr:xfrm><a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/chart"><c:chart r:id="\(rid)"/></a:graphicData></a:graphic></xdr:graphicFrame><xdr:clientData/></xdr:twoCellAnchor>
        """
        try appendAnchor(anchorXML, to: &drawing)
        package.setXML(drawing.tree, for: drawing.part)
        // Make sure formulas are recalculated when opened.
        try? setFullCalcOnLoad()
        package.setXML(sheetTree, for: sheet.path)
        return "已在 \(sheet.name)!\(anchorCell) 创建图表 \(spec.type)"
    }

    private mutating func updateChart(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let index = try args.requiredInt("chart")
        let sheetXML = package.string(for: sheet.path) ?? ""
        let refs = chartReferencePartNames(sheetPath: sheet.path, sheetXML: sheetXML)
        guard index >= 1, index <= refs.count else {
            throw SandWorkError.documentFormatError("图表索引 \(index) 超出范围（共 \(refs.count) 个图表）")
        }
        let part = refs[index - 1]
        let chartTree = try package.xml(for: part)
        if let spec = try ChartSupport.update(tree: chartTree, args: args) {
            ChartSupport.refreshEmbeddedWorkbook(in: &package, chartPart: part, spec: spec)
        }
        package.setXML(chartTree, for: part)
        return "已更新 \(sheet.name) 第 \(index) 个图表"
    }

    private mutating func deleteChart(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let index = try args.requiredInt("chart")
        let sheetXML = package.string(for: sheet.path) ?? ""
        let refs = chartReferencePartNames(sheetPath: sheet.path, sheetXML: sheetXML)
        guard index >= 1, index <= refs.count else {
            throw SandWorkError.documentFormatError("图表索引 \(index) 超出范围（共 \(refs.count) 个图表）")
        }
        let targetPart = refs[index - 1]
        // Remove the anchor referencing this chart.
        let drawingInfo = try? existingDrawing(on: sheet, sheetRootXML: sheetXML)
        if let drawingInfo {
            let tree = try XMLTree.parse(drawingInfo.xml)
            if let root = tree.root {
                let anchors = root.childElements(localName: "twoCellAnchor") + root.childElements(localName: "oneCellAnchor")
                for anchor in anchors {
                    if let chartRef = anchor.descendants(localName: "chart").first,
                       let rid = chartRef.attribute("r:id"),
                       let rel = package.relationships(for: drawingInfo.part).first(where: { $0.id == rid }),
                       OOXMLPackage.resolveTarget(rel.target, relativeTo: drawingInfo.part) == targetPart {
                        root.removeChild(anchor)
                        package.removeRelationship(from: drawingInfo.part, id: rid)
                    }
                }
                package.setXML(tree, for: drawingInfo.part)
            }
        }
        package.remove(targetPart)
        return "已删除 \(sheet.name) 第 \(index) 个图表"
    }

    private func existingDrawing(on sheet: SheetInfo, sheetRootXML: String) throws -> (part: String, xml: String)? {
        guard let tree = try? XMLTree.parse(sheetRootXML), let root = tree.root,
              let drawing = root.firstChild(localName: "drawing"), let rid = drawing.attribute("r:id"),
              let rel = package.relationships(for: sheet.path).first(where: { $0.id == rid }) else { return nil }
        let part = OOXMLPackage.resolveTarget(rel.target, relativeTo: sheet.path)
        guard let xml = package.string(for: part) else { return nil }
        return (part, xml)
    }

    private func chartReferencePartNames(sheetPath: String, sheetXML: String) -> [String] {
        guard let drawingTree = try? XMLTree.parse(sheetXML), let root = drawingTree.root,
              let drawing = root.firstChild(localName: "drawing"), let rid = drawing.attribute("r:id"),
              let rel = package.relationships(for: sheetPath).first(where: { $0.id == rid }) else { return [] }
        let drawingPart = OOXMLPackage.resolveTarget(rel.target, relativeTo: sheetPath)
        guard let drawingXML = package.string(for: drawingPart), let tree = try? XMLTree.parse(drawingXML), let drawingRoot = tree.root else { return [] }
        let rels = package.relationships(for: drawingPart)
        var parts: [String] = []
        for chartRef in drawingRoot.descendants(localName: "chart") {
            guard let chartRID = chartRef.attribute("r:id"), let chartRel = rels.first(where: { $0.id == chartRID }) else { continue }
            parts.append(OOXMLPackage.resolveTarget(chartRel.target, relativeTo: drawingPart))
        }
        return parts
    }

    private mutating func setFullCalcOnLoad() throws {
        let tree = try package.xml(for: "xl/workbook.xml")
        guard let root = tree.root else { return }
        if let calcPr = root.firstChild(localName: "calcPr") {
            calcPr.setAttribute("fullCalcOnLoad", "1")
        } else {
            root.append(XMLNode(name: "calcPr", attributes: [("fullCalcOnLoad", "1")], selfClosing: true))
        }
        package.setXML(tree, for: "xl/workbook.xml")
    }

    // MARK: - Table objects

    private mutating func createTableObject(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let range = (try args.requiredString("range")).uppercased()
        let bounds = try parseRange(range)
        let tableName = args.string("name") ?? "Table\(bounds.minRow)\(bounds.minCol)"
        let tableIndex = nextTableIndex()
        let part = "xl/tables/table\(tableIndex).xml"
        var columns = ""
        let columnCount = bounds.maxCol - bounds.minCol + 1
        for offset in 0..<columnCount {
            columns += "<tableColumn id=\"\(offset + 1)\" name=\"列\(offset + 1)\"/>"
        }
        let tableXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <table xmlns="\(OOXMLNamespace.s)" id="\(tableIndex)" name="\(XMLSupport.escape(tableName))" displayName="\(XMLSupport.escape(tableName))" ref="\(range)" totalsRowShown="0"><autoFilter ref="\(range)"/><tableColumns count="\(columnCount)">\(columns)</tableColumns><tableStyleInfo name="TableStyleMedium2" showFirstColumn="0" showLastColumn="0" showRowStripes="1" showColumnStripes="0"/></table>
        """
        package.setString(tableXML, for: part)
        package.ensureOverrideContentType(partName: part, contentType: "application/vnd.openxmlformats-officedocument.spreadsheetml.table+xml")
        let rid = try package.addRelationship(from: sheet.path, type: "http://schemas.openxmlformats.org/officeDocument/2006/relationships/table", target: "../tables/table\(tableIndex).xml")
        let tree = try loadSheet(sheet)
        let root = try worksheetRoot(tree)
        let tableParts = root.firstChild(localName: "tableParts") ?? {
            let node = XMLNode(name: "tableParts", attributes: [("count", "0")])
            if let ext = root.firstChild(localName: "extLst"), let index = root.indexOfChild(ext) {
                root.insert(node, at: index)
            } else { root.append(node) }
            return node
        }()
        root.ensureNamespace(prefix: "r", uri: OOXMLNamespace.r)
        tableParts.append(XMLNode(name: "tablePart", attributes: [("r:id", rid)], selfClosing: true))
        tableParts.setAttribute("count", "\(tableParts.childElements(localName: "tablePart").count)")
        package.setXML(tree, for: sheet.path)
        return "已在 \(sheet.name)!\(range) 创建表格「\(tableName)」"
    }

    private mutating func deleteTableObject(_ args: OperationArguments) throws -> String {
        let sheet = try resolveSheet(args)
        let index = try args.requiredInt("table")
        let tree = try loadSheet(sheet)
        let root = try worksheetRoot(tree)
        guard let tableParts = root.firstChild(localName: "tableParts") else {
            throw SandWorkError.documentFormatError("当前工作表没有表格对象")
        }
        let parts = tableParts.childElements(localName: "tablePart")
        guard index >= 1, index <= parts.count else {
            throw SandWorkError.documentFormatError("表格对象索引 \(index) 超出范围（共 \(parts.count) 个）")
        }
        let partNode = parts[index - 1]
        if let rid = partNode.attribute("r:id"), let rel = package.relationships(for: sheet.path).first(where: { $0.id == rid }) {
            let target = OOXMLPackage.resolveTarget(rel.target, relativeTo: sheet.path)
            package.remove(target)
            package.removeRelationship(from: sheet.path, id: rid)
        }
        tableParts.removeChild(partNode)
        tableParts.setAttribute("count", "\(tableParts.childElements(localName: "tablePart").count)")
        package.setXML(tree, for: sheet.path)
        return "已删除 \(sheet.name) 第 \(index) 个表格对象"
    }

    private func nextTableIndex() -> Int {
        var maxIndex = 0
        for name in package.names {
            if name.hasPrefix("xl/tables/table"), name.hasSuffix(".xml") {
                let digits = name.replacingOccurrences(of: "xl/tables/table", with: "").replacingOccurrences(of: ".xml", with: "")
                if let value = Int(digits) { maxIndex = max(maxIndex, value) }
            }
        }
        return maxIndex + 1
    }

    // MARK: - Reference helpers

    private func parseReference(_ ref: String) throws -> (col: Int, row: Int) {
        var letters = ""
        var digits = ""
        for ch in ref {
            if ch.isLetter { letters.append(ch) }
            else if ch.isNumber { digits.append(ch) }
        }
        guard !letters.isEmpty, !digits.isEmpty, let row = Int(digits), row >= 1 else {
            throw SandWorkError.documentFormatError("无效的单元格引用：\(ref)")
        }
        var col = 0
        for ch in letters.uppercased().unicodeScalars {
            guard ch.value >= 65, ch.value <= 90 else {
                throw SandWorkError.documentFormatError("无效的单元格引用：\(ref)")
            }
            col = col * 26 + Int(ch.value - 64)
        }
        return (col, row)
    }

    private func parseRange(_ range: String) throws -> (minCol: Int, minRow: Int, maxCol: Int, maxRow: Int) {
        let parts = range.split(separator: ":").map(String.init)
        if parts.count == 1 {
            let (c, r) = try parseReference(parts[0])
            return (c, r, c, r)
        }
        guard parts.count == 2 else { throw SandWorkError.documentFormatError("无效的区域引用：\(range)") }
        let (c1, r1) = try parseReference(parts[0])
        let (c2, r2) = try parseReference(parts[1])
        return (min(c1, c2), min(r1, r2), max(c1, c2), max(r1, r2))
    }

    private func cellColumnIndex(_ ref: String) -> Int {
        (try? parseReference(ref).col) ?? 0
    }

    private func columnName(for index: Int) -> String {
        var value = max(1, index)
        var result = ""
        while value > 0 {
            let remainder = (value - 1) % 26
            result = String(UnicodeScalar(65 + remainder)!) + result
            value = (value - 1) / 26
        }
        return result
    }

    private func makeCellNode(ref: String, value: String, style: String?) -> XMLNode {
        let cell: XMLNode
        if Double(value) != nil && !isBooleanLiteral(value) {
            cell = XMLNode(name: "c", attributes: [("r", ref)])
            cell.append(XMLNode(name: "v", text: value))
        } else if isBooleanLiteral(value) {
            cell = XMLNode(name: "c", attributes: [("r", ref), ("t", "b")])
            cell.append(XMLNode(name: "v", text: value.uppercased() == "TRUE" ? "1" : "0"))
        } else {
            cell = XMLNode(name: "c", attributes: [("r", ref), ("t", "inlineStr")])
            let isNode = XMLNode(name: "is")
            let t = XMLNode(name: "t", text: value)
            t.setAttribute("xml:space", "preserve")
            isNode.append(t)
            cell.append(isNode)
        }
        if let style { cell.setAttribute("s", style) }
        return cell
    }
}

// MARK: - Styles

struct XlsxStyleManager {
    var tree: XMLTree
    private var root: XMLNode

    init(tree: XMLTree) {
        self.tree = tree
        self.root = tree.root ?? XMLNode(name: "styleSheet")
    }

    mutating func styleIndex(baseStyleIndex: String?, args: OperationArguments, package: inout OOXMLPackage) throws -> String {
        guard let root = tree.root else { return baseStyleIndex ?? "0" }
        let cellXfs = ensureChild("cellXfs", in: root)
        let existingIndex = Int(baseStyleIndex ?? "") ?? 0
        let xfs = cellXfs.childElements(localName: "xf")
        let baseXF = xfs.indices.contains(existingIndex) ? xfs[existingIndex].deepCopy() : XMLNode(name: "xf", attributes: [("numFmtId", "0"), ("fontId", "0"), ("fillId", "0"), ("borderId", "0"), ("xfId", "0")])
        _ = package

        let fontKeys = ["bold", "italic", "font_size", "font_color", "font_name"]
        if fontKeys.contains(where: { args.raw[$0] != nil }) {
            let fonts = ensureChild("fonts", in: root)
            let fontList = fonts.childElements(localName: "font")
            let currentFontID = Int(baseXF.attribute("fontId") ?? "0") ?? 0
            let font = fontList.indices.contains(currentFontID) ? fontList[currentFontID].deepCopy() : XMLNode(name: "font")
            if let bold = args.raw["bold"] as? Bool {
                font.removeAllChildren(localName: "b")
                if bold { font.append(XMLNode(name: "b", selfClosing: true)) }
            }
            if let italic = args.raw["italic"] as? Bool {
                font.removeAllChildren(localName: "i")
                if italic { font.append(XMLNode(name: "i", selfClosing: true)) }
            }
            if let size = args.double("font_size") {
                font.removeAllChildren(localName: "sz")
                font.append(XMLNode(name: "sz", attributes: [("val", "\(size)")], selfClosing: true))
            }
            if let color = args.string("font_color") {
                font.removeAllChildren(localName: "color")
                font.append(XMLNode(name: "color", attributes: [("rgb", argb(color))], selfClosing: true))
            }
            if let fontName = args.string("font_name") {
                font.removeAllChildren(localName: "name")
                font.append(XMLNode(name: "name", attributes: [("val", fontName)], selfClosing: true))
            }
            fonts.append(font)
            fonts.setAttribute("count", "\(fonts.childElements(localName: "font").count)")
            baseXF.setAttribute("fontId", "\(fonts.childElements(localName: "font").count - 1)")
            baseXF.setAttribute("applyFont", "1")
        }

        if let fill = args.string("fill_color") {
            let fills = ensureChild("fills", in: root)
            let fillNode = XMLNode(name: "fill")
            if fill.lowercased() == "none" {
                fillNode.append(XMLNode(name: "patternFill", attributes: [("patternType", "none")], selfClosing: true))
            } else {
                let pattern = XMLNode(name: "patternFill", attributes: [("patternType", "solid")])
                pattern.append(XMLNode(name: "fgColor", attributes: [("rgb", argb(fill))], selfClosing: true))
                pattern.append(XMLNode(name: "bgColor", attributes: [("indexed", "64")], selfClosing: true))
                fillNode.append(pattern)
            }
            fills.append(fillNode)
            fills.setAttribute("count", "\(fills.childElements(localName: "fill").count)")
            baseXF.setAttribute("fillId", "\(fills.childElements(localName: "fill").count - 1)")
            baseXF.setAttribute("applyFill", "1")
        }

        if let numberFormat = args.string("number_format") ?? (args.raw["number_format"].map { JSONOutput.scalar($0) }) {
            let numFmtID = try ensureNumberFormat(numberFormat, in: root)
            baseXF.setAttribute("numFmtId", "\(numFmtID)")
            baseXF.setAttribute("applyNumberFormat", "1")
        }

        let hasAlignment = args.string("horizontal") != nil || args.string("vertical") != nil || args.bool("wrap_text") || args.raw["alignment"] != nil
        if hasAlignment {
            let alignment = baseXF.firstChild(localName: "alignment")?.deepCopy() ?? XMLNode(name: "alignment")
            baseXF.removeAllChildren(localName: "alignment")
            if let horizontal = args.string("horizontal") { alignment.setAttribute("horizontal", horizontal) }
            if let vertical = args.string("vertical") { alignment.setAttribute("vertical", vertical) }
            if args.bool("wrap_text") { alignment.setAttribute("wrapText", "1") }
            baseXF.append(alignment)
            baseXF.setAttribute("applyAlignment", "1")
        }
        cellXfs.append(baseXF)
        cellXfs.setAttribute("count", "\(cellXfs.childElements(localName: "xf").count)")
        return "\(cellXfs.childElements(localName: "xf").count - 1)"
    }

    private mutating func ensureChild(_ name: String, in root: XMLNode) -> XMLNode {
        if let existing = root.firstChild(localName: name) { return existing }
        let node = XMLNode(name: name)
        let order = ["numFmts", "fonts", "fills", "borders", "cellStyleXfs", "cellXfs", "cellStyles", "dxfs", "tableStyles", "colors", "extLst"]
        if let nextIndex = order.firstIndex(of: name) {
            for later in order[(nextIndex + 1)...] {
                if let found = root.firstChild(localName: later), let idx = root.indexOfChild(found) {
                    root.insert(node, at: idx)
                    return node
                }
            }
        }
        root.append(node)
        return node
    }

    private mutating func ensureNumberFormat(_ format: String, in root: XMLNode) throws -> Int {
        if let intValue = Int(format) {
            return intValue
        }
        let numFmts = ensureChild("numFmts", in: root)
        for item in numFmts.childElements(localName: "numFmt") {
            if item.attribute("formatCode") == format, let id = Int(item.attribute("numFmtId") ?? "") {
                return id
            }
        }
        let existing = numFmts.childElements(localName: "numFmt").compactMap { Int($0.attribute("numFmtId") ?? "") }.max() ?? 163
        let newID = max(164, existing + 1)
        numFmts.append(XMLNode(name: "numFmt", attributes: [("numFmtId", "\(newID)"), ("formatCode", format)], selfClosing: true))
        numFmts.setAttribute("count", "\(numFmts.childElements(localName: "numFmt").count)")
        return newID
    }

    private func argb(_ color: String) -> String {
        var value = color.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "").uppercased()
        if value.count == 6 { value = "FF" + value }
        if value.count == 3 {
            let chars = Array(value)
            value = "FF" + chars.map { "\($0)\($0)" }.joined()
        }
        return value.count == 8 ? value : "FF000000"
    }
}

// MARK: - XLSX handler delegation

extension XlsxHandler {
    public func inspectStructured(from url: URL) throws -> String {
        try XlsxStructuredEditor(url: url).inspect()
    }

    public func applyStructured(operationsJSON: String, to url: URL) throws -> String {
        var editor = try XlsxStructuredEditor(url: url)
        return try editor.apply(operationsJSON: operationsJSON)
    }
}