# SandWork

简体中文 | [English](README.md)

**SandWork 是一款本地优先的 macOS 文档工作台：用 AI 改文件，但永远不直接碰你的源文件。**

你可以引用 Mac 上任意位置的文件。SandWork 会把它们拷贝到隔离的工作区，让你和 AI 在副本上并排编辑；每一次改动都会留下内容寻址的版本快照；只有当你明确点击“推送”时，结果才会写回原文件所在位置。

## 为什么是 SandWork

- **源文件始终只读。** 引用文件时只拷贝到 SandWork 自己的工作区目录，在你点击“推送”之前，原始路径不会被写入任何字节。
- **不会被遗忘的规则守卫。** 只读的安全底线、可编辑的全局规则、每个对话独立的会话规则，在每一次模型请求中都会完整注入；本地守卫引擎还会对路径与操作再做一次硬校验，模型无法绕过。
- **为真实办公文件而做。** Markdown、纯文本、CSV 使用内置编辑器；`.docx`、`.xlsx`、`.pptx` 可用内容区模式（预览 / 应用窗口 / 并排 / 虚拟界面）或系统默认应用打开工作区副本，同时由 SandWork 直接解析 OOXML 供 AI 读写；PDF 只读解析。100MB+、上千页的大文件通过写时复制克隆与内容寻址存储处理。
- **原生、快速。** SwiftUI + Swift，macOS 26+，不套壳 Electron，不依赖第三方 Swift 包。
- **自带模型。** 支持 OpenAI 兼容接口、Anthropic，以及通过 Ollama / LM Studio 运行的本地模型。API Key 保存在 macOS 钥匙串，没有 SandWork 账号，也没有官方后端。
- **语音与文字。** 端侧流式语音识别，支持按住说话和可随时打断的免提模式；AI 回复可选择朗读。
- **虚拟界面与接管电脑。** “虚拟界面”模式在内容区实时显示真实桌面（自动排除 SandWork 自身窗口）。点击“接管电脑”后，AI 获得本次会话有效的桌面操作权限：优先读取辅助功能控件树，控件树不足时再按需用视觉截图兜底；点击“停止接管”或按全局快捷键 ⌃⌥⌘. 立即停止。切回预览或应用窗口模式不会撤销接管，退出 SandWork 或停止接管后失效。
- **节省 Token 的上下文。** 文件工具返回 SHA-256 短哈希，模型可跳过未变化文件的全文重读；较早的超长工具结果会折叠成简短摘要，超过更大阈值时自动调用模型生成结构化对话摘要并替换旧消息，界面仍保留完整聊天记录。

## 环境要求

- macOS 26 或更高版本（建议 Apple 芯片）
- Xcode 27 与 Swift 6
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）用于生成 Xcode 工程
- 不依赖任何第三方 Swift 包

## 快速开始

```bash
# 生成 Xcode 工程并打开
xcodegen generate
open SandWork.xcodeproj

# 运行核心库测试
cd Packages/SandWorkKit && swift test

# 运行性能基准
./scripts/benchmark.sh
```

## 仓库结构

```
App/SandWork/                 SwiftUI 应用目标（界面、应用模型、语音与快捷键集成）
Packages/SandWorkKit/         核心库：工作区、版本、规则守卫引擎、文档处理器、AI 客户端
  Sources/SandWorkKit/
  Tests/SandWorkKitTests/
docs/                         架构、规则守卫、验收标准、开发说明
scripts/                      基准与发布辅助脚本
project.yml                   XcodeGen 工程定义
```

## 文档

- [架构设计](docs/architecture.md)
- [规则守卫](docs/rules-guard.md)
- [验收标准](docs/acceptance.md)
- [开发指南](docs/development.md)
- [术语表](docs/terminology.md)
- [更新日志](CHANGELOG.md)

## 参与贡献

欢迎贡献。请先阅读 [CONTRIBUTING.md](CONTRIBUTING.md) 和[行为准则](CODE_OF_CONDUCT.md)。报告安全问题请遵循 [SECURITY.md](SECURITY.md)。

## 许可证

基于 [Apache License 2.0](LICENSE) 开源。

Copyright 2026 The SandWork Authors.