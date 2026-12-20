import Foundation
import ImageIO
import CoreGraphics

// MARK: - Operation arguments

struct OperationArguments {
    let raw: [String: Any]

    var op: String { (raw["op"] as? String) ?? "" }

    func string(_ key: String) -> String? {
        if let value = raw[key] as? String { return value }
        return nil
    }

    func requiredString(_ key: String) throws -> String {
        guard let value = string(key) else {
            throw SandWorkError.documentFormatError("操作 \(op.isEmpty ? "未知" : op) 缺少参数：\(key)")
        }
        return value
    }

    func int(_ key: String) -> Int? {
        if let value = raw[key] as? Int { return value }
        if let value = raw[key] as? NSNumber { return value.intValue }
        if let value = raw[key] as? String { return Int(value) }
        return nil
    }

    func requiredInt(_ key: String) throws -> Int {
        guard let value = int(key) else {
            throw SandWorkError.documentFormatError("操作 \(op.isEmpty ? "未知" : op) 缺少参数：\(key)")
        }
        return value
    }

    func double(_ key: String) -> Double? {
        if let value = raw[key] as? Double { return value }
        if let value = raw[key] as? NSNumber { return value.doubleValue }
        if let value = raw[key] as? String { return Double(value) }
        return nil
    }

    func bool(_ key: String, default defaultValue: Bool = false) -> Bool {
        if let value = raw[key] as? Bool { return value }
        if let value = raw[key] as? NSNumber { return value.boolValue }
        if let value = raw[key] as? String {
            let lower = value.lowercased()
            if lower == "true" || lower == "1" || lower == "yes" { return true }
            if lower == "false" || lower == "0" || lower == "no" { return false }
        }
        return defaultValue
    }

    func stringArray(_ key: String) -> [String]? {
        guard let array = raw[key] as? [Any] else { return nil }
        return array.map { item -> String in
            if let string = item as? String { return string }
            if let number = item as? NSNumber { return number.stringValue }
            return "\(item)"
        }
    }

    func doubleArray(_ key: String) -> [Double]? {
        guard let array = raw[key] as? [Any] else { return nil }
        return array.map { item -> Double in
            if let number = item as? NSNumber { return number.doubleValue }
            if let string = item as? String { return Double(string) ?? 0 }
            return 0
        }
    }

    func stringMatrix(_ key: String) -> [[String]]? {
        guard let array = raw[key] as? [Any] else { return nil }
        return array.map { row in
            if let strings = row as? [String] { return strings }
            if let items = row as? [Any] {
                return items.map { item -> String in
                    if let string = item as? String { return string }
                    if let number = item as? NSNumber { return number.stringValue }
                    return "\(item)"
                }
            }
            return []
        }
    }

    func dictionaryArray(_ key: String) -> [[String: Any]]? {
        raw[key] as? [[String: Any]]
    }
}

enum StructuredOperations {
    static func parse(_ json: String) throws -> [OperationArguments] {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            throw SandWorkError.documentFormatError("operations 不是有效的 JSON")
        }
        if let array = object as? [[String: Any]] {
            return array.map { OperationArguments(raw: $0) }
        }
        if let single = object as? [String: Any] {
            if let operations = single["operations"] as? [[String: Any]] {
                return operations.map { OperationArguments(raw: $0) }
            }
            return [OperationArguments(raw: single)]
        }
        throw SandWorkError.documentFormatError("operations 必须是操作对象数组")
    }
}

enum JSONOutput {
    /// Converts a JSON scalar (string/number/bool) to plain text without JSON quoting.
    static func scalar(_ value: Any) -> String {
        if let text = value as? String { return text }
        if let bool = value as? Bool { return bool ? "TRUE" : "FALSE" }
        if let number = value as? NSNumber { return number.stringValue }
        return "\(value)"
    }

    static func string(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}

// MARK: - XML helpers

extension XMLNode {
    func indexOfChild(_ target: XMLNode) -> Int? {
        children.firstIndex {
            if case .element(let node) = $0 { return node === target }
            return false
        }
    }

    @discardableResult
    func replaceChild(_ target: XMLNode, with replacement: XMLNode) -> Bool {
        guard let index = indexOfChild(target) else { return false }
        children[index] = .element(replacement)
        return true
    }

    func parent(of target: XMLNode) -> XMLNode? {
        for child in childElements {
            if child === target { return self }
            if let found = child.parent(of: target) { return found }
        }
        return nil
    }

    @discardableResult
    func removeDescendant(_ target: XMLNode) -> Bool {
        if children.contains(where: {
            if case .element(let node) = $0 { return node === target }
            return false
        }) {
            removeChild(target)
            return true
        }
        for child in childElements {
            if child.removeDescendant(target) { return true }
        }
        return false
    }

    /// Removes the nearest ancestor (or self) matching a predicate.
    @discardableResult
    func removeNearestAncestor(of target: XMLNode, where predicate: (XMLNode) -> Bool) -> Bool {
        guard let parent = parent(of: target) else { return false }
        if predicate(target) {
            parent.removeChild(target)
            return true
        }
        if predicate(parent) {
            return removeDescendant(parent)
        }
        return removeNearestAncestor(of: parent, where: predicate)
    }

    func firstDescendant(where predicate: (XMLNode) -> Bool) -> XMLNode? {
        for child in childElements {
            if predicate(child) { return child }
            if let found = child.firstDescendant(where: predicate) { return found }
        }
        return nil
    }

    func allDescendants(where predicate: (XMLNode) -> Bool) -> [XMLNode] {
        var result: [XMLNode] = []
        func walk(_ node: XMLNode) {
            for child in node.childElements {
                if predicate(child) { result.append(child) }
                walk(child)
            }
        }
        walk(self)
        return result
    }
}

extension OOXMLPackage {
    mutating func updateRelationshipTarget(from part: String, id: String, newTarget: String) {
        let relsName = OOXMLPackage.relationshipsName(for: part)
        guard let xml = string(for: relsName),
              let tree = try? XMLTree.parse(xml),
              let root = tree.root else { return }
        if let relationship = root.descendants(localName: "Relationship").first(where: { $0.attribute("Id") == id }) {
            relationship.setAttribute("Target", newTarget)
            setXML(tree, for: relsName)
        }
    }

    mutating func removeRelationship(from part: String, id: String) {
        let relsName = OOXMLPackage.relationshipsName(for: part)
        guard let xml = string(for: relsName),
              let tree = try? XMLTree.parse(xml),
              let root = tree.root else { return }
        if let relationship = root.descendants(localName: "Relationship").first(where: { $0.attribute("Id") == id }) {
            root.removeChild(relationship)
            setXML(tree, for: relsName)
        }
    }
}

// MARK: - Images

struct ImageSupport {
    let data: Data
    let ext: String
    let contentType: String
    let pixelWidth: Int
    let pixelHeight: Int

    static func contentType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "bmp": return "image/bmp"
        case "tif", "tiff": return "image/tiff"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        default: return "application/octet-stream"
        }
    }

    static func inspect(_ data: Data) -> ImageSupport? {
        let bytes = [UInt8](data.prefix(16))
        var ext: String?
        if bytes.count >= 8, bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 { ext = "png" }
        else if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8 { ext = "jpeg" }
        else if bytes.count >= 4, bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46 { ext = "gif" }
        else if bytes.count >= 2, bytes[0] == 0x42, bytes[1] == 0x4D { ext = "bmp" }
        else if bytes.count >= 4, (bytes[0] == 0x49 && bytes[1] == 0x49) || (bytes[0] == 0x4D && bytes[1] == 0x4D) { ext = "tiff" }
        else if bytes.count >= 12, bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46 { ext = "webp" }
        guard let ext else { return nil }

        var width = 0
        var height = 0
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        }
        if width <= 0 { width = 320 }
        if height <= 0 { height = 240 }
        return ImageSupport(data: data,
                            ext: ext,
                            contentType: contentType(forExtension: ext),
                            pixelWidth: width,
                            pixelHeight: height)
    }

    static func loadSource(named name: String, beside documentURL: URL) throws -> ImageSupport {
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\"), name != ".", name != ".." else {
            throw SandWorkError.documentFormatError("图片源必须是工作区内的单个文件名：\(name)")
        }
        let url = documentURL.deletingLastPathComponent().appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SandWorkError.documentFormatError("工作区中找不到图片文件：\(name)")
        }
        let data = try Data(contentsOf: url)
        guard let info = inspect(data) else {
            throw SandWorkError.documentFormatError("无法识别的图片格式：\(name)")
        }
        return info
    }

    static func emu(points: Double) -> Int {
        Int((points * 12700).rounded())
    }

    static func points(emu: Int) -> Double {
        Double(emu) / 12700.0
    }

    func resolvedSize(widthPoints: Double?, heightPoints: Double?) -> (width: Double, height: Double) {
        let pixelWidth = Double(max(1, pixelWidth))
        let pixelHeight = Double(max(1, pixelHeight))
        if let widthPoints, let heightPoints, widthPoints > 0, heightPoints > 0 {
            return (widthPoints, heightPoints)
        }
        // 96 DPI default width capped to a sensible document width.
        let naturalWidth = pixelWidth * 72.0 / 96.0
        let naturalHeight = pixelHeight * 72.0 / 96.0
        if let widthPoints, widthPoints > 0 {
            return (widthPoints, widthPoints * naturalHeight / naturalWidth)
        }
        if let heightPoints, heightPoints > 0 {
            return (heightPoints * naturalWidth / naturalHeight, heightPoints)
        }
        let cappedWidth = min(naturalWidth, 468.0)
        return (cappedWidth, cappedWidth * naturalHeight / naturalWidth)
    }
}

// MARK: - Shared namespace URIs

enum OOXMLNamespace {
    static let w = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
    static let r = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    static let wp = "http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing"
    static let a = "http://schemas.openxmlformats.org/drawingml/2006/main"
    static let pic = "http://schemas.openxmlformats.org/drawingml/2006/picture"
    static let c = "http://schemas.openxmlformats.org/drawingml/2006/chart"
    static let dgm = "http://schemas.openxmlformats.org/drawingml/2006/diagram"
    static let m = "http://schemas.openxmlformats.org/officeDocument/2006/math"
    static let p = "http://schemas.openxmlformats.org/presentationml/2006/main"
    static let s = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    static let xdr = "http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing"
    static let pkgRel = "http://schemas.openxmlformats.org/package/2006/relationships"
    static let contentTypes = "http://schemas.openxmlformats.org/package/2006/content-types"
    static let chartRel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/chart"
    static let imageRel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/image"
    static let diagramDataRel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/diagramData"
    static let diagramLayoutRel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/diagramLayout"
    static let diagramStyleRel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/diagramQuickStyle"
    static let diagramColorsRel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/diagramColors"
    static let diagramDrawingRel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/diagramDrawing"
    static let packageRel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/package"
    static let chartContentType = "application/vnd.openxmlformats-officedocument.drawingml.chart+xml"
    static let diagramDataContentType = "application/vnd.openxmlformats-officedocument.drawingml.diagramData+xml"
    static let diagramLayoutContentType = "application/vnd.openxmlformats-officedocument.drawingml.diagramLayout+xml"
    static let diagramStyleContentType = "application/vnd.openxmlformats-officedocument.drawingml.diagramStyle+xml"
    static let diagramColorsContentType = "application/vnd.openxmlformats-officedocument.drawingml.diagramColors+xml"
    static let diagramDrawingContentType = "application/vnd.openxmlformats-officedocument.drawingml.diagramDrawing+xml"
    static let xlsxContentType = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
}