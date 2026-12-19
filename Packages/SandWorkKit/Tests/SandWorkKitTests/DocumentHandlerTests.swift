import XCTest
@testable import SandWorkKit

final class DocumentHandlerTests: XCTestCase {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SandWorkDocs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - ZIP

    func testZipRoundTripStoredAndCompressedEntries() throws {
        let big = Data(String(repeating: "SandWork 压缩测试数据 ", count: 4000).utf8)
        let small = Data("tiny".utf8)
        let archiveData = ZipArchive.build(entries: [
            (name: "docs/中文名称.txt", data: big),
            (name: "small.bin", data: small),
            (name: "empty.txt", data: Data())
        ])
        let reader = try ZipArchive(data: archiveData)
        XCTAssertEqual(reader.names, ["docs/中文名称.txt", "small.bin", "empty.txt"])
        XCTAssertEqual(try reader.data(for: "docs/中文名称.txt"), big)
        XCTAssertEqual(try reader.data(for: "small.bin"), small)
        XCTAssertEqual(try reader.data(for: "empty.txt"), Data())
        XCTAssertNil(try reader.data(for: "missing"))
        XCTAssertFalse(reader.contains("missing"))
        // Deflate actually shrank the repetitive payload.
        XCTAssertLessThan(archiveData.count, big.count / 4)
    }

    func testZipRejectsCorruptData() throws {
        XCTAssertThrowsError(try ZipArchive(data: Data("not a zip".utf8)))
        XCTAssertThrowsError(try ZipArchive(data: Data()))
        let valid = ZipArchive.build(entries: [(name: "a.txt", data: Data("hello".utf8))])
        // Truncating the archive breaks the central directory.
        XCTAssertThrowsError(try ZipArchive(data: Data(valid.prefix(12))))
        // Corrupting the local header signature is detected when the entry is read.
        var localCorrupt = valid
        localCorrupt[0] = 0x00
        let reader = try ZipArchive(data: localCorrupt)
        XCTAssertThrowsError(try reader.data(for: "a.txt"))
        // A non-ZIP payload stored as the entry body still round-trips raw bytes.
        let notActuallyZip = ZipArchive.build(entries: [(name: "x", data: Data([0x01, 0x02]))])
        XCTAssertEqual(try ZipArchive(data: notActuallyZip).data(for: "x"), Data([0x01, 0x02]))
    }

    // MARK: - Docx

    private func makeDocx(at url: URL, documentXML: String) throws {
        let entries: [(name: String, data: Data)] = [
            ("[Content_Types].xml", Data("<Types/>".utf8)),
            ("word/document.xml", Data(documentXML.utf8))
        ]
        try ZipArchive.build(entries: entries).write(to: url)
    }

    func testDocxExtractAndReplaceSingleRun() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("bid.docx")
        try makeDocx(at: url, documentXML: """
        <w:document><w:body>
        <w:p><w:r><w:t>项目名称：智慧园区</w:t></w:r></w:p>
        <w:p><w:r><w:t>报价：100 万元</w:t></w:r></w:p>
        </w:body></w:document>
        """)

        let handler = DocxHandler()
        XCTAssertEqual(try handler.extractText(from: url).text, "项目名称：智慧园区\n报价：100 万元")
        let applied = try handler.replaceText([TextReplacement(oldText: "智慧园区", newText: "数字园区", replaceAll: true)], in: url)
        XCTAssertEqual(applied, 1)
        XCTAssertEqual(try handler.extractText(from: url).text, "项目名称：数字园区\n报价：100 万元")
        // Package structure survives the rewrite.
        let archive = try ZipArchive(data: Data(contentsOf: url))
        XCTAssertTrue(archive.contains("[Content_Types].xml"))
        XCTAssertTrue(archive.contains("word/document.xml"))
    }

    func testDocxReplaceSpanningRunsAndPreservesOtherParagraphs() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("span.docx")
        try makeDocx(at: url, documentXML: """
        <w:document><w:body>
        <w:p><w:r><w:rPr><w:b/></w:rPr><w:t>投标人：</w:t></w:r><w:r><w:t>示例公司</w:t></w:r></w:p>
        <w:p><w:r><w:t>保持不变的段落</w:t></w:r></w:p>
        </w:body></w:document>
        """)

        let handler = DocxHandler()
        XCTAssertEqual(try handler.extractText(from: url).text, "投标人：示例公司\n保持不变的段落")
        let applied = try handler.replaceText([TextReplacement(oldText: "投标人：示例公司", newText: "供应商：星辰科技")], in: url)
        XCTAssertEqual(applied, 1)
        let text = try handler.extractText(from: url).text
        XCTAssertEqual(text, "供应商：星辰科技\n保持不变的段落")
        XCTAssertFalse(text.contains("示例公司"))
    }

    func testDocxMissingPartThrows() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("broken.docx")
        try ZipArchive.build(entries: [(name: "a.txt", data: Data("x".utf8))]).write(to: url)
        XCTAssertThrowsError(try DocxHandler().extractText(from: url))
    }

    // MARK: - Xlsx

    private func makeXlsx(at url: URL) throws {
        let entries: [(name: String, data: Data)] = [
            ("xl/workbook.xml", Data("""
            <workbook><sheets><sheet name="报价表" sheetId="1" r:id="rId1"/></sheets></workbook>
            """.utf8)),
            ("xl/_rels/workbook.xml.rels", Data("""
            <Relationships><Relationship Id="rId1" Type="worksheet" Target="worksheets/sheet1.xml"/></Relationships>
            """.utf8)),
            ("xl/sharedStrings.xml", Data("""
            <sst><si><t>项目名称</t></si><si><t>服务器采购</t></si></sst>
            """.utf8)),
            ("xl/worksheets/sheet1.xml", Data("""
            <worksheet><sheetData>
            <row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c></row>
            <row r="2"><c r="A2" s="1"><v>42</v></c></row>
            </sheetData></worksheet>
            """.utf8))
        ]
        try ZipArchive.build(entries: entries).write(to: url)
    }

    func testXlsxExtractReplaceTextAndCells() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("quote.xlsx")
        try makeXlsx(at: url)

        let handler = XlsxHandler()
        let initial = try handler.extractText(from: url).text
        XCTAssertTrue(initial.contains("[工作表：报价表]"))
        XCTAssertTrue(initial.contains("A1=项目名称 | B1=服务器采购"))
        XCTAssertTrue(initial.contains("A2=42"))

        let applied = try handler.replaceText([TextReplacement(oldText: "服务器采购", newText: "云服务器采购")], in: url)
        XCTAssertEqual(applied, 1)
        XCTAssertTrue(try handler.extractText(from: url).text.contains("B1=云服务器采购"))

        // Replace an existing cell (style survives) and add a brand-new cell/row.
        try handler.replaceCell(sheet: "报价表", cell: "a2", value: "43", in: url)
        try handler.replaceCell(sheet: "报价表", cell: "C3", value: "新增备注", in: url)
        let updated = try handler.extractText(from: url).text
        XCTAssertTrue(updated.contains("A2=43"))
        XCTAssertTrue(updated.contains("C3=新增备注"))
        let sheetXML = String(decoding: try XCTUnwrap(try ZipArchive(data: Data(contentsOf: url)).data(for: "xl/worksheets/sheet1.xml")), as: UTF8.self)
        XCTAssertTrue(sheetXML.contains("<row r=\"3\">"))

        XCTAssertThrowsError(try handler.replaceCell(sheet: nil, cell: "1A", value: "x", in: url))
        XCTAssertThrowsError(try handler.replaceCell(sheet: nil, cell: "A0", value: "x", in: url))
    }

    // MARK: - Pptx

    private func slideXML(_ text: String) -> Data {
        Data("""
        <p:sld><p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:t>\(text)</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld></p:sld>
        """.utf8)
    }

    func testPptxExtractAndReplaceAcrossSlidesWithNumericOrder() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("deck.pptx")
        let entries: [(name: String, data: Data)] = [
            ("ppt/slides/slide2.xml", slideXML("第二页：方案总览")),
            ("ppt/slides/slide10.xml", slideXML("第十页：报价明细")),
            ("ppt/slides/slide1.xml", slideXML("封面：星辰科技"))
        ]
        try ZipArchive.build(entries: entries).write(to: url)

        let handler = PptxHandler()
        let text = try handler.extractText(from: url).text
        XCTAssertTrue(text.hasPrefix("[幻灯片 1]\n封面：星辰科技"))
        XCTAssertTrue(text.contains("[幻灯片 2]\n第二页：方案总览"))
        XCTAssertTrue(text.contains("[幻灯片 3]\n第十页：报价明细"))
        XCTAssertLessThan(text.range(of: "[幻灯片 2]")!.lowerBound, text.range(of: "[幻灯片 3]")!.lowerBound)

        let applied = try handler.replaceText([TextReplacement(oldText: "星辰科技", newText: "星辰智能", replaceAll: true)], in: url)
        XCTAssertEqual(applied, 1)
        let updated = try handler.extractText(from: url).text
        XCTAssertTrue(updated.contains("封面：星辰智能"))
        XCTAssertTrue(updated.contains("第二页：方案总览"))
    }

    // MARK: - Plain text & service

    func testPlainTextHandlerReplaceAllAndWrite() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("note.md")
        try Data("苹果 和 苹果 还有 苹果".utf8).write(to: url)

        let handler = PlainTextHandler()
        XCTAssertEqual(try handler.extractText(from: url).text, "苹果 和 苹果 还有 苹果")
        let first = try handler.replaceText([TextReplacement(oldText: "苹果", newText: "梨", replaceAll: false)], in: url)
        XCTAssertEqual(first, 1)
        XCTAssertEqual(try handler.extractText(from: url).text, "梨 和 苹果 还有 苹果")

        try handler.writePlainText("整文件重写", to: url)
        XCTAssertEqual(try handler.extractText(from: url).text, "整文件重写")
    }

    func testDocumentServiceCapabilitiesAndCacheInvalidation() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("data.csv")
        try Data("a,b\n1,2\n".utf8).write(to: url)

        let service = DocumentService(cacheDirectory: dir.appendingPathComponent("cache"))
        XCTAssertEqual(service.capabilities(for: .pdf).isReadOnly, true)
        XCTAssertFalse(service.capabilities(for: .pdf).canReplaceText)
        XCTAssertTrue(service.capabilities(for: .docx).canReplaceText)
        XCTAssertTrue(service.capabilities(for: .xlsx).canEditCells)
        XCTAssertFalse(service.capabilities(for: .pptx).canRewriteWholeFile)
        XCTAssertNil(service.handler(for: .other))

        let first = try service.extractText(from: url, kind: .csv).text
        XCTAssertEqual(first, "a,b\n1,2\n")
        _ = try service.replaceText([TextReplacement(oldText: "1,2", newText: "3,4", replaceAll: true)], in: url, kind: .csv)
        XCTAssertEqual(try service.extractText(from: url, kind: .csv).text, "a,b\n3,4\n")

        XCTAssertThrowsError(try service.writePlainText("x", to: dir.appendingPathComponent("x.docx"), kind: .docx))
    }
}