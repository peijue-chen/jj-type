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

    /// Payloads above this stay text-only: the tree would mean tens of millions
    /// of outline items, and the pretty-printed copy doubles memory for nothing.
    private static let treeByteLimit = 2 * 1024 * 1024
    /// Characters of body text rendered in the text view. `bodyRawText` keeps the
    /// whole response for 复制, so the cut is display-only.
    private static let displayCharLimit = 500_000

    static func make(from response: APIResponse) -> APIResponsePresentation {
        let rawText = String(data: response.body, encoding: .utf8)
        var displayText = rawText
            ?? "（二进制响应，无法以文本显示，共 \(response.body.count) 字节）"
        var jsonRoot: APIJSONValue?
        if rawText != nil, response.body.count <= Self.treeByteLimit,
           let object = try? JSONSerialization.jsonObject(with: response.body,
                                                           options: [.fragmentsAllowed]) {
            let value = APIJSONValue.from(jsonObject: object)
            if value.isContainer {
                jsonRoot = value
                if let pretty = try? JSONSerialization.data(
                    withJSONObject: object,
                    options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed]),
                   let prettyText = String(data: pretty, encoding: .utf8) {
                    displayText = prettyText
                }
            }
        }
        if displayText.count > Self.displayCharLimit {
            let cut = displayText.index(displayText.startIndex, offsetBy: Self.displayCharLimit)
            displayText = String(displayText[..<cut]) +
                "\n\n…（内容过长，只显示了前 \(Self.displayCharLimit) 个字符，共 \(response.body.count) 字节；" +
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
                                       contentType: response.contentType)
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
