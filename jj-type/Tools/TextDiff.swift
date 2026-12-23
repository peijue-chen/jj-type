//
//  TextDiff.swift
//  jj-type
//
//  Line-based text diff behind 开发工具 → 文本对比. Uses Myers' O(ND) shortest
//  edit script after trimming the common prefix/suffix, then renders a unified
//  diff with 3 lines of context. Pure Foundation — no AppKit.
//

import Foundation

nonisolated enum TextDiff {
    enum Op: Equatable, Sendable {
        case equal(String)
        case delete(String)
        case insert(String)
    }

    struct Result: Sendable {
        var ops: [Op]
        var insertions: Int
        var deletions: Int

        var isIdentical: Bool { insertions == 0 && deletions == 0 }
    }

    private struct Line {
        var text: String
        var key: String
    }

    /// Normalizes CRLF/CR to LF and drops one final line-break so a trailing
    /// newline does not show up as a phantom empty line on one side.
    static func lines(of text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if normalized.hasSuffix("\n") {
            normalized.removeLast()
        }
        guard !normalized.isEmpty else { return [""] }
        return normalized.components(separatedBy: "\n")
    }

    static func compute(old: String, new: String,
                        ignoreTrailingWhitespace: Bool = false) -> Result {
        let oldLines = lines(of: old)
        let newLines = lines(of: new)
        let left = oldLines.map { line -> Line in
            let key = ignoreTrailingWhitespace ? trimTrailing(line) : line
            return Line(text: line, key: key)
        }
        let right = newLines.map { line -> Line in
            let key = ignoreTrailingWhitespace ? trimTrailing(line) : line
            return Line(text: line, key: key)
        }

        // Trim the common prefix / suffix first: typical edits touch a tiny
        // middle section and this keeps Myers' trace table small.
        var prefix = 0
        while prefix < left.count, prefix < right.count,
              left[prefix].key == right[prefix].key {
            prefix += 1
        }
        var suffix = 0
        while suffix < left.count - prefix, suffix < right.count - prefix,
              left[left.count - 1 - suffix].key == right[right.count - 1 - suffix].key {
            suffix += 1
        }
        let leftMiddle = Array(left[prefix..<(left.count - suffix)])
        let rightMiddle = Array(right[prefix..<(right.count - suffix)])

        var ops: [Op] = []
        for index in 0..<prefix {
            ops.append(.equal(left[index].text))
        }
        if leftMiddle.isEmpty {
            ops.append(contentsOf: rightMiddle.map { .insert($0.text) })
        } else if rightMiddle.isEmpty {
            ops.append(contentsOf: leftMiddle.map { .delete($0.text) })
        } else {
            ops.append(contentsOf: myers(leftMiddle, rightMiddle))
        }
        for index in 0..<suffix {
            ops.append(.equal(left[left.count - suffix + index].text))
        }

        let insertions = ops.reduce(0) { $0 + ($1.isInsert ? 1 : 0) }
        let deletions = ops.reduce(0) { $0 + ($1.isDelete ? 1 : 0) }
        return Result(ops: ops, insertions: insertions, deletions: deletions)
    }

    private static func trimTrailing(_ line: String) -> String {
        var result = line
        while let last = result.last, last == " " || last == "\t" {
            result.removeLast()
        }
        return result
    }

    /// Myers diff returning the edit script in forward order. Falls back to a
    /// plain delete+insert middle when the edit distance exceeds the guard:
    /// the trace table grows with D² and a 10k-line completely different pair
    /// must never exhaust memory.
    private static func myers(_ a: [Line], _ b: [Line]) -> [Op] {
        let n = a.count
        let m = b.count
        let maxDistance = n + m
        // Snapshot only the active diagonal band per edit distance. Copying
        // the full `v` every round cost O(D²) memory (~256 MB at D=4000);
        // banded Int32 snapshots keep the worst case around 16 MB at D=2000.
        let distanceCap = min(maxDistance, 2000)
        let offset = distanceCap + 1
        var v = [Int32](repeating: 0, count: 2 * offset + 3)
        var trace: [[Int32]] = []
        trace.reserveCapacity(distanceCap + 1)
        var foundD: Int?

        outer: for d in 0...distanceCap {
            trace.append(Array(v[(offset - d - 1)...(offset + d + 1)]))
            var k = -d
            while k <= d {
                var x: Int
                if k == -d || (k != d && v[offset + k - 1] < v[offset + k + 1]) {
                    x = Int(v[offset + k + 1])
                } else {
                    x = Int(v[offset + k - 1]) + 1
                }
                var y = x - k
                while x < n, y < m, a[x].key == b[y].key {
                    x += 1
                    y += 1
                }
                v[offset + k] = Int32(x)
                if x >= n, y >= m {
                    foundD = d
                    break outer
                }
                k += 2
            }
        }

        guard let foundD else {
            // Beyond the guard: report the whole middle as replaced.
            return a.map { .delete($0.text) } + b.map { .insert($0.text) }
        }

        var reversed: [Op] = []
        var x = n
        var y = m
        for d in stride(from: foundD, through: 0, by: -1) {
            let band = trace[d]
            let base = d + 1
            let k = x - y
            let previousK: Int
            if k == -d || (k != d && Int(band[k - 1 + base]) < Int(band[k + 1 + base])) {
                previousK = k + 1
            } else {
                previousK = k - 1
            }
            let previousX = Int(band[previousK + base])
            let previousY = previousX - previousK
            while x > previousX, y > previousY {
                reversed.append(.equal(a[x - 1].text))
                x -= 1
                y -= 1
            }
            if d > 0 {
                if x == previousX {
                    reversed.append(.insert(b[previousY].text))
                    y = previousY
                } else {
                    reversed.append(.delete(a[previousX].text))
                    x = previousX
                }
            }
        }
        return reversed.reversed()
    }

    /// Unified diff with `context` unchanged lines around each change. Returns
    /// an empty string when the two inputs are identical.
    static func unified(_ result: Result, context: Int = 3) -> String {
        guard !result.isIdentical else { return "" }
        let ops = result.ops
        let count = ops.count

        // Per-index line numbers (1-based) before applying that op.
        var oldBefore = [Int](repeating: 1, count: count + 1)
        var newBefore = [Int](repeating: 1, count: count + 1)
        var oldLine = 1
        var newLine = 1
        for (index, op) in ops.enumerated() {
            oldBefore[index] = oldLine
            newBefore[index] = newLine
            switch op {
            case .equal:
                oldLine += 1
                newLine += 1
            case .delete:
                oldLine += 1
            case .insert:
                newLine += 1
            }
        }
        oldBefore[count] = oldLine
        newBefore[count] = newLine

        var keep = [Bool](repeating: false, count: count)
        for (index, op) in ops.enumerated() where !op.isEqual {
            let lower = max(0, index - context)
            let upper = min(count - 1, index + context)
            for j in lower...upper {
                keep[j] = true
            }
        }

        var output: [String] = []
        var index = 0
        while index < count {
            guard keep[index] else {
                index += 1
                continue
            }
            let start = index
            while index + 1 < count, keep[index + 1] {
                index += 1
            }
            let end = index
            var oldCount = 0
            var newCount = 0
            for j in start...end {
                switch ops[j] {
                case .equal:
                    oldCount += 1
                    newCount += 1
                case .delete:
                    oldCount += 1
                case .insert:
                    newCount += 1
                }
            }
            let oldStart = oldBefore[start]
            let newStart = newBefore[start]
            output.append("@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@")
            for j in start...end {
                switch ops[j] {
                case .equal(let line): output.append(" " + line)
                case .delete(let line): output.append("-" + line)
                case .insert(let line): output.append("+" + line)
                }
            }
            index = end + 1
        }
        return output.joined(separator: "\n")
    }
}

private extension TextDiff.Op {
    nonisolated var isEqual: Bool {
        if case .equal = self { return true }
        return false
    }
    nonisolated var isInsert: Bool {
        if case .insert = self { return true }
        return false
    }
    nonisolated var isDelete: Bool {
        if case .delete = self { return true }
        return false
    }
}
