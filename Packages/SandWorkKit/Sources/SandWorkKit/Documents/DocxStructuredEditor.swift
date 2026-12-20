import Foundation

/// Structured DOCX editor operating directly on the WordprocessingML package.
/// Unknown parts and unknown elements are preserved verbatim.
struct DocxStructuredEditor {
    let url: URL
    var package: OOXMLPackage
    var tree: XMLTree
    var root: XMLNode
    var body: XMLNode

    init(url: URL) throws {
        self.url = url
        var package = try OOXMLPackage(url: url)
        guard let xml = package.string(for: "word/document.xml") else {
            throw SandWorkError.documentFormatError("缺少 word/document.xml")
        }
        let tree = try XMLTree.parse(xml)
        guard let root = tree.root, let body = root.firstChild(localName: "body") else {
            throw SandWorkError.documentFormatError("word/document.xml 缺少 w:body")
        }
        self.package = package
        self.tree = tree
        self.root = root
        self.body = body
    }

    mutating func save() throws {
        package.setXML(tree, for: "word/document.xml")
        try package.write(to: url)
    }

    // MARK: - Inspection

    func inspect() -> String {
        var paragraphs: [[String: Any]] = []
        for (offset, p) in paragraphNodes().enumerated() {
            var item: [String: Any] = [
                "index": offset + 1,
                "text": DocxStructuredEditor.truncated(DocxStructuredEditor.paragraphText(p), 600)
            ]
            if let style = DocxStructuredEditor.paragraphStyle(p) { item["style"] = style }
            if !p.descendants(localName: "drawing").isEmpty { item["has_drawing"] = true }
            paragraphs.append(item)
        }

        var tables: [[String: Any]] = []
        for (offset, tbl) in tableNodes().enumerated() {
            let rows = DocxStructuredEditor.rowNodes(tbl)
            let cells = rows.map { row in
                DocxStructuredEditor.cellNodes(row).map { DocxStructuredEditor.cellText($0) }
            }
            tables.append([
                "index": offset + 1,
                "rows": rows.count,
                "cols": cells.map(\.count).max() ?? 0,
                "cells": cells
            ])
        }

        var images: [[String: Any]] = []
        let rels = package.relationships(for: "word/document.xml")
        for (offset, blip) in DocxStructuredEditor.contentBlips(in: root).enumerated() {
            guard let rid = blip.attribute("r:embed") ?? blip.attribute("r:link") else { continue }
            let target = rels.first { $0.id == rid }?.target ?? ""
            var item: [String: Any] = ["index": offset + 1, "relationship": rid, "target": target]
            if let paragraphIndex = DocxStructuredEditor.bodyParagraphIndex(of: blip, body: body) {
                item["paragraph"] = paragraphIndex
            }
            if let inline = DocxStructuredEditor.nearestAncestor(of: blip, localName: "inline", in: root) ?? DocxStructuredEditor.nearestAncestor(of: blip, localName: "anchor", in: root),
               let extent = inline.firstDescendant(localName: "extent"),
               let cx = extent.attribute("cx").flatMap(Int.init),
               let cy = extent.attribute("cy").flatMap(Int.init) {
                item["width_pt"] = (Double(cx) / 12700.0 * 10).rounded() / 10
                item["height_pt"] = (Double(cy) / 12700.0 * 10).rounded() / 10
            }
            images.append(item)
        }

        var charts: [[String: Any]] = []
        let chartRefs = DocxStructuredEditor.chartReferences(in: root)
        for (offset, ref) in chartRefs.enumerated() {
            var item: [String: Any] = ["index": offset + 1]
            if let paragraphIndex = DocxStructuredEditor.bodyParagraphIndex(of: ref.node, body: body) {
                item["paragraph"] = paragraphIndex
            }
            if let rid = ref.relationshipID,
               let rel = rels.first(where: { $0.id == rid }) {
                let part = OOXMLPackage.resolveTarget(rel.target, relativeTo: "word/document.xml")
                if let xml = package.string(for: part), let chartTree = try? XMLTree.parse(xml) {
                    for (key, value) in ChartSupport.inspect(tree: chartTree) {
                        item[key] = value
                    }
                }
            }
            charts.append(item)
        }

        var smartArts: [[String: Any]] = []
        for (offset, relIds) in root.descendants(localName: "relIds").enumerated() {
            var item: [String: Any] = ["index": offset + 1]
            if let paragraphIndex = DocxStructuredEditor.bodyParagraphIndex(of: relIds, body: body) {
                item["paragraph"] = paragraphIndex
            }
            if let dm = relIds.attribute("r:dm"),
               let rel = rels.first(where: { $0.id == dm }) {
                let part = OOXMLPackage.resolveTarget(rel.target, relativeTo: "word/document.xml")
                if let xml = package.string(for: part), let dataTree = try? XMLTree.parse(xml) {
                    item["nodes"] = SmartArtSupport.nodeTexts(in: dataTree)
                }
            }
            smartArts.append(item)
        }

        var formulas: [[String: Any]] = []
        for (offset, math) in DocxStructuredEditor.formulaUnits(in: root).enumerated() {
            var item: [String: Any] = ["index": offset + 1, "text": math.textContent]
            if let paragraphIndex = DocxStructuredEditor.bodyParagraphIndex(of: math, body: body) {
                item["paragraph"] = paragraphIndex
            }
            formulas.append(item)
        }

        var result: [String: Any] = [
            "format": "docx",
            "paragraph_count": paragraphs.count,
            "table_count": tables.count,
            "paragraphs": paragraphs,
            "tables": tables,
            "images": images,
            "charts": charts,
            "smartart": smartArts,
            "formulas": formulas
        ]
        let headers = headerFooterTexts(kind: "header")
        let footers = headerFooterTexts(kind: "footer")
        if !headers.isEmpty { result["headers"] = headers }
        if !footers.isEmpty { result["footers"] = footers }
        return JSONOutput.string(result)
    }

    // MARK: - Apply operations

    mutating func apply(operationsJSON: String) throws -> String {
        let operations = try StructuredOperations.parse(operationsJSON)
        var messages: [String] = []
        for args in operations {
            let message = try applyOne(args)
            messages.append(message)
        }
        try save()
        return messages.isEmpty ? "未执行任何操作" : messages.joined(separator: "\n")
    }

    private mutating func applyOne(_ args: OperationArguments) throws -> String {
        switch args.op {
        case "docx_replace_text":
            return try replaceText(args)
        case "docx_set_paragraph_text":
            return try setParagraphText(args)
        case "docx_insert_paragraph":
            return try insertParagraph(args)
        case "docx_delete_paragraph":
            return try deleteParagraph(args)
        case "docx_format_paragraph":
            return try formatParagraph(args)
        case "docx_create_table":
            return try createTable(args)
        case "docx_set_cell":
            return try setCell(args)
        case "docx_insert_row":
            return try insertRow(args)
        case "docx_delete_row":
            return try deleteRow(args)
        case "docx_insert_column":
            return try insertColumn(args)
        case "docx_delete_column":
            return try deleteColumn(args)
        case "docx_merge_cells":
            return try mergeCells(args)
        case "docx_unmerge_cells", "docx_split_cell":
            return try unmergeCells(args)
        case "docx_delete_table":
            return try deleteTable(args)
        case "docx_insert_image":
            return try insertImage(args)
        case "docx_replace_image":
            return try replaceImage(args)
        case "docx_delete_image":
            return try deleteImage(args)
        case "docx_insert_formula":
            return try insertFormula(args)
        case "docx_update_formula":
            return try updateFormula(args)
        case "docx_delete_formula":
            return try deleteFormula(args)
        case "docx_create_chart":
            return try createChart(args)
        case "docx_update_chart":
            return try updateChart(args)
        case "docx_delete_chart":
            return try deleteChart(args)
        case "docx_create_smartart":
            return try createSmartArt(args)
        case "docx_update_smartart":
            return try updateSmartArt(args)
        case "docx_set_header":
            return try setHeaderFooter(args, kind: "header")
        case "docx_set_footer":
            return try setHeaderFooter(args, kind: "footer")
        case "docx_insert_page_break":
            return try insertPageBreak(args)
        case "docx_insert_section_break":
            return try insertSectionBreak(args)
        case "docx_clear_document":
            return try clearDocument()
        default:
            throw SandWorkError.documentFormatError("不支持的 DOCX 操作：\(args.op)")
        }
    }

    // MARK: - Basic block helpers

    func paragraphNodes() -> [XMLNode] {
        body.childElements(localName: "p")
    }

    func tableNodes() -> [XMLNode] {
        body.childElements(localName: "tbl")
    }

    func paragraphNode(index: Int) throws -> XMLNode {
        let nodes = paragraphNodes()
        guard index >= 1, index <= nodes.count else {
            throw SandWorkError.documentFormatError("段落索引 \(index) 超出范围（共 \(nodes.count) 个正文段落）")
        }
        return nodes[index - 1]
    }

    func tableNode(index: Int) throws -> XMLNode {
        let nodes = tableNodes()
        guard index >= 1, index <= nodes.count else {
            throw SandWorkError.documentFormatError("表格索引 \(index) 超出范围（共 \(nodes.count) 个表格）")
        }
        return nodes[index - 1]
    }

    mutating func insertBlock(_ node: XMLNode, afterParagraph: Int?) throws {
        if let afterParagraph {
            if afterParagraph == 0 {
                let insertIndex = body.children.firstIndex {
                    if case .element(let candidate) = $0 { return candidate.localName != "sectPr" }
                    return false
                } ?? body.children.count
                body.insert(node, at: insertIndex)
                return
            }
            let anchor = try paragraphNode(index: afterParagraph)
            guard let index = body.indexOfChild(anchor) else {
                throw SandWorkError.documentFormatError("无法定位段落 \(afterParagraph)")
            }
            body.insert(node, at: index + 1)
        } else {
            if let sectPr = body.childElements(localName: "sectPr").last, let index = body.indexOfChild(sectPr) {
                body.insert(node, at: index)
            } else {
                body.append(node)
            }
        }
    }

    mutating func ensureNumberingPart() throws -> (bullet: Int, number: Int) {
        let partName = "word/numbering.xml"
        var tree: XMLTree
        if let xml = package.string(for: partName), let parsed = try? XMLTree.parse(xml) {
            tree = parsed
        } else {
            tree = XMLTree(root: XMLNode(name: "w:numbering", attributes: [("xmlns:w", OOXMLNamespace.w)]))
        }
        guard let root = tree.root else {
            throw SandWorkError.documentFormatError("numbering.xml 无效")
        }
        func existingNum(forFormat format: String) -> Int? {
            let abstracts = root.childElements(localName: "abstractNum")
            var abstractIDByFormat: [Int: String] = [:]
            for abstract in abstracts {
                let id = Int(abstract.attribute("w:abstractNumId") ?? "") ?? -1
                if let lvl = abstract.firstChild(localName: "lvl"),
                   let fmt = lvl.firstChild(localName: "numFmt")?.attribute("w:val") {
                    abstractIDByFormat[id] = fmt
                }
            }
            for num in root.childElements(localName: "num") {
                if let absID = num.firstChild(localName: "abstractNumId")?.attribute("w:val").flatMap(Int.init),
                   abstractIDByFormat[absID] == format,
                   let numID = num.attribute("w:numId").flatMap(Int.init) {
                    return numID
                }
            }
            return nil
        }
        var bullet = existingNum(forFormat: "bullet")
        var number = existingNum(forFormat: "decimal")
        var nextAbstract = (root.childElements(localName: "abstractNum").compactMap { $0.attribute("w:abstractNumId").flatMap(Int.init) }.max() ?? -1) + 1
        var nextNum = (root.childElements(localName: "num").compactMap { $0.attribute("w:numId").flatMap(Int.init) }.max() ?? 0) + 1

        func makeAbstract(id: Int, format: String, text: String, font: String?) -> XMLNode {
            let abstract = XMLNode(name: "w:abstractNum", attributes: [("w:abstractNumId", "\(id)")])
            abstract.append(XMLNode(name: "w:multiLevelType", attributes: [("w:val", "hybridMultilevel")], selfClosing: true))
            let lvl = XMLNode(name: "w:lvl", attributes: [("w:ilvl", "0")])
            lvl.append(XMLNode(name: "w:start", attributes: [("w:val", "1")], selfClosing: true))
            lvl.append(XMLNode(name: "w:numFmt", attributes: [("w:val", format)], selfClosing: true))
            if let font {
                let rPr = XMLNode(name: "w:rPr")
                rPr.append(XMLNode(name: "w:rFonts", attributes: [("w:ascii", font), ("w:hAnsi", font), ("w:hint", "default")], selfClosing: true))
                lvl.append(rPr)
            }
            lvl.append(XMLNode(name: "w:lvlText", attributes: [("w:val", text)], selfClosing: true))
            lvl.append(XMLNode(name: "w:lvlJc", attributes: [("w:val", "left")], selfClosing: true))
            let pPr = XMLNode(name: "w:pPr")
            pPr.append(XMLNode(name: "w:ind", attributes: [("w:left", "720"), ("w:hanging", "360")], selfClosing: true))
            lvl.append(pPr)
            abstract.append(lvl)
            return abstract
        }

        if bullet == nil {
            let abstractID = nextAbstract; nextAbstract += 1
            root.append(makeAbstract(id: abstractID, format: "bullet", text: "•", font: "Symbol"))
            let num = XMLNode(name: "w:num", attributes: [("w:numId", "\(nextNum)")])
            num.append(XMLNode(name: "w:abstractNumId", attributes: [("w:val", "\(abstractID)")], selfClosing: true))
            root.append(num)
            bullet = nextNum; nextNum += 1
        }
        if number == nil {
            let abstractID = nextAbstract; nextAbstract += 1
            root.append(makeAbstract(id: abstractID, format: "decimal", text: "%1.", font: nil))
            let num = XMLNode(name: "w:num", attributes: [("w:numId", "\(nextNum)")])
            num.append(XMLNode(name: "w:abstractNumId", attributes: [("w:val", "\(abstractID)")], selfClosing: true))
            root.append(num)
            number = nextNum; nextNum += 1
        }

        // Place abstractNum before num elements as Word expects.
        let abstracts = root.childElements(localName: "abstractNum")
        let nums = root.childElements(localName: "num")
        let others = root.childElements.filter { $0.localName != "abstractNum" && $0.localName != "num" }
        root.children = []
        for node in others { root.append(node) }
        for node in abstracts { root.append(node) }
        for node in nums { root.append(node) }

        package.setXML(tree, for: partName)
        if !package.relationships(for: "word/document.xml").contains(where: { $0.type.hasSuffix("/numbering") }) {
            _ = try package.addRelationship(from: "word/document.xml",
                                            type: "http://schemas.openxmlformats.org/officeDocument/2006/relationships/numbering",
                                            target: "numbering.xml")
        }
        package.ensureOverrideContentType(partName: partName, contentType: "application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml")
        return (bullet ?? 1, number ?? 2)
    }

    // MARK: - Paragraphs

    private mutating func replaceText(_ args: OperationArguments) throws -> String {
        let old = try args.requiredString("old")
        let new = try args.requiredString("new")
        let all = args.bool("all")
        let xml = tree.serialized()
        let (updated, applied) = OOXMLParagraphEditor.replace(in: xml,
                                                              paragraphTag: "w:p",
                                                              textTag: "w:t",
                                                              replacements: [TextReplacement(oldText: old, newText: new, replaceAll: all)])
        guard applied > 0 else {
            return "未找到匹配文本，文件未修改"
        }
        let parsed = try XMLTree.parse(updated)
        guard let newRoot = parsed.root, let newBody = newRoot.firstChild(localName: "body") else {
            throw SandWorkError.documentFormatError("替换后 document.xml 无效")
        }
        tree = parsed
        root = newRoot
        body = newBody
        return "已替换 \(applied) 处文本"
    }

    private mutating func setParagraphText(_ args: OperationArguments) throws -> String {
        let index = try args.requiredInt("paragraph")
        let text = try args.requiredString("text")
        let p = try paragraphNode(index: index)
        DocxStructuredEditor.replaceParagraphText(p, with: text)
        return "已设置段落 \(index) 的文本"
    }

    private mutating func insertParagraph(_ args: OperationArguments) throws -> String {
        let text = try args.requiredString("text")
        let after = args.int("after_paragraph")
        let paragraph = try makeParagraphNode(text: text, args: args)
        try insertBlock(paragraph, afterParagraph: after)
        return "已插入段落"
    }

    private mutating func deleteParagraph(_ args: OperationArguments) throws -> String {
        let index = try args.requiredInt("paragraph")
        let p = try paragraphNode(index: index)
        body.removeChild(p)
        return "已删除段落 \(index)"
    }

    private mutating func formatParagraph(_ args: OperationArguments) throws -> String {
        let index = try args.requiredInt("paragraph")
        let p = try paragraphNode(index: index)
        try DocxStructuredEditor.applyParagraphFormatting(p, args: args)
        return "已设置段落 \(index) 的格式"
    }

    mutating func makeParagraphNode(text: String, args: OperationArguments) throws -> XMLNode {
        let p = XMLNode(name: "w:p")
        let pPr = XMLNode(name: "w:pPr")
        var directBold = false
        var directSize: Double?

        if let rawStyle = args.string("style"), !rawStyle.isEmpty {
            let mapped = DocxStructuredEditor.styleMapping(rawStyle)
            if let styleID = mapped.id {
                pPr.append(XMLNode(name: "w:pStyle", attributes: [("w:val", styleID)], selfClosing: true))
            }
            directBold = mapped.bold
            directSize = mapped.size
        }

        if let list = args.string("list")?.lowercased(), list == "bullet" || list == "number" || list == "numbered" {
            let ids = try ensureNumberingPart()
            let numPr = XMLNode(name: "w:numPr")
            numPr.append(XMLNode(name: "w:ilvl", attributes: [("w:val", "0")], selfClosing: true))
            numPr.append(XMLNode(name: "w:numId", attributes: [("w:val", "\(list == "bullet" ? ids.bullet : ids.number)")], selfClosing: true))
            pPr.append(numPr)
            pPr.append(XMLNode(name: "w:ind", attributes: [("w:left", "720"), ("w:hanging", "360")], selfClosing: true))
        }

        if let align = DocxStructuredEditor.alignmentValue(args.string("alignment") ?? args.string("align")) {
            pPr.append(XMLNode(name: "w:jc", attributes: [("w:val", align)], selfClosing: true))
        }
        if args.raw.keys.contains("indent_left") || args.raw.keys.contains("first_line_indent") {
            var attrs: [(String, String)] = []
            if let left = args.double("indent_left") { attrs.append(("w:left", "\(Int((left * 20).rounded()))")) }
            if let first = args.double("first_line_indent") { attrs.append(("w:firstLine", "\(Int((first * 20).rounded()))")) }
            if !attrs.isEmpty {
                pPr.append(XMLNode(name: "w:ind", attributes: attrs, selfClosing: true))
            }
        }
        if args.raw.keys.contains("space_before") || args.raw.keys.contains("space_after") || args.raw.keys.contains("line_spacing") {
            var attrs: [(String, String)] = []
            if let before = args.double("space_before") { attrs.append(("w:before", "\(Int((before * 20).rounded()))")) }
            if let after = args.double("space_after") { attrs.append(("w:after", "\(Int((after * 20).rounded()))")) }
            if let spacing = args.double("line_spacing"), spacing > 0 { attrs.append(("w:line", "\(Int((spacing * 240).rounded()))")); attrs.append(("w:lineRule", "auto")) }
            if !attrs.isEmpty {
                pPr.append(XMLNode(name: "w:spacing", attributes: attrs, selfClosing: true))
            }
        }
        if !pPr.children.isEmpty { p.append(pPr) }

        let rPr = XMLNode(name: "w:rPr")
        if args.raw.keys.contains("bold") { DocxStructuredEditor.setToggle(rPr, name: "w:b", enabled: args.bool("bold")) }
        else if directBold { DocxStructuredEditor.setToggle(rPr, name: "w:b", enabled: true) }
        if args.raw.keys.contains("italic") { DocxStructuredEditor.setToggle(rPr, name: "w:i", enabled: args.bool("italic")) }
        if args.raw.keys.contains("underline") { DocxStructuredEditor.setUnderline(rPr, enabled: args.bool("underline")) }
        if let color = args.string("color") { DocxStructuredEditor.setColor(rPr, hex: color) }
        if let name = args.string("font_name") ?? args.string("font") {
            rPr.removeAllChildren(localName: "rFonts")
            rPr.append(XMLNode(name: "w:rFonts", attributes: [("w:ascii", name), ("w:hAnsi", name), ("w:eastAsia", name)], selfClosing: true))
        }
        if let size = args.double("font_size") ?? directSize {
            DocxStructuredEditor.setFontSize(rPr, points: size)
        }
        if let highlight = args.string("highlight") { DocxStructuredEditor.setHighlight(rPr, value: highlight) }

        let lines = text.components(separatedBy: "\n")
        for (lineIndex, line) in lines.enumerated() {
            let run = XMLNode(name: "w:r")
            if !rPr.children.isEmpty { run.append(rPr.deepCopy()) }
            if lineIndex > 0 {
                run.append(XMLNode(name: "w:br", selfClosing: true))
            }
            let t = XMLNode(name: "w:t", text: line)
            t.setAttribute("xml:space", "preserve")
            run.append(t)
            p.append(run)
        }
        if p.childElements(localName: "r").isEmpty {
            let run = XMLNode(name: "w:r")
            if !rPr.children.isEmpty { run.append(rPr.deepCopy()) }
            let t = XMLNode(name: "w:t", text: "")
            t.setAttribute("xml:space", "preserve")
            run.append(t)
            p.append(run)
        }
        return p
    }

    // MARK: - Formatting helpers

    static func styleMapping(_ raw: String) -> (id: String?, bold: Bool, size: Double?) {
        let lower = raw.lowercased().replacingOccurrences(of: " ", with: "")
        switch lower {
        case "标题", "title": return ("Title", true, 26)
        case "副标题", "subtitle": return ("Subtitle", false, 16)
        case "标题1", "heading1", "h1": return ("Heading1", true, 22)
        case "标题2", "heading2", "h2": return ("Heading2", true, 18)
        case "标题3", "heading3", "h3": return ("Heading3", true, 16)
        case "标题4", "heading4", "h4": return ("Heading4", true, 15)
        case "标题5", "heading5", "h5": return ("Heading5", true, 14)
        case "标题6", "heading6", "h6": return ("Heading6", true, 13)
        case "正文", "normal", "body", "": return (nil, false, nil)
        default:
            // Pass through custom style IDs verbatim (e.g. "Heading1" or "ListParagraph").
            return (raw, false, nil)
        }
    }

    static func alignmentValue(_ raw: String?) -> String? {
        guard let raw = raw?.lowercased() else { return nil }
        switch raw {
        case "left", "左", "左对齐": return "left"
        case "center", "centre", "居中", "中": return "center"
        case "right", "右", "右对齐": return "right"
        case "justify", "both", "两端对齐": return "both"
        default: return nil
        }
    }

    static func setToggle(_ rPr: XMLNode, name: String, enabled: Bool) {
        rPr.removeAllChildren(localName: name)
        if enabled {
            rPr.append(XMLNode(name: name, selfClosing: true))
        }
    }

    static func setUnderline(_ rPr: XMLNode, enabled: Bool, value: String = "single") {
        rPr.removeAllChildren(localName: "w:u")
        if enabled {
            rPr.append(XMLNode(name: "w:u", attributes: [("w:val", value)], selfClosing: true))
        }
    }

    static func setColor(_ rPr: XMLNode, hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")).uppercased()
        rPr.removeAllChildren(localName: "w:color")
        rPr.append(XMLNode(name: "w:color", attributes: [("w:val", cleaned)], selfClosing: true))
    }

    static func setFontSize(_ rPr: XMLNode, points: Double) {
        let halfPoints = max(1, Int((points * 2).rounded()))
        rPr.removeAllChildren(localName: "w:sz")
        rPr.removeAllChildren(localName: "w:szCs")
        rPr.append(XMLNode(name: "w:sz", attributes: [("w:val", "\(halfPoints)")], selfClosing: true))
        rPr.append(XMLNode(name: "w:szCs", attributes: [("w:val", "\(halfPoints)")], selfClosing: true))
    }

    static func setHighlight(_ rPr: XMLNode, value: String) {
        rPr.removeAllChildren(localName: "w:highlight")
        rPr.append(XMLNode(name: "w:highlight", attributes: [("w:val", value)], selfClosing: true))
    }

    static func runProperties(for run: XMLNode) -> XMLNode {
        if let existing = run.firstChild(localName: "rPr") { return existing }
        let rPr = XMLNode(name: "w:rPr")
        run.insert(rPr, at: 0)
        return rPr
    }

    static func paragraphProperties(for paragraph: XMLNode) -> XMLNode {
        if let existing = paragraph.firstChild(localName: "pPr") { return existing }
        let pPr = XMLNode(name: "w:pPr")
        paragraph.insert(pPr, at: 0)
        return pPr
    }

    static func applyRunFormatting(_ run: XMLNode, args: OperationArguments) {
        let rPr = runProperties(for: run)
        if args.raw.keys.contains("bold") { DocxStructuredEditor.setToggle(rPr, name: "w:b", enabled: args.bool("bold")) }
        if args.raw.keys.contains("italic") { DocxStructuredEditor.setToggle(rPr, name: "w:i", enabled: args.bool("italic")) }
        if args.raw.keys.contains("underline") { DocxStructuredEditor.setUnderline(rPr, enabled: args.bool("underline")) }
        if let color = args.string("color") { DocxStructuredEditor.setColor(rPr, hex: color) }
        if let name = args.string("font_name") ?? args.string("font") {
            rPr.removeAllChildren(localName: "rFonts")
            rPr.append(XMLNode(name: "w:rFonts", attributes: [("w:ascii", name), ("w:hAnsi", name), ("w:eastAsia", name)], selfClosing: true))
        }
        if let size = args.double("font_size") { DocxStructuredEditor.setFontSize(rPr, points: size) }
        if let highlight = args.string("highlight") { DocxStructuredEditor.setHighlight(rPr, value: highlight) }
    }

    static func applyParagraphFormatting(_ paragraph: XMLNode, args: OperationArguments) throws {
        let pPr = paragraphProperties(for: paragraph)
        if let rawStyle = args.string("style") {
            let mapped = styleMapping(rawStyle)
            pPr.removeAllChildren(localName: "pStyle")
            if let id = mapped.id {
                pPr.append(XMLNode(name: "w:pStyle", attributes: [("w:val", id)], selfClosing: true))
            }
        }
        if let align = alignmentValue(args.string("alignment") ?? args.string("align")) {
            pPr.removeAllChildren(localName: "jc")
            pPr.append(XMLNode(name: "w:jc", attributes: [("w:val", align)], selfClosing: true))
        }
        if args.raw.keys.contains("space_before") || args.raw.keys.contains("space_after") || args.raw.keys.contains("line_spacing") {
            let spacing: XMLNode
            if let existing = pPr.firstChild(localName: "spacing") {
                spacing = existing
            } else {
                spacing = XMLNode(name: "w:spacing", selfClosing: true)
                pPr.append(spacing)
            }
            if let before = args.double("space_before") { spacing.setAttribute("w:before", "\(Int((before * 20).rounded()))") }
            if let after = args.double("space_after") { spacing.setAttribute("w:after", "\(Int((after * 20).rounded()))") }
            if let line = args.double("line_spacing"), line > 0 {
                spacing.setAttribute("w:line", "\(Int((line * 240).rounded()))")
                spacing.setAttribute("w:lineRule", "auto")
            }
        }
        if args.raw.keys.contains("indent_left") || args.raw.keys.contains("first_line_indent") {
            let indent: XMLNode
            if let existing = pPr.firstChild(localName: "ind") {
                indent = existing
            } else {
                indent = XMLNode(name: "w:ind", selfClosing: true)
                pPr.append(indent)
            }
            if let left = args.double("indent_left") { indent.setAttribute("w:left", "\(Int((left * 20).rounded()))") }
            if let first = args.double("first_line_indent") { indent.setAttribute("w:firstLine", "\(Int((first * 20).rounded()))") }
        }
        let runs = paragraph.descendants(localName: "r")
        for run in runs {
            applyRunFormatting(run, args: args)
        }
    }

    static func replaceParagraphText(_ paragraph: XMLNode, with text: String) {
        let pPr = paragraph.firstChild(localName: "pPr")?.deepCopy()
        let firstRPr = paragraph.descendants(localName: "r").first?.firstChild(localName: "rPr")?.deepCopy()
        paragraph.children = []
        if let pPr { paragraph.append(pPr) }
        let lines = text.components(separatedBy: "\n")
        for (offset, line) in lines.enumerated() {
            let run = XMLNode(name: "w:r")
            if let firstRPr { run.append(firstRPr.deepCopy()) }
            if offset > 0 { run.append(XMLNode(name: "w:br", selfClosing: true)) }
            let t = XMLNode(name: "w:t", text: line)
            t.setAttribute("xml:space", "preserve")
            run.append(t)
            paragraph.append(run)
        }
        if lines.isEmpty {
            let run = XMLNode(name: "w:r")
            if let firstRPr { run.append(firstRPr.deepCopy()) }
            let t = XMLNode(name: "w:t", text: "")
            t.setAttribute("xml:space", "preserve")
            run.append(t)
            paragraph.append(run)
        }
        paragraph.selfClosing = false
    }


    // MARK: - Tables

    private mutating func createTable(_ args: OperationArguments) throws -> String {
        guard let rows = args.stringMatrix("rows"), !rows.isEmpty else {
            throw SandWorkError.documentFormatError("docx_create_table 需要 rows（二维字符串数组）")
        }
        let header = args.bool("header", default: true)
        let table = DocxStructuredEditor.makeTableNode(rows: rows, header: header)
        try insertBlock(table, afterParagraph: args.int("after_paragraph"))
        return "已创建 \(rows.count) 行 × \(rows.map(\.count).max() ?? 0) 列的表格"
    }

    private mutating func setCell(_ args: OperationArguments) throws -> String {
        let table = try tableNode(index: try args.requiredInt("table"))
        let row = try args.requiredInt("row")
        let col = try args.requiredInt("column")
        let cell = try DocxStructuredEditor.cell(table: table, row: row, column: col)
        DocxStructuredEditor.setCellText(cell, text: try args.requiredString("text"))
        return "已设置表格 \(args.int("table") ?? 1) 第 \(row) 行第 \(col) 列"
    }

    private mutating func insertRow(_ args: OperationArguments) throws -> String {
        let tableIndex = try args.requiredInt("table")
        let table = try tableNode(index: tableIndex)
        let rows = DocxStructuredEditor.rowNodes(table)
        guard !rows.isEmpty else { throw SandWorkError.documentFormatError("表格为空，无法插入行") }
        let afterRow = args.int("after_row") ?? rows.count
        let referenceIndex = max(0, min(rows.count - 1, (afterRow == 0 ? 0 : afterRow - 1)))
        let reference = rows[referenceIndex]
        let newRow = reference.deepCopy()
        let values = args.stringArray("values")
        let cells = DocxStructuredEditor.cellNodes(newRow)
        for (index, cell) in cells.enumerated() {
            let value = values?.element(at: index) ?? ""
            DocxStructuredEditor.setCellText(cell, text: value)
            cell.removeDescendants(localName: "gridSpan")
            cell.removeDescendants(localName: "vMerge")
        }
        if afterRow == 0, let firstIndex = table.indexOfChild(reference) {
            table.insert(newRow, at: firstIndex)
        } else if let referenceIndexInChildren = table.indexOfChild(reference) {
            table.insert(newRow, at: referenceIndexInChildren + 1)
        } else {
            table.append(newRow)
        }
        return "已在表格 \(tableIndex) 第 \(afterRow) 行后插入一行"
    }

    private mutating func deleteRow(_ args: OperationArguments) throws -> String {
        let table = try tableNode(index: try args.requiredInt("table"))
        let row = try args.requiredInt("row")
        let rows = DocxStructuredEditor.rowNodes(table)
        guard row >= 1, row <= rows.count else {
            throw SandWorkError.documentFormatError("行索引 \(row) 超出范围（共 \(rows.count) 行）")
        }
        table.removeChild(rows[row - 1])
        return "已删除表格第 \(row) 行"
    }

    private mutating func insertColumn(_ args: OperationArguments) throws -> String {
        let tableIndex = try args.requiredInt("table")
        let table = try tableNode(index: tableIndex)
        let rows = DocxStructuredEditor.rowNodes(table)
        guard !rows.isEmpty else { throw SandWorkError.documentFormatError("表格为空，无法插入列") }
        let afterColumn = args.int("after_column") ?? (rows.map { DocxStructuredEditor.cellNodes($0).count }.max() ?? 0)
        let values = args.stringArray("values")

        for (rowOffset, row) in rows.enumerated() {
            let cells = DocxStructuredEditor.cellNodes(row)
            guard !cells.isEmpty else { continue }
            let referenceIndex = afterColumn == 0 ? 0 : min(cells.count - 1, max(0, afterColumn - 1))
            let reference = cells[referenceIndex]
            let newCell = reference.deepCopy()
            newCell.removeDescendants(localName: "gridSpan")
            newCell.removeDescendants(localName: "vMerge")
            DocxStructuredEditor.setCellText(newCell, text: values?.element(at: rowOffset) ?? "")
            guard let childIndex = row.indexOfChild(reference) else { continue }
            if afterColumn == 0 {
                row.insert(newCell, at: childIndex)
            } else {
                row.insert(newCell, at: childIndex + 1)
            }
        }

        let grid = table.firstChild(localName: "tblGrid")
        let gridColumns = grid?.childElements(localName: "gridCol") ?? []
        let newWidth = gridColumns.first?.attribute("w:w") ?? "\(max(600, 9000 / max(1, (rows.first.map { DocxStructuredEditor.cellNodes($0).count } ?? 1))))"
        if let grid {
            let insertIndex = afterColumn == 0 ? 0 : min(gridColumns.count, afterColumn)
            // Insert into the XML children while keeping non-element nodes.
            let elementIndex: Int
            if insertIndex >= gridColumns.count, let last = gridColumns.last, let lastChildIndex = grid.indexOfChild(last) {
                elementIndex = lastChildIndex + 1
            } else if insertIndex < gridColumns.count, let target = gridColumns.element(at: insertIndex), let targetIndex = grid.indexOfChild(target) {
                elementIndex = targetIndex
            } else {
                elementIndex = grid.children.count
            }
            grid.insert(XMLNode(name: "w:gridCol", attributes: [("w:w", newWidth)], selfClosing: true), at: elementIndex)
        }
        return "已在表格 \(tableIndex) 第 \(afterColumn) 列后插入一列"
    }

    private mutating func deleteColumn(_ args: OperationArguments) throws -> String {
        let table = try tableNode(index: try args.requiredInt("table"))
        let column = try args.requiredInt("column")
        let rows = DocxStructuredEditor.rowNodes(table)
        for row in rows {
            let cells = DocxStructuredEditor.cellNodes(row)
            guard column >= 1, column <= cells.count else { continue }
            row.removeChild(cells[column - 1])
        }
        if let grid = table.firstChild(localName: "tblGrid") {
            let cols = grid.childElements(localName: "gridCol")
            if column >= 1, column <= cols.count {
                grid.removeChild(cols[column - 1])
            }
        }
        return "已删除表格第 \(column) 列"
    }

    private mutating func mergeCells(_ args: OperationArguments) throws -> String {
        let tableIndex = try args.requiredInt("table")
        let table = try tableNode(index: tableIndex)
        let rawR1 = try args.requiredInt("row1")
        let rawR2 = try args.requiredInt("row2")
        let rawC1 = try args.requiredInt("column1")
        let rawC2 = try args.requiredInt("column2")
        let r1 = min(rawR1, rawR2)
        let r2 = max(rawR1, rawR2)
        let c1 = min(rawC1, rawC2)
        let c2 = max(rawC1, rawC2)
        let rows = DocxStructuredEditor.rowNodes(table)
        guard r1 >= 1, r2 <= rows.count else {
            throw SandWorkError.documentFormatError("合并行范围超出表格范围")
        }
        let colspan = c2 - c1 + 1
        let rowspan = r2 - r1 + 1
        for rowNumber in r1...r2 {
            let row = rows[rowNumber - 1]
            let cells = DocxStructuredEditor.cellNodes(row)
            guard c1 >= 1, c2 <= cells.count else {
                throw SandWorkError.documentFormatError("合并列范围超出第 \(rowNumber) 行的列数")
            }
            let primary = cells[c1 - 1]
            DocxStructuredEditor.setCellSpan(primary, gridSpan: colspan)
            if rowspan > 1 {
                if rowNumber == r1 {
                    DocxStructuredEditor.setVerticalMerge(primary, value: "restart")
                } else {
                    DocxStructuredEditor.setVerticalMerge(primary, value: "continue")
                    DocxStructuredEditor.setCellText(primary, text: "")
                }
            }
            for offset in stride(from: c2 - 1, through: c1, by: -1) {
                row.removeChild(cells[offset])
            }
        }
        if let text = args.string("text"), !text.isEmpty {
            let primary = try DocxStructuredEditor.cell(table: table, row: r1, column: c1)
            DocxStructuredEditor.setCellText(primary, text: text)
        }
        return "已合并表格 \(args.int("table") ?? 1) 的第 \(r1)–\(r2) 行、第 \(c1)–\(c2) 列"
    }

    private mutating func unmergeCells(_ args: OperationArguments) throws -> String {
        let table = try tableNode(index: try args.requiredInt("table"))
        let rowNumber = try args.requiredInt("row")
        let columnNumber = try args.requiredInt("column")
        let rows = DocxStructuredEditor.rowNodes(table)
        guard rowNumber >= 1, rowNumber <= rows.count else { throw SandWorkError.documentFormatError("行索引超出范围") }
        let row = rows[rowNumber - 1]
        let cells = DocxStructuredEditor.cellNodes(row)
        guard columnNumber >= 1, columnNumber <= cells.count else { throw SandWorkError.documentFormatError("列索引超出范围") }
        let primary = cells[columnNumber - 1]
        let span = DocxStructuredEditor.gridSpan(of: primary)
        guard span > 1 else { throw SandWorkError.documentFormatError("该单元格没有横向合并") }
        DocxStructuredEditor.setCellSpan(primary, gridSpan: 1)
        let insertAfter = row.indexOfChild(primary) ?? (row.children.count - 1)
        for offset in 1..<span {
            let blank = XMLNode(name: "w:tc")
            let tcPr = XMLNode(name: "w:tcPr")
            if let width = primary.firstChild(localName: "tcPr")?.firstChild(localName: "tcW")?.attribute("w:w") {
                tcPr.append(XMLNode(name: "w:tcW", attributes: [("w:w", "\(max(1, (Int(width) ?? 1000) / span))"), ("w:type", "dxa")], selfClosing: true))
            }
            blank.append(tcPr)
            let p = XMLNode(name: "w:p")
            p.append(XMLNode(name: "w:r", children: [.element(XMLNode(name: "w:t", text: ""))]))
            blank.append(p)
            row.insert(blank, at: insertAfter + offset)
        }
        return "已拆分表格单元格（第 \(rowNumber) 行，第 \(columnNumber) 列）"
    }

    private mutating func deleteTable(_ args: OperationArguments) throws -> String {
        let index = try args.requiredInt("table")
        let table = try tableNode(index: index)
        body.removeChild(table)
        return "已删除表格 \(index)"
    }

    static func makeTableNode(rows: [[String]], header: Bool) -> XMLNode {
        let columnCount = max(1, rows.map(\.count).max() ?? 1)
        let totalWidth = 9000
        let columnWidth = max(400, totalWidth / columnCount)
        let table = XMLNode(name: "w:tbl")
        let tblPr = XMLNode(name: "w:tblPr")
        tblPr.append(XMLNode(name: "w:tblW", attributes: [("w:w", "\(totalWidth)"), ("w:type", "dxa")], selfClosing: true))
        let borders = XMLNode(name: "w:tblBorders")
        for edge in ["top", "left", "bottom", "right", "insideH", "insideV"] {
            borders.append(XMLNode(name: "w:\(edge)", attributes: [("w:val", "single"), ("w:sz", "4"), ("w:space", "0"), ("w:color", "auto")], selfClosing: true))
        }
        tblPr.append(borders)
        let look = XMLNode(name: "w:tblLook", attributes: [("w:val", "04A0"), ("w:firstRow", header ? "1" : "0"), ("w:lastRow", "0"), ("w:firstColumn", "0"), ("w:lastColumn", "0"), ("w:noHBand", "0"), ("w:noVBand", "1")], selfClosing: true)
        tblPr.append(look)
        table.append(tblPr)
        let grid = XMLNode(name: "w:tblGrid")
        for _ in 0..<columnCount {
            grid.append(XMLNode(name: "w:gridCol", attributes: [("w:w", "\(columnWidth)")], selfClosing: true))
        }
        table.append(grid)
        for (rowIndex, rowValues) in rows.enumerated() {
            let row = XMLNode(name: "w:tr")
            for column in 0..<columnCount {
                let value = rowValues.element(at: column) ?? ""
                // Word requires every row to have the same number of grid columns.
                let cell = makeCellNode(text: value, bold: header && rowIndex == 0, width: columnWidth)
                row.append(cell)
            }
            table.append(row)
        }
        return table
    }

    static func makeCellNode(text: String, bold: Bool, width: Int) -> XMLNode {
        let cell = XMLNode(name: "w:tc")
        let tcPr = XMLNode(name: "w:tcPr")
        tcPr.append(XMLNode(name: "w:tcW", attributes: [("w:w", "\(width)"), ("w:type", "dxa")], selfClosing: true))
        cell.append(tcPr)
        let lines = text.components(separatedBy: "\n")
        for line in lines {
            let p = XMLNode(name: "w:p")
            let run = XMLNode(name: "w:r")
            if bold {
                let rPr = XMLNode(name: "w:rPr")
                rPr.append(XMLNode(name: "w:b", selfClosing: true))
                run.append(rPr)
            }
            let t = XMLNode(name: "w:t", text: line)
            t.setAttribute("xml:space", "preserve")
            run.append(t)
            p.append(run)
            cell.append(p)
        }
        if lines.isEmpty {
            let p = XMLNode(name: "w:p")
            let run = XMLNode(name: "w:r")
            let t = XMLNode(name: "w:t", text: "")
            t.setAttribute("xml:space", "preserve")
            run.append(t)
            p.append(run)
            cell.append(p)
        }
        return cell
    }

    static func cell(table: XMLNode, row: Int, column: Int) throws -> XMLNode {
        let rows = rowNodes(table)
        guard row >= 1, row <= rows.count else {
            throw SandWorkError.documentFormatError("行索引 \(row) 超出范围（共 \(rows.count) 行）")
        }
        let cells = cellNodes(rows[row - 1])
        guard column >= 1, column <= cells.count else {
            throw SandWorkError.documentFormatError("列索引 \(column) 超出范围（第 \(row) 行共 \(cells.count) 列）")
        }
        return cells[column - 1]
    }

    static func setCellText(_ cell: XMLNode, text: String) {
        let tcPr = cell.firstChild(localName: "tcPr")?.deepCopy()
        cell.children = []
        if let tcPr { cell.append(tcPr) }
        let lines = text.components(separatedBy: "\n")
        for line in lines {
            let p = XMLNode(name: "w:p")
            let run = XMLNode(name: "w:r")
            let t = XMLNode(name: "w:t", text: line)
            t.setAttribute("xml:space", "preserve")
            run.append(t)
            p.append(run)
            cell.append(p)
        }
        if lines.isEmpty {
            let p = XMLNode(name: "w:p")
            p.append(XMLNode(name: "w:r", children: [.element(XMLNode(name: "w:t", text: ""))]))
            cell.append(p)
        }
        cell.selfClosing = false
    }

    static func gridSpan(of cell: XMLNode) -> Int {
        cell.firstChild(localName: "tcPr")?.firstChild(localName: "gridSpan")?.attribute("w:val").flatMap(Int.init) ?? 1
    }

    static func setCellSpan(_ cell: XMLNode, gridSpan: Int) {
        let tcPr = cell.firstChild(localName: "tcPr") ?? {
            let p = XMLNode(name: "w:tcPr")
            cell.insert(p, at: 0)
            return p
        }()
        tcPr.removeAllChildren(localName: "gridSpan")
        if gridSpan > 1 {
            tcPr.append(XMLNode(name: "w:gridSpan", attributes: [("w:val", "\(gridSpan)")], selfClosing: true))
        }
    }

    static func setVerticalMerge(_ cell: XMLNode, value: String) {
        let tcPr = cell.firstChild(localName: "tcPr") ?? {
            let p = XMLNode(name: "w:tcPr")
            cell.insert(p, at: 0)
            return p
        }()
        tcPr.removeAllChildren(localName: "vMerge")
        if value == "restart" {
            tcPr.append(XMLNode(name: "w:vMerge", attributes: [("w:val", "restart")], selfClosing: true))
        } else {
            tcPr.append(XMLNode(name: "w:vMerge", selfClosing: true))
        }
    }

    // MARK: - Images

    mutating func ensureRootNamespaces() {
        for (prefix, uri) in [("r", OOXMLNamespace.r), ("wp", OOXMLNamespace.wp), ("a", OOXMLNamespace.a),
                              ("pic", OOXMLNamespace.pic), ("c", OOXMLNamespace.c), ("dgm", OOXMLNamespace.dgm),
                              ("m", OOXMLNamespace.m)] {
            root.ensureNamespace(prefix: prefix, uri: uri)
        }
    }

    func nextDocPrID() -> Int {
        let ids = root.descendants(localName: "docPr").compactMap { $0.attribute("id").flatMap(Int.init) }
        return (ids.max() ?? 0) + 1
    }

    func makeInlinePictureXML(relationshipID: String, docPrID: Int, widthEMU: Int, heightEMU: Int, name: String) -> String {
        """
        <w:r><w:drawing><wp:inline distT="0" distB="0" distL="0" distR="0"><wp:extent cx="\(widthEMU)" cy="\(heightEMU)"/><wp:effectExtent l="0" t="0" r="0" b="0"/><wp:docPr id="\(docPrID)" name="图片 \(docPrID)"/><wp:cNvGraphicFramePr><a:graphicFrameLocks noChangeAspect="1"/></wp:cNvGraphicFramePr><a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:pic><pic:nvPicPr><pic:cNvPr id="\(docPrID)" name="\(XMLSupport.escape(name))"/><pic:cNvPicPr/></pic:nvPicPr><pic:blipFill><a:blip r:embed="\(relationshipID)"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill><pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="\(widthEMU)" cy="\(heightEMU)"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r>
        """
    }

    mutating func insertDrawingRun(_ runXML: String, afterParagraph: Int?) throws {
        ensureRootNamespaces()
        let wrapper = "<root xmlns:w=\"\(OOXMLNamespace.w)\" xmlns:r=\"\(OOXMLNamespace.r)\" xmlns:wp=\"\(OOXMLNamespace.wp)\" xmlns:a=\"\(OOXMLNamespace.a)\" xmlns:pic=\"\(OOXMLNamespace.pic)\" xmlns:c=\"\(OOXMLNamespace.c)\" xmlns:dgm=\"\(OOXMLNamespace.dgm)\" xmlns:m=\"\(OOXMLNamespace.m)\">\(runXML)</root>"
        let parsed = try XMLTree.parse(wrapper)
        guard let contentRoot = parsed.root, let run = contentRoot.childElements.first else {
            throw SandWorkError.documentFormatError("无法解析插入内容")
        }
        let paragraph = XMLNode(name: "w:p")
        paragraph.append(run)
        try insertBlock(paragraph, afterParagraph: afterParagraph)
    }

    private mutating func insertImage(_ args: OperationArguments) throws -> String {
        let source = try args.requiredString("source")
        let info = try ImageSupport.loadSource(named: source, beside: url)
        let mediaName = package.nextPartName(prefix: "word/media/image", suffix: ".\(info.ext)")
        package.setData(info.data, for: mediaName)
        package.ensureDefaultContentType(extension: info.ext, contentType: info.contentType)
        let basename = (mediaName as NSString).lastPathComponent
        let rid = try package.addRelationship(from: "word/document.xml", type: OOXMLNamespace.imageRel, target: "media/\(basename)")
        let size = info.resolvedSize(widthPoints: args.double("width"), heightPoints: args.double("height"))
        let cx = ImageSupport.emu(points: size.width)
        let cy = ImageSupport.emu(points: size.height)
        let runXML = makeInlinePictureXML(relationshipID: rid, docPrID: nextDocPrID(), widthEMU: cx, heightEMU: cy, name: source)
        try insertDrawingRun(runXML, afterParagraph: args.int("after_paragraph"))
        return "已插入图片 \(source)（\(Int(size.width))×\(Int(size.height)) pt）"
    }

    private mutating func replaceImage(_ args: OperationArguments) throws -> String {
        let index = try args.requiredInt("image")
        let blips = DocxStructuredEditor.contentBlips(in: root)
        guard index >= 1, index <= blips.count else {
            throw SandWorkError.documentFormatError("图片索引 \(index) 超出范围（共 \(blips.count) 张图片）")
        }
        let blip = blips[index - 1]
        guard let rid = blip.attribute("r:embed") ?? blip.attribute("r:link") else {
            throw SandWorkError.documentFormatError("图片缺少关系引用")
        }
        let source = try args.requiredString("source")
        let info = try ImageSupport.loadSource(named: source, beside: url)
        let mediaName = package.nextPartName(prefix: "word/media/image", suffix: ".\(info.ext)")
        package.setData(info.data, for: mediaName)
        package.ensureDefaultContentType(extension: info.ext, contentType: info.contentType)
        package.updateRelationshipTarget(from: "word/document.xml", id: rid, newTarget: "media/\((mediaName as NSString).lastPathComponent)")
        if let width = args.double("width"), let height = args.double("height") {
            if let inline = root.parent(of: blip).flatMap({ findAncestor(inlineOrAnchor: $0, in: root) }) ?? findAncestor(inlineOrAnchor: blip, in: root) {
                let cx = ImageSupport.emu(points: width)
                let cy = ImageSupport.emu(points: height)
                inline.firstDescendant(localName: "extent")?.setAttribute("cx", "\(cx)")
                inline.firstDescendant(localName: "extent")?.setAttribute("cy", "\(cy)")
                if let ext = inline.firstDescendant(localName: "ext") {
                    ext.setAttribute("cx", "\(cx)")
                    ext.setAttribute("cy", "\(cy)")
                }
            }
        }
        return "已替换图片 \(index)"
    }

    private func findAncestor(inlineOrAnchor node: XMLNode, in root: XMLNode) -> XMLNode? {
        var current: XMLNode? = node
        while let candidate = current {
            if candidate.localName == "inline" || candidate.localName == "anchor" { return candidate }
            current = root.parent(of: candidate)
        }
        return nil
    }

    private mutating func deleteImage(_ args: OperationArguments) throws -> String {
        let index = try args.requiredInt("image")
        let blips = DocxStructuredEditor.contentBlips(in: root)
        guard index >= 1, index <= blips.count else {
            throw SandWorkError.documentFormatError("图片索引 \(index) 超出范围（共 \(blips.count) 张图片）")
        }
        let blip = blips[index - 1]
        if !root.removeNearestAncestor(of: blip, where: { $0.localName == "r" }) {
            _ = root.removeNearestAncestor(of: blip, where: { $0.localName == "drawing" })
        }
        return "已删除图片 \(index)"
    }

    // MARK: - Formulas (OMML)

    func parseFormulaNode(_ omml: String) throws -> XMLNode {
        var xml = omml.trimmingCharacters(in: .whitespacesAndNewlines)
        if !xml.contains("<") {
            xml = "<m:oMath><m:r><m:t>\(XMLSupport.escape(omml))</m:t></m:r></m:oMath>"
        }
        let wrapped = "<root xmlns:m=\"\(OOXMLNamespace.m)\" xmlns:w=\"\(OOXMLNamespace.w)\">\(xml)</root>"
        let parsed = try XMLTree.parse(wrapped)
        guard let contentRoot = parsed.root,
              let formula = contentRoot.childElements.first(where: { $0.localName == "oMathPara" || $0.localName == "oMath" }) else {
            throw SandWorkError.documentFormatError("omml 必须包含 m:oMath 或 m:oMathPara 元素")
        }
        return formula
    }

    private mutating func insertFormula(_ args: OperationArguments) throws -> String {
        let omml = try args.requiredString("omml")
        let formula = try parseFormulaNode(omml)
        ensureRootNamespaces()
        let p = XMLNode(name: "w:p")
        p.append(formula)
        try insertBlock(p, afterParagraph: args.int("after_paragraph"))
        return "已插入公式"
    }

    private mutating func updateFormula(_ args: OperationArguments) throws -> String {
        let index = try args.requiredInt("formula")
        let units = DocxStructuredEditor.formulaUnits(in: root)
        guard index >= 1, index <= units.count else {
            throw SandWorkError.documentFormatError("公式索引 \(index) 超出范围（共 \(units.count) 个公式）")
        }
        let old = units[index - 1]
        guard let parent = root.parent(of: old) else { throw SandWorkError.documentFormatError("无法定位公式父节点") }
        let replacement = try parseFormulaNode(try args.requiredString("omml"))
        guard parent.replaceChild(old, with: replacement) else { throw SandWorkError.documentFormatError("无法替换公式") }
        ensureRootNamespaces()
        return "已更新公式 \(index)"
    }

    private mutating func deleteFormula(_ args: OperationArguments) throws -> String {
        let index = try args.requiredInt("formula")
        let units = DocxStructuredEditor.formulaUnits(in: root)
        guard index >= 1, index <= units.count else {
            throw SandWorkError.documentFormatError("公式索引 \(index) 超出范围（共 \(units.count) 个公式）")
        }
        let unit = units[index - 1]
        if let parent = root.parent(of: unit) {
            parent.removeChild(unit)
        } else if let paragraph = DocxStructuredEditor.nearestAncestor(of: unit, localName: "p", in: root), let parent = root.parent(of: paragraph) {
            parent.removeChild(paragraph)
        }
        return "已删除公式 \(index)"
    }

    // MARK: - Charts

    private mutating func createChart(_ args: OperationArguments) throws -> String {
        let spec = try ChartSpec.from(args)
        let chartPart = package.nextPartName(prefix: "word/charts/chart", suffix: ".xml")
        package.ensureOverrideContentType(partName: chartPart, contentType: OOXMLNamespace.chartContentType)
        let externalDataID = try ChartSupport.embedWorkbook(in: &package, chartPart: chartPart, spec: spec)
        let chartXML = ChartSupport.makeChartXML(spec: spec, externalDataID: externalDataID)
        package.setString(chartXML, for: chartPart)
        let basename = (chartPart as NSString).lastPathComponent
        let rid = try package.addRelationship(from: "word/document.xml", type: OOXMLNamespace.chartRel, target: "charts/\(basename)")
        let widthPt = args.double("width") ?? 480
        let heightPt = args.double("height") ?? 300
        let cx = ImageSupport.emu(points: widthPt)
        let cy = ImageSupport.emu(points: heightPt)
        let docPrID = nextDocPrID()
        let chartDrawing = """
        <w:drawing><wp:inline distT="0" distB="0" distL="0" distR="0"><wp:extent cx="\(cx)" cy="\(cy)"/><wp:effectExtent l="0" t="0" r="0" b="0"/><wp:docPr id="\(docPrID)" name="图表 \(docPrID)"/><wp:cNvGraphicFramePr/><a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/chart"><c:chart r:id="\(rid)"/></a:graphicData></a:graphic></wp:inline></w:drawing>
        """
        var runXML = "<w:r>\(chartDrawing)</w:r>"
        // Office/WPS understand the dgm namespace and take the native chart branch;
        // Quick Look does not, so it picks the picture fallback instead of dropping the chart.
        if let png = ChartPreviewRenderer.makePNG(spec: spec, widthPt: widthPt, heightPt: heightPt) {
            let mediaName = package.nextPartName(prefix: "word/media/chart", suffix: ".png")
            package.setData(png, for: mediaName)
            package.ensureDefaultContentType(extension: "png", contentType: "image/png")
            let basename = (mediaName as NSString).lastPathComponent
            let imageRID = try package.addRelationship(from: "word/document.xml", type: OOXMLNamespace.imageRel, target: "media/\(basename)")
            let pictureRun = makeInlinePictureXML(relationshipID: imageRID, docPrID: docPrID + 50000, widthEMU: cx, heightEMU: cy, name: "图表 \(docPrID)")
            let pictureDrawing = String(pictureRun.dropFirst("<w:r>".count).dropLast("</w:r>".count))
            runXML = """
            <w:r><mc:AlternateContent xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006"><mc:Choice Requires="dgm">\(chartDrawing)</mc:Choice><mc:Fallback>\(pictureDrawing)</mc:Fallback></mc:AlternateContent></w:r>
            """
        }
        try insertDrawingRun(runXML, afterParagraph: args.int("after_paragraph"))
        return "已创建图表 \(spec.type)（\(spec.series.count) 个系列）"
    }

    private mutating func updateChart(_ args: OperationArguments) throws -> String {
        let index = try args.requiredInt("chart")
        let refs = DocxStructuredEditor.chartReferences(in: root)
        guard index >= 1, index <= refs.count else {
            throw SandWorkError.documentFormatError("图表索引 \(index) 超出范围（共 \(refs.count) 个图表）")
        }
        guard let rid = refs[index - 1].relationshipID,
              let rel = package.relationships(for: "word/document.xml").first(where: { $0.id == rid }) else {
            throw SandWorkError.documentFormatError("图表关系缺失")
        }
        let part = OOXMLPackage.resolveTarget(rel.target, relativeTo: "word/document.xml")
        guard let xml = package.string(for: part) else { throw SandWorkError.documentFormatError("找不到图表部件 \(part)") }
        let chartTree = try XMLTree.parse(xml)
        if let spec = try ChartSupport.update(tree: chartTree, args: args) {
            ChartSupport.refreshEmbeddedWorkbook(in: &package, chartPart: part, spec: spec)
            refreshChartFallback(chartPart: part, spec: spec)
        }
        package.setXML(chartTree, for: part)
        return "已更新图表 \(index)"
    }

    private mutating func refreshChartFallback(chartPart: String, spec: ChartSpec) {
        guard let rel = package.relationships(for: "word/document.xml").first(where: { $0.type == OOXMLNamespace.chartRel && OOXMLPackage.resolveTarget($0.target, relativeTo: "word/document.xml") == chartPart }),
              let alt = root.descendants(localName: "AlternateContent").first(where: { $0.firstDescendant(localName: "chart")?.attribute("r:id") == rel.id }),
              let fallback = alt.firstChild(localName: "Fallback"),
              let blip = fallback.firstDescendant(localName: "blip"),
              let rid = blip.attribute("r:embed"),
              let imageRel = package.relationships(for: "word/document.xml").first(where: { $0.id == rid }) else { return }
        let mediaPart = OOXMLPackage.resolveTarget(imageRel.target, relativeTo: "word/document.xml")
        let extent = fallback.firstDescendant(localName: "extent")
        let widthPt = extent?.attribute("cx").flatMap(Double.init).map { $0 / 12700.0 } ?? 480
        let heightPt = extent?.attribute("cy").flatMap(Double.init).map { $0 / 12700.0 } ?? 300
        if let png = ChartPreviewRenderer.makePNG(spec: spec, widthPt: widthPt, heightPt: heightPt) {
            package.setData(png, for: mediaPart)
        }
    }

    private mutating func deleteChart(_ args: OperationArguments) throws -> String {
        let index = try args.requiredInt("chart")
        let refs = DocxStructuredEditor.chartReferences(in: root)
        guard index >= 1, index <= refs.count else {
            throw SandWorkError.documentFormatError("图表索引 \(index) 超出范围（共 \(refs.count) 个图表）")
        }
        let node = refs[index - 1].node
        if !root.removeNearestAncestor(of: node, where: { $0.localName == "r" }) {
            _ = root.removeNearestAncestor(of: node, where: { $0.localName == "drawing" })
        }
        return "已删除图表 \(index)"
    }

    // MARK: - SmartArt

    private mutating func createSmartArt(_ args: OperationArguments) throws -> String {
        let nodes = args.stringArray("nodes") ?? []
        guard !nodes.isEmpty else { throw SandWorkError.documentFormatError("docx_create_smartart 需要 nodes（节点文本数组）") }
        ensureRootNamespaces()
        let docPrID = nextDocPrID()
        let widthPt = args.double("width") ?? 480
        let heightPt = args.double("height") ?? 240
        let refs = try SmartArtSupport.create(in: &package,
                                              hostPart: "word/document.xml",
                                              partPrefix: "word/diagrams/",
                                              targetPrefix: "diagrams/",
                                              nodes: nodes,
                                              widthPt: widthPt,
                                              heightPt: heightPt,
                                              docPrID: docPrID,
                                              layoutKind: "docx")
        let cx = ImageSupport.emu(points: widthPt)
        let cy = ImageSupport.emu(points: heightPt)
        let diagramDrawing = """
        <w:drawing><wp:inline distT="0" distB="0" distL="0" distR="0"><wp:extent cx="\(cx)" cy="\(cy)"/><wp:effectExtent l="0" t="0" r="0" b="0"/><wp:docPr id="\(docPrID)" name="SmartArt \(docPrID)"/><wp:cNvGraphicFramePr/><a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/diagram"><dgm:relIds r:dm="\(refs.dm)" r:lo="\(refs.lo)" r:qs="\(refs.qs)" r:cs="\(refs.cs)" r:dr="\(refs.dr)"/></a:graphicData></a:graphic></wp:inline></w:drawing>
        """
        var runXML = "<w:r>\(diagramDrawing)</w:r>"
        if let png = SmartArtSupport.makeFallbackPNG(nodes: nodes, widthPt: widthPt, heightPt: heightPt) {
            let mediaName = package.nextPartName(prefix: "word/media/smartart", suffix: ".png")
            package.setData(png, for: mediaName)
            package.ensureDefaultContentType(extension: "png", contentType: "image/png")
            let basename = (mediaName as NSString).lastPathComponent
            let imageRID = try package.addRelationship(from: "word/document.xml", type: OOXMLNamespace.imageRel, target: "media/\(basename)")
            let pictureRun = makeInlinePictureXML(relationshipID: imageRID, docPrID: docPrID + 50000, widthEMU: cx, heightEMU: cy, name: "SmartArt \(docPrID)")
            let pictureDrawing = String(pictureRun.dropFirst("<w:r>".count).dropLast("</w:r>".count))
            runXML = """
            <w:r><mc:AlternateContent xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006"><mc:Choice Requires="dgm">\(diagramDrawing)</mc:Choice><mc:Fallback>\(pictureDrawing)</mc:Fallback></mc:AlternateContent></w:r>
            """
        }
        try insertDrawingRun(runXML, afterParagraph: args.int("after_paragraph"))
        return "已创建 SmartArt（\(nodes.count) 个节点）"
    }

    private mutating func updateSmartArt(_ args: OperationArguments) throws -> String {
        let index = try args.requiredInt("smartart")
        let relIdsList = root.descendants(localName: "relIds")
        guard index >= 1, index <= relIdsList.count else {
            throw SandWorkError.documentFormatError("SmartArt 索引 \(index) 超出范围（共 \(relIdsList.count) 个）")
        }
        guard let dm = relIdsList[index - 1].attribute("r:dm"),
              let rel = package.relationships(for: "word/document.xml").first(where: { $0.id == dm }) else {
            throw SandWorkError.documentFormatError("SmartArt 数据关系缺失")
        }
        let part = OOXMLPackage.resolveTarget(rel.target, relativeTo: "word/document.xml")
        let message: String
        if args.raw["node"] != nil && args.raw["text"] != nil {
            let nodeIndex = try args.requiredInt("node")
            let text = try args.requiredString("text")
            try SmartArtSupport.setNodeText(in: &package, partName: part, nodeIndex: nodeIndex, text: text)
            message = "已更新 SmartArt \(index) 节点 \(nodeIndex) 文本"
        } else if let text = args.string("text"), args.bool("add_node") {
            try SmartArtSupport.addNode(in: &package, partName: part, text: text)
            message = "已向 SmartArt \(index) 添加节点"
        } else if let nodeIndex = args.int("delete_node") {
            try SmartArtSupport.deleteNode(in: &package, partName: part, nodeIndex: nodeIndex)
            message = "已删除 SmartArt \(index) 节点 \(nodeIndex)"
        } else {
            throw SandWorkError.documentFormatError("docx_update_smartart 需要 node+text、add_node+text 或 delete_node")
        }
        refreshSmartArtFallback(dm: dm, dataPart: part)
        return message
    }

    private mutating func refreshSmartArtFallback(dm: String, dataPart: String) {
        guard let dataXML = package.string(for: dataPart),
              let dataTree = try? XMLTree.parse(dataXML) else { return }
        let nodes = SmartArtSupport.nodeTexts(in: dataTree)
        guard !nodes.isEmpty else { return }
        guard let alt = root.descendants(localName: "AlternateContent").first(where: { $0.firstDescendant(localName: "relIds")?.attribute("r:dm") == dm }),
              let fallback = alt.firstChild(localName: "Fallback"),
              let blip = fallback.firstDescendant(localName: "blip"),
              let rid = blip.attribute("r:embed"),
              let rel = package.relationships(for: "word/document.xml").first(where: { $0.id == rid }) else { return }
        let mediaPart = OOXMLPackage.resolveTarget(rel.target, relativeTo: "word/document.xml")
        let extent = fallback.firstDescendant(localName: "extent")
        let widthPt = extent?.attribute("cx").flatMap(Double.init).map { $0 / 12700.0 } ?? 480
        let heightPt = extent?.attribute("cy").flatMap(Double.init).map { $0 / 12700.0 } ?? 240
        if let png = SmartArtSupport.makeFallbackPNG(nodes: nodes, widthPt: widthPt, heightPt: heightPt) {
            package.setData(png, for: mediaPart)
        }
    }

    // MARK: - Headers / footers

    func headerFooterTexts(kind: String) -> [String] {
        guard let sectPr = body.childElements(localName: "sectPr").last else { return [] }
        let refName = kind == "header" ? "headerReference" : "footerReference"
        let rels = package.relationships(for: "word/document.xml")
        var texts: [String] = []
        for ref in sectPr.childElements(localName: refName) {
            guard let rid = ref.attribute("r:id"),
                  let rel = rels.first(where: { $0.id == rid }) else { continue }
            let part = OOXMLPackage.resolveTarget(rel.target, relativeTo: "word/document.xml")
            guard let xml = package.string(for: part), let tree = try? XMLTree.parse(xml), let root = tree.root else { continue }
            let text = root.descendants(localName: "p").map { DocxStructuredEditor.paragraphText($0) }.joined(separator: "\n")
            texts.append(text)
        }
        return texts
    }

    private mutating func setHeaderFooter(_ args: OperationArguments, kind: String) throws -> String {
        let text = try args.requiredString("text")
        ensureRootNamespaces()
        let tag = kind == "header" ? "hdr" : "ftr"
        let refName = kind == "header" ? "headerReference" : "footerReference"
        let relType = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/\(kind)"
        let contentType = kind == "header"
            ? "application/vnd.openxmlformats-officedocument.wordprocessingml.header+xml"
            : "application/vnd.openxmlformats-officedocument.wordprocessingml.footer+xml"

        var sectPr = body.childElements(localName: "sectPr").last
        if sectPr == nil {
            let created = XMLNode(name: "w:sectPr")
            created.append(XMLNode(name: "w:pgSz", attributes: [("w:w", "11906"), ("w:h", "16838")], selfClosing: true))
            body.append(created)
            sectPr = created
        }
        guard let sectPr else { throw SandWorkError.documentFormatError("无法创建节属性") }
        let relsName = OOXMLPackage.relationshipsName(for: "word/document.xml")
        _ = relsName

        if let existingRef = sectPr.childElements(localName: refName).first(where: { $0.attribute("w:type") == "default" }),
           let rid = existingRef.attribute("r:id"),
           let rel = package.relationships(for: "word/document.xml").first(where: { $0.id == rid }) {
            let part = OOXMLPackage.resolveTarget(rel.target, relativeTo: "word/document.xml")
            if let xml = package.string(for: part), let tree = try? XMLTree.parse(xml), let partRoot = tree.root {
                if let p = partRoot.firstDescendant(localName: "p") {
                    DocxStructuredEditor.replaceParagraphText(p, with: text)
                } else {
                    let p = XMLNode(name: "w:p")
                    let r = XMLNode(name: "w:r")
                    let t = XMLNode(name: "w:t", text: text)
                    t.setAttribute("xml:space", "preserve")
                    r.append(t); p.append(r); partRoot.append(p)
                }
                package.setXML(tree, for: part)
                return "已设置\(kind == "header" ? "页眉" : "页脚")"
            }
        }

        let partName = package.nextPartName(prefix: "word/\(kind)", suffix: ".xml")
        let basename = (partName as NSString).lastPathComponent
        let partXML = "<w:\(tag) xmlns:w=\"\(OOXMLNamespace.w)\" xmlns:r=\"\(OOXMLNamespace.r)\"><w:p><w:r><w:t xml:space=\"preserve\">\(XMLSupport.escape(text))</w:t></w:r></w:p></w:\(tag)>"
        package.setString(partXML, for: partName)
        package.ensureOverrideContentType(partName: partName, contentType: contentType)
        let rid = try package.addRelationship(from: "word/document.xml", type: relType, target: basename)
        let reference = XMLNode(name: "w:\(refName)", attributes: [("w:type", "default"), ("r:id", rid)], selfClosing: true)
        sectPr.insert(reference, at: 0)
        return "已设置\(kind == "header" ? "页眉" : "页脚")"
    }

    // MARK: - Page / section breaks & clear

    private mutating func insertPageBreak(_ args: OperationArguments) throws -> String {
        let p = XMLNode(name: "w:p")
        let run = XMLNode(name: "w:r")
        run.append(XMLNode(name: "w:br", attributes: [("w:type", "page")], selfClosing: true))
        p.append(run)
        try insertBlock(p, afterParagraph: args.int("after_paragraph"))
        return "已插入分页符"
    }

    private mutating func insertSectionBreak(_ args: OperationArguments) throws -> String {
        let after = args.int("after_paragraph")
        guard let bodySectPr = body.childElements(localName: "sectPr").last else {
            throw SandWorkError.documentFormatError("文档缺少节属性，无法插入分节符")
        }
        let p = XMLNode(name: "w:p")
        let pPr = XMLNode(name: "w:pPr")
        pPr.append(bodySectPr.deepCopy())
        p.append(pPr)
        try insertBlock(p, afterParagraph: after)
        return "已插入分节符"
    }

    private mutating func clearDocument() throws -> String {
        let sectPrs = body.childElements(localName: "sectPr")
        let preserved = sectPrs.map { $0.deepCopy() }
        body.children = []
        for sectPr in preserved { body.append(sectPr) }
        body.append(DocxStructuredEditor.makeParagraphNodeForClear())
        return "已清空文档正文（保留节设置）"
    }

    private static func makeParagraphNodeForClear() -> XMLNode {
        let p = XMLNode(name: "w:p")
        let run = XMLNode(name: "w:r")
        let t = XMLNode(name: "w:t", text: "")
        t.setAttribute("xml:space", "preserve")
        run.append(t)
        p.append(run)
        return p
    }

    // MARK: - Text extraction helpers

    static func paragraphText(_ paragraph: XMLNode) -> String {
        var out = ""
        func walk(_ node: XMLNode) {
            for child in node.childElements {
                switch child.localName {
                case "t": out += child.textContent
                case "tab": out += "\t"
                case "br": out += "\n"
                case "cr": out += "\n"
                case "pPr", "rPr", "drawing", "pict":
                    continue
                default: walk(child)
                }
            }
        }
        walk(paragraph)
        return out
    }

    static func paragraphStyle(_ paragraph: XMLNode) -> String? {
        paragraph.firstChild(localName: "pPr")?.firstChild(localName: "pStyle")?.attribute("w:val")
    }

    static func cellText(_ cell: XMLNode) -> String {
        let paragraphs = cell.descendants(localName: "p")
        return paragraphs.map { paragraphText($0) }.joined(separator: "\n")
    }

    static func rowNodes(_ table: XMLNode) -> [XMLNode] {
        table.childElements(localName: "tr")
    }

    static func cellNodes(_ row: XMLNode) -> [XMLNode] {
        row.childElements(localName: "tc")
    }

    static func truncated(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    static func nearestAncestor(of node: XMLNode, localName: String, in root: XMLNode) -> XMLNode? {
        guard let parent = root.parent(of: node) else { return nil }
        if parent.localName == localName { return parent }
        return nearestAncestor(of: parent, localName: localName, in: root)
    }

    static func bodyParagraphIndex(of node: XMLNode, body: XMLNode) -> Int? {
        guard let p = nearestAncestor(of: node, localName: "p", in: body) else { return nil }
        let paragraphs = body.childElements(localName: "p")
        guard let index = paragraphs.firstIndex(where: { $0 === p }) else { return nil }
        return index + 1
    }

    static func formulaUnits(in root: XMLNode) -> [XMLNode] {
        let para = root.descendants(localName: "oMathPara")
        if !para.isEmpty { return para }
        return root.descendants(localName: "oMath")
    }

    static func contentBlips(in root: XMLNode) -> [XMLNode] {
        var result: [XMLNode] = []
        func walk(_ node: XMLNode) {
            for child in node.childElements {
                if child.localName == "Fallback" { continue }
                if child.localName == "blip" { result.append(child) }
                walk(child)
            }
        }
        walk(root)
        return result
    }

    static func chartReferences(in root: XMLNode) -> [(node: XMLNode, relationshipID: String?)] {
        var refs: [(XMLNode, String?)] = []
        for graphicData in root.descendants(localName: "graphicData") {
            let uri = graphicData.attribute("uri") ?? ""
            if uri.hasSuffix("/chart"), let chart = graphicData.firstChild(localName: "chart") {
                refs.append((chart, chart.attribute("r:id")))
            }
        }
        return refs
    }
}

extension XMLNode {
    func removeAllChildren(localName: String) {
        children.removeAll {
            if case .element(let node) = $0 { return node.localName == localName }
            return false
        }
    }

    func removeDescendants(localName: String) {
        children.removeAll {
            if case .element(let node) = $0 {
                if node.localName == localName { return true }
                node.removeDescendants(localName: localName)
            }
            return false
        }
    }
}

extension Array {
    func element(at index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
