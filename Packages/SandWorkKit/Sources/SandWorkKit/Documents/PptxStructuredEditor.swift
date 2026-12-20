import Foundation

/// Structured editor for PPTX presentations with lossless XML round-tripping.
struct PptxStructuredEditor {
    let url: URL
    var package: OOXMLPackage

    init(url: URL) throws {
        self.url = url
        self.package = try OOXMLPackage(url: url)
    }

    // MARK: - Slide access

    private struct SlideInfo {
        let index: Int
        let id: String
        let relationshipID: String
        let path: String
    }

    private func slides() throws -> [SlideInfo] {
        let presentation = try package.xml(for: "ppt/presentation.xml")
        guard let root = presentation.root, let list = root.firstChild(localName: "sldIdLst") else {
            return []
        }
        let rels = package.relationships(for: "ppt/presentation.xml")
        var result: [SlideInfo] = []
        for (offset, node) in list.childElements(localName: "sldId").enumerated() {
            guard let rid = node.attribute("r:id"), let rel = rels.first(where: { $0.id == rid }) else { continue }
            let path = OOXMLPackage.resolveTarget(rel.target, relativeTo: "ppt/presentation.xml")
            result.append(SlideInfo(index: offset + 1, id: node.attribute("id") ?? "", relationshipID: rid, path: path))
        }
        return result
    }

    private func resolveSlide(_ args: OperationArguments) throws -> SlideInfo {
        let all = try slides()
        let index = args.int("slide") ?? 1
        guard index >= 1, index <= all.count else {
            throw SandWorkError.documentFormatError("幻灯片索引 \(index) 超出范围（共 \(all.count) 页）")
        }
        return all[index - 1]
    }

    private mutating func loadSlide(_ info: SlideInfo) throws -> XMLTree {
        try package.xml(for: info.path)
    }

    private func root(_ tree: XMLTree) throws -> XMLNode {
        guard let root = tree.root else { throw SandWorkError.documentFormatError("幻灯片 XML 为空") }
        return root
    }

    private func spTree(in slideRoot: XMLNode) -> XMLNode? {
        slideRoot.descendants(localName: "spTree").first
    }

    private func shapeNodes(in slideRoot: XMLNode) -> [XMLNode] {
        guard let tree = spTree(in: slideRoot) else { return [] }
        return tree.childElements.filter { ["sp", "pic", "graphicFrame", "grpSp", "cxnSp"].contains($0.localName) }
    }

    private func shapeID(of shape: XMLNode) -> String? {
        for child in shape.childElements {
            if let cNvPr = child.firstDescendant(localName: "cNvPr") ?? child.childElements(localName: "cNvPr").first {
                return cNvPr.attribute("id")
            }
        }
        return shape.descendants(localName: "cNvPr").first?.attribute("id")
    }

    private func shapeName(of shape: XMLNode) -> String {
        shape.descendants(localName: "cNvPr").first?.attribute("name") ?? ""
    }

    private func resolveShape(in slideRoot: XMLNode, args: OperationArguments) throws -> XMLNode {
        let shapes = shapeNodes(in: slideRoot)
        if let targetID = args.string("shape_id") {
            if let found = shapes.first(where: { shapeID(of: $0) == targetID }) { return found }
            throw SandWorkError.documentFormatError("找不到形状 ID：\(targetID)")
        }
        let index = try args.requiredInt("shape")
        guard index >= 1, index <= shapes.count else {
            throw SandWorkError.documentFormatError("形状索引 \(index) 超出范围（共 \(shapes.count) 个形状）")
        }
        return shapes[index - 1]
    }

    private func nextShapeID(in slideRoot: XMLNode) -> Int {
        (slideRoot.descendants(localName: "cNvPr").compactMap { $0.attribute("id").flatMap(Int.init) }.max() ?? 1) + 1
    }

    private func generateShapeID(in slideRoot: XMLNode) -> Int {
        (slideRoot.descendants(localName: "cNvPr").compactMap { $0.attribute("id").flatMap(Int.init) }.max() ?? 1) + 1
    }

    // MARK: - Inspect

    func inspect() throws -> String {
        let infos = try slides()
        var reports: [[String: Any]] = []
        for info in infos {
            guard let tree = try? package.xml(for: info.path), let root = tree.root else { continue }
            let shapes = shapeNodes(in: root)
            var shapeReports: [[String: Any]] = []
            for (offset, shape) in shapes.enumerated() {
                var item: [String: Any] = [
                    "index": offset + 1,
                    "kind": shape.localName,
                    "name": shapeName(of: shape)
                ]
                if let id = shapeID(of: shape) { item["id"] = id }
                if let ph = shape.descendants(localName: "ph").first {
                    if let type = ph.attribute("type") { item["placeholder"] = type }
                }
                let paragraphs = shape.descendants(localName: "p").map { node -> String in
                    node.descendants(localName: "t").map(\.textContent).joined()
                }
                let text = paragraphs.filter { !$0.isEmpty }.joined(separator: "\n")
                if !text.isEmpty { item["text"] = text }
                if shape.localName == "pic" {
                    item["type"] = "picture"
                    if let blip = shape.descendants(localName: "blip").first, let rid = blip.attribute("r:embed") {
                        item["relationship_id"] = rid
                    }
                }
                if let tbl = shape.descendants(localName: "tbl").first {
                    item["type"] = "table"
                    let rows = tbl.childElements(localName: "tr")
                    item["rows"] = rows.count
                    item["columns"] = rows.first?.childElements(localName: "tc").count ?? 0
                    var cells: [[String: Any]] = []
                    for (r, row) in rows.enumerated() {
                        for (c, cell) in row.childElements(localName: "tc").enumerated() where r < 40 && c < 12 {
                            let cellText = cell.descendants(localName: "t").map(\.textContent).joined()
                            cells.append(["row": r + 1, "column": c + 1, "text": cellText])
                        }
                    }
                    item["cells"] = cells
                }
                if shape.descendants(localName: "chart").first != nil { item["type"] = "chart" }
                if shape.descendants(localName: "relIds").first != nil { item["type"] = "smartart" }
                if let xfrm = shape.firstDescendant(localName: "xfrm") ?? shape.firstChild(localName: "spPr")?.firstChild(localName: "xfrm"),
                   let off = xfrm.firstChild(localName: "off"), let ext = xfrm.firstChild(localName: "ext") {
                    item["x"] = Int(off.attribute("x") ?? "0").map { Double($0) / 914400 }
                    item["y"] = Int(off.attribute("y") ?? "0").map { Double($0) / 914400 }
                    item["width"] = Int(ext.attribute("cx") ?? "0").map { Double($0) / 914400 }
                    item["height"] = Int(ext.attribute("cy") ?? "0").map { Double($0) / 914400 }
                }
                shapeReports.append(item)
            }
            var report: [String: Any] = ["index": info.index, "shape_count": shapes.count, "shapes": shapeReports]
            if let transition = root.firstChild(localName: "transition") {
                let effect = transition.childElements.first?.localName ?? ""
                report["transition"] = ["effect": effect, "speed": transition.attribute("spd") ?? "med"]
            }
            if let timing = root.firstChild(localName: "timing") {
                let effects = timing.descendants(localName: "animEffect").count + timing.descendants(localName: "anim").count + timing.descendants(localName: "set").count
                report["animation_count"] = max(1, effects)
            }
            if let notesPart = notesPart(for: info), let notesXML = package.string(for: notesPart), let notesTree = try? XMLTree.parse(notesXML), let notesRoot = notesTree.root {
                let notesText = notesRoot.descendants(localName: "t").map(\.textContent).joined()
                if !notesText.isEmpty { report["notes"] = notesText }
            }
            reports.append(report)
        }
        return JSONOutput.string(["format": "pptx", "slide_count": infos.count, "slides": reports])
    }

    // MARK: - Apply

    mutating func apply(operationsJSON: String) throws -> String {
        let operations = try StructuredOperations.parse(operationsJSON)
        guard !operations.isEmpty else { return "没有可执行的演示文稿操作。" }
        var results: [String] = []
        for operation in operations {
            results.append(try apply(operation))
        }
        try package.write(to: url)
        return results.joined(separator: "\n")
    }

    private mutating func apply(_ args: OperationArguments) throws -> String {
        switch try args.requiredString("op") {
        case "pptx_set_text", "pptx_replace_text": return try setText(args)
        case "pptx_format_text": return try formatText(args)
        case "pptx_add_text_box": return try addTextBox(args)
        case "pptx_add_shape": return try addShape(args)
        case "pptx_delete_shape": return try deleteShape(args)
        case "pptx_set_shape_position": return try setShapePosition(args)
        case "pptx_add_picture": return try addPicture(args)
        case "pptx_replace_picture": return try replacePicture(args)
        case "pptx_delete_picture": return try deletePicture(args)
        case "pptx_add_slide": return try addSlide(args)
        case "pptx_delete_slide": return try deleteSlide(args)
        case "pptx_move_slide": return try moveSlide(args)
        case "pptx_duplicate_slide": return try duplicateSlide(args)
        case "pptx_add_table": return try addTable(args)
        case "pptx_set_cell": return try setCell(args)
        case "pptx_insert_table_row": return try insertTableRow(args)
        case "pptx_delete_table_row": return try deleteTableRow(args)
        case "pptx_insert_table_column": return try insertTableColumn(args)
        case "pptx_delete_table_column": return try deleteTableColumn(args)
        case "pptx_add_chart": return try addChart(args)
        case "pptx_update_chart": return try updateChart(args)
        case "pptx_delete_chart": return try deleteChart(args)
        case "pptx_add_smartart": return try addSmartArt(args)
        case "pptx_update_smartart": return try updateSmartArt(args)
        case "pptx_set_transition": return try setTransition(args)
        case "pptx_set_animation": return try setAnimation(args)
        case "pptx_clear_animations": return try clearAnimations(args)
        case "pptx_set_notes": return try setNotes(args)
        case "pptx_clear_slide": return try clearSlide(args)
        case "pptx_set_background": return try setBackground(args)
        default:
            throw SandWorkError.documentFormatError("不支持的 PPTX 操作：\(try args.requiredString("op"))")
        }
    }

    // MARK: - Text & shapes

    private mutating func setText(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let shape = try resolveShape(in: slideRoot, args: args)
        guard let txBody = shape.firstChild(localName: "txBody") else {
            throw SandWorkError.documentFormatError("该形状没有文本框")
        }
        let text = try args.requiredString("text")
        setTextBody(txBody, text: text)
        package.setXML(tree, for: info.path)
        return "已更新第 \(info.index) 页形状 \(args.int("shape") ?? 0) 文本"
    }

    private mutating func formatText(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let shape = try resolveShape(in: slideRoot, args: args)
        let runs = shape.descendants(localName: "r")
        guard !runs.isEmpty else { throw SandWorkError.documentFormatError("该形状没有可排版的文字") }
        let paragraphIndex = args.int("paragraph")
        let targetRuns: [XMLNode]
        if let paragraphIndex {
            let paragraphs = shape.descendants(localName: "p")
            guard paragraphIndex >= 1, paragraphIndex <= paragraphs.count else {
                throw SandWorkError.documentFormatError("段落索引 \(paragraphIndex) 超出范围")
            }
            targetRuns = paragraphs[paragraphIndex - 1].descendants(localName: "r")
        } else {
            targetRuns = runs
        }
        for run in targetRuns {
            applyRunFormat(run, args: args)
        }
        if let align = args.string("align"), let paragraph = targetRuns.first.flatMap({ first -> XMLNode? in
            var current: XMLNode? = first
            while let node = current {
                if node.localName == "p" { return node }
                current = slideRoot.parent(of: node)
            }
            return nil
        }) {
            let pPr = paragraph.firstChild(localName: "pPr") ?? {
                let node = XMLNode(name: "a:pPr")
                paragraph.insert(node, at: 0)
                return node
            }()
            pPr.setAttribute("algn", align)
        }
        package.setXML(tree, for: info.path)
        return "已设置第 \(info.index) 页文字格式"
    }

    private func applyRunFormat(_ run: XMLNode, args: OperationArguments) {
        var rPr = run.firstChild(localName: "rPr")
        if rPr == nil {
            let node = XMLNode(name: "a:rPr")
            let textNode = run.firstChild(localName: "t")
            if let textNode, let index = run.indexOfChild(textNode) {
                run.insert(node, at: index)
            } else {
                run.insert(node, at: 0)
            }
            rPr = node
        }
        guard let rPr else { return }
        if let bold = args.raw["bold"] as? Bool { rPr.setAttribute("b", bold ? "1" : "0") }
        if let italic = args.raw["italic"] as? Bool { rPr.setAttribute("i", italic ? "1" : "0") }
        if let underline = args.raw["underline"] as? Bool {
            rPr.setAttribute("u", underline ? "sng" : "none")
        }
        if let size = args.double("font_size") {
            rPr.setAttribute("sz", "\(Int(size * 100))")
        }
        if let font = args.string("font_name") {
            rPr.removeAllChildren(localName: "latin")
            rPr.append(XMLNode(name: "a:latin", attributes: [("typeface", font)], selfClosing: true))
        }
        if let color = args.string("font_color") {
            rPr.removeAllChildren(localName: "solidFill")
            let fill = XMLNode(name: "a:solidFill")
            fill.append(XMLNode(name: "a:srgbClr", attributes: [("val", hexColor(color))], selfClosing: true))
            rPr.append(fill)
        }
    }

    private func setTextBody(_ txBody: XMLNode, text: String) {
        let bodyPr = txBody.firstChild(localName: "bodyPr")?.deepCopy() ?? XMLNode(name: "a:bodyPr")
        let lstStyle = txBody.firstChild(localName: "lstStyle")?.deepCopy() ?? XMLNode(name: "a:lstStyle")
        txBody.children = []
        txBody.append(bodyPr)
        txBody.append(lstStyle)
        for line in text.components(separatedBy: "\n") {
            let p = XMLNode(name: "a:p")
            let r = XMLNode(name: "a:r")
            r.append(XMLNode(name: "a:rPr", attributes: [("lang", "zh-CN"), ("dirty", "0")], selfClosing: true))
            r.append(XMLNode(name: "a:t", text: line))
            p.append(r)
            p.append(XMLNode(name: "a:endParaRPr", attributes: [("lang", "zh-CN")], selfClosing: true))
            txBody.append(p)
        }
    }

    private mutating func addTextBox(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let text = try args.requiredString("text")
        let xml = shapeXML(shapeID: 1, name: args.string("name") ?? "文本框", preset: "rect",
                           x: args.double("x") ?? 1, y: args.double("y") ?? 1,
                           width: args.double("width") ?? 4, height: args.double("height") ?? 1,
                           fill: nil, line: nil, text: text, textArgs: args)
        return try appendShapeXML(xml, to: info, kind: "文本框")
    }

    private mutating func addShape(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let preset = args.string("preset") ?? "rect"
        let xml = shapeXML(shapeID: 1, name: args.string("name") ?? "形状", preset: preset,
                           x: args.double("x") ?? 1, y: args.double("y") ?? 1,
                           width: args.double("width") ?? 2, height: args.double("height") ?? 1.5,
                           fill: args.string("fill_color"), line: args.string("line_color") ?? args.string("border_color"),
                           text: args.string("text"), textArgs: args)
        return try appendShapeXML(xml, to: info, kind: "形状")
    }

    private mutating func appendShapeXML(_ xml: String, to info: SlideInfo, kind: String) throws -> String {
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let id = nextShapeID(in: slideRoot)
        let filled = xml.replacingOccurrences(of: "{{ID}}", with: "\(id)")
        let fragments = try PptxStructuredEditor.fragments(filled)
        guard let shape = fragments.first, let treeNode = spTree(in: slideRoot) else {
            throw SandWorkError.documentFormatError("无法创建\(kind)")
        }
        treeNode.append(shape)
        package.setXML(tree, for: info.path)
        return "已在第 \(info.index) 页添加\(kind)"
    }

    private func shapeXML(shapeID: Int, name: String, preset: String, x: Double, y: Double, width: Double, height: Double, fill: String?, line: String?, text: String?, textArgs: OperationArguments) -> String {
        let cx = Int(max(1, width) * 914400)
        let cy = Int(max(1, height) * 914400)
        let offX = Int(max(0, x) * 914400)
        let offY = Int(max(0, y) * 914400)
        var fillXML = "<a:noFill/>"
        if let fill, !fill.isEmpty {
            fillXML = "<a:solidFill><a:srgbClr val=\"\(hexColor(fill))\"/></a:solidFill>"
        }
        var lineXML = "<a:ln><a:noFill/></a:ln>"
        if let line, !line.isEmpty {
            lineXML = "<a:ln w=\"12700\"><a:solidFill><a:srgbClr val=\"\(hexColor(line))\"/></a:solidFill></a:ln>"
        }
        var txBody = ""
        if let text {
            var rPrAttrs = "lang=\"zh-CN\" dirty=\"0\""
            if let bold = textArgs.raw["bold"] as? Bool, bold { rPrAttrs += " b=\"1\"" }
            if let italic = textArgs.raw["italic"] as? Bool, italic { rPrAttrs += " i=\"1\"" }
            if let size = textArgs.double("font_size") { rPrAttrs += " sz=\"\(Int(size * 100))\"" }
            var rPrInner = ""
            if let color = textArgs.string("font_color") {
                rPrInner = "<a:solidFill><a:srgbClr val=\"\(hexColor(color))\"/></a:solidFill>"
            }
            let lines = text.components(separatedBy: "\n").map { line in
                "<a:p><a:r><a:rPr \(rPrAttrs)>\(rPrInner)</a:rPr><a:t>\(XMLSupport.escape(line))</a:t></a:r></a:p>"
            }.joined()
            txBody = "<p:txBody><a:bodyPr wrap=\"square\"/><a:lstStyle/>\(lines)</p:txBody>"
        }
        return """
        <p:sp><p:nvSpPr><p:cNvPr id="{{ID}}" name="\(XMLSupport.escape(name))"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr><p:spPr><a:xfrm><a:off x="\(offX)" y="\(offY)"/><a:ext cx="\(cx)" cy="\(cy)"/></a:xfrm><a:prstGeom prst="\(preset)"><a:avLst/></a:prstGeom>\(fillXML)\(lineXML)</p:spPr>\(txBody)</p:sp>
        """
        .replacingOccurrences(of: "{{ID}}", with: "\(shapeID)")
    }

    private mutating func deleteShape(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let shape = try resolveShape(in: slideRoot, args: args)
        if let parent = slideRoot.parent(of: shape) {
            parent.removeChild(shape)
        } else if let treeNode = spTree(in: slideRoot) {
            treeNode.removeChild(shape)
        }
        package.setXML(tree, for: info.path)
        return "已删除第 \(info.index) 页的形状"
    }

    private mutating func setShapePosition(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let shape = try resolveShape(in: slideRoot, args: args)
        guard let xfrm = shape.firstChild(localName: "spPr")?.firstChild(localName: "xfrm") ?? shape.firstChild(localName: "xfrm") ?? shape.firstDescendant(localName: "xfrm") else {
            throw SandWorkError.documentFormatError("该形状没有位置信息")
        }
        if let off = xfrm.firstChild(localName: "off") {
            if let x = args.double("x") { off.setAttribute("x", "\(Int(x * 914400))") }
            if let y = args.double("y") { off.setAttribute("y", "\(Int(y * 914400))") }
        }
        if let ext = xfrm.firstChild(localName: "ext") {
            if let width = args.double("width") { ext.setAttribute("cx", "\(Int(width * 914400))") }
            if let height = args.double("height") { ext.setAttribute("cy", "\(Int(height * 914400))") }
        }
        package.setXML(tree, for: info.path)
        return "已调整第 \(info.index) 页形状的位置/尺寸"
    }

    // MARK: - Pictures

    private mutating func addPicture(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let source = try args.requiredString("source")
        let image = try ImageSupport.loadSource(named: source, beside: url)
        let mediaPart = package.nextPartName(prefix: "ppt/media/image", suffix: ".\(image.ext)")
        package.setData(image.data, for: mediaPart)
        package.ensureDefaultContentType(extension: image.ext, contentType: image.contentType)
        let rid = try package.addRelationship(from: info.path, type: OOXMLNamespace.imageRel, target: "../media/\((mediaPart as NSString).lastPathComponent)")
        let natural = image.resolvedSize(widthPoints: nil, heightPoints: nil)
        let width = args.double("width") ?? natural.width / 72
        let height = args.double("height") ?? natural.height / 72
        let x = args.double("x") ?? 1, y = args.double("y") ?? 1
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let id = nextShapeID(in: slideRoot)
        let picXML = """
        <p:pic><p:nvPicPr><p:cNvPr id="\(id)" name="图片 \(id)"/><p:cNvPicPr><a:picLocks noChangeAspect="1"/></p:cNvPicPr><p:nvPr/></p:nvPicPr><p:blipFill><a:blip r:embed="\(rid)"/><a:stretch><a:fillRect/></a:stretch></p:blipFill><p:spPr><a:xfrm><a:off x="\(Int(x * 914400))" y="\(Int(y * 914400))"/><a:ext cx="\(Int(width * 914400))" cy="\(Int(height * 914400))"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr></p:pic>
        """
        let fragments = try PptxStructuredEditor.fragments(picXML)
        guard let pic = fragments.first, let treeNode = spTree(in: slideRoot) else {
            throw SandWorkError.documentFormatError("无法创建图片")
        }
        treeNode.append(pic)
        package.setXML(tree, for: info.path)
        return "已在第 \(info.index) 页插入图片 \(source)"
    }

    private mutating func replacePicture(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let index = try args.requiredInt("image")
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let pictures = slideRoot.descendants(localName: "pic")
        guard index >= 1, index <= pictures.count else {
            throw SandWorkError.documentFormatError("图片索引 \(index) 超出范围（共 \(pictures.count) 张图片）")
        }
        let pic = pictures[index - 1]
        guard let blip = pic.descendants(localName: "blip").first, let rid = blip.attribute("r:embed") else {
            throw SandWorkError.documentFormatError("图片缺少关系引用")
        }
        let image = try ImageSupport.loadSource(named: try args.requiredString("source"), beside: url)
        let mediaPart = package.nextPartName(prefix: "ppt/media/image", suffix: ".\(image.ext)")
        package.setData(image.data, for: mediaPart)
        package.ensureDefaultContentType(extension: image.ext, contentType: image.contentType)
        package.updateRelationshipTarget(from: info.path, id: rid, newTarget: "../media/\((mediaPart as NSString).lastPathComponent)")
        if let xfrm = pic.firstChild(localName: "spPr")?.firstChild(localName: "xfrm"), let ext = xfrm.firstChild(localName: "ext") {
            if let width = args.double("width") { ext.setAttribute("cx", "\(Int(width * 914400))") }
            if let height = args.double("height") { ext.setAttribute("cy", "\(Int(height * 914400))") }
        }
        package.setXML(tree, for: info.path)
        return "已替换第 \(info.index) 页第 \(index) 张图片"
    }

    private mutating func deletePicture(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let index = try args.requiredInt("image")
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let pictures = slideRoot.descendants(localName: "pic")
        guard index >= 1, index <= pictures.count else {
            throw SandWorkError.documentFormatError("图片索引 \(index) 超出范围（共 \(pictures.count) 张图片）")
        }
        if let parent = slideRoot.parent(of: pictures[index - 1]) {
            parent.removeChild(pictures[index - 1])
        }
        package.setXML(tree, for: info.path)
        return "已删除第 \(info.index) 页第 \(index) 张图片"
    }

    // MARK: - Slides

    private func slideLayoutPath() -> String {
        for info in (try? slides()) ?? [] {
            if let rel = package.relationships(for: info.path).first(where: { $0.type.hasSuffix("/slideLayout") }) {
                return OOXMLPackage.resolveTarget(rel.target, relativeTo: info.path)
            }
        }
        return package.names.first(where: { $0.hasPrefix("ppt/slideLayouts/slideLayout") && $0.hasSuffix(".xml") }) ?? "ppt/slideLayouts/slideLayout1.xml"
    }

    private func relativePath(from fromPart: String, to toPart: String) -> String {
        let fromDir = (fromPart as NSString).deletingLastPathComponent
        let fromComps = fromDir.split(separator: "/").map(String.init)
        let toComps = toPart.split(separator: "/").map(String.init)
        var common = 0
        while common < fromComps.count, common < toComps.count, fromComps[common] == toComps[common] {
            common += 1
        }
        let ups = Array(repeating: "..", count: fromComps.count - common)
        let rest = Array(toComps[common...])
        return (ups + rest).joined(separator: "/")
    }

    private mutating func addSlide(_ args: OperationArguments) throws -> String {
        let all = try slides()
        let partName = package.nextPartName(prefix: "ppt/slides/slide", suffix: ".xml")
        let layoutPath = slideLayoutPath()
        let relTarget = relativePath(from: partName, to: layoutPath)
        let layoutCompat = "<p:sld xmlns:a=\"\(OOXMLNamespace.a)\" xmlns:r=\"\(OOXMLNamespace.r)\" xmlns:p=\"\(OOXMLNamespace.p)\">"
        _ = layoutCompat
        let slideXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:sld xmlns:a="\(OOXMLNamespace.a)" xmlns:r="\(OOXMLNamespace.r)" xmlns:p="\(OOXMLNamespace.p)"><p:cSld><p:spTree><p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr></p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sld>
        """
        package.setString(slideXML, for: partName)
        package.ensureOverrideContentType(partName: partName, contentType: "application/vnd.openxmlformats-officedocument.presentationml.slide+xml")
        _ = try package.addRelationship(from: partName, type: "http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideLayout", target: relTarget)
        let rid = try package.addRelationship(from: "ppt/presentation.xml", type: "http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide", target: "slides/\((partName as NSString).lastPathComponent)")
        let presentation = try package.xml(for: "ppt/presentation.xml")
        guard let presRoot = presentation.root else { throw SandWorkError.documentFormatError("presentation.xml 异常") }
        presRoot.ensureNamespace(prefix: "r", uri: OOXMLNamespace.r)
        let list = presRoot.firstChild(localName: "sldIdLst") ?? {
            let node = XMLNode(name: "p:sldIdLst"); presRoot.insert(node, at: 0); return node
        }()
        let maxID = list.childElements(localName: "sldId").compactMap { Int($0.attribute("id") ?? "") }.max() ?? 255
        let newID = maxID + 1
        let newNode = XMLNode(name: "p:sldId", attributes: [("id", "\(newID)"), ("r:id", rid)], selfClosing: true)
        let insertAt = args.int("position") ?? (all.count + 1)
        let children = list.childElements(localName: "sldId")
        if insertAt >= 1, insertAt <= children.count, let idx = list.indexOfChild(children[insertAt - 1]) {
            list.insert(newNode, at: idx)
        } else {
            list.append(newNode)
        }
        package.setXML(presentation, for: "ppt/presentation.xml")
        return "已新增第 \(min(max(insertAt, 1), all.count + 1)) 页幻灯片"
    }

    private mutating func deleteSlide(_ args: OperationArguments) throws -> String {
        let all = try slides()
        guard all.count > 1 else { throw SandWorkError.documentFormatError("演示文稿至少需要保留一页幻灯片") }
        let target = try resolveSlide(args)
        let presentation = try package.xml(for: "ppt/presentation.xml")
        guard let presRoot = presentation.root, let list = presRoot.firstChild(localName: "sldIdLst"),
              let listNode = list.childElements(localName: "sldId").first(where: { $0.attribute("r:id") == target.relationshipID }) else {
            throw SandWorkError.documentFormatError("找不到幻灯片条目")
        }
        list.removeChild(listNode)
        package.removeRelationship(from: "ppt/presentation.xml", id: target.relationshipID)
        package.remove(target.path)
        package.remove(OOXMLPackage.relationshipsName(for: target.path))
        package.setXML(presentation, for: "ppt/presentation.xml")
        return "已删除第 \(target.index) 页幻灯片"
    }

    private mutating func moveSlide(_ args: OperationArguments) throws -> String {
        let from = try args.requiredInt("from")
        let to = try args.requiredInt("to")
        let presentation = try package.xml(for: "ppt/presentation.xml")
        guard let presRoot = presentation.root, let list = presRoot.firstChild(localName: "sldIdLst") else {
            throw SandWorkError.documentFormatError("presentation.xml 异常")
        }
        let children = list.childElements(localName: "sldId")
        guard from >= 1, from <= children.count, to >= 1, to <= children.count else {
            throw SandWorkError.documentFormatError("幻灯片位置超出范围")
        }
        if let sourceIndex = list.indexOfChild(children[from - 1]) {
            let node = children[from - 1].deepCopy()
            list.children.remove(at: sourceIndex)
            let remaining = list.childElements(localName: "sldId")
            if to >= remaining.count + 1 {
                list.append(node)
            } else if let targetIndex = list.indexOfChild(remaining[to - 1]) {
                list.insert(node, at: targetIndex)
            }
        }
        package.setXML(presentation, for: "ppt/presentation.xml")
        return "已将第 \(from) 页移动到第 \(to) 页"
    }

    private mutating func duplicateSlide(_ args: OperationArguments) throws -> String {
        let source = try resolveSlide(args)
        let all = try slides()
        guard let sourceXML = package.string(for: source.path) else {
            throw SandWorkError.documentFormatError("找不到幻灯片内容")
        }
        let partName = package.nextPartName(prefix: "ppt/slides/slide", suffix: ".xml")
        package.setString(sourceXML, for: partName)
        package.ensureOverrideContentType(partName: partName, contentType: "application/vnd.openxmlformats-officedocument.presentationml.slide+xml")
        let relsName = OOXMLPackage.relationshipsName(for: source.path)
        if let relsXML = package.string(for: relsName) {
            package.setString(relsXML, for: OOXMLPackage.relationshipsName(for: partName))
        }
        let rid = try package.addRelationship(from: "ppt/presentation.xml", type: "http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide", target: "slides/\((partName as NSString).lastPathComponent)")
        let presentation = try package.xml(for: "ppt/presentation.xml")
        guard let presRoot = presentation.root, let list = presRoot.firstChild(localName: "sldIdLst") else {
            throw SandWorkError.documentFormatError("presentation.xml 异常")
        }
        let maxID = list.childElements(localName: "sldId").compactMap { Int($0.attribute("id") ?? "") }.max() ?? 255
        let newNode = XMLNode(name: "p:sldId", attributes: [("id", "\(maxID + 1)"), ("r:id", rid)], selfClosing: true)
        let targetIndex = all.firstIndex(where: { $0.index == source.index }) ?? 0
        if targetIndex + 1 < list.childElements(localName: "sldId").count,
           let idx = list.indexOfChild(list.childElements(localName: "sldId")[targetIndex + 1]) {
            list.insert(newNode, at: idx)
        } else {
            list.append(newNode)
        }
        package.setXML(presentation, for: "ppt/presentation.xml")
        return "已复制第 \(source.index) 页幻灯片"
    }

    // MARK: - Tables

    private mutating func addTable(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        guard let rows = args.stringMatrix("rows"), !rows.isEmpty else {
            throw SandWorkError.documentFormatError("pptx_add_table 需要 rows（二维字符串数组）")
        }
        let columnCount = max(1, rows.map(\.count).max() ?? 1)
        let width = args.double("width") ?? 6
        let height = args.double("height") ?? Double(rows.count) * 0.5
        let x = args.double("x") ?? 1
        let y = args.double("y") ?? 1
        let cx = Int(max(1, width) * 914400)
        let cy = Int(max(1, height) * 914400)
        let colWidth = max(1, cx / columnCount)
        let rowHeight = max(1, cy / rows.count)

        var grid = ""
        for _ in 0..<columnCount { grid += "<a:gridCol w=\"\(colWidth)\"/>" }
        var rowsXML = ""
        for values in rows {
            rowsXML += "<a:tr h=\"\(rowHeight)\">"
            for col in 0..<columnCount {
                let text = values.element(at: col) ?? ""
                rowsXML += "<a:tc><a:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang=\"zh-CN\" dirty=\"0\"/><a:t>\(XMLSupport.escape(text))</a:t></a:r></a:p></a:txBody><a:tcPr/></a:tc>"
            }
            rowsXML += "</a:tr>"
        }
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let id = nextShapeID(in: slideRoot)
        let frameXML = """
        <p:graphicFrame><p:nvGraphicFramePr><p:cNvPr id="\(id)" name="表格 \(id)"/><p:cNvGraphicFramePr><a:graphicFrameLocks noGrp="1"/></p:cNvGraphicFramePr><p:nvPr/></p:nvGraphicFramePr><p:xfrm><a:off x="\(Int(x * 914400))" y="\(Int(y * 914400))"/><a:ext cx="\(cx)" cy="\(cy)"/></p:xfrm><a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/table"><a:tbl><a:tblPr firstRow="1" bandRow="1"/><a:tblGrid>\(grid)</a:tblGrid>\(rowsXML)</a:tbl></a:graphicData></a:graphic></p:graphicFrame>
        """
        let fragments = try PptxStructuredEditor.fragments(frameXML)
        guard let frame = fragments.first, let treeNode = spTree(in: slideRoot) else {
            throw SandWorkError.documentFormatError("无法创建表格")
        }
        treeNode.append(frame)
        package.setXML(tree, for: info.path)
        return "已在第 \(info.index) 页添加 \(rows.count) 行 × \(columnCount) 列的表格"
    }

    private func tableNode(in slideRoot: XMLNode, tableIndex: Int) throws -> XMLNode {
        let tables = slideRoot.descendants(localName: "tbl")
        guard tableIndex >= 1, tableIndex <= tables.count else {
            throw SandWorkError.documentFormatError("表格索引 \(tableIndex) 超出范围（共 \(tables.count) 个表格）")
        }
        return tables[tableIndex - 1]
    }

    private func tableCell(in table: XMLNode, row: Int, column: Int) throws -> XMLNode {
        let rows = table.childElements(localName: "tr")
        guard row >= 1, row <= rows.count else {
            throw SandWorkError.documentFormatError("行索引 \(row) 超出范围（共 \(rows.count) 行）")
        }
        let cells = rows[row - 1].childElements(localName: "tc")
        guard column >= 1, column <= cells.count else {
            throw SandWorkError.documentFormatError("列索引 \(column) 超出范围（共 \(cells.count) 列）")
        }
        return cells[column - 1]
    }

    private func setCellText(_ cell: XMLNode, text: String) {
        let txBody = cell.firstChild(localName: "txBody") ?? {
            let node = XMLNode(name: "a:txBody"); cell.insert(node, at: 0); return node
        }()
        let tcPr = cell.firstChild(localName: "tcPr")?.deepCopy()
        cell.children = []
        cell.append(txBody)
        if let tcPr { cell.append(tcPr) }
        setTextBody(txBody, text: text)
    }

    private mutating func setCell(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let table = try tableNode(in: slideRoot, tableIndex: args.int("table") ?? 1)
        let cell = try tableCell(in: table, row: try args.requiredInt("row"), column: try args.requiredInt("column"))
        setCellText(cell, text: try args.requiredString("text"))
        package.setXML(tree, for: info.path)
        return "已设置第 \(info.index) 页表格单元格内容"
    }

    private mutating func insertTableRow(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let table = try tableNode(in: slideRoot, tableIndex: args.int("table") ?? 1)
        let rows = table.childElements(localName: "tr")
        guard let first = rows.first else { throw SandWorkError.documentFormatError("表格为空") }
        let after = args.int("after_row") ?? rows.count
        let reference = rows[min(max(after - 1, 0), rows.count - 1)]
        let newRow = reference.deepCopy()
        let columns = newRow.childElements(localName: "tc").count
        let values = args.stringArray("values") ?? []
        for (offset, cell) in newRow.childElements(localName: "tc").enumerated() where offset < columns {
            setCellText(cell, text: values.element(at: offset) ?? "")
        }
        if after == 0, let idx = table.indexOfChild(first) {
            table.insert(newRow, at: idx)
        } else if let idx = table.indexOfChild(reference) {
            table.insert(newRow, at: idx + 1)
        }
        package.setXML(tree, for: info.path)
        return "已在第 \(info.index) 页表格第 \(after) 行后插入一行"
    }

    private mutating func deleteTableRow(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let table = try tableNode(in: slideRoot, tableIndex: args.int("table") ?? 1)
        let rows = table.childElements(localName: "tr")
        let row = try args.requiredInt("row")
        guard rows.count > 1, row >= 1, row <= rows.count else {
            throw SandWorkError.documentFormatError("无法删除该行（行索引或至少保留一行）")
        }
        table.removeChild(rows[row - 1])
        package.setXML(tree, for: info.path)
        return "已删除第 \(info.index) 页表格第 \(row) 行"
    }

    private mutating func insertTableColumn(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let table = try tableNode(in: slideRoot, tableIndex: args.int("table") ?? 1)
        let grid = table.firstChild(localName: "tblGrid")
        let gridCols = grid?.childElements(localName: "gridCol") ?? []
        let afterColumn = args.int("after_column") ?? gridCols.count
        let values = args.stringArray("values") ?? []
        let colWidth = gridCols.first?.attribute("w") ?? "914400"
        if let grid {
            let node = XMLNode(name: "a:gridCol", attributes: [("w", colWidth)], selfClosing: true)
            if afterColumn == 0, let first = gridCols.first, let idx = grid.indexOfChild(first) {
                grid.insert(node, at: idx)
            } else if let lastIndex = gridCols.element(at: min(afterColumn - 1, gridCols.count - 1)), let idx = grid.indexOfChild(lastIndex) {
                grid.insert(node, at: idx + 1)
            } else { grid.append(node) }
        }
        for (rowOffset, row) in table.childElements(localName: "tr").enumerated() {
            let cells = row.childElements(localName: "tc")
            guard let reference = cells.element(at: afterColumn == 0 ? 0 : min(afterColumn - 1, cells.count - 1)) else { continue }
            let newCell = reference.deepCopy()
            setCellText(newCell, text: values.element(at: rowOffset) ?? "")
            if let idx = row.indexOfChild(reference) {
                row.insert(newCell, at: afterColumn == 0 ? idx : idx + 1)
            }
        }
        package.setXML(tree, for: info.path)
        return "已在第 \(info.index) 页表格第 \(afterColumn) 列后插入一列"
    }

    private mutating func deleteTableColumn(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let table = try tableNode(in: slideRoot, tableIndex: args.int("table") ?? 1)
        let column = try args.requiredInt("column")
        let rows = table.childElements(localName: "tr")
        guard let firstCells = rows.first?.childElements(localName: "tc"), firstCells.count > 1, column >= 1, column <= firstCells.count else {
            throw SandWorkError.documentFormatError("无法删除该列（列索引或至少保留一列）")
        }
        for row in rows {
            let cells = row.childElements(localName: "tc")
            if column <= cells.count { row.removeChild(cells[column - 1]) }
        }
        if let grid = table.firstChild(localName: "tblGrid") {
            let cols = grid.childElements(localName: "gridCol")
            if column <= cols.count { grid.removeChild(cols[column - 1]) }
        }
        package.setXML(tree, for: info.path)
        return "已删除第 \(info.index) 页表格第 \(column) 列"
    }

    // MARK: - Charts & SmartArt

    private mutating func addChart(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let spec = try ChartSpec.from(args)
        let chartPart = package.nextPartName(prefix: "ppt/charts/chart", suffix: ".xml")
        package.ensureOverrideContentType(partName: chartPart, contentType: OOXMLNamespace.chartContentType)
        let externalDataID = try ChartSupport.embedWorkbook(in: &package, chartPart: chartPart, spec: spec)
        package.setString(ChartSupport.makeChartXML(spec: spec, externalDataID: externalDataID), for: chartPart)
        let rid = try package.addRelationship(from: info.path, type: OOXMLNamespace.chartRel, target: "../charts/\((chartPart as NSString).lastPathComponent)")
        let x = args.double("x") ?? 1, y = args.double("y") ?? 1
        let width = args.double("width") ?? 5, height = args.double("height") ?? 3
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let id = nextShapeID(in: slideRoot)
        let frameXML = """
        <p:graphicFrame><p:nvGraphicFramePr><p:cNvPr id="\(id)" name="图表 \(id)"/><p:cNvGraphicFramePr/><p:nvPr/></p:nvGraphicFramePr><p:xfrm><a:off x="\(Int(x * 914400))" y="\(Int(y * 914400))"/><a:ext cx="\(Int(width * 914400))" cy="\(Int(height * 914400))"/></p:xfrm><a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/chart"><c:chart r:id="\(rid)"/></a:graphicData></a:graphic></p:graphicFrame>
        """
        let fragments = try PptxStructuredEditor.fragments(frameXML)
        guard let frame = fragments.first, let treeNode = spTree(in: slideRoot) else {
            throw SandWorkError.documentFormatError("无法创建图表")
        }
        slideRoot.ensureNamespace(prefix: "c", uri: OOXMLNamespace.c)
        treeNode.append(frame)
        package.setXML(tree, for: info.path)
        return "已在第 \(info.index) 页创建图表 \(spec.type)"
    }

    private func chartParts(in slideRoot: XMLNode, slidePath: String) -> [String] {
        let rels = package.relationships(for: slidePath)
        var parts: [String] = []
        for ref in slideRoot.descendants(localName: "chart") {
            guard let rid = ref.attribute("r:id"), let rel = rels.first(where: { $0.id == rid }) else { continue }
            parts.append(OOXMLPackage.resolveTarget(rel.target, relativeTo: slidePath))
        }
        return parts
    }

    private mutating func updateChart(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let parts = chartParts(in: slideRoot, slidePath: info.path)
        let index = try args.requiredInt("chart")
        guard index >= 1, index <= parts.count else {
            throw SandWorkError.documentFormatError("图表索引 \(index) 超出范围（共 \(parts.count) 个图表）")
        }
        let chartTree = try package.xml(for: parts[index - 1])
        if let spec = try ChartSupport.update(tree: chartTree, args: args) {
            ChartSupport.refreshEmbeddedWorkbook(in: &package, chartPart: parts[index - 1], spec: spec)
        }
        package.setXML(chartTree, for: parts[index - 1])
        return "已更新第 \(info.index) 页第 \(index) 个图表"
    }

    private mutating func deleteChart(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let chartRefs = slideRoot.descendants(localName: "chart")
        let index = try args.requiredInt("chart")
        guard index >= 1, index <= chartRefs.count else {
            throw SandWorkError.documentFormatError("图表索引 \(index) 超出范围（共 \(chartRefs.count) 个图表）")
        }
        let chartRef = chartRefs[index - 1]
        if let rid = chartRef.attribute("r:id"), let rel = package.relationships(for: info.path).first(where: { $0.id == rid }) {
            let part = OOXMLPackage.resolveTarget(rel.target, relativeTo: info.path)
            package.removeRelationship(from: info.path, id: rid)
            package.remove(part)
        }
        if !slideRoot.removeNearestAncestor(of: chartRef, where: { $0.localName == "graphicFrame" }) {
            _ = slideRoot.removeNearestAncestor(of: chartRef, where: { $0.localName == "sp" })
        }
        package.setXML(tree, for: info.path)
        return "已删除第 \(info.index) 页第 \(index) 个图表"
    }

    private mutating func addSmartArt(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let nodes = args.stringArray("nodes") ?? []
        guard !nodes.isEmpty else { throw SandWorkError.documentFormatError("pptx_add_smartart 需要 nodes") }
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let id = nextShapeID(in: slideRoot)
        let width = args.double("width") ?? 6, height = args.double("height") ?? 3
        let x = args.double("x") ?? 1, y = args.double("y") ?? 1
        let refs = try SmartArtSupport.create(in: &package, hostPart: info.path, partPrefix: "ppt/diagrams/", targetPrefix: "../diagrams/", nodes: nodes, widthPt: width * 72, heightPt: height * 72, docPrID: id, layoutKind: "pptx")
        let frameXML = """
        <p:graphicFrame><p:nvGraphicFramePr><p:cNvPr id="\(id)" name="SmartArt \(id)"/><p:cNvGraphicFramePr/><p:nvPr/></p:nvGraphicFramePr><p:xfrm><a:off x="\(Int(x * 914400))" y="\(Int(y * 914400))"/><a:ext cx="\(Int(width * 914400))" cy="\(Int(height * 914400))"/></p:xfrm><a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/diagram"><dgm:relIds r:dm="\(refs.dm)" r:lo="\(refs.lo)" r:qs="\(refs.qs)" r:cs="\(refs.cs)" r:dr="\(refs.dr)"/></a:graphicData></a:graphic></p:graphicFrame>
        """
        let fragments = try PptxStructuredEditor.fragments(frameXML, extraNamespaces: "xmlns:dgm=\"\(OOXMLNamespace.dgm)\"")
        guard let frame = fragments.first, let treeNode = spTree(in: slideRoot) else {
            throw SandWorkError.documentFormatError("无法创建 SmartArt")
        }
        slideRoot.ensureNamespace(prefix: "dgm", uri: OOXMLNamespace.dgm)
        treeNode.append(frame)
        package.setXML(tree, for: info.path)
        return "已在第 \(info.index) 页创建 SmartArt（\(nodes.count) 个节点）"
    }

    private mutating func updateSmartArt(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let relIds = slideRoot.descendants(localName: "relIds")
        let index = try args.requiredInt("smartart")
        guard index >= 1, index <= relIds.count else {
            throw SandWorkError.documentFormatError("SmartArt 索引 \(index) 超出范围（共 \(relIds.count) 个）")
        }
        guard let dm = relIds[index - 1].attribute("r:dm"), let rel = package.relationships(for: info.path).first(where: { $0.id == dm }) else {
            throw SandWorkError.documentFormatError("SmartArt 数据关系缺失")
        }
        let part = OOXMLPackage.resolveTarget(rel.target, relativeTo: info.path)
        if args.raw["node"] != nil, args.raw["text"] != nil {
            try SmartArtSupport.setNodeText(in: &package, partName: part, nodeIndex: try args.requiredInt("node"), text: try args.requiredString("text"))
            return "已更新第 \(info.index) 页 SmartArt \(index) 节点文本"
        }
        if args.bool("add_node"), let text = args.string("text") {
            try SmartArtSupport.addNode(in: &package, partName: part, text: text)
            return "已向第 \(info.index) 页 SmartArt \(index) 添加节点"
        }
        if let nodeIndex = args.int("delete_node") {
            try SmartArtSupport.deleteNode(in: &package, partName: part, nodeIndex: nodeIndex)
            return "已删除第 \(info.index) 页 SmartArt \(index) 的节点 \(nodeIndex)"
        }
        throw SandWorkError.documentFormatError("pptx_update_smartart 需要 node+text、add_node+text 或 delete_node")
    }

    // MARK: - Transition / animation / notes / background

    private mutating func setTransition(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        slideRoot.removeAllChildren(localName: "transition")
        let effect = (args.string("effect") ?? "fade").lowercased()
        guard effect != "none" else {
            package.setXML(tree, for: info.path)
            return "已移除第 \(info.index) 页的切换效果"
        }
        let speed = args.string("speed") ?? "med"
        let transition = XMLNode(name: "p:transition", attributes: [("spd", speed)])
        switch effect {
        case "fade": transition.append(XMLNode(name: "p:fade", selfClosing: true))
        case "push": transition.append(XMLNode(name: "p:push", attributes: [("dir", args.string("direction") ?? "l")], selfClosing: true))
        case "wipe": transition.append(XMLNode(name: "p:wipe", attributes: [("dir", args.string("direction") ?? "l")], selfClosing: true))
        case "split": transition.append(XMLNode(name: "p:split", attributes: [("orient", "horz"), ("dir", "out")], selfClosing: true))
        case "zoom": transition.append(XMLNode(name: "p:zoom", selfClosing: true))
        case "cut": transition.append(XMLNode(name: "p:cut", selfClosing: true))
        case "dissolve": transition.append(XMLNode(name: "p:dissolve", selfClosing: true))
        case "cover": transition.append(XMLNode(name: "p:cover", attributes: [("dir", "l")], selfClosing: true))
        default: transition.append(XMLNode(name: "p:fade", selfClosing: true))
        }
        insertSlideChild(transition, into: slideRoot, after: ["cSld", "clrMapOvr"], before: ["timing", "extLst"])
        package.setXML(tree, for: info.path)
        return "已设置第 \(info.index) 页切换效果为 \(effect)"
    }

    private mutating func setAnimation(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        let shape = try resolveShape(in: slideRoot, args: args)
        guard let shapeID = shapeID(of: shape) else {
            throw SandWorkError.documentFormatError("形状缺少 ID，无法添加动画")
        }
        let effect = (args.string("effect") ?? "fadeIn").lowercased()
        let duration = Int((args.double("duration") ?? 0.5) * 1000)
        let start = args.string("start") ?? "onClick"
        let delay: String
        let nodeType: String
        switch start {
        case "withPrevious": delay = "0"; nodeType = "withEffect"
        case "afterPrevious": delay = "0"; nodeType = "afterEffect"
        default: delay = "indefinite"; nodeType = "clickEffect"
        }
        let filter: String
        let presetID: Int
        let presetClass: String
        switch effect {
        case "appear": filter = "appear"; presetID = 1; presetClass = "entr"
        case "flyIn": filter = "slide(fromBottom)"; presetID = 2; presetClass = "entr"
        case "zoomIn", "zoom": filter = "zoom(in)"; presetID = 23; presetClass = "entr"
        case "wipe": filter = "wipe(right)"; presetID = 22; presetClass = "entr"
        case "fadeOut": filter = "fade(out)"; presetID = 10; presetClass = "exit"
        case "disappear": filter = "disappear"; presetID = 1; presetClass = "exit"
        default: filter = "fade(in)"; presetID = 10; presetClass = "entr"
        }
        slideRoot.removeAllChildren(localName: "timing")
        let timingXML = """
        <p:timing><p:tnLst><p:par><p:cTn id="1" dur="indefinite" restart="never" nodeType="tmRoot"><p:childTnLst><p:seq concurrent="1" nextAc="seek"><p:cTn id="2" dur="indefinite" nodeType="mainSeq"><p:childTnLst><p:par><p:cTn id="3" fill="hold"><p:stCondLst><p:cond delay="indefinite"/></p:stCondLst><p:childTnLst><p:par><p:cTn id="4" fill="hold"><p:stCondLst><p:cond delay="0"/></p:stCondLst><p:childTnLst><p:par><p:cTn id="5" presetID="\(presetID)" presetClass="\(presetClass)" presetSubtype="0" fill="hold" grpId="0" nodeType="\(nodeType)"><p:stCondLst><p:cond delay="\(delay)"/></p:stCondLst><p:childTnLst><p:set><p:cBhvr><p:cTn id="6" dur="1" fill="hold"><p:stCondLst><p:cond delay="0"/></p:stCondLst></p:cTn><p:tgtEl><p:spTgt spid="\(shapeID)"/></p:tgtEl><p:attrNameLst><p:attrName>style.visibility</p:attrName></p:attrNameLst></p:cBhvr><p:to><p:strVal val="visible"/></p:to></p:set><p:animEffect transition="in" filter="\(filter)"><p:cBhvr><p:cTn id="7" dur="\(duration)"/><p:tgtEl><p:spTgt spid="\(shapeID)"/></p:tgtEl></p:cBhvr></p:animEffect></p:childTnLst></p:cTn></p:par></p:childTnLst></p:cTn></p:par></p:childTnLst></p:cTn></p:par></p:childTnLst></p:cTn><p:prevCondLst><p:cond evt="onPrev" delay="0"><p:tgtEl><p:sldTgt/></p:tgtEl></p:cond></p:prevCondLst><p:nextCondLst><p:cond evt="onNext" delay="0"><p:tgtEl><p:sldTgt/></p:tgtEl></p:cond></p:nextCondLst></p:seq></p:childTnLst></p:cTn></p:par></p:tnLst></p:timing>
        """
        let fragments = try PptxStructuredEditor.fragments(timingXML)
        guard let timing = fragments.first else { throw SandWorkError.documentFormatError("无法生成动画") }
        insertSlideChild(timing, into: slideRoot, after: ["cSld", "clrMapOvr", "transition"], before: ["extLst"])
        package.setXML(tree, for: info.path)
        return "已为第 \(info.index) 页形状 \(args.int("shape") ?? 0) 添加动画 \(effect)"
    }

    private mutating func clearAnimations(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        slideRoot.removeAllChildren(localName: "timing")
        package.setXML(tree, for: info.path)
        return "已清除第 \(info.index) 页的全部动画"
    }

    private func insertSlideChild(_ node: XMLNode, into slideRoot: XMLNode, after afterNames: [String], before beforeNames: [String]) {
        if let child = slideRoot.childElements.first(where: { beforeNames.contains($0.localName) }), let index = slideRoot.indexOfChild(child) {
            slideRoot.insert(node, at: index)
            return
        }
        for name in afterNames.reversed() {
            if let sibling = slideRoot.firstChild(localName: name), let index = slideRoot.indexOfChild(sibling) {
                slideRoot.insert(node, at: index + 1)
                return
            }
        }
        slideRoot.append(node)
    }

    private mutating func setBackground(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        guard let cSld = slideRoot.firstChild(localName: "cSld") else {
            throw SandWorkError.documentFormatError("幻灯片缺少 cSld")
        }
        cSld.removeAllChildren(localName: "bg")
        let color = args.string("color") ?? "FFFFFF"
        let bg = XMLNode(name: "p:bg")
        let bgPr = XMLNode(name: "p:bgPr")
        let fill = XMLNode(name: "a:solidFill")
        fill.append(XMLNode(name: "a:srgbClr", attributes: [("val", hexColor(color))], selfClosing: true))
        bgPr.append(fill)
        bgPr.append(XMLNode(name: "a:effectLst", selfClosing: true))
        bg.append(bgPr)
        cSld.insert(bg, at: 0)
        package.setXML(tree, for: info.path)
        return "已设置第 \(info.index) 页背景色"
    }

    private mutating func clearSlide(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let tree = try loadSlide(info)
        let slideRoot = try root(tree)
        guard let treeNode = spTree(in: slideRoot) else { return "幻灯片为空" }
        for shape in shapeNodes(in: slideRoot) {
            treeNode.removeChild(shape)
        }
        slideRoot.removeAllChildren(localName: "timing")
        package.setXML(tree, for: info.path)
        return "已清空第 \(info.index) 页的内容"
    }

    // MARK: - Notes

    private func notesPart(for info: SlideInfo) -> String? {
        if let rel = package.relationships(for: info.path).first(where: { $0.type.hasSuffix("/notesSlide") }) {
            return OOXMLPackage.resolveTarget(rel.target, relativeTo: info.path)
        }
        return nil
    }

    private mutating func setNotes(_ args: OperationArguments) throws -> String {
        let info = try resolveSlide(args)
        let text = try args.requiredString("text")
        if let existing = notesPart(for: info), var notesXML = package.string(for: existing), let notesTree = try? XMLTree.parse(notesXML), let notesRoot = notesTree.root {
            let textNodes = notesRoot.descendants(localName: "t")
            if let first = textNodes.first {
                first.setTextContent(text)
                for other in textNodes.dropFirst() { other.setTextContent("") }
            } else {
                // Add a text box to the notes shapes.
                let id = (notesRoot.descendants(localName: "cNvPr").compactMap { $0.attribute("id").flatMap(Int.init) }.max() ?? 1) + 1
                let shapeXML = shapeXML(shapeID: id, name: "备注", preset: "rect", x: 0.5, y: 0.5, width: 6, height: 3, fill: nil, line: nil, text: text, textArgs: args)
                let fragments = try PptxStructuredEditor.fragments(shapeXML)
                if let shape = fragments.first, let treeNode = notesRoot.descendants(localName: "spTree").first {
                    treeNode.append(shape)
                }
            }
            package.setXML(notesTree, for: existing)
            notesXML = ""
            return "已设置第 \(info.index) 页备注"
        }
        // Create a notes slide referencing the notes master when present.
        guard let notesMaster = package.names.first(where: { $0.hasPrefix("ppt/notesMasters/notesMaster") && $0.hasSuffix(".xml") }) else {
            throw SandWorkError.documentFormatError("演示文稿缺少备注母版，无法新建备注")
        }
        let partName = package.nextPartName(prefix: "ppt/notesSlides/notesSlide", suffix: ".xml")
        let notesXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:notes xmlns:a="\(OOXMLNamespace.a)" xmlns:r="\(OOXMLNamespace.r)" xmlns:p="\(OOXMLNamespace.p)"><p:cSld><p:spTree><p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/><p:sp><p:nvSpPr><p:cNvPr id="2" name="备注占位符"/><p:cNvSpPr><a:spLocks noGrp="1"/></p:cNvSpPr><p:nvPr><p:ph type="body" sz="quarter" idx="1"/></p:nvPr></p:nvSpPr><p:spPr/><p:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang="zh-CN" dirty="0"/><a:t>\(XMLSupport.escape(text))</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:notes>
        """
        package.setString(notesXML, for: partName)
        package.ensureOverrideContentType(partName: partName, contentType: "application/vnd.openxmlformats-officedocument.presentationml.notesSlide+xml")
        _ = try package.addRelationship(from: partName, type: "http://schemas.openxmlformats.org/officeDocument/2006/relationships/notesMaster", target: relativePath(from: partName, to: notesMaster))
        _ = try package.addRelationship(from: partName, type: "http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide", target: relativePath(from: partName, to: info.path))
        _ = try package.addRelationship(from: info.path, type: "http://schemas.openxmlformats.org/officeDocument/2006/relationships/notesSlide", target: relativePath(from: info.path, to: partName))
        return "已为第 \(info.index) 页创建备注"
    }

    // MARK: - XML helpers

    private func hexColor(_ value: String) -> String {
        var color = value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "").uppercased()
        if color.count == 3 {
            color = color.map { "\($0)\($0)" }.joined()
        }
        return color.count == 6 ? color : "000000"
    }

    static func fragments(_ xml: String, extraNamespaces: String = "") throws -> [XMLNode] {
        let wrapper = "<root xmlns:p=\"\(OOXMLNamespace.p)\" xmlns:a=\"\(OOXMLNamespace.a)\" xmlns:r=\"\(OOXMLNamespace.r)\" xmlns:c=\"\(OOXMLNamespace.c)\" \(extraNamespaces)>\(xml)</root>"
        let parsed = try XMLTree.parse(wrapper)
        return parsed.root?.childElements ?? []
    }
}

extension PptxHandler {
    public func inspectStructured(from url: URL) throws -> String {
        try PptxStructuredEditor(url: url).inspect()
    }

    public func applyStructured(operationsJSON: String, to url: URL) throws -> String {
        var editor = try PptxStructuredEditor(url: url)
        return try editor.apply(operationsJSON: operationsJSON)
    }
}