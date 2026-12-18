// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

/// One line of a line-based diff.
public struct DiffLine: Hashable, Sendable {
    public enum Kind: Sendable { case same, added, removed }
    public var kind: Kind
    public var text: String

    public init(kind: Kind, text: String) {
        self.kind = kind
        self.text = text
    }
}

/// Line diff using a longest-common-subsequence table. Used to render the
/// `diff` content of file-edit tool calls.
public enum LineDiff {
    /// Above this many cells the table is skipped and the new text is shown as added.
    public static let maxCells = 400_000

    public static func compute(old: String, new: String) -> [DiffLine] {
        let a = old.isEmpty ? [] : old.components(separatedBy: "\n")
        let b = new.isEmpty ? [] : new.components(separatedBy: "\n")
        if a.count * b.count > maxCells { return b.map { DiffLine(kind: .added, text: $0) } }
        var lcs = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        if !a.isEmpty && !b.isEmpty {
            for i in stride(from: a.count - 1, through: 0, by: -1) {
                for j in stride(from: b.count - 1, through: 0, by: -1) {
                    lcs[i][j] = a[i] == b[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
                }
            }
        }
        var out: [DiffLine] = []
        var i = 0
        var j = 0
        while i < a.count && j < b.count {
            if a[i] == b[j] {
                out.append(DiffLine(kind: .same, text: a[i]))
                i += 1
                j += 1
            } else if lcs[i + 1][j] >= lcs[i][j + 1] {
                out.append(DiffLine(kind: .removed, text: a[i]))
                i += 1
            } else {
                out.append(DiffLine(kind: .added, text: b[j]))
                j += 1
            }
        }
        while i < a.count {
            out.append(DiffLine(kind: .removed, text: a[i]))
            i += 1
        }
        while j < b.count {
            out.append(DiffLine(kind: .added, text: b[j]))
            j += 1
        }
        return out
    }
}
