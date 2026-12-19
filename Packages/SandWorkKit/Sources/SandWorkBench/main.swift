import Foundation
import Darwin
import SandWorkKit

// SandWorkBench — performance baseline for SandWorkKit.
// Run through `scripts/benchmark.sh` (release build) so numbers reflect optimized code.

struct Metric {
    let name: String
    let value: Double
    let unit: String
    let threshold: Double
    var passed: Bool { value <= threshold }
}

func format(_ value: Double) -> String {
    value >= 100 ? String(format: "%.1f", value) : String(format: "%.3f", value)
}

func currentResidentBytes() -> UInt64 {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result: kern_return_t = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
        }
    }
    return result == KERN_SUCCESS ? info.resident_size : 0
}

let debugBench = ProcessInfo.processInfo.environment["SANDWORK_BENCH_DEBUG"] != nil
func debugRSS(_ stage: String) {
    guard debugBench else { return }
    print(String(format: "[debug] %@ RSS = %.1f MB", stage, Double(currentResidentBytes()) / (1024 * 1024)))
}

func measure<T>(_ body: () throws -> T) rethrows -> (T, Double) {
    let start = DispatchTime.now().uptimeNanoseconds
    let value = try body()
    let end = DispatchTime.now().uptimeNanoseconds
    return (value, Double(end - start) / 1_000_000_000)
}

let fileManager = FileManager.default
let payloadMegabytes = 100
let base = fileManager.temporaryDirectory.appendingPathComponent("SandWorkBench-\(UUID().uuidString)", isDirectory: true)
let sourceDir = base.appendingPathComponent("sources", isDirectory: true)
let paths = AppPaths(root: base.appendingPathComponent("appdata", isDirectory: true))

var metrics: [Metric] = []
var exitCode: Int32 = 0

do {
    try fileManager.createDirectory(at: sourceDir, withIntermediateDirectories: true)
    debugRSS("启动")

    // Prepare a 100 MB source document (fixture creation is not measured).
    let sourceURL = sourceDir.appendingPathComponent("投标文件-100MB.bin")
    fileManager.createFile(atPath: sourceURL.path, contents: nil)
    guard let handle = try? FileHandle(forWritingTo: sourceURL) else {
        fatalError("无法创建基准测试文件")
    }
    let block = Data(repeating: 0x5A, count: 1024 * 1024)
    for _ in 0..<payloadMegabytes { handle.write(block) }
    try handle.close()
    let sourceSize = (try fileManager.attributesOfItem(atPath: sourceURL.path)[.size] as? NSNumber)?.int64Value ?? 0
    debugRSS("写入 100MB 测试文件后")

    let manager = try WorkspaceManager(paths: paths)
    let workspace = try manager.createWorkspace(name: "性能基准")

    // 1. 引用导入（拷贝到工作区）≤ 1s
    let (imported, importSeconds) = try measure {
        try manager.importFiles([sourceURL], into: workspace.id)
    }
    guard let file = imported.first else { fatalError("导入失败") }
    metrics.append(Metric(name: "引用导入（\(payloadMegabytes) MB，拷贝+哈希+入库）", value: importSeconds, unit: "s", threshold: 1.0))
    debugRSS("导入后")

    // 2. 冷启动打开工作区（新实例列出并加载工作区）≤ 0.5s
    let (_, openSeconds) = try measure {
        let fresh = try WorkspaceManager(paths: paths)
        _ = try fresh.listWorkspaces()
        return try fresh.workspace(id: workspace.id)
    }
    metrics.append(Metric(name: "冷启动打开工作区", value: openSeconds, unit: "s", threshold: 0.5))

    // 3. 修改后创建快照（内容寻址 + 去重）≤ 0.5s
    let workingURL = manager.workingCopyURL(workspaceID: workspace.id, file: file)
    do {
        let patchHandle = try FileHandle(forWritingTo: workingURL)
        try patchHandle.seekToEnd()
        try patchHandle.write(contentsOf: Data("——已修订".utf8))
        try patchHandle.close()
    }
    let (snapshot, snapshotSeconds) = try measure {
        try manager.snapshot(workspaceID: workspace.id, fileID: file.id, reason: .manualSave, summary: "基准快照")
    }
    guard let newVersion = snapshot else {
        throw SandWorkError.io("基准快照未生成新版本")
    }
    metrics.append(Metric(name: "创建快照（\(payloadMegabytes) MB 新版本）", value: snapshotSeconds, unit: "s", threshold: 0.5))
    debugRSS("创建快照后")

    // 4. 回滚到首个版本 ≤ 0.5s
    let firstVersion = try manager.workspace(id: workspace.id).file(id: file.id)!.versions[0]
    let (_, rollbackSeconds) = try measure {
        try manager.rollback(workspaceID: workspace.id, fileID: file.id, to: firstVersion.id)
    }
    metrics.append(Metric(name: "回滚到 v1（\(payloadMegabytes) MB）", value: rollbackSeconds, unit: "s", threshold: 0.5))
    debugRSS("回滚后")

    // 5. 进程常驻内存（核心库基准；界面空闲内存走人工验收清单）≤ 150 MB
    let rssMegabytes = Double(currentResidentBytes()) / (1024 * 1024)
    metrics.append(Metric(name: "进程常驻内存（RSS）", value: rssMegabytes, unit: "MB", threshold: 150.0))

    // Verify integrity: v1 content hash unchanged, v2 distinct, working copy equals v1 after rollback.
    let versions = try manager.workspace(id: workspace.id).file(id: file.id)!.versions
    guard versions.count == 3, versions[2].reason == .rollback, versions[2].objectHash == firstVersion.objectHash,
          versions[1].objectHash == newVersion.objectHash, versions[1].objectHash != firstVersion.objectHash else {
        throw SandWorkError.io("基准完整性校验失败：版本链不符合预期")
    }
    let workingHash = try Hashing.sha256Hex(ofFileAt: workingURL)
    guard workingHash == firstVersion.objectHash else {
        throw SandWorkError.io("基准完整性校验失败：回滚后的工作副本哈希不一致")
    }
    let sourceHash = try Hashing.sha256Hex(ofFileAt: sourceURL)
    guard sourceHash == firstVersion.objectHash else {
        throw SandWorkError.io("基准完整性校验失败：源文件被改动")
    }

    // Report
    print("SandWork 性能基准（\(payloadMegabytes) MB 文件，\(sourceSize) 字节）")
    print(String(repeating: "─", count: 74))
    for metric in metrics {
        let mark = metric.passed ? "✓ 通过" : "✗ 超出"
        let line = "\(metric.name)  \(format(metric.value)) \(metric.unit)  ≤ \(format(metric.threshold)) \(metric.unit)  \(mark)"
        print(line)
        if !metric.passed { exitCode = 1 }
    }
    print(String(repeating: "─", count: 74))
    print("说明：语音首词 ≤300ms、按键上屏 <50ms、界面空闲内存 ≤150MB 需按 docs/acceptance.md 人工/实机验证。")
    if exitCode == 0 {
        print("结果：全部核心性能阈值通过。")
    } else {
        print("结果：存在未达标指标。")
    }

    try? fileManager.removeItem(at: base)
} catch {
    print("基准运行失败：\(error.localizedDescription)")
    try? fileManager.removeItem(at: base)
    exit(2)
}

exit(exitCode)