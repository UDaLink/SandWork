import Foundation

public enum GuardOperation: Sendable, Equatable {
    case read(path: String)
    case write(path: String, contentLength: Int)
    case clear(path: String)
    case clearScope(path: String, scope: String)
    case create(path: String)
    case delete(path: String)
    case runMacro(path: String, macro: String, app: String)
    case push(mode: PushMode)
}

public enum GuardDecision: Sendable, Equatable {
    case allow
    case requireConfirmation(ConfirmationRequest)
    case deny(String)

    public var isAllowed: Bool {
        if case .allow = self { return true }
        return false
    }
}

/// Local, code-level enforcement of the safety rules. It never asks the model for permission.
public struct LocalGuard: Sendable {
    public let filesRoot: URL

    public init(filesRoot: URL) {
        self.filesRoot = filesRoot
    }

    public func evaluate(_ operation: GuardOperation, confirmed: Bool = false) -> GuardDecision {
        switch operation {
        case .read(let path):
            do {
                _ = try WorkspacePathGuard.resolve(path, inside: filesRoot)
                return .allow
            } catch {
                return .deny("禁止读取工作区以外的路径：\(path)")
            }

        case .create(let path):
            do {
                _ = try WorkspacePathGuard.resolveForWrite(path, inside: filesRoot)
                return .allow
            } catch {
                return .deny("禁止在工作区以外创建文件：\(path)")
            }

        case .write(let path, let contentLength):
            do {
                let url = try WorkspacePathGuard.resolveForWrite(path, inside: filesRoot)
                if contentLength == 0, FileManager.default.fileExists(atPath: url.path) {
                    return evaluate(.clear(path: path), confirmed: confirmed)
                }
                return .allow
            } catch {
                return .deny("禁止写入工作区以外的路径：\(path)")
            }

        case .clear(let path):
            if confirmed { return .allow }
            return .requireConfirmation(ConfirmationRequest(action: "清空文件内容",
                                                            detail: "AI 请求清空 \(path)",
                                                            toolName: "write_file"))

        case .clearScope(let path, let scope):
            do {
                _ = try WorkspacePathGuard.resolve(path, inside: filesRoot)
            } catch {
                return .deny("禁止操作工作区以外的文件：\(path)")
            }
            if confirmed { return .allow }
            return .requireConfirmation(ConfirmationRequest(action: "清空\(scope)",
                                                            detail: "AI 请求清空 \(path) 的\(scope)，此操作不可撤销（可通过版本回滚）",
                                                            toolName: "edit_document"))

        case .runMacro(let path, let macro, let app):
            do {
                _ = try WorkspacePathGuard.resolve(path, inside: filesRoot)
            } catch {
                return .deny("禁止操作工作区以外的文件：\(path)")
            }
            if confirmed { return .allow }
            return .requireConfirmation(ConfirmationRequest(action: "运行宏",
                                                            detail: "将在 \(app) 中运行 \(path) 的宏 \(macro)。宏代码由 AI 提供，执行时会复制工作副本到临时目录；宏在外部应用权限下运行，不是强沙箱。",
                                                            toolName: "run_macro"))

        case .delete(let path):
            do {
                _ = try WorkspacePathGuard.resolve(path, inside: filesRoot)
            } catch {
                return .deny("禁止删除工作区以外的文件：\(path)")
            }
            if confirmed { return .allow }
            return .requireConfirmation(ConfirmationRequest(action: "删除文件",
                                                            detail: "AI 请求删除 \(path)",
                                                            toolName: "delete_file"))

        case .push(let mode):
            switch mode {
            case .newVersion:
                return .allow
            case .replaceOriginal:
                if confirmed { return .allow }
                return .requireConfirmation(ConfirmationRequest(action: "替换原文件",
                                                                detail: "将覆盖源文件，并在源目录自动创建备份。"))
            }
        }
    }
}