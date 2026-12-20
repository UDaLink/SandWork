import Foundation

public enum DocumentKind: String, Codable, CaseIterable, Hashable, Sendable {
    case markdown
    case plainText
    case csv
    case docx
    case xlsx
    case pptx
    case pdf
    case other

    public static func from(fileName: String) -> DocumentKind {
        switch URL(fileURLWithPath: fileName).pathExtension.lowercased() {
        case "md", "markdown": return .markdown
        case "txt", "text": return .plainText
        case "csv": return .csv
        case "docx": return .docx
        case "xlsx": return .xlsx
        case "pptx": return .pptx
        case "pdf": return .pdf
        default: return .other
        }
    }

    public var displayName: String {
        switch self {
        case .markdown: return "Markdown"
        case .plainText: return "纯文本"
        case .csv: return "CSV"
        case .docx: return "Word 文档"
        case .xlsx: return "Excel 表格"
        case .pptx: return "PowerPoint 演示文稿"
        case .pdf: return "PDF"
        case .other: return "其他文件"
        }
    }

    /// Files that can be edited in SandWork's built-in text editor.
    public var isBuiltInEditable: Bool {
        self == .markdown || self == .plainText || self == .csv
    }

    /// Files opened in the system default app on the working copy.
    public var opensInDefaultApp: Bool {
        self == .docx || self == .xlsx || self == .pptx
    }

    /// Files that use 内容区模式 (预览 / 应用窗口 / 并排) in the middle pane.
    public var supportsContentModes: Bool {
        self == .docx || self == .xlsx || self == .pptx || self == .pdf
    }

    public var iconName: String {
        switch self {
        case .markdown, .plainText: return "doc.text"
        case .csv, .xlsx: return "tablecells"
        case .docx: return "doc.richtext"
        case .pptx: return "rectangle.on.rectangle"
        case .pdf: return "doc.viewfinder"
        case .other: return "doc"
        }
    }
}

public struct FileCapabilities: Sendable, Hashable {
    public var canReadText: Bool
    public var canReplaceText: Bool
    public var canRewriteWholeFile: Bool
    public var canEditCells: Bool
    public var isReadOnly: Bool

    public init(canReadText: Bool = false,
                canReplaceText: Bool = false,
                canRewriteWholeFile: Bool = false,
                canEditCells: Bool = false,
                isReadOnly: Bool = false) {
        self.canReadText = canReadText
        self.canReplaceText = canReplaceText
        self.canRewriteWholeFile = canRewriteWholeFile
        self.canEditCells = canEditCells
        self.isReadOnly = isReadOnly
    }
}

public struct ExtractedDocument: Sendable, Equatable {
    public var text: String
    public var metadata: [String: String]

    public init(text: String, metadata: [String: String] = [:]) {
        self.text = text
        self.metadata = metadata
    }
}

public struct TextReplacement: Sendable, Equatable {
    public var oldText: String
    public var newText: String
    public var replaceAll: Bool

    public init(oldText: String, newText: String, replaceAll: Bool = false) {
        self.oldText = oldText
        self.newText = newText
        self.replaceAll = replaceAll
    }
}