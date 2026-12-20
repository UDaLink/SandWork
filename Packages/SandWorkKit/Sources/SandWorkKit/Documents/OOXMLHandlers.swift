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

    init(entries: [(name: String, data: Data)]) {
        var index: [String: Int] = [:]
        for (offset, entry) in entries.enumerated() {
            index[entry.name] = offset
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

    mutating func remove(_ name: String) {
        guard let idx = indexByName[name] else { return }
        entries.remove(at: idx)
        indexByName.removeAll()
        for (offset, entry) in entries.enumerated() {
            indexByName[entry.name] = offset
        }
    }

    func xml(for name: String) throws -> XMLTree {
        guard let data = data(for: name) else {
            throw SandWorkError.documentFormatError("缺少 OOXML 部件：\(name)")
        }
        return try XMLTree.parse(data)
    }

    mutating func setXML(_ tree: XMLTree, for name: String) {
        setString(tree.serialized(), for: name)
    }

    func write(to url: URL) throws {
        let zip = ZipArchive.build(entries: entries)
        try FileOperations.atomicWrite(zip, to: url)
    }
}

// MARK: - Relationships & content types

extension OOXMLPackage {
    static func relationshipsName(for part: String) -> String {
        let ns = part as NSString
        let dir = ns.deletingLastPathComponent
        let file = ns.lastPathComponent
        return dir.isEmpty ? "_rels/\(file).rels" : "\(dir)/_rels/\(file).rels"
    }

    static func resolveTarget(_ target: String, relativeTo part: String) -> String {
        if target.hasPrefix("/") { return String(target.dropFirst()) }
        let base = (part as NSString).deletingLastPathComponent
        let joined = base.isEmpty ? target : "\(base)/\(target)"
        var parts: [String] = []
        for component in joined.split(separator: "/") {
            if component == "." { continue }
            if component == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else {
                parts.append(String(component))
            }
        }
        return parts.joined(separator: "/")
    }

    /// Returns `(id, type, target)` tuples for a part's `.rels` file.
    func relationships(for part: String) -> [(id: String, type: String, target: String)] {
        let relsName = OOXMLPackage.relationshipsName(for: part)
        guard let xml = string(for: relsName) else { return [] }
        let tree = try? XMLTree.parse(xml)
        guard let root = tree?.root else { return [] }
        return root.descendants(localName: "Relationship").compactMap { node in
            guard let id = node.attribute("Id"), let target = node.attribute("Target") else { return nil }
            return (id, node.attribute("Type") ?? "", target)
        }
    }

    func relationshipTarget(for part: String, id: String) -> String? {
        relationships(for: part).first { $0.id == id }?.target
    }

    mutating func addRelationship(from part: String,
                                  type: String,
                                  target: String,
                                  id preferredID: String? = nil,
                                  external: Bool = false) throws -> String {
        let relsName = OOXMLPackage.relationshipsName(for: part)
        var tree: XMLTree
        if let xml = string(for: relsName), let parsed = try? XMLTree.parse(xml) {
            tree = parsed
        } else {
            tree = XMLTree(root: XMLNode(name: "Relationships", attributes: [("xmlns", "http://schemas.openxmlformats.org/package/2006/relationships")]))
        }
        guard let root = tree.root else {
            throw SandWorkError.documentFormatError("关系文件无效：\(relsName)")
        }
        var used = Set(root.descendants(localName: "Relationship").compactMap { $0.attribute("Id") })
        let id: String
        if let preferredID, !used.contains(preferredID) {
            id = preferredID
        } else {
            var counter = root.descendants(localName: "Relationship").count + 1
            while used.contains("rId\(counter)") { counter += 1 }
            id = "rId\(counter)"
            used.insert(id)
        }
        var attrs: [(String, String)] = [
            ("Id", id),
            ("Type", type),
            ("Target", target)
        ]
        if external { attrs.append(("TargetMode", "External")) }
        root.append(XMLNode(name: "Relationship", attributes: attrs, selfClosing: true))
        setXML(tree, for: relsName)
        return id
    }

    func nextPartName(prefix: String, suffix: String) -> String {
        var counter = 1
        while true {
            let candidate = "\(prefix)\(counter)\(suffix)"
            if !names.contains(candidate) { return candidate }
            counter += 1
        }
    }

    /// Registers a `<Default Extension="..." ContentType="..."/>` if absent.
    mutating func ensureDefaultContentType(extension ext: String, contentType: String) {
        let lower = ext.lowercased()
        var tree: XMLTree
        if let xml = string(for: "[Content_Types].xml"), let parsed = try? XMLTree.parse(xml) {
            tree = parsed
        } else {
            tree = XMLTree(root: XMLNode(name: "Types", attributes: [("xmlns", "http://schemas.openxmlformats.org/package/2006/content-types")]))
        }
        guard let root = tree.root else { return }
        let existing = root.descendants(localName: "Default").contains { ($0.attribute("Extension") ?? "").lowercased() == lower }
        if !existing {
            root.append(XMLNode(name: "Default", attributes: [("Extension", ext), ("ContentType", contentType)], selfClosing: true))
            setXML(tree, for: "[Content_Types].xml")
        }
    }

    /// Registers an `<Override PartName="/..." ContentType="..."/>` if absent or updates it.
    mutating func ensureOverrideContentType(partName: String, contentType: String) {
        let normalized = partName.hasPrefix("/") ? partName : "/\(partName)"
        var tree: XMLTree
        if let xml = string(for: "[Content_Types].xml"), let parsed = try? XMLTree.parse(xml) {
            tree = parsed
        } else {
            tree = XMLTree(root: XMLNode(name: "Types", attributes: [("xmlns", "http://schemas.openxmlformats.org/package/2006/content-types")]))
        }
        guard let root = tree.root else { return }
        if let existing = root.descendants(localName: "Override").first(where: { $0.attribute("PartName") == normalized }) {
            existing.setAttribute("ContentType", contentType)
        } else {
            root.append(XMLNode(name: "Override", attributes: [("PartName", normalized), ("ContentType", contentType)], selfClosing: true))
        }
        setXML(tree, for: "[Content_Types].xml")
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

    public func inspectStructured(from url: URL) throws -> String {
        try DocxStructuredEditor(url: url).inspect()
    }

    public func applyStructured(operationsJSON: String, to url: URL) throws -> String {
        var editor = try DocxStructuredEditor(url: url)
        return try editor.apply(operationsJSON: operationsJSON)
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