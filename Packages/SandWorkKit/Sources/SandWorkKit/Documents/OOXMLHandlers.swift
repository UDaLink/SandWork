import Foundation

/// An OOXML package (.docx/.xlsx/.pptx) loaded into memory as ordered ZIP entries.
struct OOXMLPackage {
    private(set) var entries: [(name: String, data: Data)]
    private var indexByName: [String: Int]

    init(url: URL) throws {
        let raw = try Data(contentsOf: url)
        let archive = try ZipArchive(data: raw)
        var entries: [(name: String, data: Data)] = []
        var index: [String: Int] = [:]
        for name in archive.names {
            guard let data = try archive.data(for: name) else { continue }
            index[name] = entries.count
            entries.append((name: name, data: data))
        }
        self.entries = entries
        self.indexByName = index
    }

    var names: [String] { entries.map(\.name) }

    func data(for name: String) -> Data? {
        guard let idx = indexByName[name] else { return nil }
        return entries[idx].data
    }

    func string(for name: String) -> String? {
        guard let data = data(for: name) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    mutating func setData(_ data: Data, for name: String) {
        if let idx = indexByName[name] {
            entries[idx].data = data
        } else {
            indexByName[name] = entries.count
            entries.append((name: name, data: data))
        }
    }

    mutating func setString(_ string: String, for name: String) {
        setData(Data(string.utf8), for: name)
    }

    func write(to url: URL) throws {
        let zip = ZipArchive.build(entries: entries)
        try FileOperations.atomicWrite(zip, to: url)
    }
}

public struct DocxHandler: DocumentHandler {
    public let name = "DOCX"
    public let supportedExtensions: Set<String> = ["docx"]
    public let capabilities = FileCapabilities(canReadText: true,
                                               canReplaceText: true,
                                               canRewriteWholeFile: false,
                                               canEditCells: false,
                                               isReadOnly: false)

    public init() {}

    public func extractText(from url: URL) throws -> ExtractedDocument {
        let package = try OOXMLPackage(url: url)
        guard let xml = package.string(for: "word/document.xml") else {
            throw SandWorkError.documentFormatError("缺少 word/document.xml")
        }
        let text = OOXMLParagraphEditor.extractText(from: xml, paragraphTag: "w:p", textTag: "w:t")
        return ExtractedDocument(text: text, metadata: ["format": "docx"])
    }

    public func replaceText(_ edits: [TextReplacement], in url: URL) throws -> Int {
        var package = try OOXMLPackage(url: url)
        guard let xml = package.string(for: "word/document.xml") else {
            throw SandWorkError.documentFormatError("缺少 word/document.xml")
        }
        let (updated, applied) = OOXMLParagraphEditor.replace(in: xml,
                                                              paragraphTag: "w:p",
                                                              textTag: "w:t",
                                                              replacements: edits)
        if applied > 0 {
            package.setString(updated, for: "word/document.xml")
            try package.write(to: url)
        }
        return applied
    }
}

public struct PptxHandler: DocumentHandler {
    public let name = "PPTX"
    public let supportedExtensions: Set<String> = ["pptx"]
    public let capabilities = FileCapabilities(canReadText: true,
                                               canReplaceText: true,
                                               canRewriteWholeFile: false,
                                               canEditCells: false,
                                               isReadOnly: false)

    public init() {}

    private func slideEntryNames(in package: OOXMLPackage) -> [String] {
        package.names
            .filter { $0.hasPrefix("ppt/slides/slide") && $0.hasSuffix(".xml") }
            .sorted { lhs, rhs in
                let l = Int(lhs.dropFirst("ppt/slides/slide".count).dropLast(4)) ?? 0
                let r = Int(rhs.dropFirst("ppt/slides/slide".count).dropLast(4)) ?? 0
                return l < r
            }
    }

    public func extractText(from url: URL) throws -> ExtractedDocument {
        let package = try OOXMLPackage(url: url)
        var parts: [String] = []
        for (offset, name) in slideEntryNames(in: package).enumerated() {
            guard let xml = package.string(for: name) else { continue }
            let body = OOXMLParagraphEditor.extractText(from: xml, paragraphTag: "a:p", textTag: "a:t")
            parts.append("[幻灯片 \(offset + 1)]\n\(body)")
        }
        return ExtractedDocument(text: parts.joined(separator: "\n\n"), metadata: ["format": "pptx"])
    }

    public func replaceText(_ edits: [TextReplacement], in url: URL) throws -> Int {
        var package = try OOXMLPackage(url: url)
        var applied = 0
        for name in slideEntryNames(in: package) {
            guard let xml = package.string(for: name) else { continue }
            let (updated, count) = OOXMLParagraphEditor.replace(in: xml,
                                                                 paragraphTag: "a:p",
                                                                 textTag: "a:t",
                                                                 replacements: edits)
            if count > 0 {
                package.setString(updated, for: name)
                applied += count
            }
        }
        if applied > 0 {
            try package.write(to: url)
        }
        return applied
    }
}