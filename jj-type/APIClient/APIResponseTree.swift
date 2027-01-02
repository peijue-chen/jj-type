//
//  APIResponseTree.swift
//  jj-type
//
//  Response-body model for the API client: the JSON is converted once on a
//  background thread into a Sendable value enum, then wrapped in lazily-built
//  outline nodes so expand/collapse stays cheap even for multi-MB payloads.
//

import AppKit
import Foundation

nonisolated indirect enum APIJSONValue: Sendable {
    case object([(key: String, value: APIJSONValue)])
    case array([APIJSONValue])
    case string(String)
    case number(String)
    case bool(Bool)
    case null

    var isContainer: Bool {
        switch self {
        case .object, .array: return true
        default: return false
        }
    }

    var isArray: Bool {
        if case .array = self { return true }
        return false
    }

    /// Rebuilds an `Any` graph so `JSONSerialization` can emit a subtree as JSON.
    /// Numbers go through `NSDecimalNumber` to keep the literal text intact.
    var jsonObject: Any {
        switch self {
        case .object(let pairs):
            var dict = [String: Any](minimumCapacity: pairs.count)
            for pair in pairs { dict[pair.key] = pair.value.jsonObject }
            return dict
        case .array(let items):
            return items.map { $0.jsonObject }
        case .string(let value): return value
        case .number(let text): return NSDecimalNumber(string: text)
        case .bool(let flag): return flag
        case .null: return NSNull()
        }
    }

    /// Copy-ready text for a leaf (string WITHOUT quotes, number as it arrived);
    /// a container falls back to its pretty JSON.
    var scalarText: String {
        switch self {
        case .string(let value): return value
        case .number(let text): return text
        case .bool(let flag): return "\(flag)"
        case .null: return "null"
        case .object, .array: return prettyJSON ?? ""
        }
    }

    var prettyJSON: String? {
        guard let data = try? JSONSerialization.data(
            withJSONObject: jsonObject,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        ) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Indented JSON for the text tab, written under a hard character budget and
    /// returning whether the document was cut. Keys are already sorted by
    /// `from(jsonObject:)`, so this matches `prettyJSON`'s shape without ever
    /// materialising a string larger than what the view can show.
    func prettyText(budget: Int) -> (text: String, truncated: Bool) {
        var out = ""
        var written = 0

        func escape(_ text: String) -> String {
            var escaped = ""
            escaped.reserveCapacity(text.count + 8)
            for scalar in text.unicodeScalars {
                switch scalar {
                case "\"": escaped += "\\\""
                case "\\": escaped += "\\\\"
                case "\n": escaped += "\\n"
                case "\r": escaped += "\\r"
                case "\t": escaped += "\\t"
                default:
                    if scalar.value < 0x20 { escaped += String(format: "\\u%04x", scalar.value) }
                    else { escaped.unicodeScalars.append(scalar) }
                }
            }
            return escaped
        }
        func pad(_ depth: Int) -> String { String(repeating: "  ", count: depth) }
        /// Appends up to the remaining budget. Returns false when the piece was
        /// clamped (or the budget was already spent) so callers stop immediately.
        func emit(_ piece: String) -> Bool {
            let remaining = budget - written
            guard remaining > 0 else { return false }
            if piece.count > remaining {
                out += String(piece.prefix(remaining))
                written = budget
                return false
            }
            out += piece
            written += piece.count
            return true
        }
        /// false = budget spent, stop walking (a full traversal of a 20 MB graph to
        /// produce 500 KB of text is exactly the waste this replaces).
        func write(_ node: APIJSONValue, depth: Int) -> Bool {
            if written >= budget { return false }
            switch node {
            case .string(let value):
                let remaining = budget - written
                // Truncate BEFORE escaping so a huge base64 leaf cannot blow the
                // display budget or build a multi-megabyte intermediate string.
                let raw = value.count > remaining ? String(value.prefix(remaining + 1)) : value
                return emit("\"\(escape(raw))\"")
            case .number(let literal): return emit(literal)
            case .bool(let flag): return emit(flag ? "true" : "false")
            case .null: return emit("null")
            case .object(let pairs):
                if pairs.isEmpty { return emit("{}") }
                guard emit("{\n") else { return false }
                for (index, pair) in pairs.enumerated() {
                    if written >= budget { return false }
                    let remaining = budget - written
                    let rawKey = pair.key.count > remaining ? String(pair.key.prefix(remaining + 1)) : pair.key
                    guard emit(pad(depth + 1) + "\"\(escape(rawKey))\" : ") else { return false }
                    if !write(pair.value, depth: depth + 1) { return false }
                    guard emit(index == pairs.count - 1 ? "\n" : ",\n") else { return false }
                }
                return emit(pad(depth) + "}")
            case .array(let items):
                if items.isEmpty { return emit("[]") }
                guard emit("[\n") else { return false }
                for (index, item) in items.enumerated() {
                    if written >= budget { return false }
                    guard emit(pad(depth + 1)) else { return false }
                    if !write(item, depth: depth + 1) { return false }
                    guard emit(index == items.count - 1 ? "\n" : ",\n") else { return false }
                }
                return emit(pad(depth) + "]")
            }
        }

        // Separate statement on purpose: reading `out` inside the tuple literal would
        // evaluate it BEFORE the walk (tuple elements go left to right) and hand back
        // an empty document.
        let completed = write(self, depth: 0)
        return (out, !completed)
    }

    static func from(jsonObject any: Any) -> APIJSONValue {
        if let dict = any as? [String: Any] {
            let pairs = dict.keys.sorted().compactMap { key -> (key: String, value: APIJSONValue)? in
                guard let value = dict[key] else { return nil }
                return (key, from(jsonObject: value))
            }
            return .object(pairs)
        }
        if let array = any as? [Any] {
            return .array(array.map { from(jsonObject: $0) })
        }
        if let number = any as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            return .number(number.stringValue)
        }
        if let string = any as? String { return .string(string) }
        if any is NSNull { return .null }
        return .string("\(any)")
    }
}

final class APIJSONNode {
    let key: String?
    let value: APIJSONValue
    private var cachedChildren: [APIJSONNode]?

    init(key: String?, value: APIJSONValue) {
        self.key = key
        self.value = value
    }

    var children: [APIJSONNode] {
        if let cachedChildren { return cachedChildren }
        let built: [APIJSONNode]
        switch value {
        case .object(let pairs):
            built = pairs.map { APIJSONNode(key: $0.key, value: $0.value) }
        case .array(let items):
            built = items.enumerated().map { APIJSONNode(key: "\($0.offset)", value: $0.element) }
        default:
            built = []
        }
        cachedChildren = built
        return built
    }

    var isExpandable: Bool { value.isContainer }

    var countText: String {
        switch value {
        case .object(let pairs): return "\(pairs.count) 个键"
        case .array(let items): return "\(items.count) 项"
        default: return ""
        }
    }
}

/// Response presentation prepared off the main actor and handed back as a
/// Sendable snapshot.
nonisolated struct APIResponsePresentation: Sendable {
    let statusCode: Int
    let statusText: String
    let headersText: String
    let bodyRawText: String?
    let bodyDisplayText: String
    let jsonRoot: APIJSONValue?
    let duration: TimeInterval
    let byteCount: Int
    let contentType: String?

    /// Payloads above this stay text-only. The value graph is built eagerly by
    /// `JSONSerialization` and copied into `APIJSONValue`, so the whole tree is
    /// resident for the tab's lifetime (and `APIExecutor.maxResponseBytes` already
    /// refuses anything past 32 MB). Rows themselves are lazy, so 20 MB is browsable —
    /// only 展开全部 is still capped (see `expandAllByteLimit`).
    static let treeByteLimit = 20 * 1024 * 1024
    /// Above this, 展开全部 is refused: a recursive expand of a multi-MB document
    /// materialises every node and row at once, which is a beachball, not a view.
    static let expandAllByteLimit = 2 * 1024 * 1024
    /// Characters of body text rendered in the text view. `bodyRawText` keeps the
    /// whole response for 复制, so the cut is display-only.
    private static let displayCharLimit = 500_000

    /// Why the tree is unavailable, phrased where the rule lives so the number in
    /// the sentence cannot drift from the constant. nil = a tree exists, or the body
    /// simply is not JSON (the text view already says what it is).
    let treeNote: String?

    static func make(from response: APIResponse) -> APIResponsePresentation {
        let rawText = String(data: response.body, encoding: .utf8)
        var displayText = rawText
            ?? "（二进制响应，无法以文本显示，共 \(response.body.count) 字节）"
        var displayTruncated = false
        var jsonRoot: APIJSONValue?
        var treeNote: String?
        if rawText != nil, response.body.count <= Self.treeByteLimit,
           let object = try? JSONSerialization.jsonObject(with: response.body,
                                                           options: [.fragmentsAllowed]) {
            let value = APIJSONValue.from(jsonObject: object)
            if value.isContainer {
                jsonRoot = value
                // Budgeted writer: the old path serialized the ENTIRE document
                // through JSONSerialization (a second full graph + string) only for
                // the cut below to drop almost all of it.
                let pretty = value.prettyText(budget: Self.displayCharLimit)
                displayText = pretty.text
                displayTruncated = pretty.truncated
            }
        }
        if jsonRoot == nil, let text = rawText {
            // Only blame the size limit when the payload actually looks like a JSON
            // document — a 30 MB CSV has no tree for a different reason entirely.
            if response.body.count > Self.treeByteLimit,
               let head = String(text.prefix(64)).trimmingCharacters(
                    in: .whitespacesAndNewlines).first, head == "{" || head == "[" {
                treeNote = "响应体超过 \(Self.treeByteLimit / 1_048_576) MB，仅提供文本视图"
            }
            if displayText.count > Self.displayCharLimit {
                let cut = text.index(text.startIndex, offsetBy: Self.displayCharLimit,
                                     limitedBy: text.endIndex) ?? text.endIndex
                displayText = String(text[..<cut])
                displayTruncated = true
            }
        }
        if displayTruncated {
            displayText += "\n\n…（内容过长，只显示了前 \(Self.displayCharLimit) 个字符，共 \(response.body.count) 字节；" +
                "右键「复制整个响应体」可取得完整内容）"
        }
        let headersText = response.headers
            .map { "\($0.name): \($0.value)" }
            .joined(separator: "\n")
        return APIResponsePresentation(statusCode: response.statusCode,
                                       statusText: response.statusText,
                                       headersText: headersText,
                                       bodyRawText: rawText,
                                       bodyDisplayText: displayText,
                                       jsonRoot: jsonRoot,
                                       duration: response.duration,
                                       byteCount: response.body.count,
                                       contentType: response.contentType,
                                       treeNote: treeNote)
    }
}

/// One reused outline row for the response JSON tree: key + value/summary,
/// type-tinted like the developer tool's JSON tree.
final class APIJSONRowView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("apiJSONRow")

    private let keyLabel = NSTextField(labelWithString: "")
    private let valueLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.identifier

        keyLabel.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        keyLabel.lineBreakMode = .byTruncatingMiddle

        valueLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        valueLabel.lineBreakMode = .byTruncatingTail
        valueLabel.maximumNumberOfLines = 1

        let row = NSStackView(views: [keyLabel, valueLabel])
        row.orientation = .horizontal
        row.spacing = 6
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(node: APIJSONNode) {
        keyLabel.stringValue = node.key.map { "\"\($0)\":" } ?? ""
        switch node.value {
        case .object, .array:
            valueLabel.textColor = .secondaryLabelColor
            let summary = "\(node.value.isArray ? "[…]" : "{…}") \(node.countText)"
            valueLabel.stringValue = summary
        case .string(let string):
            valueLabel.textColor = .systemGreen
            valueLabel.stringValue = "\"\(string)\""
        case .number(let number):
            valueLabel.textColor = .systemBlue
            valueLabel.stringValue = number
        case .bool(let flag):
            valueLabel.textColor = .systemPurple
            valueLabel.stringValue = "\(flag)"
        case .null:
            valueLabel.textColor = .secondaryLabelColor
            valueLabel.stringValue = "null"
        }
    }
}
