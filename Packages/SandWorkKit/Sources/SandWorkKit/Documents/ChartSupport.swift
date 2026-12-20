import Foundation

struct ChartSeriesSpec {
    var name: String
    var values: [Double]
}

struct ChartSpec {
    var type: String
    var title: String?
    var categories: [String]
    var series: [ChartSeriesSpec]

    static func from(_ args: OperationArguments) throws -> ChartSpec {
        let rawType = (args.string("chart_type") ?? args.string("type") ?? "column").lowercased()
        let type = ChartSupport.normalizedType(rawType)
        let title = args.string("title")
        let categories = args.stringArray("categories") ?? []
        let rawSeries = args.dictionaryArray("series") ?? []
        var series: [ChartSeriesSpec] = []
        for (index, item) in rawSeries.enumerated() {
            let wrapped = OperationArguments(raw: item)
            let name = wrapped.string("name") ?? "系列 \(index + 1)"
            let values = wrapped.doubleArray("values") ?? []
            series.append(ChartSeriesSpec(name: name, values: values))
        }
        if series.isEmpty {
            throw SandWorkError.documentFormatError("图表至少需要一个数据系列（series）")
        }
        return ChartSpec(type: type, title: title, categories: categories, series: series)
    }
}

enum ChartSupport {
    static let supportedTypes: Set<String> = ["column", "bar", "line", "area", "pie", "doughnut", "scatter"]

    static func normalizedType(_ raw: String) -> String {
        switch raw.lowercased() {
        case "column", "columns", "柱状图", "柱形图", "bar_vertical", "clusteredcolumn": return "column"
        case "bar", "条形图", "bar_horizontal": return "bar"
        case "line", "折线图", "lines": return "line"
        case "area", "面积图": return "area"
        case "pie", "饼图": return "pie"
        case "doughnut", "doughnut", "环形图", "donut": return "doughnut"
        case "scatter", "散点图", "xy": return "scatter"
        default: return "column"
        }
    }

    // MARK: - Build chart XML

    static func makeChartXML(spec: ChartSpec, externalDataID: String? = nil) -> String {
        let type = normalizedType(spec.type)
        let isPie = type == "pie" || type == "doughnut"
        let isScatter = type == "scatter"

        var titleXML = ""
        if let title = spec.title, !title.isEmpty {
            titleXML = """
            <c:title><c:tx><c:rich><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang="zh-CN" dirty="0"/><a:t>\(escape(title))</a:t></a:r></a:p></c:rich></c:tx><c:overlay val="0"/></c:title>
            <c:autoTitleDeleted val="0"/>
            """
        } else {
            titleXML = "<c:autoTitleDeleted val=\"1\"/>"
        }

        let plot: String
        switch type {
        case "bar", "column":
            plot = axisChartXML(tag: "barChart",
                                extra: "<c:barDir val=\"\(type == "column" ? "col" : "bar")\"/><c:grouping val=\"clustered\"/><c:varyColors val=\"0\"/>",
                                footer: "<c:gapWidth val=\"150\"/>",
                                spec: spec)
        case "line":
            plot = axisChartXML(tag: "lineChart",
                                extra: "<c:grouping val=\"standard\"/><c:varyColors val=\"0\"/>",
                                footer: "<c:marker val=\"1\"/><c:smooth val=\"0\"/>",
                                spec: spec)
        case "area":
            plot = axisChartXML(tag: "areaChart",
                                extra: "<c:grouping val=\"standard\"/><c:varyColors val=\"0\"/>",
                                footer: "<c:axId val=\"1\"/><c:axId val=\"2\"/>",
                                spec: spec,
                                includeAxisIDsInside: false)
        case "pie", "doughnut":
            let tag = type == "pie" ? "pieChart" : "doughnutChart"
            var seriesXML = ""
            for (index, s) in spec.series.enumerated() {
                seriesXML += "<c:ser><c:idx val=\"\(index)\"/><c:order val=\"\(index)\"/>"
                if let cat = categoryCacheXML(spec.categories) { seriesXML += "<c:cat>\(cat)</c:cat>" }
                seriesXML += "<c:val>\(numberCacheXML(s.values, reference: "$B$\(index + 2)"))</c:val></c:ser>"
            }
            let hole = type == "doughnut" ? "<c:holeSize val=\"50\"/>" : ""
            plot = "<c:\(tag)><c:varyColors val=\"1\"/>\(seriesXML)\(hole)</c:\(tag)>"
        case "scatter":
            var seriesXML = ""
            for (index, s) in spec.series.enumerated() {
                let xValues = (0..<s.values.count).map { Double($0 + 1) }
                seriesXML += "<c:ser><c:idx val=\"\(index)\"/><c:order val=\"\(index)\"/>"
                seriesXML += "<c:tx><c:v>\(escape(s.name))</c:v></c:tx>"
                seriesXML += "<c:spPr><a:ln w=\"28575\"><a:solidFill><a:schemeClr val=\"accent\(index % 6 + 1)\"/></a:solidFill></a:ln></c:spPr>"
                seriesXML += "<c:xVal>\(numberCacheXML(xValues, reference: "$A$2"))</c:xVal>"
                seriesXML += "<c:yVal>\(numberCacheXML(s.values, reference: "$B$2"))</c:yVal></c:ser>"
            }
            plot = "<c:scatterChart><c:scatterStyle val=\"lineMarker\"/><c:varyColors val=\"0\"/>\(seriesXML)<c:axId val=\"1\"/><c:axId val=\"2\"/></c:scatterChart>"
        default:
            plot = axisChartXML(tag: "lineChart",
                                extra: "<c:grouping val=\"standard\"/><c:varyColors val=\"0\"/>",
                                footer: "", spec: spec)
        }

        let axes: String
        if isPie {
            axes = ""
        } else if isScatter {
            axes = """
            <c:valAx><c:axId val="1"/><c:scaling><c:orientation val="minMax"/></c:scaling><c:delete val="0"/><c:axPos val="b"/><c:numFmt formatCode="General" sourceLinked="1"/><c:majorTickMark val="out"/><c:minorTickMark val="none"/><c:tickLblPos val="nextTo"/><c:crossAx val="2"/><c:crosses val="autoZero"/><c:auto val="1"/><c:lblAlgn val="ctr"/><c:lblOffset val="100"/></c:valAx>
            <c:valAx><c:axId val="2"/><c:scaling><c:orientation val="minMax"/></c:scaling><c:delete val="0"/><c:axPos val="l"/><c:numFmt formatCode="General" sourceLinked="1"/><c:majorTickMark val="out"/><c:minorTickMark val="none"/><c:tickLblPos val="nextTo"/><c:crossAx val="1"/><c:crosses val="autoZero"/><c:crossBetween val="midCat"/></c:valAx>
            """
        } else {
            axes = """
            <c:catAx><c:axId val="1"/><c:scaling><c:orientation val="minMax"/></c:scaling><c:delete val="0"/><c:axPos val="b"/><c:numFmt formatCode="General" sourceLinked="1"/><c:majorTickMark val="out"/><c:minorTickMark val="none"/><c:tickLblPos val="nextTo"/><c:crossAx val="2"/><c:crosses val="autoZero"/><c:auto val="1"/><c:lblAlgn val="ctr"/><c:lblOffset val="100"/></c:catAx>
            <c:valAx><c:axId val="2"/><c:scaling><c:orientation val="minMax"/></c:scaling><c:delete val="0"/><c:axPos val="l"/><c:numFmt formatCode="General" sourceLinked="1"/><c:majorTickMark val="out"/><c:minorTickMark val="none"/><c:tickLblPos val="nextTo"/><c:crossAx val="1"/><c:crosses val="autoZero"/><c:crossBetween val="between"/></c:valAx>
            """
        }
        let legend = spec.series.count > 1 || isPie ? "<c:legend><c:legendPos val=\"r\"/><c:overlay val=\"0\"/></c:legend>" : ""
        let externalData = externalDataID.map { "<c:externalData r:id=\"\($0)\"><c:autoUpdate val=\"0\"/></c:externalData>" } ?? ""
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <c:chartSpace xmlns:c="\(OOXMLNamespace.c)" xmlns:a="\(OOXMLNamespace.a)" xmlns:r="\(OOXMLNamespace.r)"><c:lang val="zh-CN"/><c:roundedCorners val="0"/><c:chart>\(titleXML)<c:plotArea><c:layout/>\(plot)\(axes)</c:plotArea>\(legend)<c:plotVisOnly val="1"/><c:dispBlanksAs val="gap"/></c:chart>\(externalData)</c:chartSpace>
        """
    }

    // MARK: - Embedded workbook

    /// Embeds a small workbook containing the chart's source data so Office apps can
    /// "edit data" and macOS Quick Look can render the chart without hanging.
    static func embedWorkbook(in package: inout OOXMLPackage, chartPart: String, spec: ChartSpec) throws -> String {
        let rootDir = chartPart.split(separator: "/").first.map(String.init) ?? "word"
        let embedPart = package.nextPartName(prefix: "\(rootDir)/embeddings/Microsoft_Excel_Worksheet", suffix: ".xlsx")
        package.setData(makeWorkbookData(spec: spec), for: embedPart)
        package.ensureDefaultContentType(extension: "xlsx", contentType: OOXMLNamespace.xlsxContentType)
        let basename = (embedPart as NSString).lastPathComponent
        return try package.addRelationship(from: chartPart, type: OOXMLNamespace.packageRel, target: "../embeddings/\(basename)")
    }

    /// Replaces the embedded workbook for an existing chart if one is attached.
    static func refreshEmbeddedWorkbook(in package: inout OOXMLPackage, chartPart: String, spec: ChartSpec) {
        guard let rel = package.relationships(for: chartPart).first(where: { $0.type == OOXMLNamespace.packageRel }) else { return }
        let part = OOXMLPackage.resolveTarget(rel.target, relativeTo: chartPart)
        if package.data(for: part) != nil {
            package.setData(makeWorkbookData(spec: spec), for: part)
        }
    }

    static func makeWorkbookData(spec: ChartSpec) -> Data {
        let rowCount = max(spec.categories.count, spec.series.map { $0.values.count }.max() ?? 0)

        func columnLetter(_ index: Int) -> String {
            var value = index
            var result = ""
            while value > 0 {
                let rem = (value - 1) % 26
                result = String(UnicodeScalar(65 + rem)!) + result
                value = (value - 1) / 26
            }
            return result
        }
        func stringCell(ref: String, text: String) -> String {
            "<c r=\"\(ref)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(escape(text))</t></is></c>"
        }
        func numberCell(ref: String, value: Double) -> String {
            let text = value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : String(value)
            return "<c r=\"\(ref)\"><v>\(text)</v></c>"
        }

        var rows = ""
        var header = stringCell(ref: "A1", text: spec.type == "scatter" ? "X" : "类别")
        for (index, s) in spec.series.enumerated() {
            header += stringCell(ref: "\(columnLetter(index + 2))1", text: s.name)
        }
        rows += "<row r=\"1\">\(header)</row>"
        for row in 0..<rowCount {
            let rowNumber = row + 2
            var cells = ""
            if spec.type == "scatter" && spec.categories.isEmpty {
                cells += numberCell(ref: "A\(rowNumber)", value: Double(row + 1))
            } else if row < spec.categories.count {
                cells += stringCell(ref: "A\(rowNumber)", text: spec.categories[row])
            }
            for (index, s) in spec.series.enumerated() {
                let col = columnLetter(index + 2)
                if row < s.values.count {
                    cells += numberCell(ref: "\(col)\(rowNumber)", value: s.values[row])
                }
            }
            rows += "<row r=\"\(rowNumber)\">\(cells)</row>"
        }
        let sheetXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="\(OOXMLNamespace.s)"><sheetData>\(rows)</sheetData></worksheet>
        """
        let workbookXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="\(OOXMLNamespace.s)" xmlns:r="\(OOXMLNamespace.r)"><sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets></workbook>
        """
        let workbookRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="\(OOXMLNamespace.pkgRel)"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>
        """
        let rootRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="\(OOXMLNamespace.pkgRel)"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>
        """
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="\(OOXMLNamespace.contentTypes)"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/></Types>
        """
        return ZipArchive.build(entries: [
            ("[Content_Types].xml", Data(contentTypes.utf8)),
            ("_rels/.rels", Data(rootRels.utf8)),
            ("xl/workbook.xml", Data(workbookXML.utf8)),
            ("xl/_rels/workbook.xml.rels", Data(workbookRels.utf8)),
            ("xl/worksheets/sheet1.xml", Data(sheetXML.utf8)),
        ])
    }

    private static func axisChartXML(tag: String, extra: String, footer: String, spec: ChartSpec, includeAxisIDsInside: Bool = true) -> String {
        var seriesXML = ""
        for (index, s) in spec.series.enumerated() {
            seriesXML += "<c:ser><c:idx val=\"\(index)\"/><c:order val=\"\(index)\"/>"
            seriesXML += "<c:tx><c:strRef><c:f>Sheet1!$B$1</c:f><c:strCache><c:ptCount val=\"1\"/><c:pt idx=\"0\"><c:v>\(escape(s.name))</c:v></c:pt></c:strCache></c:strRef></c:tx>"
            seriesXML += "<c:spPr><a:ln w=\"28575\"><a:solidFill><a:schemeClr val=\"accent\(index % 6 + 1)\"/></a:solidFill></a:ln></c:spPr>"
            if tag == "barChart" || tag == "areaChart" {
                seriesXML += "<c:invertIfNegative val=\"0\"/>"
            }
            if let cat = categoryCacheXML(spec.categories) { seriesXML += "<c:cat>\(cat)</c:cat>" }
            seriesXML += "<c:val>\(numberCacheXML(s.values, reference: "$B$2"))</c:val></c:ser>"
        }
        let axisIDs = includeAxisIDsInside ? "<c:axId val=\"1\"/><c:axId val=\"2\"/>" : ""
        return "<c:\(tag)>\(extra)\(seriesXML)\(footer)\(axisIDs)</c:\(tag)>"
    }

    private static func categoryCacheXML(_ categories: [String]) -> String? {
        guard !categories.isEmpty else { return nil }
        var points = ""
        for (index, value) in categories.enumerated() {
            points += "<c:pt idx=\"\(index)\"><c:v>\(escape(value))</c:v></c:pt>"
        }
        return "<c:strRef><c:f>Sheet1!$A$2:$A$\(categories.count + 1)</c:f><c:strCache><c:ptCount val=\"\(categories.count)\"/>\(points)</c:strCache></c:strRef>"
    }

    private static func numberCacheXML(_ values: [Double], reference: String) -> String {
        var points = ""
        for (index, value) in values.enumerated() {
            let text = value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : String(value)
            points += "<c:pt idx=\"\(index)\"><c:v>\(text)</c:v></c:pt>"
        }
        return "<c:numRef><c:f>Sheet1!\(reference)</c:f><c:numCache><c:formatCode>General</c:formatCode><c:ptCount val=\"\(values.count)\"/>\(points)</c:numCache></c:numRef>"
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: - Inspect / update

    static func inspect(tree: XMLTree) -> [String: Any] {
        guard let root = tree.root else { return [:] }
        var result: [String: Any] = [:]
        let typeTags = ["barChart", "lineChart", "areaChart", "pieChart", "doughnutChart", "scatterChart"]
        if let chartType = typeTags.first(where: { root.firstDescendant(localName: $0) != nil }) {
            result["type"] = typeName(forTag: chartType, root: root)
        }
        if let title = root.firstDescendant(localName: "title") {
            let text = title.descendants(localName: "t").map(\.textContent).joined()
            result["title"] = text
        }
        var seriesList: [[String: Any]] = []
        for ser in root.descendants(localName: "ser") {
            var item: [String: Any] = [:]
            if let tx = ser.firstDescendant(localName: "tx") {
                let v = tx.firstDescendant(localName: "v")?.textContent
                let t = tx.descendants(localName: "t").map(\.textContent).joined()
                item["name"] = v ?? t
            }
            if let val = ser.firstDescendant(localName: "val") ?? ser.firstDescendant(localName: "yVal") {
                item["values"] = val.descendants(localName: "pt").compactMap { pt -> Double? in
                    guard let v = pt.firstDescendant(localName: "v")?.textContent else { return nil }
                    return Double(v)
                }
            }
            if let cat = ser.firstDescendant(localName: "cat") ?? ser.firstDescendant(localName: "xVal") {
                item["categories"] = cat.descendants(localName: "pt").compactMap { $0.firstDescendant(localName: "v")?.textContent }
            }
            seriesList.append(item)
        }
        result["series"] = seriesList
        return result
    }

    private static func typeName(forTag tag: String, root: XMLNode) -> String {
        switch tag {
        case "barChart":
            let dir = root.descendants(localName: "barDir").first?.attribute("val") ?? "col"
            return dir == "bar" ? "bar" : "column"
        case "lineChart": return "line"
        case "areaChart": return "area"
        case "pieChart": return "pie"
        case "doughnutChart": return "doughnut"
        case "scatterChart": return "scatter"
        default: return "column"
        }
    }

    /// Applies title/series/type updates to an existing chart XML tree in place.
    @discardableResult
    static func update(tree: XMLTree, args: OperationArguments) throws -> ChartSpec? {
        guard let root = tree.root, let chart = root.firstDescendant(localName: "chart") else {
            throw SandWorkError.documentFormatError("图表部件缺少 c:chart")
        }
        if let newTitle = args.string("title") {
            if let existingTitle = chart.firstChild(localName: "title") {
                if newTitle.isEmpty {
                    chart.removeChild(existingTitle)
                    if let auto = chart.firstChild(localName: "autoTitleDeleted") {
                        auto.setAttribute("val", "1")
                    } else {
                        chart.insert(XMLNode(name: "c:autoTitleDeleted", attributes: [("val", "1")], selfClosing: true), at: 0)
                    }
                } else {
                    for t in existingTitle.descendants(localName: "t") { t.setTextContent(newTitle) }
                    if existingTitle.descendants(localName: "t").isEmpty {
                        chart.removeChild(existingTitle)
                        let replacement = try XMLTree.parse("<c:title xmlns:c=\"\(OOXMLNamespace.c)\" xmlns:a=\"\(OOXMLNamespace.a)\"><c:tx><c:rich><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang=\"zh-CN\"/><a:t>\(escape(newTitle))</a:t></a:r></a:p></c:rich></c:tx><c:overlay val=\"0\"/></c:title>").root!
                        chart.insert(replacement, at: 0)
                    }
                }
            } else if !newTitle.isEmpty {
                let titleXML = "<c:title xmlns:c=\"\(OOXMLNamespace.c)\" xmlns:a=\"\(OOXMLNamespace.a)\"><c:tx><c:rich><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang=\"zh-CN\"/><a:t>\(escape(newTitle))</a:t></a:r></a:p></c:rich></c:tx><c:overlay val=\"0\"/></c:title>"
                if let parsed = try? XMLTree.parse(titleXML).root {
                    chart.insert(parsed, at: 0)
                }
            }
        }

        guard args.dictionaryArray("series") != nil || args.stringArray("categories") != nil else { return nil }
        // Rebuild plotArea content with provided data while keeping a requested chart type if given.
        let spec = try ChartSpec.from(args)
        let newTree = try XMLTree.parse(makeChartXML(spec: spec))
        guard let newPlot = newTree.root?.firstDescendant(localName: "plotArea") else { return nil }
        if let oldPlot = chart.firstChild(localName: "plotArea") {
            let oldIndex = chart.children.firstIndex {
                if case .element(let node) = $0 { return node === oldPlot }
                return false
            } ?? chart.children.count
            chart.removeChild(oldPlot)
            chart.insert(newPlot.deepCopy(), at: min(oldIndex, chart.children.count))
        } else {
            chart.append(newPlot.deepCopy())
        }
        return spec
    }
}