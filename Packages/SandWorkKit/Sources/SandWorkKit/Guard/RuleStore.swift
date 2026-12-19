import Foundation

/// Persistent storage for user-editable global rules.
public final class RuleStore: @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()

    public init(paths: AppPaths = AppPaths()) throws {
        try paths.ensureDirectories()
        self.fileURL = paths.globalRulesFile
    }

    public static var defaultGlobalRules: [Rule] {
        [
            Rule(title: "先读后改", content: "修改文件前先读取相关文件的当前内容，不要凭记忆或猜测修改。"),
            Rule(title: "保持原意", content: "除非我明确要求，否则保持原文的语气、术语和段落结构，只做必要的修改。")
        ]
    }

    public func load() throws -> [Rule] {
        lock.lock(); defer { lock.unlock() }
        if let rules = try JSONCoding.load([Rule].self, from: fileURL) {
            return rules
        }
        let defaults = RuleStore.defaultGlobalRules
        try JSONCoding.save(defaults, to: fileURL)
        return defaults
    }

    public func save(_ rules: [Rule]) throws {
        lock.lock(); defer { lock.unlock() }
        try JSONCoding.save(rules, to: fileURL)
    }

    @discardableResult
    public func add(title: String, content: String) throws -> Rule {
        lock.lock(); defer { lock.unlock() }
        var rules = (try? JSONCoding.load([Rule].self, from: fileURL)) ?? RuleStore.defaultGlobalRules
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let rule = Rule(title: trimmedTitle.isEmpty ? "未命名规则" : trimmedTitle, content: trimmedContent)
        rules.append(rule)
        try JSONCoding.save(rules, to: fileURL)
        return rule
    }
}