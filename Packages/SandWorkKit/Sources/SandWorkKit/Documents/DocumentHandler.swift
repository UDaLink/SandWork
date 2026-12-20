import Foundation

public protocol DocumentHandler: Sendable {
    var name: String { get }
    var supportedExtensions: Set<String> { get }
    var capabilities: FileCapabilities { get }
    func extractText(from url: URL) throws -> ExtractedDocument
    func replaceText(_ edits: [TextReplacement], in url: URL) throws -> Int
    func writePlainText(_ text: String, to url: URL) throws
    func replaceCell(sheet: String?, cell: String, value: String, in url: URL) throws
    /// Returns a JSON description of the document's editable structure.
    func inspectStructured(from url: URL) throws -> String
    /// Applies a JSON array of structured operations to the document working copy.
    func applyStructured(operationsJSON: String, to url: URL) throws -> String
}

public extension DocumentHandler {
    func replaceText(_ edits: [TextReplacement], in url: URL) throws -> Int {
        throw SandWorkError.unsupportedOperation("\(name) 不支持文本替换")
    }

    func writePlainText(_ text: String, to url: URL) throws {
        throw SandWorkError.unsupportedOperation("\(name) 不支持整文件重写")
    }

    func replaceCell(sheet: String?, cell: String, value: String, in url: URL) throws {
        throw SandWorkError.unsupportedOperation("\(name) 不支持单元格编辑")
    }

    func inspectStructured(from url: URL) throws -> String {
        throw SandWorkError.unsupportedOperation("\(name) 不支持结构化查看")
    }

    func applyStructured(operationsJSON: String, to url: URL) throws -> String {
        throw SandWorkError.unsupportedOperation("\(name) 不支持结构化编辑")
    }
}

public struct PlainTextHandler: DocumentHandler {
    public let name = "PlainText"
    public let supportedExtensions: Set<String> = ["md", "markdown", "txt", "text", "csv"]
    public let capabilities = FileCapabilities(canReadText: true,
                                               canReplaceText: true,
                                               canRewriteWholeFile: true,
                                               canEditCells: false,
                                               isReadOnly: false)

    public init() {}

    public func extractText(from url: URL) throws -> ExtractedDocument {
        let data = try Data(contentsOf: url)
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(decoding: data, as: UTF8.self)
        return ExtractedDocument(text: text)
    }

    public func replaceText(_ edits: [TextReplacement], in url: URL) throws -> Int {
        let original = try extractText(from: url).text
        var text = original
        var applied = 0
        for edit in edits {
            guard !edit.oldText.isEmpty else { continue }
            if edit.replaceAll {
                var searchStart = text.startIndex
                while let range = text.range(of: edit.oldText, range: searchStart..<text.endIndex) {
                    text.replaceSubrange(range, with: edit.newText)
                    applied += 1
                    searchStart = text.index(range.lowerBound, offsetBy: edit.newText.count)
                    if searchStart > text.endIndex { break }
                }
            } else if let range = text.range(of: edit.oldText) {
                text.replaceSubrange(range, with: edit.newText)
                applied += 1
            }
        }
        if applied > 0, text != original {
            try FileOperations.atomicWrite(Data(text.utf8), to: url)
        }
        return applied
    }

    public func writePlainText(_ text: String, to url: URL) throws {
        try FileOperations.atomicWrite(Data(text.utf8), to: url)
    }
}