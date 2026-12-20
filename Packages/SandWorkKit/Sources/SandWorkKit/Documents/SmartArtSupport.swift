import Foundation
import CoreGraphics
import CoreText
import ImageIO

struct SmartArtRefs {
    let dm: String
    let lo: String
    let qs: String
    let cs: String
    let dr: String
}

/// Builds and edits DrawingML diagram (SmartArt) parts without external dependencies.
enum SmartArtSupport {
    static func create(in package: inout OOXMLPackage,
                       hostPart: String,
                       partPrefix: String,
                       targetPrefix: String,
                       nodes: [String],
                       widthPt: Double,
                       heightPt: Double,
                       docPrID: Int,
                       layoutKind: String) throws -> SmartArtRefs {
        let dataPart = package.nextPartName(prefix: "\(partPrefix)data", suffix: ".xml")
        let layoutPart = package.nextPartName(prefix: "\(partPrefix)layout", suffix: ".xml")
        let stylePart = package.nextPartName(prefix: "\(partPrefix)quickStyle", suffix: ".xml")
        let colorsPart = package.nextPartName(prefix: "\(partPrefix)colors", suffix: ".xml")
        let drawingPart = package.nextPartName(prefix: "\(partPrefix)drawing", suffix: ".xml")

        package.setString(makeDataXML(nodes: nodes), for: dataPart)
        package.setString(makeLayoutXML(), for: layoutPart)
        package.setString(makeQuickStyleXML(), for: stylePart)
        package.setString(makeColorsXML(), for: colorsPart)
        package.setString(makeDrawingXML(nodes: nodes, widthPt: widthPt, heightPt: heightPt, docPrID: docPrID), for: drawingPart)

        package.ensureOverrideContentType(partName: dataPart, contentType: OOXMLNamespace.diagramDataContentType)
        package.ensureOverrideContentType(partName: layoutPart, contentType: OOXMLNamespace.diagramLayoutContentType)
        package.ensureOverrideContentType(partName: stylePart, contentType: OOXMLNamespace.diagramStyleContentType)
        package.ensureOverrideContentType(partName: colorsPart, contentType: OOXMLNamespace.diagramColorsContentType)
        package.ensureOverrideContentType(partName: drawingPart, contentType: OOXMLNamespace.diagramDrawingContentType)

        func relativeTarget(_ partName: String) -> String {
            let basename = (partName as NSString).lastPathComponent
            return targetPrefix + basename
        }
        let dm = try package.addRelationship(from: hostPart, type: OOXMLNamespace.diagramDataRel, target: relativeTarget(dataPart))
        let lo = try package.addRelationship(from: hostPart, type: OOXMLNamespace.diagramLayoutRel, target: relativeTarget(layoutPart))
        let qs = try package.addRelationship(from: hostPart, type: OOXMLNamespace.diagramStyleRel, target: relativeTarget(stylePart))
        let cs = try package.addRelationship(from: hostPart, type: OOXMLNamespace.diagramColorsRel, target: relativeTarget(colorsPart))
        let dr = try package.addRelationship(from: hostPart, type: OOXMLNamespace.diagramDrawingRel, target: relativeTarget(drawingPart))

        // Each data part points at its cached drawing.
        _ = try? package.addRelationship(from: dataPart, type: OOXMLNamespace.diagramDrawingRel, target: (drawingPart as NSString).lastPathComponent)
        return SmartArtRefs(dm: dm, lo: lo, qs: qs, cs: cs, dr: dr)
    }

    static func makeDataXML(nodes: [String]) -> String {
        var points = """
        <dgm:pt modelId="0" type="doc"><dgm:prSet/><dgm:spPr/><dgm:t><a:bodyPr/><a:lstStyle/><a:p/></dgm:t></dgm:pt>
        """
        var connections = ""
        for (offset, text) in nodes.enumerated() {
            let modelID = offset + 1
            points += """
            <dgm:pt modelId="\(modelID)"><dgm:prSet/><dgm:spPr/><dgm:t><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang="zh-CN" dirty="0"/><a:t>\(escape(text))</a:t></a:r></a:p></dgm:t></dgm:pt>
            """
            connections += """
            <dgm:cxn modelId="\(1000 + offset)" srcId="0" destId="\(modelID)" srcOrd="\(offset)" destOrd="0" parTransId="\(2000 + offset)" sibTransId="\(3000 + offset)"/>
            """
        }
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <dgm:dataModel xmlns:dgm="\(OOXMLNamespace.dgm)" xmlns:a="\(OOXMLNamespace.a)"><dgm:ptLst>\(points)</dgm:ptLst><dgm:cxnLst>\(connections)</dgm:cxnLst><dgm:bg/><dgm:whole/></dgm:dataModel>
        """
    }

    static func makeLayoutXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <dgm:layoutDef xmlns:dgm="\(OOXMLNamespace.dgm)" xmlns:a="\(OOXMLNamespace.a)"><dgm:title val=""/><dgm:desc val=""/><dgm:catLst/><dgm:sampData><dgm:dataModel><dgm:ptLst><dgm:pt modelId="0" type="doc"><dgm:prSet/><dgm:spPr/><dgm:t><a:bodyPr/><a:lstStyle/><a:p/></dgm:t></dgm:pt><dgm:pt modelId="1"><dgm:prSet/><dgm:spPr/><dgm:t><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang="zh-CN"/><a:t>Text</a:t></a:r></a:p></dgm:t></dgm:pt></dgm:ptLst><dgm:cxnLst><dgm:cxn modelId="2" srcId="0" destId="1" srcOrd="0" destOrd="0" parTransId="3" sibTransId="4"/></dgm:cxnLst><dgm:bg/><dgm:whole/></dgm:dataModel></dgm:sampData><dgm:styleData><dgm:dataModel><dgm:ptLst><dgm:pt modelId="0" type="doc"><dgm:prSet/><dgm:spPr/><dgm:t><a:bodyPr/><a:lstStyle/><a:p/></dgm:t></dgm:pt><dgm:pt modelId="1"><dgm:prSet/><dgm:spPr/><dgm:t><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang="zh-CN"/><a:t>Text</a:t></a:r></a:p></dgm:t></dgm:pt></dgm:ptLst><dgm:cxnLst><dgm:cxn modelId="2" srcId="0" destId="1" srcOrd="0" destOrd="0" parTransId="3" sibTransId="4"/></dgm:cxnLst><dgm:bg/><dgm:whole/></dgm:dataModel></dgm:styleData><dgm:clrData><dgm:dataModel><dgm:ptLst><dgm:pt modelId="0" type="doc"><dgm:prSet/><dgm:spPr/><dgm:t><a:bodyPr/><a:lstStyle/><a:p/></dgm:t></dgm:pt><dgm:pt modelId="1"><dgm:prSet/><dgm:spPr/><dgm:t><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang="zh-CN"/><a:t>Text</a:t></a:r></a:p></dgm:t></dgm:pt></dgm:ptLst><dgm:cxnLst><dgm:cxn modelId="2" srcId="0" destId="1" srcOrd="0" destOrd="0" parTransId="3" sibTransId="4"/></dgm:cxnLst><dgm:bg/><dgm:whole/></dgm:dataModel></dgm:clrData><dgm:layoutNode name="linear"><dgm:alg type="lin"/><dgm:shape type="none"/><dgm:presOf/><dgm:constrLst/><dgm:ruleLst/><dgm:forEach name="a" axis="ch"><dgm:layoutNode name="a"><dgm:alg type="tx"/><dgm:shape type="roundRect"/><dgm:presOf axis="desOrSelf" ptType="node"/><dgm:constrLst/><dgm:ruleLst/></dgm:layoutNode></dgm:forEach></dgm:layoutNode></dgm:layoutDef>
        """
    }

    static func makeQuickStyleXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <dgm:styleDef xmlns:dgm="\(OOXMLNamespace.dgm)" xmlns:a="\(OOXMLNamespace.a)"><dgm:title val=""/><dgm:desc val=""/><dgm:catLst/><dgm:scene3d/><dgm:styleLbl name="node0"><dgm:scene3d/><dgm:sp3d/><dgm:txPr><a:p><a:pPr/></a:p></dgm:txPr><dgm:style><a:lnRef idx="1"><a:scrgbClr r="0" g="0" b="0"/></a:lnRef><a:fillRef idx="1"><a:scrgbClr r="0" g="0" b="0"/></a:fillRef><a:effectRef idx="0"><a:scrgbClr r="0" g="0" b="0"/></a:effectRef><a:fontRef idx="minor"><a:scrgbClr r="0" g="0" b="0"/></a:fontRef></dgm:style></dgm:styleLbl></dgm:styleDef>
        """
    }

    static func makeColorsXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <dgm:colorsDef xmlns:dgm="\(OOXMLNamespace.dgm)" xmlns:a="\(OOXMLNamespace.a)"><dgm:title val=""/><dgm:desc val=""/><dgm:catLst/><dgm:styleLbl name="node0"><dgm:fillClrLst meth="repeat"><a:schemeClr val="accent1"/></dgm:fillClrLst><dgm:linClrLst meth="repeat"><a:srgbClr val="FFFFFF"/></dgm:linClrLst><dgm:effectClrLst meth="repeat"><a:schemeClr val="accent1"/></dgm:effectClrLst><dgm:txLinClrLst meth="repeat"><a:srgbClr val="FFFFFF"/></dgm:txLinClrLst><dgm:txFillClrLst meth="repeat"><a:schemeClr val="lt1"/></dgm:txFillClrLst><dgm:txEffectClrLst meth="repeat"><a:schemeClr val="accent1"/></dgm:txEffectClrLst></dgm:styleLbl></dgm:colorsDef>
        """
    }

    static func makeDrawingXML(nodes: [String], widthPt: Double, heightPt: Double, docPrID: Int) -> String {
        let cx = ImageSupport.emu(points: widthPt)
        let cy = ImageSupport.emu(points: heightPt)
        let count = max(1, nodes.count)
        let boxWidth = max(1, cx / count - 40000)
        let boxHeight = max(1, cy - 80000)
        var shapes = ""
        for (offset, text) in nodes.enumerated() {
            let x = offset * (boxWidth + 40000) + 20000
            shapes += """
            <dsp:sp><dsp:nvSpPr><dsp:cNvPr id="\(offset + 2)" name="Node \(offset + 1)"/><dsp:cNvSpPr/></dsp:nvSpPr><dsp:spPr><a:xfrm><a:off x="\(x)" y="40000"/><a:ext cx="\(boxWidth)" cy="\(boxHeight)"/></a:xfrm><a:prstGeom prst="roundRect"><a:avLst/></a:prstGeom><a:solidFill><a:schemeClr val="accent1"/></a:solidFill><a:ln><a:solidFill><a:srgbClr val="FFFFFF"/></a:solidFill></a:ln></dsp:spPr><dsp:txBody><a:bodyPr anchor="ctr"/><a:lstStyle/><a:p><a:pPr algn="ctr"/><a:r><a:rPr lang="zh-CN" sz="1400" b="1"><a:solidFill><a:srgbClr val="FFFFFF"/></a:solidFill></a:rPr><a:t>\(escape(text))</a:t></a:r></a:p></dsp:txBody></dsp:sp>
            """
        }
        _ = docPrID
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <dgm:drawing xmlns:dgm="\(OOXMLNamespace.dgm)" xmlns:a="\(OOXMLNamespace.a)" xmlns:dsp="http://schemas.microsoft.com/office/drawing/2008/diagram"><dgm:spTree><dgm:nvGrpSpPr><dgm:cNvPr id="1" name=""/><dgm:cNvGrpSpPr/></dgm:nvGrpSpPr><dgm:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="\(cx)" cy="\(cy)"/><a:chOff x="0" y="0"/><a:chExt cx="\(cx)" cy="\(cy)"/></a:xfrm></dgm:grpSpPr>\(shapes)</dgm:spTree></dgm:drawing>
        """
    }

    // MARK: - Inspect / edit

    static func nodePoints(in tree: XMLTree) -> [XMLNode] {
        guard let root = tree.root else { return [] }
        return root.descendants(localName: "pt").filter { pt in
            guard let type = pt.attribute("type") else { return true } // normal nodes have no type attribute
            return type == "node"
        }
    }

    static func nodeTexts(in tree: XMLTree) -> [String] {
        nodePoints(in: tree).map { point in
            let text = point.firstChild(localName: "t")
            if let t = text {
                return t.descendants(localName: "t").map(\.textContent).joined()
            }
            return point.docText
        }
    }

    static func setNodeText(in package: inout OOXMLPackage, partName: String, nodeIndex: Int, text: String) throws {
        guard let xml = package.string(for: partName) else {
            throw SandWorkError.documentFormatError("找不到 SmartArt 数据部件")
        }
        let tree = try XMLTree.parse(xml)
        let points = nodePoints(in: tree)
        guard nodeIndex >= 1, nodeIndex <= points.count else {
            throw SandWorkError.documentFormatError("SmartArt 节点索引 \(nodeIndex) 超出范围（共 \(points.count) 个节点）")
        }
        let point = points[nodeIndex - 1]
        if let t = point.firstChild(localName: "t") {
            let textNodes = t.descendants(localName: "t")
            if let first = textNodes.first {
                first.setTextContent(text)
                for extra in textNodes.dropFirst() { extra.setTextContent("") }
            } else {
                let p = XMLNode(name: "a:p")
                let r = XMLNode(name: "a:r")
                let aT = XMLNode(name: "a:t", text: text)
                r.append(aT)
                p.append(r)
                t.append(p)
            }
        } else {
            let t = XMLNode(name: "dgm:t")
            t.append(XMLNode(name: "a:bodyPr", selfClosing: true))
            t.append(XMLNode(name: "a:lstStyle", selfClosing: true))
            let p = XMLNode(name: "a:p")
            let r = XMLNode(name: "a:r")
            r.append(XMLNode(name: "a:t", text: text))
            p.append(r)
            t.append(p)
            point.append(t)
        }
        package.setXML(tree, for: partName)
        try? refreshDrawingText(in: &package, dataPartName: partName, nodeIndex: nodeIndex, text: text, nodeCount: points.count)
    }

    static func addNode(in package: inout OOXMLPackage, partName: String, text: String) throws {
        guard let xml = package.string(for: partName) else {
            throw SandWorkError.documentFormatError("找不到 SmartArt 数据部件")
        }
        let tree = try XMLTree.parse(xml)
        guard let root = tree.root, let ptLst = root.firstChild(localName: "ptLst") else {
            throw SandWorkError.documentFormatError("SmartArt 数据部件缺少 ptLst")
        }
        let allPoints = ptLst.childElements(localName: "pt")
        let maxID = allPoints.compactMap { $0.attribute("modelId").flatMap(Int.init) }.max() ?? 0
        let newID = maxID + 1
        let newPoint = XMLNode(name: "dgm:pt", attributes: [("modelId", "\(newID)")])
        newPoint.append(XMLNode(name: "dgm:prSet", selfClosing: true))
        newPoint.append(XMLNode(name: "dgm:spPr", selfClosing: true))
        let t = XMLNode(name: "dgm:t")
        t.append(XMLNode(name: "a:bodyPr", selfClosing: true))
        t.append(XMLNode(name: "a:lstStyle", selfClosing: true))
        let p = XMLNode(name: "a:p")
        let r = XMLNode(name: "a:r")
        r.append(XMLNode(name: "a:t", text: text))
        p.append(r); t.append(p); newPoint.append(t)
        ptLst.append(newPoint)
        if let cxnLst = root.firstChild(localName: "cxnLst") {
            let order = allPoints.count - 1
            let cxn = XMLNode(name: "dgm:cxn", attributes: [
                ("modelId", "\(5000 + newID)"),
                ("srcId", "0"),
                ("destId", "\(newID)"),
                ("srcOrd", "\(order)"),
                ("destOrd", "0"),
                ("parTransId", "\(newID + 6000)"),
                ("sibTransId", "\(newID + 7000)")
            ], selfClosing: true)
            cxnLst.append(cxn)
        }
        package.setXML(tree, for: partName)
        try? refreshDrawingText(in: &package, dataPartName: partName, nodeIndex: nil, text: text, nodeCount: allPoints.count + 1)
    }

    static func deleteNode(in package: inout OOXMLPackage, partName: String, nodeIndex: Int) throws {
        guard let xml = package.string(for: partName) else {
            throw SandWorkError.documentFormatError("找不到 SmartArt 数据部件")
        }
        let tree = try XMLTree.parse(xml)
        let points = nodePoints(in: tree)
        guard nodeIndex >= 1, nodeIndex <= points.count else {
            throw SandWorkError.documentFormatError("SmartArt 节点索引 \(nodeIndex) 超出范围（共 \(points.count) 个节点）")
        }
        let point = points[nodeIndex - 1]
        guard let root = tree.root, let ptLst = root.firstChild(localName: "ptLst") else { return }
        let removedID = point.attribute("modelId")
        ptLst.removeChild(point)
        if let cxnLst = root.firstChild(localName: "cxnLst"), let removedID {
            for cxn in cxnLst.childElements(localName: "cxn") where cxn.attribute("destId") == removedID || cxn.attribute("srcId") == removedID {
                cxnLst.removeChild(cxn)
            }
        }
        package.setXML(tree, for: partName)
    }

    private static func refreshDrawingText(in package: inout OOXMLPackage, dataPartName: String, nodeIndex: Int?, text: String, nodeCount: Int) throws {
        guard let drawingRel = package.relationships(for: dataPartName).first(where: { $0.type.hasSuffix("/diagramDrawing") }),
              let xml = package.string(for: OOXMLPackage.relationshipsName(for: dataPartName)) else { return }
        _ = xml
        let drawingPart = OOXMLPackage.resolveTarget(drawingRel.target, relativeTo: dataPartName)
        guard let drawingXML = package.string(for: drawingPart), let tree = try? XMLTree.parse(drawingXML) else { return }
        let texts = tree.root?.descendants(localName: "t") ?? []
        if let nodeIndex, nodeIndex >= 1, nodeIndex <= texts.count {
            texts[nodeIndex - 1].setTextContent(text)
            package.setXML(tree, for: drawingPart)
        }
    }

    // MARK: - Preview fallback image

    /// Renders a simple picture of the SmartArt nodes. It is stored as an
    /// `mc:Fallback` so previewers that do not understand diagrams (macOS Quick Look)
    /// can still show the content instead of hanging.
    static func makeFallbackPNG(nodes: [String], widthPt: Double, heightPt: Double) -> Data? {
        let safeWidth = max(40.0, widthPt)
        let safeHeight = max(24.0, heightPt)
        let scale = 2.0
        let pixelWidth = Int((safeWidth * scale).rounded())
        let pixelHeight = Int((safeHeight * scale).rounded())
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard pixelWidth > 0, pixelHeight > 0,
              let context = CGContext(data: nil,
                                      width: pixelWidth,
                                      height: pixelHeight,
                                      bitsPerComponent: 8,
                                      bytesPerRow: 0,
                                      space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0))
        context.clear(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        context.scaleBy(x: scale, y: scale)

        let count = max(1, nodes.count)
        let gap = 40000.0 / 12700.0
        let boxWidth = max(1, safeWidth / Double(count) - gap)
        let boxHeight = max(1, safeHeight - gap)
        let accent = CGColor(red: 0.267, green: 0.447, blue: 0.769, alpha: 1)
        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let fontSize = CGFloat(min(14.0, max(7.0, boxHeight * 0.32)))
        let font = CTFontCreateWithName("PingFangSC-Semibold" as CFString, fontSize, nil)

        for (offset, text) in nodes.enumerated() {
            let x = Double(offset) * (boxWidth + gap) + gap
            let rect = CGRect(x: x, y: gap, width: boxWidth, height: boxHeight)
            let path = CGPath(roundedRect: rect, cornerWidth: min(6, boxHeight * 0.15), cornerHeight: min(6, boxHeight * 0.15), transform: nil)
            context.addPath(path)
            context.setFillColor(accent)
            context.fillPath()
            context.addPath(path)
            context.setStrokeColor(white)
            context.setLineWidth(1)
            context.strokePath()

            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): white
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let lineWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            let baseline = rect.midY - (ascent - descent) / 2
            context.saveGState()
            context.clip(to: rect.insetBy(dx: 3, dy: 2))
            context.textPosition = CGPoint(x: rect.midX - lineWidth / 2, y: baseline)
            CTLineDraw(line, context)
            context.restoreGState()
        }

        guard let image = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    static func escape(_ text: String) -> String {
        XMLSupport.escape(text)
    }
}

private extension XMLNode {
    var docText: String {
        textContent
    }
}