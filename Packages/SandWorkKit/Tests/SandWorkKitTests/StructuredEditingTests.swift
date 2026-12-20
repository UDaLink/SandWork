import XCTest
import Foundation
@testable import SandWorkKit

final class StructuredEditingTests: XCTestCase {
    private let service = DocumentService()

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SandWorkStructured-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func tinyPNG() -> Data {
        Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAFgwJ/lYQ9WQAAAABJRU5ErkJggg==")!
    }

    private func apply(_ operations: [[String: Any]], to url: URL, kind: DocumentKind) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: operations)
        let json = String(decoding: data, as: UTF8.self)
        return try service.applyStructured(operationsJSON: json, to: url, kind: kind)
    }

    private func inspect(_ url: URL, kind: DocumentKind) throws -> [String: Any] {
        let output = try service.inspectStructured(from: url, kind: kind)
        return (try JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any] ?? [:]
    }

    // MARK: - DOCX

    func testDOCXFullStructuredEditing() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let md = dir.appendingPathComponent("input.md")
        try Data("""
        # 报告标题
        第一段正文

        | 姓名 | 分数 |
        | --- | --- |
        | 张三 | 90 |
        """.utf8).write(to: md)
        let docx = dir.appendingPathComponent("out.docx")
        let conversion = try service.convert(source: md, kind: .markdown, toExtension: "docx", outputURL: docx)
        XCTAssertEqual(conversion.warnings.count, 0)
        try tinyPNG().write(to: dir.appendingPathComponent("pic.png"))

        let initial = try inspect(docx, kind: .docx)
        XCTAssertEqual(initial["format"] as? String, "docx")
        XCTAssertGreaterThanOrEqual(initial["paragraph_count"] as? Int ?? 0, 2)
        XCTAssertEqual(initial["table_count"] as? Int, 1)

        let chartSeries: [[String: Any]] = [["name": "销量", "values": [10, 20, 30]]]
        let ops: [[String: Any]] = [
            ["op": "docx_replace_text", "old": "第一段正文", "new": "修改后的正文"],
            ["op": "docx_set_paragraph_text", "paragraph": 1, "text": "新标题"],
            ["op": "docx_format_paragraph", "paragraph": 1, "bold": true, "font_size": 20, "color": "1F4E79", "alignment": "center"],
            ["op": "docx_insert_paragraph", "after_paragraph": 2, "text": "新增段落", "list": "bullet", "italic": true],
            ["op": "docx_create_table", "rows": [["项目", "数量"], ["A", "1"]], "after_paragraph": 3],
            ["op": "docx_set_cell", "table": 2, "row": 2, "column": 2, "text": "99"],
            ["op": "docx_insert_row", "table": 2, "after_row": 2, "values": ["B", "2"]],
            ["op": "docx_insert_column", "table": 2, "after_column": 2, "values": ["备注", "x", "y"]],
            ["op": "docx_delete_row", "table": 2, "row": 3],
            ["op": "docx_delete_column", "table": 2, "column": 3],
            ["op": "docx_merge_cells", "table": 1, "row1": 1, "column1": 1, "row2": 1, "column2": 2, "text": "合并"],
            ["op": "docx_unmerge_cells", "table": 1, "row": 1, "column": 1],
            ["op": "docx_insert_image", "source": "pic.png", "width": 120, "height": 80, "after_paragraph": 2],
            ["op": "docx_insert_formula", "omml": "<m:oMath xmlns:m=\"http://schemas.openxmlformats.org/officeDocument/2006/math\"><m:r><m:t>x+y</m:t></m:r></m:oMath>", "after_paragraph": 2],
            ["op": "docx_create_chart", "chart_type": "column", "title": "销售图", "categories": ["一月", "二月", "三月"], "series": chartSeries, "after_paragraph": 2],
            ["op": "docx_create_smartart", "nodes": ["开始", "执行", "结束"], "after_paragraph": 2],
            ["op": "docx_set_header", "text": "页眉文字"],
            ["op": "docx_set_footer", "text": "页脚文字"],
            ["op": "docx_insert_page_break", "after_paragraph": 2],
            ["op": "docx_insert_section_break", "after_paragraph": 2]
        ]
        let summary = try apply(ops, to: docx, kind: .docx)
        XCTAssertTrue(summary.contains("已创建"), summary)

        let after = try inspect(docx, kind: .docx)
        XCTAssertEqual(after["table_count"] as? Int, 2)
        XCTAssertEqual((after["images"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual((after["formulas"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual((after["charts"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual((after["smartart"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual(after["headers"] as? [String], ["页眉文字"])
        XCTAssertEqual(after["footers"] as? [String], ["页脚文字"])
        let paragraphs = after["paragraphs"] as? [[String: Any]] ?? []
        XCTAssertTrue(paragraphs.contains { ($0["text"] as? String) == "新标题" })
        XCTAssertTrue(paragraphs.contains { ($0["text"] as? String) == "修改后的正文" })
        let tables = after["tables"] as? [[String: Any]] ?? []
        let secondCells = tables[1]["cells"] as? [[String]]
        XCTAssertEqual(secondCells?[1][1], "99")
        XCTAssertEqual(secondCells?[1].count, 2)

        // Update chart / SmartArt, delete objects, replace/delete image.
        let updateOps: [[String: Any]] = [
            ["op": "docx_update_chart", "chart": 1, "title": "新标题", "series": chartSeries],
            ["op": "docx_update_smartart", "smartart": 1, "node": 1, "text": "起点"],
            ["op": "docx_update_smartart", "smartart": 1, "add_node": true, "text": "补充"],
            ["op": "docx_replace_image", "image": 1, "source": "pic.png", "width": 60, "height": 40],
            ["op": "docx_update_formula", "formula": 1, "omml": "<m:oMath xmlns:m=\"http://schemas.openxmlformats.org/officeDocument/2006/math\"><m:r><m:t>a-b</m:t></m:r></m:oMath>"]
        ]
        _ = try apply(updateOps, to: docx, kind: .docx)
        let updated = try inspect(docx, kind: .docx)
        let chartInfo = (updated["charts"] as? [[String: Any]])?.first ?? [:]
        XCTAssertEqual(chartInfo["title"] as? String, "新标题")
        let smartNodes = ((updated["smartart"] as? [[String: Any]])?.first?["nodes"] as? [String]) ?? []
        XCTAssertEqual(smartNodes.first, "起点")
        XCTAssertEqual(smartNodes.count, 4)
        XCTAssertEqual((updated["formulas"] as? [[String: Any]])?.first?["text"] as? String, "a-b")

        let deleteOps: [[String: Any]] = [
            ["op": "docx_delete_chart", "chart": 1],
            ["op": "docx_delete_formula", "formula": 1],
            ["op": "docx_delete_image", "image": 1],
            ["op": "docx_delete_paragraph", "paragraph": 1]
        ]
        _ = try apply(deleteOps, to: docx, kind: .docx)
        let deleted = try inspect(docx, kind: .docx)
        XCTAssertEqual((deleted["charts"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual((deleted["formulas"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual((deleted["images"] as? [[String: Any]])?.count, 0)

        // Clear document must work at engine level (guard confirmation is covered separately).
        _ = try apply([["op": "docx_clear_document"]], to: docx, kind: .docx)
        let cleared = try inspect(docx, kind: .docx)
        XCTAssertEqual(cleared["table_count"] as? Int, 0)
        XCTAssertEqual((cleared["paragraphs"] as? [[String: Any]])?.filter { !(($0["text"] as? String) ?? "").isEmpty }.count ?? 0, 0)
    }

    func testDOCXExtractTextAndLegacyReplaceStillWork() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let md = dir.appendingPathComponent("legacy.md")
        try Data("旧公司\n正文旧公司\n".utf8).write(to: md)
        let docx = dir.appendingPathComponent("legacy.docx")
        _ = try service.convert(source: md, kind: .markdown, toExtension: "docx", outputURL: docx)
        let replaced = try service.replaceText([TextReplacement(oldText: "旧公司", newText: "新公司", replaceAll: true)], in: docx, kind: .docx)
        XCTAssertEqual(replaced, 2)
        let text = try service.extractTextCached(from: docx, kind: .docx)
        XCTAssertTrue(text.contains("新公司"))
        XCTAssertFalse(text.contains("旧公司"))
    }

    // MARK: - XLSX

    func testXLSXFullStructuredEditing() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let csv = dir.appendingPathComponent("data.csv")
        try Data("姓名,分数\n张三,90\n李四,85\n".utf8).write(to: csv)
        let xlsx = dir.appendingPathComponent("data.xlsx")
        let conversion = try service.convert(source: csv, kind: .csv, toExtension: "xlsx", outputURL: xlsx)
        XCTAssertEqual(conversion.warnings.count, 0)
        try tinyPNG().write(to: dir.appendingPathComponent("pic.png"))

        let initial = try inspect(xlsx, kind: .xlsx)
        let sheets = initial["sheets"] as? [[String: Any]] ?? []
        XCTAssertEqual(sheets.count, 1)
        XCTAssertEqual((sheets.first?["preview"] as? [[String: Any]])?.first?["ref"] as? String, "A1")

        let ops: [[String: Any]] = [
            ["op": "xlsx_set_cell", "cell": "A1", "value": "姓名", "bold": true, "font_size": 14, "fill_color": "DDEBF7", "font_color": "1F4E79", "alignment": "center"],
            ["op": "xlsx_set_cell", "cell": "D1", "value": "合计"],
            ["op": "xlsx_set_column_width", "column": "A", "width": 20],
            ["op": "xlsx_set_row_height", "row": 1, "height": 24],
            ["op": "xlsx_insert_row", "row": 2, "values": ["王五", "70"]],
            ["op": "xlsx_delete_row", "row": 3],
            ["op": "xlsx_insert_column", "column": 4],
            ["op": "xlsx_delete_column", "column": 4],
            ["op": "xlsx_set_formula", "cell": "D2", "formula": "SUM(B2:B3)", "number_format": "0.00"],
            ["op": "xlsx_set_number_format", "cell": "B2", "format": "0.0"],
            ["op": "xlsx_merge_cells", "range": "E1:F1"],
            ["op": "xlsx_add_sheet", "name": "第二表"],
            ["op": "xlsx_set_cell", "sheet": "第二表", "cell": "A1", "value": "内容"],
            ["op": "xlsx_create_table", "sheet": "第二表", "range": "A1:A2", "name": "TableSecond"],
            ["op": "xlsx_insert_image", "sheet": "第二表", "cell": "B2", "source": "pic.png", "width": 80, "height": 60],
            ["op": "xlsx_add_chart", "sheet": "第二表", "cell": "D2", "chart_type": "line", "title": "趋势", "categories": ["1", "2"], "series": [["name": "值", "values": [1, 2]]]],
            ["op": "xlsx_freeze_pane", "row": 1, "column": 1]
        ]
        let summary = try apply(ops, to: xlsx, kind: .xlsx)
        XCTAssertTrue(summary.contains("已设置"), summary)

        let after = try inspect(xlsx, kind: .xlsx)
        let sheetsAfter = after["sheets"] as? [[String: Any]] ?? []
        XCTAssertEqual(sheetsAfter.count, 2)
        let first = sheetsAfter[0]
        XCTAssertTrue((first["merged_cells"] as? [String] ?? []).contains("E1:F1"))
        XCTAssertEqual(first["charts"] as? Int, 0)
        let firstPreview = first["preview"] as? [[String: Any]] ?? []
        XCTAssertTrue(firstPreview.contains { ($0["ref"] as? String) == "A1" && ($0["value"] as? String) == "姓名" })
        XCTAssertTrue(firstPreview.contains { ($0["ref"] as? String) == "D2" && (($0["formula"] as? String) ?? "").contains("SUM") })
        XCTAssertTrue(firstPreview.contains { ($0["ref"] as? String) == "A2" && ($0["value"] as? String) == "王五" })
        let second = sheetsAfter[1]
        XCTAssertEqual(second["name"] as? String, "第二表")
        XCTAssertGreaterThanOrEqual(second["images"] as? Int ?? 0, 1)
        XCTAssertGreaterThanOrEqual(second["charts"] as? Int ?? 0, 1)
        XCTAssertGreaterThanOrEqual(second["table_objects"] as? Int ?? 0, 1)

        let moreOps: [[String: Any]] = [
            ["op": "xlsx_rename_sheet", "sheet": "第二表", "new_name": "数据表"],
            ["op": "xlsx_update_chart", "sheet": "数据表", "chart": 1, "title": "新趋势"],
            ["op": "xlsx_clear_cell", "sheet": "数据表", "cell": "A1"],
            ["op": "xlsx_clear_range", "sheet": "数据表", "range": "A2:A3"],
            ["op": "xlsx_delete_chart", "sheet": "数据表", "chart": 1],
            ["op": "xlsx_delete_table", "sheet": "数据表", "table": 1],
            ["op": "xlsx_unmerge_cells", "range": "E1:F1"]
        ]
        _ = try apply(moreOps, to: xlsx, kind: .xlsx)
        let more = try inspect(xlsx, kind: .xlsx)
        let sheetsMore = more["sheets"] as? [[String: Any]] ?? []
        XCTAssertEqual(sheetsMore[1]["name"] as? String, "数据表")
        XCTAssertEqual(sheetsMore[1]["charts"] as? Int, 0)
        XCTAssertEqual(sheetsMore[1]["table_objects"] as? Int, 0)

        // Delete sheet, then clear remaining sheet.
        _ = try apply([["op": "xlsx_delete_sheet", "sheet": "数据表"]], to: xlsx, kind: .xlsx)
        XCTAssertEqual((try inspect(xlsx, kind: .xlsx)["sheets"] as? [[String: Any]])?.count, 1)
        _ = try apply([["op": "xlsx_clear_sheet", "sheet": 1]], to: xlsx, kind: .xlsx)
        let cleared = try inspect(xlsx, kind: .xlsx)
        XCTAssertEqual(((cleared["sheets"] as? [[String: Any]])?.first?["preview"] as? [[String: Any]])?.count, 0)
    }

    // MARK: - PPTX

    func testPPTXFullStructuredEditing() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pptx = dir.appendingPathComponent("slides.pptx")
        try minimalPPTX().write(to: pptx)
        try tinyPNG().write(to: dir.appendingPathComponent("pic.png"))

        let initial = try inspect(pptx, kind: .pptx)
        XCTAssertEqual((initial["slides"] as? [[String: Any]])?.count, 1)
        XCTAssertNil(((initial["slides"] as? [[String: Any]])?.first?["transition"] as? [String: Any])?["effect"])

        let ops: [[String: Any]] = [
            ["op": "pptx_set_text", "slide": 1, "shape": 1, "text": "改后的标题"],
            ["op": "pptx_format_text", "slide": 1, "shape": 1, "bold": true, "italic": true, "font_size": 30, "font_color": "FF0000", "align": "center"],
            ["op": "pptx_add_text_box", "slide": 1, "text": "文本框内容", "x": 1, "y": 2, "width": 4, "height": 1, "font_size": 18],
            ["op": "pptx_add_shape", "slide": 1, "preset": "ellipse", "x": 5, "y": 2, "width": 2, "height": 1, "fill_color": "00FF00", "text": "形状"],
            ["op": "pptx_set_shape_position", "slide": 1, "shape": 2, "x": 2, "y": 3],
            ["op": "pptx_add_picture", "slide": 1, "source": "pic.png", "x": 1, "y": 4, "width": 2, "height": 1.5],
            ["op": "pptx_replace_picture", "slide": 1, "image": 1, "source": "pic.png", "width": 1.5],
            ["op": "pptx_add_table", "slide": 1, "rows": [["列1", "列2"], ["A", "B"]], "x": 4, "y": 4, "width": 5, "height": 1.5],
            ["op": "pptx_set_cell", "slide": 1, "table": 1, "row": 2, "column": 2, "text": "改B"],
            ["op": "pptx_insert_table_row", "slide": 1, "table": 1, "after_row": 2, "values": ["C", "D"]],
            ["op": "pptx_insert_table_column", "slide": 1, "table": 1, "after_column": 2, "values": ["列3", "E", "F"]],
            ["op": "pptx_delete_table_row", "slide": 1, "table": 1, "row": 3],
            ["op": "pptx_delete_table_column", "slide": 1, "table": 1, "column": 3],
            ["op": "pptx_add_chart", "slide": 1, "chart_type": "column", "title": "柱状图", "categories": ["一", "二"], "series": [["name": "S", "values": [1, 2]]], "x": 1, "y": 5, "width": 4, "height": 2],
            ["op": "pptx_update_chart", "slide": 1, "chart": 1, "title": "更新图"],
            ["op": "pptx_add_smartart", "slide": 1, "nodes": ["甲", "乙"], "x": 5, "y": 5, "width": 4, "height": 2],
            ["op": "pptx_update_smartart", "slide": 1, "smartart": 1, "node": 1, "text": "甲改"],
            ["op": "pptx_set_transition", "slide": 1, "effect": "push", "speed": "fast"],
            ["op": "pptx_set_animation", "slide": 1, "shape": 1, "effect": "fadeIn", "duration": 0.6],
            ["op": "pptx_set_background", "slide": 1, "color": "F2F2F2"],
            ["op": "pptx_duplicate_slide", "slide": 1],
            ["op": "pptx_add_slide", "position": 2],
            ["op": "pptx_move_slide", "from": 1, "to": 2]
        ]
        let summary = try apply(ops, to: pptx, kind: .pptx)
        XCTAssertTrue(summary.contains("幻灯片"), summary)

        let after = try inspect(pptx, kind: .pptx)
        let slides = after["slides"] as? [[String: Any]] ?? []
        XCTAssertEqual(slides.count, 3)
        let slide1 = slides[1] // slide 1 moved to position 2
        XCTAssertEqual((slide1["transition"] as? [String: Any])?["effect"] as? String, "push")
        XCTAssertGreaterThanOrEqual(slide1["animation_count"] as? Int ?? 0, 1)
        let shapes = slide1["shapes"] as? [[String: Any]] ?? []
        XCTAssertTrue(shapes.contains { ($0["text"] as? String) == "改后的标题" })
        XCTAssertTrue(shapes.contains { ($0["type"] as? String) == "picture" })
        XCTAssertTrue(shapes.contains { ($0["type"] as? String) == "table" })
        XCTAssertTrue(shapes.contains { ($0["type"] as? String) == "chart" })
        XCTAssertTrue(shapes.contains { ($0["type"] as? String) == "smartart" })

        let moreOps: [[String: Any]] = [
            ["op": "pptx_clear_animations", "slide": 2],
            ["op": "pptx_delete_chart", "slide": 2, "chart": 1],
            ["op": "pptx_delete_picture", "slide": 2, "image": 1],
            ["op": "pptx_delete_shape", "slide": 2, "shape": 2]
        ]
        _ = try apply(moreOps, to: pptx, kind: .pptx)
        let afterMore = try inspect(pptx, kind: .pptx)
        let slide2 = (afterMore["slides"] as? [[String: Any]])?[1] ?? [:]
        XCTAssertEqual(slide2["animation_count"] as? Int ?? 0, 0)
        let shapes2 = slide2["shapes"] as? [[String: Any]] ?? []
        XCTAssertFalse(shapes2.contains { ($0["type"] as? String) == "picture" })
        XCTAssertFalse(shapes2.contains { ($0["type"] as? String) == "chart" })

        // Delete slide 3 and clear slide 2.
        _ = try apply([["op": "pptx_delete_slide", "slide": 3]], to: pptx, kind: .pptx)
        XCTAssertEqual((try inspect(pptx, kind: .pptx)["slides"] as? [[String: Any]])?.count, 2)
        _ = try apply([["op": "pptx_clear_slide", "slide": 2]], to: pptx, kind: .pptx)
        let cleared = try inspect(pptx, kind: .pptx)
        let clearedShapes = (cleared["slides"] as? [[String: Any]])?[1]["shapes"] as? [[String: Any]] ?? []
        XCTAssertTrue(clearedShapes.allSatisfy { (($0["text"] as? String) ?? "").isEmpty })
    }

    // MARK: - Plain text / CSV

    func testPlainTextAndCSVStructuredEditing() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let md = dir.appendingPathComponent("doc.md")
        try Data("第一行\n第二行\n".utf8).write(to: md)
        _ = try apply([
            ["op": "text_replace", "old": "第二行", "new": "第二行改"],
            ["op": "text_append", "text": "第三行"],
            ["op": "text_insert_line", "line": 2, "text": "插入行"],
            ["op": "text_set_line", "line": 1, "text": "第一行改"]
        ], to: md, kind: .markdown)
        let mdText = try String(contentsOf: md, encoding: .utf8)
        XCTAssertEqual(mdText.components(separatedBy: "\n"), ["第一行改", "插入行", "第二行改", "第三行"])

        let csv = dir.appendingPathComponent("table.csv")
        try Data("a,b\n1,2\n3,4\n".utf8).write(to: csv)
        _ = try apply([
            ["op": "csv_set_cell", "row": 2, "column": 2, "value": "20"],
            ["op": "csv_insert_row", "row": 2, "values": ["x", "y"]],
            ["op": "csv_append_rows", "rows": [["5", "6"], ["7", "8"]]],
            ["op": "csv_delete_row", "row": 4],
            ["op": "csv_insert_column", "column": 2, "values": ["新列", "p", "q", "r", "s", "t"]],
            ["op": "csv_delete_column", "column": 2]
        ], to: csv, kind: .csv)
        let csvText = try String(contentsOf: csv, encoding: .utf8)
        XCTAssertTrue(csvText.contains("20"))
        XCTAssertTrue(csvText.contains("5,6"))
        XCTAssertFalse(csvText.contains("新列"))

        _ = try apply([["op": "text_clear"]], to: md, kind: .markdown)
        XCTAssertEqual(try String(contentsOf: md, encoding: .utf8), "")
    }

    // MARK: - Conversion & macros

    func testFormatConversionTargetsAndWarnings() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let md = dir.appendingPathComponent("a.md")
        try Data("# 标题\n正文\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n".utf8).write(to: md)
        let docx = dir.appendingPathComponent("a.docx")
        _ = try service.convert(source: md, kind: .markdown, toExtension: "docx", outputURL: docx)
        let mdBack = dir.appendingPathComponent("a-back.md")
        let back = try service.convert(source: docx, kind: .docx, toExtension: "md", outputURL: mdBack)
        let converted = try String(contentsOf: mdBack, encoding: .utf8)
        XCTAssertTrue(converted.contains("正文"))
        XCTAssertTrue(back.message.contains("md"))

        let csv = dir.appendingPathComponent("s.csv")
        try Data("a,b\n1,2\n".utf8).write(to: csv)
        let xlsx = dir.appendingPathComponent("s.xlsx")
        _ = try service.convert(source: csv, kind: .csv, toExtension: "xlsx", outputURL: xlsx)
        XCTAssertTrue(service.supportedConversionTargets(for: .xlsx).contains("csv"))
        XCTAssertTrue(service.supportedConversionTargets(for: .xlsx).contains("docx"))
        XCTAssertTrue(service.supportedConversionTargets(for: .pdf).contains("docx"))
        XCTAssertTrue(service.supportedConversionTargets(for: .pptx).contains("docx"))

        // XLSX -> DOCX carries a warning because only the first sheet's table text is mapped.
        let xlsxDocx = dir.appendingPathComponent("s.docx")
        let xlsxDocxResult = try service.convert(source: xlsx, kind: .xlsx, toExtension: "docx", outputURL: xlsxDocx)
        XCTAssertFalse(xlsxDocxResult.warnings.isEmpty)
        let xlsxDocxText = try service.extractTextCached(from: xlsxDocx, kind: .docx)
        XCTAssertTrue(xlsxDocxText.contains("a") || xlsxDocxText.contains("b"))
    }

    func testMacroSupportSidecarStorage() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let md = dir.appendingPathComponent("m.md")
        try Data("macro doc\n".utf8).write(to: md)
        let docx = dir.appendingPathComponent("m.docx")
        _ = try service.convert(source: md, kind: .markdown, toExtension: "docx", outputURL: docx)

        XCTAssertTrue(try MacroSupport.list(in: docx, kind: .docx).isEmpty)
        let saved = try MacroSupport.set(in: docx, kind: .docx, name: "DoWork", code: "Sub DoWork()\nRange(\"A1\").Value = 1\nEnd Sub")
        XCTAssertEqual(saved.name, "DoWork")
        let listed = try MacroSupport.list(in: docx, kind: .docx)
        XCTAssertEqual(listed.count, 1)
        XCTAssertTrue(listed[0].code.contains("DoWork"))
        XCTAssertThrowsError(try MacroSupport.set(in: docx, kind: .docx, name: "坏名字", code: "x"))
        XCTAssertTrue(try MacroSupport.delete(in: docx, kind: .docx, name: "DoWork"))
        XCTAssertFalse(try MacroSupport.delete(in: docx, kind: .docx, name: "DoWork"))
        XCTAssertTrue(try MacroSupport.list(in: docx, kind: .docx).isEmpty)
        // Source document text remains readable after customXml sidecar changes.
        XCTAssertTrue(try service.extractTextCached(from: docx, kind: .docx).contains("macro doc"))
    }

    // MARK: - Minimal PPTX fixture

    private func minimalPPTX() throws -> Data {
        let slideXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"><p:cSld><p:spTree><p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr><p:sp><p:nvSpPr><p:cNvPr id="2" name="标题 1"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr><p:spPr><a:xfrm><a:off x="914400" y="914400"/><a:ext cx="5000000" cy="1000000"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr><p:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang="zh-CN" dirty="0"/><a:t>原始标题</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sld>
        """
        let layoutXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:sldLayout xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" type="blank"><p:cSld name="空白"><p:spTree><p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr></p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sldLayout>
        """
        let masterXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:sldMaster xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"><p:cSld><p:spTree><p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr></p:spTree></p:cSld><p:clrMap bg1="lt1" tx1="dk1" bg2="lt2" tx2="dk2" accent1="accent1" accent2="accent2" accent3="accent3" accent4="accent4" accent5="accent5" accent6="accent6" hlink="hlink" folHlink="folHlink"/><p:sldLayoutIdLst><p:sldLayoutId id="2147483649" r:id="rId1"/></p:sldLayoutIdLst></p:sldMaster>
        """
        let themeXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <a:theme xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" name="Office"><a:themeElements><a:clrScheme name="Office"><a:dk1><a:sysClr val="windowText" lastClr="000000"/></a:dk1><a:lt1><a:sysClr val="window" lastClr="FFFFFF"/></a:lt1><a:dk2><a:srgbClr val="44546A"/></a:dk2><a:lt2><a:srgbClr val="E7E6E6"/></a:lt2><a:accent1><a:srgbClr val="4472C4"/></a:accent1><a:accent2><a:srgbClr val="ED7D31"/></a:accent2><a:accent3><a:srgbClr val="A5A5A5"/></a:accent3><a:accent4><a:srgbClr val="FFC000"/></a:accent4><a:accent5><a:srgbClr val="5B9BD5"/></a:accent5><a:accent6><a:srgbClr val="70AD47"/></a:accent6><a:hlink><a:srgbClr val="0563C1"/></a:hlink><a:folHlink><a:srgbClr val="954F72"/></a:folHlink></a:clrScheme><a:fontScheme name="Office"><a:majorFont><a:latin typeface="Calibri"/><a:ea typeface=""/><a:cs typeface=""/></a:majorFont><a:minorFont><a:latin typeface="Calibri"/><a:ea typeface=""/><a:cs typeface=""/></a:minorFont></a:fontScheme><a:fmtScheme name="Office"><a:fillStyleLst><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:fillStyleLst><a:lnStyleLst><a:ln w="6350"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln><a:ln w="12700"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln><a:ln w="19050"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln></a:lnStyleLst><a:effectStyleLst><a:effectStyle><a:effectLst/></a:effectStyle><a:effectStyle><a:effectLst/></a:effectStyle><a:effectStyle><a:effectLst/></a:effectStyle></a:effectStyleLst><a:bgFillStyleLst><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:bgFillStyleLst></a:fmtScheme></a:themeElements></a:theme>
        """
        let presentationXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:presentation xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" saveSubsetFonts="1"><p:sldMasterIdLst><p:sldMasterId id="2147483648" r:id="rId1"/></p:sldMasterIdLst><p:sldIdLst><p:sldId id="256" r:id="rId2"/></p:sldIdLst><p:sldSz cx="9144000" cy="6858000" type="screen4x3"/><p:notesSz cx="6858000" cy="9144000"/></p:presentation>
        """
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/ppt/presentation.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"/><Override PartName="/ppt/slides/slide1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slide+xml"/><Override PartName="/ppt/slideLayouts/slideLayout1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideLayout+xml"/><Override PartName="/ppt/slideMasters/slideMaster1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideMaster+xml"/><Override PartName="/ppt/theme/theme1.xml" ContentType="application/vnd.openxmlformats-officedocument.theme+xml"/></Types>
        """
        let rootRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="ppt/presentation.xml"/></Relationships>
        """
        let presentationRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideMaster" Target="slideMasters/slideMaster1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide" Target="slides/slide1.xml"/><Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/theme" Target="theme/theme1.xml"/></Relationships>
        """
        let slideRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideLayout" Target="../slideLayouts/slideLayout1.xml"/></Relationships>
        """
        let layoutRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideMaster" Target="../slideMasters/slideMaster1.xml"/></Relationships>
        """
        let masterRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideLayout" Target="../slideLayouts/slideLayout1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/theme" Target="../theme/theme1.xml"/></Relationships>
        """
        let entries: [(name: String, data: Data)] = [
            ("[Content_Types].xml", Data(contentTypes.utf8)),
            ("_rels/.rels", Data(rootRels.utf8)),
            ("ppt/presentation.xml", Data(presentationXML.utf8)),
            ("ppt/_rels/presentation.xml.rels", Data(presentationRels.utf8)),
            ("ppt/slides/slide1.xml", Data(slideXML.utf8)),
            ("ppt/slides/_rels/slide1.xml.rels", Data(slideRels.utf8)),
            ("ppt/slideLayouts/slideLayout1.xml", Data(layoutXML.utf8)),
            ("ppt/slideLayouts/_rels/slideLayout1.xml.rels", Data(layoutRels.utf8)),
            ("ppt/slideMasters/slideMaster1.xml", Data(masterXML.utf8)),
            ("ppt/slideMasters/_rels/slideMaster1.xml.rels", Data(masterRels.utf8)),
            ("ppt/theme/theme1.xml", Data(themeXML.utf8))
        ]
        return ZipArchive.build(entries: entries)
    }
}