//
//  APICollectionStore.swift
//  jj-type
//
//  Persistence for the API client (UserDefaults JSON) and importers for
//  Postman Collection v2.x JSON plus a small plain JSON request/collection
//  format. Postman folders become real nested folders in the sidebar tree;
//  collection-level variables ({{baseUrl}}) and bearer/basic/apikey auth are
//  resolved on import, while file uploads are skipped with a warning.
//  The tree-operations section at the bottom backs the sidebar CRUD (新建 /
//  重命名 / 删除 for collections, folders and requests).
//

import Foundation

nonisolated struct APIImportResult: Sendable {
    let collections: [APICollection]
    let warnings: [String]
}

nonisolated enum APIImportError: LocalizedError {
    case invalidJSON
    case unsupportedFormat
    case empty

    var errorDescription: String? {
        switch self {
        case .invalidJSON: return "文件不是有效的 JSON"
        case .unsupportedFormat:
            return "不支持的集合格式：请选择 Postman 导出的 Collection v2 JSON"
        case .empty: return "集合中没有可导入的请求"
        }
    }
}

final class APICollectionStore {
    nonisolated static let myCollectionName = "我的接口"

    private static let collectionsKey = "jjtype.apiClient.collections"
    private static let lastRequestKey = "jjtype.apiClient.lastRequest"
    /// One-shot copy of the previous bytes when a save would empty a non-empty
    /// library (see `saveCollections`).
    private static let collectionsBackupKey = "jjtype.apiClient.collectionsBackup"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func loadCollections() -> [APICollection] {
        guard let data = defaults.data(forKey: Self.collectionsKey), !data.isEmpty else {
            return []
        }
        if let all = try? JSONDecoder().decode([APICollection].self, from: data) { return all }
        // Element-wise fallback: answering `[]` for the whole array was the
        // dangerous half of a data-loss path — the next save (or an import) then
        // wrote the emptied list back and every imported collection was gone for
        // good. One unreadable record now costs one record.
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return [] }
        var kept: [APICollection] = []
        for element in array {
            guard let chunk = try? JSONSerialization.data(withJSONObject: element),
                  let collection = try? JSONDecoder().decode(APICollection.self, from: chunk) else {
                continue
            }
            kept.append(collection)
        }
        return kept
    }

    func saveCollections(_ collections: [APICollection]) {
        // Writing an empty library over a non-empty one is the signature of that
        // failure mode, so keep the outgoing bytes as a one-shot backup.
        if collections.isEmpty,
           let existing = defaults.data(forKey: Self.collectionsKey),
           existing.count > 2,
           defaults.data(forKey: Self.collectionsBackupKey) == nil {
            defaults.set(existing, forKey: Self.collectionsBackupKey)
        }
        guard let data = try? JSONEncoder().encode(collections) else { return }
        defaults.set(data, forKey: Self.collectionsKey)
    }

    func loadLastRequest() -> APIRequestSpec? {
        guard let data = defaults.data(forKey: Self.lastRequestKey) else { return nil }
        return try? JSONDecoder().decode(APIRequestSpec.self, from: data)
    }

    func saveLastRequest(_ spec: APIRequestSpec) {
        guard let data = try? JSONEncoder().encode(spec) else { return }
        defaults.set(data, forKey: Self.lastRequestKey)
    }

    /// Imported collections replace same-name existing ones so re-importing an
    /// updated Postman export refreshes the sidebar in place.
    nonisolated static func merge(_ imported: [APICollection],
                                  into existing: [APICollection]) -> [APICollection] {
        var result = existing
        for collection in imported {
            if let index = result.firstIndex(where: { $0.name == collection.name }) {
                result[index] = collection
            } else {
                result.append(collection)
            }
        }
        return result
    }

    // MARK: - Import

    nonisolated static func importCollections(from data: Data,
                                              fileName: String) throws -> APIImportResult {
        let json: Any
        do {
            json = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw APIImportError.invalidJSON
        }

        let result: APIImportResult
        if let dict = json as? [String: Any], dict["info"] != nil, dict["item"] != nil {
            result = parsePostman(dict, fallbackName: fileName)
        } else if let dict = json as? [String: Any], dict["requests"] != nil || dict["folders"] != nil {
            result = parseSimpleCollection(dict, fallbackName: fileName)
        } else if let array = json as? [[String: Any]] {
            if !array.isEmpty, array.allSatisfy({ $0["requests"] != nil }) {
                var collections: [APICollection] = []
                var warnings: [String] = []
                for (index, item) in array.enumerated() {
                    let parsed = parseSimpleCollection(item, fallbackName: "\(fileName) \(index + 1)")
                    collections.append(contentsOf: parsed.collections)
                    warnings.append(contentsOf: parsed.warnings)
                }
                result = APIImportResult(collections: collections, warnings: warnings)
            } else {
                result = parseSimpleRequests(array, collectionName: fileName)
            }
        } else {
            throw APIImportError.unsupportedFormat
        }

        guard result.collections.contains(where: { $0.requestCount > 0 }) else {
            throw APIImportError.empty
        }
        return result
    }

    // MARK: - Postman Collection v2.x

    private nonisolated static func parsePostman(_ dict: [String: Any],
                                                 fallbackName: String) -> APIImportResult {
        let info = dict["info"] as? [String: Any]
        let rawName = (info?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let collectionName = rawName.isEmpty ? fallbackName : rawName

        var variables: [String: String] = [:]
        if let list = dict["variable"] as? [[String: Any]] {
            for item in list {
                guard let key = item["key"] as? String, !key.isEmpty else { continue }
                if let value = item["value"] as? String {
                    variables[key] = value
                } else if let value = item["value"], !(value is NSNull) {
                    variables[key] = "\(value)"
                }
            }
        }

        let collectionAuth = parseAuth(dict["auth"], variables: variables)
        var warnings: [String] = []
        var rootRequests: [APISavedRequest] = []
        var rootFolders: [APIFolder] = []
        if let items = dict["item"] as? [[String: Any]] {
            let built = collectPostmanItems(items, variables: variables,
                                            inheritedAuth: collectionAuth, warnings: &warnings)
            rootRequests = built.requests
            rootFolders = built.folders
        }
        return APIImportResult(collections: [APICollection(name: collectionName,
                                                           requests: rootRequests,
                                                           folders: rootFolders)],
                               warnings: warnings)
    }

    private nonisolated static func collectPostmanItems(_ items: [[String: Any]],
                                                        variables: [String: String],
                                                        inheritedAuth: AuthPairs,
                                                        warnings: inout [String])
    -> (requests: [APISavedRequest], folders: [APIFolder]) {
        var requests: [APISavedRequest] = []
        var folders: [APIFolder] = []
        for item in items {
            let rawName = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let folderAuth = item["auth"] != nil
                ? parseAuth(item["auth"], variables: variables)
                : inheritedAuth
            if let children = item["item"] as? [[String: Any]] {
                let nested = collectPostmanItems(children, variables: variables,
                                                 inheritedAuth: folderAuth, warnings: &warnings)
                guard nested.requests.isEmpty == false || nested.folders.isEmpty == false else { continue }
                folders.append(APIFolder(name: rawName.isEmpty ? "文件夹" : rawName,
                                         requests: nested.requests,
                                         folders: nested.folders))
                continue
            }
            guard let requestValue = item["request"] else { continue }
            let requestDict: [String: Any]
            if let dict = requestValue as? [String: Any] {
                requestDict = dict
            } else if let urlString = requestValue as? String {
                requestDict = ["method": "GET", "url": urlString]
            } else {
                continue
            }
            let name = rawName.isEmpty ? "未命名请求" : rawName
            let spec = parsePostmanRequest(requestDict, variables: variables,
                                           inheritedAuth: folderAuth, warnings: &warnings)
            requests.append(APISavedRequest(name: name, spec: spec))
        }
        return (requests, folders)
    }

    private nonisolated static func parsePostmanRequest(_ dict: [String: Any],
                                                        variables: [String: String],
                                                        inheritedAuth: AuthPairs,
                                                        warnings: inout [String]) -> APIRequestSpec {
        let rawMethod = (dict["method"] as? String)?.uppercased() ?? "GET"
        let method = HTTPMethod(rawValue: rawMethod) ?? .get

        var url: String
        if let urlString = dict["url"] as? String {
            url = substituteVariables(urlString, variables: variables)
        } else if let urlDict = dict["url"] as? [String: Any] {
            url = parsePostmanURL(urlDict, variables: variables)
        } else {
            url = ""
        }

        var headers: [APIHeader] = []
        if let headerList = dict["header"] as? [[String: Any]] {
            for item in headerList {
                if (item["disabled"] as? Bool) == true { continue }
                guard let key = (item["key"] as? String)?
                    .trimmingCharacters(in: .whitespaces), !key.isEmpty else { continue }
                let value = substituteVariables((item["value"] as? String) ?? "", variables: variables)
                headers.append(APIHeader(enabled: true, key: key, value: value))
            }
        } else if let headerString = dict["header"] as? String {
            for line in headerString.split(whereSeparator: \.isNewline) {
                let text = String(line)
                guard let colon = text.firstIndex(of: ":") else { continue }
                let key = String(text[..<colon]).trimmingCharacters(in: .whitespaces)
                let value = String(text[text.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                if !key.isEmpty {
                    headers.append(APIHeader(enabled: true, key: key, value: value))
                }
            }
        }

        let effectiveAuth = dict["auth"] != nil
            ? parseAuth(dict["auth"], variables: variables)
            : inheritedAuth
        for auth in effectiveAuth.headers
        where !headers.contains(where: { $0.key.lowercased() == auth.key.lowercased() }) {
            headers.append(APIHeader(enabled: true, key: auth.key, value: auth.value))
        }
        for pair in effectiveAuth.query where !pair.key.isEmpty {
            url += (url.contains("?") ? "&" : "?")
                + "\(FormEncoding.encode(pair.key))=\(FormEncoding.encode(pair.value))"
        }

        var bodyMode: APIBodyMode = .none
        var rawBody = ""
        var rawFormat: APIRawFormat = .text
        var formDataFields: [APIBodyField] = []
        var urlEncodedFields: [APIBodyField] = []
        if let bodyString = dict["body"] as? String {
            rawBody = substituteVariables(bodyString, variables: variables)
            if !rawBody.isEmpty {
                bodyMode = .raw
                let contentType = headers.first { $0.key.lowercased() == "content-type" }?.value
                rawFormat = APIRawFormat.detect(body: rawBody, contentType: contentType)
            }
        } else if let bodyDict = dict["body"] as? [String: Any] {
            switch bodyDict["mode"] as? String {
            case "raw":
                rawBody = substituteVariables((bodyDict["raw"] as? String) ?? "", variables: variables)
                bodyMode = .raw
                let options = bodyDict["options"] as? [String: Any]
                let rawOptions = options?["raw"] as? [String: Any]
                let language = rawOptions?["language"] as? String
                let contentType = headers.first { $0.key.lowercased() == "content-type" }?.value
                rawFormat = rawFormatFromLanguage(language)
                    ?? APIRawFormat.detect(body: rawBody, contentType: contentType)
            case "urlencoded":
                bodyMode = .urlEncoded
                if let list = bodyDict["urlencoded"] as? [[String: Any]] {
                    for item in list {
                        let key = substituteVariables((item["key"] as? String) ?? "", variables: variables)
                        let value = substituteVariables((item["value"] as? String) ?? "", variables: variables)
                        if key.isEmpty && value.isEmpty { continue }
                        let disabled = (item["disabled"] as? Bool) == true
                        urlEncodedFields.append(APIBodyField(enabled: !disabled, key: key, value: value))
                    }
                }
            case "formdata":
                bodyMode = .formData
                if let list = bodyDict["formdata"] as? [[String: Any]] {
                    for item in list {
                        let key = substituteVariables((item["key"] as? String) ?? "", variables: variables)
                        if (item["type"] as? String) == "file" || item["src"] != nil {
                            warnings.append("已忽略文件上传字段「\(key)」")
                            continue
                        }
                        let value = substituteVariables((item["value"] as? String) ?? "", variables: variables)
                        if key.isEmpty && value.isEmpty { continue }
                        let disabled = (item["disabled"] as? Bool) == true
                        formDataFields.append(APIBodyField(enabled: !disabled, key: key, value: value))
                    }
                }
            case "graphql":
                if let graphql = bodyDict["graphql"] as? [String: Any] {
                    var payload: [String: Any] = [
                        "query": substituteVariables((graphql["query"] as? String) ?? "",
                                                     variables: variables),
                    ]
                    if let varsString = graphql["variables"] as? String, !varsString.isEmpty,
                       let varsData = varsString.data(using: .utf8),
                       let parsedVars = try? JSONSerialization.jsonObject(with: varsData) {
                        payload["variables"] = parsedVars
                    } else if let vars = graphql["variables"] as? [String: Any] {
                        payload["variables"] = vars
                    }
                    if let data = try? JSONSerialization.data(withJSONObject: payload,
                                                              options: [.sortedKeys]),
                       let text = String(data: data, encoding: .utf8) {
                        rawBody = text
                        rawFormat = .json
                        bodyMode = .raw
                    }
                }
            case "file":
                // Postman can store a body as a FILE reference. Reaching `default:`
                // here dropped the body with no word, so the imported request
                // looked fine but sent nothing.
                let src = (bodyDict["file"] as? [String: Any])?["src"] as? String ?? ""
                warnings.append("已忽略文件请求体（Postman 的 body.mode=file\(src.isEmpty ? "" : "：\(src)")）——请手动改用 Binary 并选择该文件")
            default:
                if let raw = bodyDict["raw"] as? String {
                    let substituted = substituteVariables(raw, variables: variables)
                    rawBody = substituted
                    bodyMode = .raw
                    let contentType = headers.first { $0.key.lowercased() == "content-type" }?.value
                    rawFormat = APIRawFormat.detect(body: substituted, contentType: contentType)
                } else if bodyDict["mode"] != nil {
                    warnings.append("未识别的请求体模式「\(scalarText(bodyDict["mode"] as Any))」，该请求已按无请求体导入")
                }
            }
        }

        return APIRequestSpec(method: method, url: url, headers: headers,
                              bodyMode: bodyMode, rawBody: rawBody, rawFormat: rawFormat,
                              formData: formDataFields, urlEncoded: urlEncodedFields)
    }

    private nonisolated static func rawFormatFromLanguage(_ language: String?) -> APIRawFormat? {
        switch language?.lowercased() {
        case "json": return .json
        case "xml": return .xml
        case "html": return .html
        case "javascript": return .javascript
        case "text", "plain": return .text
        default: return nil
        }
    }

    private nonisolated static func parsePostmanURL(_ dict: [String: Any],
                                                    variables: [String: String]) -> String {
        if let raw = dict["raw"] as? String, !raw.isEmpty {
            return substituteVariables(raw, variables: variables)
        }
        let scheme = (dict["protocol"] as? String) ?? "https"
        let host: String
        if let hostArray = dict["host"] as? [String] {
            host = hostArray.joined(separator: ".")
        } else {
            host = (dict["host"] as? String) ?? ""
        }
        let port = dict["port"].map { scalarText($0) } ?? ""
        let pathArray: [String]
        if let array = dict["path"] as? [String] {
            pathArray = array
        } else if let single = dict["path"] as? String {
            pathArray = [single]
        } else {
            pathArray = []
        }
        var path = pathArray.joined(separator: "/")
        if !path.isEmpty, !path.hasPrefix("/") { path = "/" + path }
        var url = "\(scheme)://\(host)\(port.isEmpty ? "" : ":\(port)")\(path)"
        if let query = dict["query"] as? [[String: Any]] {
            let pairs = query.compactMap { item -> String? in
                if (item["disabled"] as? Bool) == true { return nil }
                let key = substituteVariables((item["key"] as? String) ?? "", variables: variables)
                let value = substituteVariables((item["value"] as? String) ?? "", variables: variables)
                return value.isEmpty
                    ? FormEncoding.encode(key)
                    : "\(FormEncoding.encode(key))=\(FormEncoding.encode(value))"
            }
            if !pairs.isEmpty { url += "?" + pairs.joined(separator: "&") }
        }
        return substituteVariables(url, variables: variables)
    }

    /// Header / query pairs produced by an auth block.
    private typealias AuthPairs = (headers: [(key: String, value: String)],
                                   query: [(key: String, value: String)])

    /// Auth resolved from a Postman `auth` block, split by WHERE it goes. An
    /// `apikey` with `in: "query"` belongs in the URL — dropping it silently made
    /// every imported request answer 401. `{{variable}}` values are substituted
    /// too, since that is how Postman stores a token.
    private nonisolated static func parseAuth(_ any: Any?, variables: [String: String])
    -> AuthPairs {
        guard let dict = any as? [String: Any],
              let type = (dict["type"] as? String)?.lowercased() else { return ([], []) }
        func fieldValue(_ listKey: String, field: String) -> String? {
            guard let list = dict[listKey] as? [[String: Any]],
                  let entry = list.first(where: { ($0["key"] as? String) == field }),
                  let raw = entry["value"] as? String else { return nil }
            return substituteVariables(raw, variables: variables)
        }
        switch type {
        case "bearer":
            if let token = fieldValue("bearer", field: "token"), !token.isEmpty {
                return ([("Authorization", "Bearer \(token)")], [])
            }
        case "basic":
            let username = fieldValue("basic", field: "username") ?? ""
            let password = fieldValue("basic", field: "password") ?? ""
            if !username.isEmpty || !password.isEmpty {
                let encoded = Data("\(username):\(password)".utf8).base64EncodedString()
                return ([("Authorization", "Basic \(encoded)")], [])
            }
        case "apikey":
            let key = fieldValue("apikey", field: "key") ?? ""
            let value = fieldValue("apikey", field: "value") ?? ""
            let location = (fieldValue("apikey", field: "in") ?? "header").lowercased()
            guard !key.isEmpty else { break }
            if location == "query" { return ([], [(key, value)]) }
            return ([(key, value)], [])
        default:
            break
        }
        return ([], [])
    }

    /// Text for one JSON scalar. String-interpolating an `Any` turns `null` into
    /// `<NSNull: 0x…>` and a nested object into its ObjC description, both of
    /// which then get sent as a header value or spliced into a URL.
    private nonisolated static func scalarText(_ any: Any) -> String {
        if any is NSNull { return "" }
        if let string = any as? String { return string }
        if let number = any as? NSNumber { return number.stringValue }
        if (any as? [String: Any]) != nil || (any as? [Any]) != nil {
            guard let data = try? JSONSerialization.data(withJSONObject: any) else { return "" }
            return String(data: data, encoding: .utf8) ?? ""
        }
        return "\(any)"
    }

    private nonisolated static func substituteVariables(_ text: String,
                                                        variables: [String: String]) -> String {
        guard !variables.isEmpty, text.contains("{{"),
              let regex = try? NSRegularExpression(pattern: "\\{\\{\\s*([^{}]+?)\\s*\\}\\}") else {
            return text
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        var result = text
        for match in matches.reversed() {
            guard match.numberOfRanges > 1 else { continue }
            let key = nsText.substring(with: match.range(at: 1))
            guard let value = variables[key],
                  let range = Range(match.range, in: result) else { continue }
            result.replaceSubrange(range, with: value)
        }
        return result
    }

    // MARK: - Simple plain JSON format

    private nonisolated static func parseSimpleCollection(_ dict: [String: Any],
                                                          fallbackName: String) -> APIImportResult {
        let rawName = (dict["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let collectionName = rawName.isEmpty ? fallbackName : rawName
        let folders = parseSimpleFolders(dict["folders"] as? [[String: Any]])
        let requests = parseSimpleRequestList(dict["requests"] as? [[String: Any]])
        return APIImportResult(collections: [APICollection(name: collectionName,
                                                           requests: requests,
                                                           folders: folders)],
                               warnings: [])
    }

    private nonisolated static func parseSimpleRequestList(_ list: [[String: Any]]?) -> [APISavedRequest] {
        guard let list else { return [] }
        var requests: [APISavedRequest] = []
        for (index, item) in list.enumerated() {
            if let request = parseSimpleRequest(item, fallbackName: "请求 \(index + 1)") {
                requests.append(request)
            }
        }
        return requests
    }

    /// The simple format nests `{name, requests, folders}` objects, so one
    /// recursive helper covers every folder level. Empty folders are dropped.
    private nonisolated static func parseSimpleFolders(_ list: [[String: Any]]?) -> [APIFolder] {
        guard let list else { return [] }
        var folders: [APIFolder] = []
        for (index, item) in list.enumerated() {
            let rawName = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let nested = parseSimpleFolders(item["folders"] as? [[String: Any]])
            let requests = parseSimpleRequestList(item["requests"] as? [[String: Any]])
            guard !requests.isEmpty || !nested.isEmpty else { continue }
            folders.append(APIFolder(name: rawName.isEmpty ? "文件夹 \(index + 1)" : rawName,
                                     requests: requests, folders: nested))
        }
        return folders
    }

    private nonisolated static func parseSimpleRequests(_ array: [[String: Any]],
                                                        collectionName: String) -> APIImportResult {
        return APIImportResult(collections: [APICollection(name: collectionName,
                                                           requests: parseSimpleRequestList(array))],
                               warnings: [])
    }

    private nonisolated static func parseSimpleRequest(_ dict: [String: Any],
                                                       fallbackName: String) -> APISavedRequest? {
        let rawURL: String
        if let string = dict["url"] as? String {
            rawURL = string
        } else if let urlDict = dict["url"] as? [String: Any] {
            rawURL = parsePostmanURL(urlDict, variables: [:])
        } else {
            return nil
        }
        let method = HTTPMethod(rawValue: ((dict["method"] as? String) ?? "GET").uppercased()) ?? .get
        var headers: [APIHeader] = []
        if let list = dict["headers"] as? [[String: Any]] {
            for item in list {
                let disabled = (item["disabled"] as? Bool) == true || (item["enabled"] as? Bool) == false
                let key = (item["key"] as? String) ?? ""
                let value = (item["value"] as? String) ?? ""
                if key.isEmpty && value.isEmpty { continue }
                headers.append(APIHeader(enabled: !disabled, key: key, value: value))
            }
        } else if let map = dict["headers"] as? [String: Any] {
            for key in map.keys.sorted() {
                let value = scalarText(map[key] as Any)
                guard !value.isEmpty else { continue }
                headers.append(APIHeader(enabled: true, key: key, value: value))
            }
        }
        var spec = APIRequestSpec(method: method, url: rawURL, headers: headers)
        let bodyText: String
        if let string = dict["body"] as? String {
            bodyText = string
        } else if let bodyDict = dict["body"] as? [String: Any],
                  let raw = bodyDict["raw"] as? String {
            bodyText = raw
        } else {
            bodyText = ""
        }
        if !bodyText.isEmpty {
            if APIBodyParsing.looksLikeFormEncoded(bodyText) {
                spec.bodyMode = .urlEncoded
                spec.urlEncoded = APIBodyParsing.parseFormPairs(bodyText)
            } else {
                spec.bodyMode = .raw
                spec.rawBody = bodyText
                spec.rawFormat = APIRawFormat.detect(body: bodyText, contentType: nil)
            }
        }
        let rawName = (dict["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = rawName.isEmpty ? fallbackName : rawName
        return APISavedRequest(name: name, spec: spec)
    }

    // MARK: - Tree operations

    /// Every sidebar / tab mutation runs over the whole collection array here, so
    /// the window controller keeps one source of truth and a single save call.

    nonisolated static func findRequest(_ collections: [APICollection], id: UUID) -> APISavedRequest? {
        for collection in collections {
            if let hit = collection.requests.first(where: { $0.id == id }) { return hit }
            if let hit = findRequest(id: id, in: collection.folders) { return hit }
        }
        return nil
    }

    private nonisolated static func findRequest(id: UUID, in folders: [APIFolder]) -> APISavedRequest? {
        for folder in folders {
            if let hit = folder.requests.first(where: { $0.id == id }) { return hit }
            if let hit = findRequest(id: id, in: folder.folders) { return hit }
        }
        return nil
    }

    /// Which collection (and folder) a saved request lives in — drives the
    /// 「保存到…」 target and the context menus.
    nonisolated static func requestLocation(_ collections: [APICollection],
                                            requestID: UUID) -> (collectionID: UUID, folderID: UUID?)? {
        for collection in collections {
            if collection.requests.contains(where: { $0.id == requestID }) {
                return (collection.id, nil)
            }
            if let folderID = requestLocation(in: collection.folders, requestID: requestID) {
                return (collection.id, folderID)
            }
        }
        return nil
    }

    private nonisolated static func requestLocation(in folders: [APIFolder],
                                                    requestID: UUID) -> UUID? {
        for folder in folders {
            if folder.requests.contains(where: { $0.id == requestID }) { return folder.id }
            if let nested = requestLocation(in: folder.folders, requestID: requestID) { return nested }
        }
        return nil
    }

    /// A stale target (collection/folder deleted while the request was open)
    /// falls back to the collection root instead of dropping the save.
    nonisolated static func insertingRequest(_ collections: [APICollection],
                                             _ request: APISavedRequest,
                                             collectionID: UUID,
                                             folderID: UUID?) -> [APICollection] {
        var result = collections
        if result.firstIndex(where: { $0.id == collectionID }) == nil {
            // Reuse an existing 我的接口 instead of stacking a second container
            // with the same name every time a request points at a deleted
            // collection.
            if let fallback = result.firstIndex(where: { $0.name == myCollectionName }) {
                result[fallback].requests.append(request)
                return result
            }
            result.append(APICollection(name: myCollectionName, requests: [request]))
            return result
        }
        guard let index = result.firstIndex(where: { $0.id == collectionID }) else { return result }
        if let folderID, insertRequest(request, into: &result[index].folders, folderID: folderID) {
            return result
        }
        result[index].requests.append(request)
        return result
    }

    @discardableResult
    private nonisolated static func insertRequest(_ request: APISavedRequest,
                                                  into folders: inout [APIFolder],
                                                  folderID: UUID) -> Bool {
        for index in folders.indices {
            if folders[index].id == folderID {
                folders[index].requests.append(request)
                return true
            }
            if insertRequest(request, into: &folders[index].folders, folderID: folderID) { return true }
        }
        return false
    }

    nonisolated static func updatingRequest(_ collections: [APICollection],
                                             _ request: APISavedRequest) -> [APICollection] {
        var result = collections
        for index in result.indices {
            if let at = result[index].requests.firstIndex(where: { $0.id == request.id }) {
                result[index].requests[at] = request
                return result
            }
            if updateRequest(request, in: &result[index].folders) { return result }
        }
        return result
    }

    @discardableResult
    private nonisolated static func updateRequest(_ request: APISavedRequest,
                                                  in folders: inout [APIFolder]) -> Bool {
        for index in folders.indices {
            if let at = folders[index].requests.firstIndex(where: { $0.id == request.id }) {
                folders[index].requests[at] = request
                return true
            }
            if updateRequest(request, in: &folders[index].folders) { return true }
        }
        return false
    }

    nonisolated static func removingRequest(_ collections: [APICollection], id: UUID) -> [APICollection] {
        var result = collections
        for index in result.indices {
            result[index].requests.removeAll { $0.id == id }
            removeRequest(id: id, from: &result[index].folders)
        }
        return result
    }

    private nonisolated static func removeRequest(id: UUID, from folders: inout [APIFolder]) {
        for index in folders.indices {
            folders[index].requests.removeAll { $0.id == id }
            removeRequest(id: id, from: &folders[index].folders)
        }
    }

    nonisolated static func renamingCollection(_ collections: [APICollection],
                                               id: UUID, name: String) -> [APICollection] {
        var result = collections
        guard let index = result.firstIndex(where: { $0.id == id }), !name.isEmpty else { return result }
        result[index].name = name
        return result
    }

    nonisolated static func removingCollection(_ collections: [APICollection], id: UUID) -> [APICollection] {
        collections.filter { $0.id != id }
    }

    nonisolated static func addingFolder(_ collections: [APICollection],
                                         name: String,
                                         collectionID: UUID,
                                         parentFolderID: UUID?) -> [APICollection] {
        var result = collections
        guard let index = result.firstIndex(where: { $0.id == collectionID }) else { return result }
        if let parentFolderID {
            guard addFolder(name: name, to: &result[index].folders, parentFolderID: parentFolderID) else {
                return result
            }
            return result
        }
        result[index].folders.append(APIFolder(name: name))
        return result
    }

    @discardableResult
    private nonisolated static func addFolder(name: String, to folders: inout [APIFolder],
                                              parentFolderID: UUID) -> Bool {
        for index in folders.indices {
            if folders[index].id == parentFolderID {
                folders[index].folders.append(APIFolder(name: name))
                return true
            }
            if addFolder(name: name, to: &folders[index].folders, parentFolderID: parentFolderID) { return true }
        }
        return false
    }

    nonisolated static func renamingFolder(_ collections: [APICollection], id: UUID, name: String) -> [APICollection] {
        guard !name.isEmpty else { return collections }
        var result = collections
        for index in result.indices {
            renameFolder(id: id, name: name, in: &result[index].folders)
        }
        return result
    }

    private nonisolated static func renameFolder(id: UUID, name: String, in folders: inout [APIFolder]) {
        for index in folders.indices {
            if folders[index].id == id {
                folders[index].name = name
                return
            }
            renameFolder(id: id, name: name, in: &folders[index].folders)
        }
    }

    nonisolated static func removingFolder(_ collections: [APICollection], id: UUID) -> [APICollection] {
        var result = collections
        for index in result.indices {
            result[index].folders.removeAll { $0.id == id }
            removeFolder(id: id, from: &result[index].folders)
        }
        return result
    }

    private nonisolated static func removeFolder(id: UUID, from folders: inout [APIFolder]) {
        folders.removeAll { $0.id == id }
        for index in folders.indices {
            removeFolder(id: id, from: &folders[index].folders)
        }
    }
}
