import Foundation

public enum SandWorkError: Error, LocalizedError, Equatable, Sendable {
    case workspaceNotFound(UUID)
    case fileNotFound(String)
    case fileAlreadyExists(String)
    case sourceNotFound(String)
    case pathOutsideWorkspace(String)
    case symlinkWriteDenied(String)
    case confirmationRequired(String)
    case unsupportedOperation(String)
    case documentFormatError(String)
    case providerConfiguration(String)
    case aiRequestFailed(String)
    case cancelled
    case io(String)

    public var errorDescription: String? {
        switch self {
        case .workspaceNotFound(let id):
            return "找不到工作区：\(id.uuidString)"
        case .fileNotFound(let name):
            return "找不到文件：\(name)"
        case .fileAlreadyExists(let name):
            return "文件已存在：\(name)"
        case .sourceNotFound(let path):
            return "源文件不存在：\(path)"
        case .pathOutsideWorkspace(let path):
            return "路径不在工作区内，已拦截：\(path)"
        case .symlinkWriteDenied(let path):
            return "拒绝通过符号链接写文件：\(path)"
        case .confirmationRequired(let action):
            return "需要用户确认：\(action)"
        case .unsupportedOperation(let detail):
            return "不支持的操作：\(detail)"
        case .documentFormatError(let detail):
            return "文档格式错误：\(detail)"
        case .providerConfiguration(let detail):
            return "模型配置错误：\(detail)"
        case .aiRequestFailed(let detail):
            return "模型请求失败：\(detail)"
        case .cancelled:
            return "操作已取消"
        case .io(let detail):
            return "文件读写失败：\(detail)"
        }
    }
}