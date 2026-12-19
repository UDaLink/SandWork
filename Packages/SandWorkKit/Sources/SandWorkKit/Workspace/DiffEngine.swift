import Foundation

public enum DiffEngine {
    private static let maxLines = 20000
    private static let maxEditDistance = 4000

    public static func diffLines(old: String, new: String) -> [DiffLine] {
        if old == new { return [] }
        var a = old.components(separatedBy: "\n")
        var b = new.components(separatedBy: "\n")
        if a.count > maxLines { a = Array(a.prefix(maxLines)) }
        if b.count > maxLines { b = Array(b.prefix(maxLines)) }

        let operations = myers(a, b)
        var lines: [DiffLine] = []
        lines.reserveCapacity(operations.count)
        for (index, op) in operations.enumerated() {
            switch op {
            case .equal(let text):
                lines.append(DiffLine(id: index, kind: .context, text: text))
            case .insert(let text):
                lines.append(DiffLine(id: index, kind: .added, text: text))
            case .remove(let text):
                lines.append(DiffLine(id: index, kind: .removed, text: text))
            }
        }
        return lines
    }

    public static func summary(of lines: [DiffLine]) -> String {
        var added = 0
        var removed = 0
        for line in lines {
            switch line.kind {
            case .added: added += 1
            case .removed: removed += 1
            case .context: break
            }
        }
        if added == 0 && removed == 0 { return "内容没有变化" }
        return "新增 \(added) 行，删除 \(removed) 行"
    }

    private enum Op {
        case equal(String)
        case insert(String)
        case remove(String)
    }

    private static func myers(_ a: [String], _ b: [String]) -> [Op] {
        let n = a.count
        let m = b.count
        if n == 0 { return b.map { .insert($0) } }
        if m == 0 { return a.map { .remove($0) } }
        let maxD = min(n + m, maxEditDistance)
        let offset = maxD + 1
        var v = Array(repeating: 0, count: 2 * maxD + 3)
        var trace: [[Int]] = []
        var finalD: Int?

        outer: for d in 0...maxD {
            trace.append(v)
            var k = -d
            while k <= d {
                let idx = k + offset
                var x: Int
                if k == -d || (k != d && v[idx - 1] < v[idx + 1]) {
                    x = v[idx + 1]
                } else {
                    x = v[idx - 1] + 1
                }
                var y = x - k
                while x < n && y < m && a[x] == b[y] {
                    x += 1
                    y += 1
                }
                v[idx] = x
                if x >= n && y >= m {
                    finalD = d
                    break outer
                }
                k += 2
            }
        }

        guard let distance = finalD else {
            // Too different for the bounded Myers search: show a coarse replacement.
            return a.map { .remove($0) } + b.map { .insert($0) }
        }

        var reversed: [Op] = []
        var x = n
        var y = m
        for d in stride(from: distance, through: 0, by: -1) {
            let vPrev = trace[d]
            let k = x - y
            let idx = k + offset
            let prevK: Int
            if k == -d || (k != d && vPrev[idx - 1] < vPrev[idx + 1]) {
                prevK = k + 1
            } else {
                prevK = k - 1
            }
            let prevX = vPrev[prevK + offset]
            let prevY = prevX - prevK
            while x > prevX && y > prevY {
                reversed.append(.equal(a[x - 1]))
                x -= 1
                y -= 1
            }
            if d > 0 {
                if x == prevX {
                    reversed.append(.insert(b[prevY]))
                    y = prevY
                } else {
                    reversed.append(.remove(a[prevX]))
                    x = prevX
                }
            }
        }
        return Array(reversed.reversed())
    }
}