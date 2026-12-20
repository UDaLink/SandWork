import Foundation

/// Registry and caching facade in front of every document handler.
public final class DocumentService: @unchecked Sendable {
    private let handlers: [DocumentHandler]
    private let cacheDirectory: URL?
    private let lock = NSLock()
    private var memoryCache: [String: String] = [:]
    private var memoryOrder: [String] = []
    private let memoryLimit = 8

    public init(cacheDirectory: URL? = nil, extraHandlers: [DocumentHandler] = []) {
        self.cacheDirectory = cacheDirectory
        self.handlers = [PlainTextHandler(), DocxHandler(), XlsxHandler(), PptxHandler(), PdfHandler()] + extraHandlers
        if let cacheDirectory {
            try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        }
    }

    public var allHandlers: [DocumentHandler] { handlers }

    public func handler(for kind: DocumentKind) -> DocumentHandler? {
        switch kind {
        case .markdown, .plainText, .csv:
            return handlers.first { $0 is PlainTextHandler }
        case .docx:
            return handlers.first { $0 is DocxHandler }
        case .xlsx:
            return handlers.first { $0 is XlsxHandler }
        case .pptx:
            return handlers.first { $0 is PptxHandler }
        case .pdf:
            return handlers.first { $0 is PdfHandler }
        case .other:
            return nil
        }
    }

    public func handler(forFileName name: String) -> DocumentHandler? {
        handler(for: DocumentKind.from(fileName: name))
    }

    public func capabilities(for kind: DocumentKind) -> FileCapabilities {
        handler(for: kind)?.capabilities ?? FileCapabilities()
    }

    public func extractText(from url: URL, kind: DocumentKind) throws -> ExtractedDocument {
        guard let handler = handler(for: kind) else {
            throw SandWorkError.unsupportedOperation("不支持解析 \(kind.displayName)")
        }
        let key = cacheKey(for: url)
        if let cached = cachedText(forKey: key) {
            return ExtractedDocument(text: cached)
        }
        let extracted = try handler.extractText(from: url)
        store(text: extracted.text, forKey: key)
        return extracted
    }

    public func extractTextCached(from url: URL, kind: DocumentKind) throws -> String {
        try extractText(from: url, kind: kind).text
    }

    @discardableResult
    public func replaceText(_ edits: [TextReplacement], in url: URL, kind: DocumentKind) throws -> Int {
        guard let handler = handler(for: kind) else {
            throw SandWorkError.unsupportedOperation("不支持解析 \(kind.displayName)")
        }
        guard !edits.isEmpty else { return 0 }
        let result = try handler.replaceText(edits, in: url)
        if result > 0 { invalidate(url: url) }
        return result
    }

    public func writePlainText(_ text: String, to url: URL, kind: DocumentKind) throws {
        guard let handler = handler(for: kind) else {
            throw SandWorkError.unsupportedOperation("不支持写入 \(kind.displayName)")
        }
        guard handler.capabilities.canRewriteWholeFile else {
            throw SandWorkError.unsupportedOperation("\(kind.displayName) 不支持整文件重写，请使用替换文本或单元格编辑")
        }
        try handler.writePlainText(text, to: url)
        invalidate(url: url)
    }

    public func replaceCell(sheet: String?, cell: String, value: String, in url: URL) throws {
        guard let handler = handler(for: .xlsx) else {
            throw SandWorkError.unsupportedOperation("不支持单元格编辑")
        }
        try handler.replaceCell(sheet: sheet, cell: cell, value: value, in: url)
        invalidate(url: url)
    }

    public func inspectStructured(from url: URL, kind: DocumentKind) throws -> String {
        guard let handler = handler(for: kind) else {
            throw SandWorkError.unsupportedOperation("不支持查看 \(kind.displayName) 的结构")
        }
        return try handler.inspectStructured(from: url)
    }

    public func applyStructured(operationsJSON: String, to url: URL, kind: DocumentKind) throws -> String {
        guard let handler = handler(for: kind) else {
            throw SandWorkError.unsupportedOperation("不支持编辑 \(kind.displayName)")
        }
        let result = try handler.applyStructured(operationsJSON: operationsJSON, to: url)
        invalidate(url: url)
        return result
    }

    func supportedConversionTargets(for kind: DocumentKind) -> [String] {
        FormatConverter.supportedTargets(for: kind)
    }

    func convert(source: URL, kind: DocumentKind, toExtension targetExtension: String, outputURL: URL) throws -> FormatConverter.ConversionResult {
        try FormatConverter.convert(source: source, kind: kind, targetExtension: targetExtension, outputURL: outputURL)
    }

    // MARK: - Cache

    private func cacheKey(for url: URL) -> String {
        "\(url.path)|\(FileOperations.modificationStamp(of: url))"
    }

    private func diskCacheURL(forKey key: String) -> URL? {
        guard let cacheDirectory else { return nil }
        return cacheDirectory.appendingPathComponent(Hashing.sha256Hex(of: key) + ".txt")
    }

    private func cachedText(forKey key: String) -> String? {
        lock.lock()
        if let value = memoryCache[key] {
            lock.unlock()
            return value
        }
        lock.unlock()
        guard let url = diskCacheURL(forKey: key), let data = try? Data(contentsOf: url) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        store(text: text, forKey: key)
        return text
    }

    private func store(text: String, forKey key: String) {
        lock.lock()
        memoryCache[key] = text
        memoryOrder.removeAll { $0 == key }
        memoryOrder.append(key)
        while memoryOrder.count > memoryLimit {
            let evicted = memoryOrder.removeFirst()
            memoryCache.removeValue(forKey: evicted)
        }
        lock.unlock()
        if let url = diskCacheURL(forKey: key) {
            try? Data(text.utf8).write(to: url, options: .atomic)
        }
    }

    private func invalidate(url: URL) {
        // Clear both memory and disk cache: an atomic rewrite within the same millisecond
        // may keep the same modification stamp (and even the same file size).
        lock.lock()
        let prefix = url.path + "|"
        for key in memoryCache.keys where key.hasPrefix(prefix) {
            memoryCache.removeValue(forKey: key)
        }
        memoryOrder.removeAll { $0.hasPrefix(prefix) }
        let currentKey = cacheKey(for: url)
        lock.unlock()
        if let diskURL = diskCacheURL(forKey: currentKey) {
            try? FileManager.default.removeItem(at: diskURL)
        }
    }
}