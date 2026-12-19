import Foundation
import PDFKit

public struct PdfHandler: DocumentHandler {
    public let name = "PDF"
    public let supportedExtensions: Set<String> = ["pdf"]
    public let capabilities = FileCapabilities(canReadText: true,
                                               canReplaceText: false,
                                               canRewriteWholeFile: false,
                                               canEditCells: false,
                                               isReadOnly: true)

    public init() {}

    public func extractText(from url: URL) throws -> ExtractedDocument {
        guard let document = PDFDocument(url: url) else {
            throw SandWorkError.documentFormatError("无法打开 PDF：\(url.lastPathComponent)")
        }
        var pages: [String] = []
        for index in 0..<document.pageCount {
            let text = document.page(at: index)?.string ?? ""
            pages.append("[第 \(index + 1) 页]\n\(text)")
        }
        return ExtractedDocument(text: pages.joined(separator: "\n\n"), metadata: ["pages": String(document.pageCount)])
    }
}