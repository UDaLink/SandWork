import Foundation

struct MacroDefinition: Codable, Equatable, Sendable {
    var name: String
    var language: String
    var code: String
    var updatedAt: Date
}

/// Stores macro source inside the working copy without breaking the OOXML package.
enum MacroSupport {
    static let partName = "customXml/sandworkMacros.xml"
    static let customXMLRelationshipType = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/customXml"

    static func mainPart(for kind: DocumentKind) -> String? {
        switch kind {
        case .docx: return "word/document.xml"
        case .xlsx: return "xl/workbook.xml"
        case .pptx: return "ppt/presentation.xml"
        default: return nil
        }
    }

    static func list(in url: URL, kind: DocumentKind) throws -> [MacroDefinition] {
        guard mainPart(for: kind) != nil else {
            throw SandWorkError.unsupportedOperation("只有 DOCX/XLSX/PPTX 支持宏")
        }
        let package = try OOXMLPackage(url: url)
        return list(in: package)
    }

    static func list(in package: OOXMLPackage) -> [MacroDefinition] {
        guard let xml = package.string(for: partName), let tree = try? XMLTree.parse(xml), let root = tree.root else {
            return []
        }
        return root.childElements(localName: "macro").compactMap { node in
            guard let name = node.attribute("name") else { return nil }
            let language = node.attribute("language") ?? "VBA"
            let code = node.firstChild(localName: "code")?.textContent ?? ""
            let stamp = node.attribute("updated").flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()
            return MacroDefinition(name: name, language: language, code: code, updatedAt: stamp)
        }
    }

    static func set(in url: URL, kind: DocumentKind, name: String, code: String) throws -> MacroDefinition {
        guard let main = mainPart(for: kind) else {
            throw SandWorkError.unsupportedOperation("只有 DOCX/XLSX/PPTX 支持宏")
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidName(trimmed) else {
            throw SandWorkError.documentFormatError("宏名称必须以字母或下划线开头，只能包含字母、数字和下划线：\(name)")
        }
        var package = try OOXMLPackage(url: url)
        var macros = list(in: package)
        let definition = MacroDefinition(name: trimmed, language: "VBA", code: code, updatedAt: Date())
        if let index = macros.firstIndex(where: { $0.name.lowercased() == trimmed.lowercased() }) {
            macros[index] = definition
        } else {
            macros.append(definition)
        }
        package.setString(serialize(macros), for: partName)
        package.ensureDefaultContentType(extension: "xml", contentType: "application/xml")
        let relType = customXMLRelationshipType
        let rels = package.relationships(for: main)
        if !rels.contains(where: { $0.type == relType && OOXMLPackage.resolveTarget($0.target, relativeTo: main) == partName }) {
            let target = relativePath(from: main, to: partName)
            _ = try package.addRelationship(from: main, type: relType, target: target)
        }
        try package.write(to: url)
        return definition
    }

    @discardableResult
    static func delete(in url: URL, kind: DocumentKind, name: String) throws -> Bool {
        guard let main = mainPart(for: kind) else {
            throw SandWorkError.unsupportedOperation("只有 DOCX/XLSX/PPTX 支持宏")
        }
        var package = try OOXMLPackage(url: url)
        var macros = list(in: package)
        let before = macros.count
        macros.removeAll { $0.name.lowercased() == name.lowercased() }
        guard macros.count != before else { return false }
        if macros.isEmpty {
            package.remove(partName)
            if let rel = package.relationships(for: main).first(where: { $0.type == customXMLRelationshipType && OOXMLPackage.resolveTarget($0.target, relativeTo: main) == partName }) {
                package.removeRelationship(from: main, id: rel.id)
            }
        } else {
            package.setString(serialize(macros), for: partName)
        }
        try package.write(to: url)
        return true
    }

    private static func serialize(_ macros: [MacroDefinition]) -> String {
        let formatter = ISO8601DateFormatter()
        var body = ""
        for macro in macros {
            body += "<macro name=\"\(xmlEscape(macro.name))\" language=\"\(xmlEscape(macro.language))\" updated=\"\(formatter.string(from: macro.updatedAt))\"><code>\(xmlEscape(macro.code))</code></macro>"
        }
        return "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<sandworkMacros version=\"1\">\(body)</sandworkMacros>"
    }

    private static func isValidName(_ name: String) -> Bool {
        name.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil
    }

    private static func xmlEscape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func relativePath(from fromPart: String, to toPart: String) -> String {
        let fromDir = (fromPart as NSString).deletingLastPathComponent
        let fromComps = fromDir.split(separator: "/").map(String.init)
        let toComps = toPart.split(separator: "/").map(String.init)
        var common = 0
        while common < fromComps.count, common < toComps.count, fromComps[common] == toComps[common] {
            common += 1
        }
        let ups = Array(repeating: "..", count: fromComps.count - common)
        return (ups + toComps[common...]).joined(separator: "/")
    }
}

/// Runs macros in a temporary copy using Microsoft Office (preferred) or WPS via AppleScript.
enum MacroRunner {
    struct TargetApp {
        let name: String
        let bundleID: String
        let path: String
        let isOffice: Bool
    }

    static func detectApp(for kind: DocumentKind) -> TargetApp? {
        let fm = FileManager.default
        let officeCandidates: [(String, String, String)] = {
            switch kind {
            case .docx: return [("Microsoft Word", "com.microsoft.Word", "/Applications/Microsoft Word.app")]
            case .xlsx: return [("Microsoft Excel", "com.microsoft.Excel", "/Applications/Microsoft Excel.app")]
            case .pptx: return [("Microsoft PowerPoint", "com.microsoft.Powerpoint", "/Applications/Microsoft PowerPoint.app")]
            default: return []
            }
        }()
        for (name, bundleID, path) in officeCandidates where fm.fileExists(atPath: path) {
            return TargetApp(name: name, bundleID: bundleID, path: path, isOffice: true)
        }
        let wpsPath = "/Applications/wpsoffice.app"
        if fm.fileExists(atPath: wpsPath), ["docx", "xlsx", "pptx"].contains(kind.rawValue) {
            return TargetApp(name: "WPS Office", bundleID: "com.kingsoft.wpsoffice.mac", path: wpsPath, isOffice: false)
        }
        return nil
    }

    static func run(documentURL: URL, kind: DocumentKind, macro: MacroDefinition, app: TargetApp) throws -> String {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("SandWorkMacro-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }
        let tempFile = tempDir.appendingPathComponent(documentURL.lastPathComponent)
        try fm.copyItem(at: documentURL, to: tempFile)

        let body = extractRunnableBody(from: macro.code)
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SandWorkError.documentFormatError("宏 \(macro.name) 没有可执行代码")
        }
        let saveStatement: String
        switch kind {
        case .docx: saveStatement = "ActiveDocument.Save"
        case .xlsx: saveStatement = "ActiveWorkbook.Save"
        case .pptx: saveStatement = "ActivePresentation.Save"
        default: saveStatement = ""
        }
        let vba = "\(body)\n\(saveStatement)"
        let script: String
        switch kind {
        case .docx:
            script = appleScript(appName: app.name, filePath: tempFile.path, vba: vba, closeCommand: "close active document saving yes")
        case .xlsx:
            script = appleScript(appName: app.name, filePath: tempFile.path, vba: vba, closeCommand: "close active workbook saving yes")
        case .pptx:
            script = appleScript(appName: app.name, filePath: tempFile.path, vba: vba, closeCommand: "close active presentation saving yes")
        default:
            throw SandWorkError.unsupportedOperation("该文件类型不支持运行宏")
        }

        let result = try runOsascript(script)
        guard result.exitCode == 0 else {
            let reason = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw SandWorkError.unsupportedOperation("在 \(app.name) 中运行宏 \(macro.name) 失败：\(reason.isEmpty ? "外部应用未返回成功结果" : reason)")
        }
        guard fm.fileExists(atPath: tempFile.path) else {
            throw SandWorkError.io("外部应用运行后临时文件消失，未回写结果")
        }
        // Copy the externally modified temp file back into the working copy atomically.
        try FileOperations.replaceAtomically(from: tempFile, to: documentURL)
        return "已在 \(app.name) 中运行宏 \(macro.name)（临时副本执行并回写工作副本；宏在外部应用权限下运行，不是强沙箱）"
    }

    private static func extractRunnableBody(from code: String) -> String {
        let lines = code.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var filtered = lines.filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Attribute VB_") { return false }
            if trimmed.hasPrefix("Option Explicit") { return false }
            if trimmed.hasPrefix("Sub ") || trimmed.hasPrefix("Private Sub ") || trimmed.hasPrefix("Public Sub ") { return false }
            if trimmed.hasPrefix("End Sub") { return false }
            return true
        }
        // Drop leading/trailing empty lines.
        while let first = filtered.first, first.trimmingCharacters(in: .whitespaces).isEmpty { filtered.removeFirst() }
        while let last = filtered.last, last.trimmingCharacters(in: .whitespaces).isEmpty { filtered.removeLast() }
        return filtered.joined(separator: "\n")
    }

    private static func appleScript(appName: String, filePath: String, vba: String, closeCommand: String) -> String {
        let escapedVBA = vba.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let escapedPath = filePath.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return """
        set targetFile to POSIX file "\(escapedPath)"
        tell application "\(appName)"
            open targetFile
            delay 1
            do Visual Basic "\(escapedVBA)"
            delay 0.5
            \(closeCommand)
        end tell
        """
    }

    private static func runOsascript(_ script: String) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        do {
            try process.run()
        } catch {
            throw SandWorkError.io("无法启动 osascript：\(error.localizedDescription)")
        }
        // Wait up to 120 seconds; a hung external app must not freeze the whole turn.
        let deadline = Date().addingTimeInterval(120)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
        }
        if process.isRunning {
            process.terminate()
            throw SandWorkError.unsupportedOperation("外部应用运行超时（120 秒），已终止自动化脚本")
        }
        let stdout = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let stderr = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return (process.terminationStatus, stdout, stderr)
    }
}