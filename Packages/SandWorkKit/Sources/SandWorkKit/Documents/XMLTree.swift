import Foundation

/// A small, lossless XML tree used by the structured OOXML editors.
///
/// The tree keeps qualified names, attribute order, whitespace text nodes and unknown
/// elements intact, so editing one part never rewrites or discards constructs the
/// editor does not understand.
public final class XMLNode {
    public var name: String
    public var attributes: [(String, String)]
    public var children: [XMLContent]
    public var selfClosing: Bool

    public init(name: String, attributes: [(String, String)] = [], children: [XMLContent] = [], selfClosing: Bool = false) {
        self.name = name
        self.attributes = attributes
        self.children = children
        self.selfClosing = selfClosing
    }

    public convenience init(name: String, text: String) {
        self.init(name: name, children: [.text(text)])
    }

    public var localName: String {
        if let colon = name.lastIndex(of: ":") {
            return String(name[name.index(after: colon)...])
        }
        return name
    }

    public func attribute(_ key: String) -> String? {
        attributes.first { $0.0 == key }?.1
    }

    public func setAttribute(_ key: String, _ value: String) {
        if let index = attributes.firstIndex(where: { $0.0 == key }) {
            attributes[index].1 = value
        } else {
            attributes.append((key, value))
        }
    }

    public func removeAttribute(_ key: String) {
        attributes.removeAll { $0.0 == key }
    }

    public var childElements: [XMLNode] {
        children.compactMap {
            if case .element(let node) = $0 { return node }
            return nil
        }
    }

    public func childElements(localName: String) -> [XMLNode] {
        childElements.filter { $0.localName == localName }
    }

    public func firstChild(localName: String) -> XMLNode? {
        childElements.first { $0.localName == localName }
    }

    public func descendants(localName: String) -> [XMLNode] {
        var result: [XMLNode] = []
        func walk(_ node: XMLNode) {
            for child in node.childElements {
                if child.localName == localName { result.append(child) }
                walk(child)
            }
        }
        walk(self)
        return result
    }

    public func firstDescendant(localName: String) -> XMLNode? {
        for child in childElements {
            if child.localName == localName { return child }
            if let found = child.firstDescendant(localName: localName) { return found }
        }
        return nil
    }

    public var textContent: String {
        var out = ""
        for child in children {
            switch child {
            case .text(let value):
                out += value
            case .element(let node):
                out += node.textContent
            case .raw:
                break
            }
        }
        return out
    }

    /// Replaces the node's children with a single text node.
    public func setTextContent(_ text: String) {
        children = [.text(text)]
        selfClosing = false
    }

    public func append(_ node: XMLNode) {
        children.append(.element(node))
        selfClosing = false
    }

    public func insert(_ node: XMLNode, at index: Int) {
        children.insert(.element(node), at: index)
        selfClosing = false
    }

    public func removeChild(_ node: XMLNode) {
        children.removeAll {
            if case .element(let candidate) = $0 { return candidate === node }
            return false
        }
    }

    public func deepCopy() -> XMLNode {
        XMLNode(name: name,
                attributes: attributes,
                children: children.map { content in
                    switch content {
                    case .element(let node): return .element(node.deepCopy())
                    case .text(let text): return .text(text)
                    case .raw(let raw): return .raw(raw)
                    }
                },
                selfClosing: selfClosing)
    }

    public func serialize(into output: inout [UInt8]) {
        output.append(contentsOf: Array("<\(name)".utf8))
        for (key, value) in attributes {
            output.append(contentsOf: Array(" \(key)=\"".utf8))
            XMLTree.appendEscaped(value, to: &output, attribute: true)
            output.append(0x22)
        }
        if children.isEmpty && selfClosing {
            output.append(contentsOf: Array("/>".utf8))
            return
        }
        output.append(0x3E)
        for child in children {
            switch child {
            case .text(let text):
                XMLTree.appendEscaped(text, to: &output, attribute: false)
            case .raw(let raw):
                output.append(contentsOf: Array(raw.utf8))
            case .element(let node):
                node.serialize(into: &output)
            }
        }
        output.append(contentsOf: Array("</\(name)>".utf8))
    }

    public func serialized() -> String {
        var bytes: [UInt8] = []
        serialize(into: &bytes)
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Adds an `xmlns:<prefix>` declaration if no prefix binding exists on this element.
    public func ensureNamespace(prefix: String, uri: String) {
        let key = "xmlns:\(prefix)"
        if attribute(key) == nil {
            setAttribute(key, uri)
        }
    }
}

public enum XMLContent {
    case element(XMLNode)
    case text(String)
    case raw(String)
}

public final class XMLTree {
    /// Top-level nodes include the XML declaration, comments and the root element.
    public var topLevel: [XMLContent]

    public init(topLevel: [XMLContent]) {
        self.topLevel = topLevel
    }

    public init(root: XMLNode) {
        self.topLevel = [.element(root)]
    }

    public var root: XMLNode? {
        for content in topLevel {
            if case .element(let node) = content { return node }
        }
        return nil
    }

    public func serialized() -> String {
        var bytes: [UInt8] = []
        for content in topLevel {
            switch content {
            case .element(let node):
                node.serialize(into: &bytes)
            case .text(let text):
                XMLTree.appendEscaped(text, to: &bytes, attribute: false)
            case .raw(let raw):
                bytes.append(contentsOf: Array(raw.utf8))
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    public static func parse(_ string: String) throws -> XMLTree {
        try parse(Array(string.utf8))
    }

    public static func parse(_ data: Data) throws -> XMLTree {
        try parse(Array(data))
    }

    private static func parse(_ bytes: [UInt8]) throws -> XMLTree {
        var parser = Parser(bytes: bytes)
        let top = try parser.parseTopLevel()
        return XMLTree(topLevel: top)
    }

    // MARK: - Escaping

    static func appendEscaped(_ text: String, to output: inout [UInt8], attribute: Bool) {
        for byte in text.utf8 {
            switch byte {
            case 0x26: output.append(contentsOf: Array("&amp;".utf8))
            case 0x3C: output.append(contentsOf: Array("&lt;".utf8))
            case 0x3E: output.append(contentsOf: Array("&gt;".utf8))
            case 0x22 where attribute: output.append(contentsOf: Array("&quot;".utf8))
            default: output.append(byte)
            }
        }
    }

    static func unescape(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let bytes = Array(text.utf8)
        var out: [UInt8] = []
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x26, let semi = bytes[i...].firstIndex(of: 0x3B), semi - i <= 12 {
                let entity = String(decoding: bytes[(i + 1)..<semi], as: UTF8.self)
                switch entity {
                case "amp": out.append(0x26)
                case "lt": out.append(0x3C)
                case "gt": out.append(0x3E)
                case "quot": out.append(0x22)
                case "apos": out.append(0x27)
                default:
                    if entity.hasPrefix("#x") || entity.hasPrefix("#X"),
                       let value = UInt32(entity.dropFirst(2), radix: 16),
                       let scalar = UnicodeScalar(value) {
                        out.append(contentsOf: Array(String(scalar).utf8))
                    } else if entity.hasPrefix("#"),
                              let value = UInt32(entity.dropFirst(), radix: 10),
                              let scalar = UnicodeScalar(value) {
                        out.append(contentsOf: Array(String(scalar).utf8))
                    } else {
                        out.append(contentsOf: bytes[i...semi])
                    }
                }
                i = semi + 1
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}

private struct Parser {
    let bytes: [UInt8]
    var index: Int = 0

    init(bytes: [UInt8]) {
        var start = 0
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            start = 3
        }
        self.bytes = bytes
        self.index = start
    }

    mutating func parseTopLevel() throws -> [XMLContent] {
        var result: [XMLContent] = []
        while index < bytes.count {
            if bytes[index] == 0x3C {
                if starts(with: "<?") {
                    result.append(.raw(readUntil("?>")))
                } else if starts(with: "<!--") {
                    result.append(.raw(readUntil("-->")))
                } else if starts(with: "<![CDATA[") {
                    result.append(.raw(readUntil("]]>")))
                } else if starts(with: "<!") {
                    // DOCTYPE etc. — keep raw. Handle a simple internal subset.
                    result.append(.raw(readDeclaration()))
                } else if starts(with: "</") {
                    // Stray closing tag; skip it rather than failing a malformed part.
                    _ = readUntil(">")
                } else {
                    result.append(.element(try parseElement()))
                }
            } else {
                let text = readText()
                if !text.isEmpty { result.append(.text(XMLTree.unescape(text))) }
            }
        }
        return result
    }

    private mutating func parseElement() throws -> XMLNode {
        guard bytes[safe: index] == 0x3C else {
            throw SandWorkError.documentFormatError("XML 元素缺少起始标签")
        }
        index += 1
        let name = readName()
        guard !name.isEmpty else {
            throw SandWorkError.documentFormatError("XML 元素名称为空")
        }
        var attrs: [(String, String)] = []
        var selfClosing = false
        while index < bytes.count {
            skipWhitespace()
            guard let byte = bytes[safe: index] else { break }
            if byte == 0x3E { // >
                index += 1
                break
            }
            if byte == 0x2F { // /
                index += 1
                if bytes[safe: index] == 0x3E { index += 1 }
                selfClosing = true
                break
            }
            let attrName = readName()
            if attrName.isEmpty {
                // Skip an unexpected byte to guarantee forward progress.
                index += 1
                continue
            }
            skipWhitespace()
            var value = ""
            if bytes[safe: index] == 0x3D { // =
                index += 1
                skipWhitespace()
                if let quote = bytes[safe: index], quote == 0x22 || quote == 0x27 {
                    index += 1
                    let start = index
                    while index < bytes.count, bytes[index] != quote { index += 1 }
                    value = String(decoding: bytes[start..<min(index, bytes.count)], as: UTF8.self)
                    if index < bytes.count { index += 1 }
                } else {
                    let start = index
                    while index < bytes.count, bytes[index] != 0x3E, bytes[index] != 0x20, bytes[index] != 0x09, bytes[index] != 0x0A, bytes[index] != 0x0D {
                        index += 1
                    }
                    value = String(decoding: bytes[start..<index], as: UTF8.self)
                }
            }
            attrs.append((attrName, XMLTree.unescape(value)))
        }
        if selfClosing {
            return XMLNode(name: name, attributes: attrs, children: [], selfClosing: true)
        }
        var children: [XMLContent] = []
        while index < bytes.count {
            if bytes[index] == 0x3C {
                if starts(with: "<!--") {
                    children.append(.raw(readUntil("-->")))
                } else if starts(with: "<![CDATA[") {
                    children.append(.raw(readUntil("]]>")))
                } else if starts(with: "<?") {
                    children.append(.raw(readUntil("?>")))
                } else if starts(with: "</") {
                    index += 2
                    let closeName = readName()
                    _ = readUntil(">")
                    if closeName != name {
                        // Mismatched closing tag: still terminate to avoid swallowing the document.
                        return XMLNode(name: name, attributes: attrs, children: children, selfClosing: false)
                    }
                    return XMLNode(name: name, attributes: attrs, children: children, selfClosing: false)
                } else {
                    children.append(.element(try parseElement()))
                }
            } else {
                let text = readText()
                if !text.isEmpty { children.append(.text(XMLTree.unescape(text))) }
            }
        }
        return XMLNode(name: name, attributes: attrs, children: children, selfClosing: false)
    }

    private func starts(with target: String) -> Bool {
        let targetBytes = Array(target.utf8)
        guard index + targetBytes.count <= bytes.count else { return false }
        for offset in 0..<targetBytes.count where bytes[index + offset] != targetBytes[offset] {
            return false
        }
        return true
    }

    private mutating func readUntil(_ terminator: String) -> String {
        let term = Array(terminator.utf8)
        let start = index
        if term.isEmpty { return "" }
        var cursor = index
        while cursor + term.count <= bytes.count {
            var matched = true
            for offset in 0..<term.count where bytes[cursor + offset] != term[offset] {
                matched = false
                break
            }
            if matched {
                cursor += term.count
                index = cursor
                return String(decoding: bytes[start..<cursor], as: UTF8.self)
            }
            cursor += 1
        }
        index = bytes.count
        return String(decoding: bytes[start..<bytes.count], as: UTF8.self)
    }

    private mutating func readDeclaration() -> String {
        let start = index
        var bracketDepth = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x5B { bracketDepth += 1 } // [
            if byte == 0x5D { bracketDepth = max(0, bracketDepth - 1) } // ]
            if byte == 0x3E && bracketDepth == 0 {
                index += 1
                break
            }
            index += 1
        }
        return String(decoding: bytes[start..<min(index, bytes.count)], as: UTF8.self)
    }

    private mutating func readText() -> String {
        let start = index
        while index < bytes.count, bytes[index] != 0x3C { index += 1 }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    private mutating func readName() -> String {
        let start = index
        while index < bytes.count {
            let byte = bytes[index]
            let isNameByte = (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || (byte >= 0x30 && byte <= 0x39) || byte == 0x5F || byte == 0x3A
                || byte == 0x2D || byte == 0x2E
                || byte >= 0x80
            if !isNameByte { break }
            index += 1
        }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    private mutating func skipWhitespace() {
        while let byte = bytes[safe: index], byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
            index += 1
        }
    }
}

private extension Array where Element == UInt8 {
    subscript(safe index: Int) -> UInt8? {
        indices.contains(index) ? self[index] : nil
    }
}