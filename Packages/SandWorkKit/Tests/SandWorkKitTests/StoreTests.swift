import XCTest
@testable import SandWorkKit

final class StoreTests: XCTestCase {
    func testRuleStoreDefaultsAddAndPersist() throws {
        let env = try TempEnvironment()
        let store = try RuleStore(paths: env.paths)

        let defaults = try store.load()
        XCTAssertEqual(defaults.map(\.title), ["先读后改", "保持原意"])
        XCTAssertTrue(defaults.allSatisfy(\.isEnabled))

        let added = try store.add(title: "  条款 ", content: " 必须保留小数两位 ")
        XCTAssertEqual(added.title, "条款")
        XCTAssertEqual(added.content, "必须保留小数两位")
        let unnamed = try store.add(title: "   ", content: "x")
        XCTAssertEqual(unnamed.title, "未命名规则")

        let reloaded = try RuleStore(paths: env.paths).load()
        XCTAssertEqual(reloaded.count, 4)
        XCTAssertEqual(reloaded.last?.content, "x")

        var edited = reloaded
        edited[0].content = "改写后的规则"
        edited[1].isEnabled = false
        try store.save(edited)
        let afterSave = try RuleStore(paths: env.paths).load()
        XCTAssertEqual(afterSave[0].content, "改写后的规则")
        XCTAssertFalse(afterSave[1].isEnabled)
    }

    func testConversationStoreCRUDAndOrdering() throws {
        let env = try TempEnvironment()
        let workspace = try env.manager.createWorkspace(name: "会话")
        let store = ConversationStore(paths: env.paths)

        var first = try store.create(workspaceID: workspace.id, title: "对话一", fileIDs: [UUID()])
        let second = try store.create(workspaceID: workspace.id, title: "对话二")
        first.messages.append(.user("你好"))
        first.updatedAt = Date().addingTimeInterval(5)
        try store.save(first)

        var list = try store.list(workspaceID: workspace.id)
        XCTAssertEqual(list.map(\.id), [first.id, second.id])
        XCTAssertEqual(list[0].messages.count, 1)

        list = list.filter { $0.id != second.id }
        try store.delete(second)
        XCTAssertEqual(try store.list(workspaceID: workspace.id).map(\.id), [first.id])
        // Other workspaces are isolated.
        XCTAssertTrue(try store.list(workspaceID: UUID()).isEmpty)
    }

    func testSettingsStoreRoundTripAndActiveProviderFallback() throws {
        let env = try TempEnvironment()
        let store = try SettingsStore(paths: env.paths)
        var settings = try store.load()
        XCTAssertEqual(settings.providers.count, 3)
        XCTAssertEqual(settings.activeProvider?.id, settings.providers.first?.id)
        XCTAssertFalse(settings.voice.readRepliesAloud)
        XCTAssertFalse(settings.voice.handsFreeEnabled)
        XCTAssertEqual(settings.voice.localeIdentifier, "zh-CN")
        XCTAssertEqual(settings.editorMode, .preview)
        XCTAssertEqual(settings.maxToolIterations, 999)

        let custom = AIProviderConfig(name: "本地", kind: .openAICompatible, baseURL: "http://localhost:11434/v1", model: "qwen3:8b")
        settings.providers.append(custom)
        settings.activeProviderID = custom.id
        settings.voice.readRepliesAloud = true
        settings.voice.handsFreeEnabled = true
        settings.voice.localeIdentifier = "en-US"
        settings.editorMode = .sideBySide
        settings.maxToolIterations = 30
        try store.save(settings)

        let loaded = try SettingsStore(paths: env.paths).load()
        XCTAssertEqual(loaded.activeProvider?.id, custom.id)
        XCTAssertEqual(loaded.voice.localeIdentifier, "en-US")
        XCTAssertTrue(loaded.voice.readRepliesAloud)
        XCTAssertTrue(loaded.voice.handsFreeEnabled)
        XCTAssertEqual(loaded.editorMode, .sideBySide)
        XCTAssertEqual(loaded.maxToolIterations, 30)

        // Settings written before editorMode existed still decode with 预览 as the default.
        let legacyJSON = #"{"providers":[],"voice":{"readRepliesAloud":false,"localeIdentifier":"zh-CN","handsFreeEnabled":false}}"#
        let legacy = try JSONCoding.makeDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacy.editorMode, .preview)
        XCTAssertEqual(legacy.maxToolIterations, 999)

        // Unknown active ID falls back to the first provider.
        var broken = loaded
        broken.activeProviderID = UUID()
        XCTAssertEqual(broken.activeProvider?.id, loaded.providers.first?.id)
        // Secrets are referenced by id, never embedded in config.
        XCTAssertFalse(String(decoding: try Data(contentsOf: env.paths.settingsFile), as: UTF8.self).contains("sk-"))
    }

    func testInMemorySecretStoreAndClientFactoryValidation() throws {
        let store = InMemorySecretStore()
        try store.setSecret("sk-abc", for: "p1")
        XCTAssertEqual(try store.secret(for: "p1"), "sk-abc")
        try store.setSecret(nil, for: "p1")
        XCTAssertNil(try store.secret(for: "p1"))

        let openAI = AIProviderConfig(name: "x", kind: .openAICompatible, baseURL: " http://localhost:11434/v1 ", model: "m")
        XCTAssertNoThrow(try AIClientFactory.makeProvider(config: openAI, secretStore: store))
        XCTAssertThrowsError(try AIClientFactory.makeProvider(config: AIProviderConfig(name: "x", kind: .openAICompatible, baseURL: "ftp://x", model: "m"), secretStore: store))
        XCTAssertThrowsError(try AIClientFactory.makeProvider(config: AIProviderConfig(name: "x", kind: .openAICompatible, baseURL: "https://x", model: "  "), secretStore: store))
        // Anthropic requires a key, OpenAI-compatible local endpoints do not.
        XCTAssertThrowsError(try AIClientFactory.makeProvider(config: AIProviderConfig(name: "a", kind: .anthropic, baseURL: "https://api.anthropic.com", model: "m"), secretStore: store))
        try store.setSecret("ant-key", for: "p-ant")
        let anthropic = AIProviderConfig(name: "a", kind: .anthropic, baseURL: "https://api.anthropic.com", model: "m", secretID: "p-ant")
        XCTAssertNoThrow(try AIClientFactory.makeProvider(config: anthropic, secretStore: store))
    }

    func testJSONCodingHandlesMissingAndCorruptFiles() throws {
        let env = try TempEnvironment()
        try env.paths.ensureDirectories()
        let url = env.paths.root.appendingPathComponent("temp.json")
        XCTAssertNil(try JSONCoding.load([Rule].self, from: url))
        try Data("{ not json".utf8).write(to: url)
        XCTAssertThrowsError(try JSONCoding.load([Rule].self, from: url))
        let rule = Rule(title: "t", content: "c")
        try JSONCoding.save([rule], to: url)
        let loaded = try XCTUnwrap(try JSONCoding.load([Rule].self, from: url))
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].id, rule.id)
        XCTAssertEqual(loaded[0].title, rule.title)
        XCTAssertEqual(loaded[0].content, rule.content)
        XCTAssertTrue(loaded[0].isEnabled)
    }
}