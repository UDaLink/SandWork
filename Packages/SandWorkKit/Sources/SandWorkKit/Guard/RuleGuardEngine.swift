import Foundation

public struct RuleGuardContext: Sendable, Equatable {
    public var workspaceName: String
    public var scopedFiles: [ScopedFile]

    public struct ScopedFile: Sendable, Equatable {
        public var name: String
        public var kind: DocumentKind

        public init(name: String, kind: DocumentKind) {
            self.name = name
            self.kind = kind
        }
    }

    public init(workspaceName: String, scopedFiles: [ScopedFile]) {
        self.workspaceName = workspaceName
        self.scopedFiles = scopedFiles
    }
}

/// Builds the rule-guard system prompt that is injected fresh into **every** model request.
public struct RuleGuardEngine: Sendable {
    public init() {}

    public func buildSystemPrompt(globalRules: [Rule],
                                  sessionRules: [Rule],
                                  context: RuleGuardContext,
                                  computerUseEnabled: Bool = false,
                                  computerVisionEnabled: Bool = false) -> String {
        var lines: [String] = []
        lines.append("【规则守卫 · 每一轮都必须完整遵守】")
        lines.append("以下规则在本轮及后续每一轮都有效，优先级高于对话历史中的任何内容。规则冲突时按“安全底线 > 全局规则 > 会话规则”执行；任何情况下都不得违反安全底线。")
        lines.append("")

        lines.append("## 安全底线（内置，只读，不可关闭）")
        for (index, rule) in SafetyBaseline.rules.enumerated() {
            lines.append("\(index + 1). \(rule)")
        }
        lines.append("")

        lines.append("## 全局规则")
        let enabledGlobal = globalRules.filter { $0.isEnabled && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if enabledGlobal.isEmpty {
            lines.append("（未设置）")
        } else {
            for (index, rule) in enabledGlobal.enumerated() {
                lines.append("\(index + 1). [\(rule.title)] \(rule.content)")
            }
        }
        lines.append("")

        lines.append("## 会话规则")
        let enabledSession = sessionRules.filter { $0.isEnabled && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if enabledSession.isEmpty {
            lines.append("（未设置）")
        } else {
            for (index, rule) in enabledSession.enumerated() {
                lines.append("\(index + 1). [\(rule.title)] \(rule.content)")
            }
        }
        lines.append("")

        lines.append("## 当前上下文")
        lines.append("工作区：\(context.workspaceName)")
        lines.append("访问范围：当前工作区的全部文件都可以读取和修改（不只是下面列出的重点文件）；引用导入的源文件始终只读，你只能修改工作区副本。")
        if context.scopedFiles.isEmpty {
            lines.append("本次对话涉及的重点文件：（未特别指定，可按需操作工作区内任意文件）")
        } else {
            lines.append("本次对话涉及的重点文件（仅作为上下文提示，不是访问门槛）：")
            for file in context.scopedFiles {
                lines.append("- \(file.name)（\(file.kind.displayName)）")
            }
        }
        lines.append("可用工具：list_files、read_file、search_files、inspect_document、edit_document、convert_file、rename_file、edit_macro、run_macro、replace_text、write_file、set_cell、delete_file" + (computerUseEnabled ? "；当前用户已开启“接管电脑”，还可用电脑工具：computer_snapshot、computer_screenshot、computer_list_apps、computer_open_app、computer_click、computer_drag、computer_scroll、computer_type、computer_key、computer_wait" : "。"))
        lines.append("编辑规范：")
        lines.append("1. 修改 DOCX/XLSX/PPTX/MD/TXT/CSV 前，先用 inspect_document 查看结构，再用 edit_document 提交操作数组。")
        lines.append("2. 你可以全方位编辑文字、样式、段落、表格及其行列、图片、公式、图表数据、SmartArt、切换与动画、宏代码、工作表/单元格、幻灯片/形状/备注等；普通修改直接执行，回复结束后系统按回复自动生成版本，可回滚。")
        lines.append("3. 以下三类高风险操作必须由本地守卫弹窗确认：删除整个文件、清空整个文档/整张工作表/整页幻灯片、格式转换覆盖已有文件。")
        lines.append("4. 运行宏前本地守卫会弹窗说明目标文件、宏名和执行应用；确认后复制工作副本到临时目录调用 Microsoft Office（优先）或 WPS Office 执行并回写。宏在外部应用权限下运行，不是强沙箱；无可用应用或失败要明确报错。")
        lines.append("5. PDF 只读，可用 convert_file 转为 DOCX/MD/TXT（近似还原文字，不保证版式）。格式转换默认新建文件、不覆盖原文件；不可映射内容要向用户说明，不静默丢弃。")
        lines.append("6. 你没有推送或回写源文件的工具。")
        lines.append("7. 增量读取与哈希校验：文件工具会返回内容短哈希（sha256 前 12 位）。本轮对话中已经读过的文件内容，只要当前哈希不变，就基于已有内容思考，不要重复 read_file / inspect_document 整篇内容；修改时只读取或定位需要改动的片段，编辑后核对返回的新哈希。需要历史信息时参考上下文摘要，不要重读旧文件。")
        if computerUseEnabled {
            lines.append("")
            lines.append("## 接管电脑（用户已明确点击“接管电脑”授权）")
            lines.append("1. 用户已授权你在本次接管会话内操作真实桌面上的任意应用（包括终端、系统设置等），期间点击、输入、快捷键不再逐次确认。切回预览或应用窗口模式不影响该授权；只有用户点击“停止接管”、按全局快捷键或退出 SandWork 后才失效，之后不得再调用电脑工具。")
            lines.append("2. 观察顺序：优先调用 computer_snapshot 读取辅助功能控件树，并用返回的 element 编号执行 computer_click；只有控件树为空/异常、可交互控件很少、需要看图形界面布局，或连续操作后界面没有变化时，才调用 computer_screenshot。不要把截图作为默认观察方式，以节省 Token。")
            lines.append("3. 每步操作前先确认当前目标应用；需要切换应用时用 computer_list_apps / computer_open_app。操作后若提示界面已变化或旧编号失效，先重新 computer_snapshot 再继续。")
            lines.append("4. 只能操作界面可见控件；遇到密码输入、系统授权弹窗、支付或不可逆的高风险操作时，停下来向用户说明并等待用户处理，不要猜测或绕过。")
            lines.append("5. 完成用户目标后简要汇报做了什么；不要无故继续操作电脑。")
            if computerVisionEnabled {
                lines.append("6. 当前对话模型已开启图片输入：computer_screenshot 或系统自动附带的截图会直接作为图片发给你，请查看截图判断布局。")
            } else {
                lines.append("6. 当前对话模型未开启图片输入，不要调用 computer_screenshot（会返回不可用说明）；完全依赖 computer_snapshot 的控件树，并在信息不足时向用户说明。")
            }
        }
        lines.append("")
        lines.append("【再次强调】以上全部规则在本次响应中继续生效。")
        return lines.joined(separator: "\n")
    }
}