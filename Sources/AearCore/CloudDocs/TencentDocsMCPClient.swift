import Foundation

public struct TencentDocRemoteItem: Equatable, Sendable, Identifiable {
    public var id: String { fileID }
    public var fileID: String
    public var title: String
    public var isFolder: Bool
    public var url: String
    public var modifiedText: String

    public init(
        fileID: String,
        title: String,
        isFolder: Bool = false,
        url: String = "",
        modifiedText: String = ""
    ) {
        self.fileID = fileID
        self.title = title
        self.isFolder = isFolder
        self.url = url.isEmpty ? "https://docs.qq.com/doc/\(fileID)" : url
        self.modifiedText = modifiedText
    }
}

public struct TencentFetchedDocument: Equatable, Sendable {
    public var fileID: String
    public var title: String
    public var sourceURL: String
    public var markdown: String
    public var modifiedText: String

    public init(fileID: String, title: String, sourceURL: String, markdown: String, modifiedText: String = "") {
        self.fileID = fileID
        self.title = title
        self.sourceURL = sourceURL
        self.markdown = markdown
        self.modifiedText = modifiedText
    }
}

/// Pure-Swift Streamable HTTP MCP JSON-RPC 2.0 client for Tencent Docs (`https://docs.qq.com/openapi/mcp`).
/// Supports both `application/json` and `text/event-stream` (SSE) MCP envelopes.
public actor TencentDocsMCPClient {
    private let httpTransport: LLMHTTPTransport
    private let loadSecret: @Sendable (String) -> String?
    private var nextRequestID = 1
    private var sessionID: String?

    public init(
        httpTransport: LLMHTTPTransport = URLSessionLLMTransport(),
        loadSecret: @escaping @Sendable (String) -> String? = { KeychainSecret.load(account: $0) }
    ) {
        self.httpTransport = httpTransport
        self.loadSecret = loadSecret
    }

    public func testConnection(endpoint: String = CloudDocsConfiguration.defaultTencentMCPEndpoint, tokenOverride: String? = nil) async throws -> [String] {
        _ = try await sendRPC(
            method: "initialize",
            params: [
                "protocolVersion": "2024-11-05",
                "capabilities": [:],
                "clientInfo": ["name": "earpiece", "version": "0.2.1"],
            ],
            endpoint: endpoint,
            tokenOverride: tokenOverride
        )
        let listResult = try await sendRPC(
            method: "tools/list",
            params: [:],
            endpoint: endpoint,
            tokenOverride: tokenOverride
        )
        let tools = (listResult["tools"] as? [[String: Any]]) ?? []
        return tools.compactMap { $0["name"] as? String }
    }

    public func fetchDocument(
        fileID: String,
        rawURL: String? = nil,
        endpoint: String = CloudDocsConfiguration.defaultTencentMCPEndpoint,
        tokenOverride: String? = nil
    ) async throws -> TencentFetchedDocument {
        let cleanID = fileID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty else {
            throw CloudDocsError.unsupportedURL("缺少腾讯文档 file_id")
        }
        let sourceURL = (rawURL?.isEmpty == false) ? rawURL! : "https://docs.qq.com/doc/\(cleanID)"

        let result: [String: Any]
        do {
            result = try await callTool(
                name: "get_content",
                arguments: ["file_id": cleanID],
                endpoint: endpoint,
                tokenOverride: tokenOverride
            )
        } catch {
            var altArgs: [String: Any] = ["fileId": cleanID]
            if let rawURL, !rawURL.isEmpty { altArgs["url"] = rawURL }
            result = try await callTool(
                name: "get_content",
                arguments: altArgs,
                endpoint: endpoint,
                tokenOverride: tokenOverride
            )
        }

        let rawText = Self.extractToolText(from: result)
        guard !rawText.isEmpty else {
            throw CloudDocsError.apiError("腾讯文档未返回正文内容（\(cleanID)）")
        }

        if let data = rawText.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let nested = (obj["data"] as? [String: Any]) ?? obj
            if let code = (obj["code"] as? Int) ?? (nested["code"] as? Int), code != 0 {
                throw Self.mapTencentErrorCode(code, message: (obj["msg"] as? String) ?? (nested["message"] as? String))
            }
            let title = (nested["title"] as? String)
                ?? (nested["name"] as? String)
                ?? (obj["title"] as? String)
                ?? cleanID
            let content = (nested["content"] as? String)
                ?? (nested["markdown"] as? String)
                ?? (nested["text"] as? String)
                ?? rawText
            let mod = nested["modify_time"].map { "\($0)" } ?? nested["updated_at"].map { "\($0)" } ?? ""
            return TencentFetchedDocument(
                fileID: cleanID,
                title: title,
                sourceURL: sourceURL,
                markdown: content.trimmingCharacters(in: .whitespacesAndNewlines),
                modifiedText: mod
            )
        }

        let title = Self.inferTitle(from: rawText) ?? cleanID
        return TencentFetchedDocument(
            fileID: cleanID,
            title: title,
            sourceURL: sourceURL,
            markdown: rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    public func searchFiles(
        query: String,
        limit: Int = 20,
        endpoint: String = CloudDocsConfiguration.defaultTencentMCPEndpoint,
        tokenOverride: String? = nil
    ) async throws -> [TencentDocRemoteItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let result = try await callTool(
            name: "search_space_file",
            arguments: ["keyword": trimmed, "query": trimmed, "page_size": min(max(1, limit), 40)],
            endpoint: endpoint,
            tokenOverride: tokenOverride
        )
        return Array(Self.parseRemoteItems(from: Self.extractToolText(from: result)).prefix(limit))
    }

    public func listSpaceNodes(
        nodeID: String = "",
        limit: Int = 40,
        endpoint: String = CloudDocsConfiguration.defaultTencentMCPEndpoint,
        tokenOverride: String? = nil
    ) async throws -> [TencentDocRemoteItem] {
        var args: [String: Any] = ["page_size": min(max(1, limit), 40)]
        if !nodeID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args["node_id"] = nodeID
            args["folder_id"] = nodeID
        }
        let result = try await callTool(
            name: "query_space_node",
            arguments: args,
            endpoint: endpoint,
            tokenOverride: tokenOverride
        )
        return Array(Self.parseRemoteItems(from: Self.extractToolText(from: result)).prefix(limit))
    }

    // MARK: - Private JSON-RPC Transport

    private func callTool(
        name: String,
        arguments: [String: Any],
        endpoint: String,
        tokenOverride: String?
    ) async throws -> [String: Any] {
        let res = try await sendRPC(
            method: "tools/call",
            params: ["name": name, "arguments": arguments],
            endpoint: endpoint,
            tokenOverride: tokenOverride
        )
        if let isError = res["isError"] as? Bool, isError {
            let msg = Self.extractToolText(from: res)
            throw CloudDocsError.apiError(msg.isEmpty ? "腾讯文档工具 \(name) 调用失败" : msg)
        }
        return res
    }

    private func sendRPC(
        method: String,
        params: [String: Any],
        endpoint: String,
        tokenOverride: String?
    ) async throws -> [String: Any] {
        let cleanEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: cleanEndpoint.isEmpty ? CloudDocsConfiguration.defaultTencentMCPEndpoint : cleanEndpoint) else {
            throw CloudDocsError.apiError("腾讯文档 MCP 地址无效：\(endpoint)")
        }
        let rawToken = (tokenOverride ?? loadSecret(CloudDocsConfiguration.tencentDocsTokenKeychainAccount) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bearerToken = rawToken.lowercased().hasPrefix("bearer ")
            ? String(rawToken.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            : rawToken
        guard !bearerToken.isEmpty else {
            throw CloudDocsError.missingCredentials("请先在「备战与 AI → 腾讯文档」填入从 docs.qq.com 开放平台获取的 API Token")
        }

        let id = nextRequestID
        nextRequestID += 1
        var request = URLRequest(url: url, timeoutInterval: 25)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        if let sessionID, !sessionID.isEmpty {
            request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        }
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await httpTransport.send(request)
        if let sid = response.value(forHTTPHeaderField: "Mcp-Session-Id"), !sid.isEmpty {
            sessionID = sid
        }
        if response.statusCode == 401 || response.statusCode == 403 {
            throw CloudDocsError.missingCredentials("腾讯文档 Token 鉴权失败（HTTP \(response.statusCode)），请在 docs.qq.com 开放平台重新获取并保存 Token")
        }
        guard (200...299).contains(response.statusCode) else {
            let snippet = String(decoding: data.prefix(200), as: UTF8.self)
            throw CloudDocsError.apiError("腾讯文档 MCP 返回 HTTP \(response.statusCode)：\(snippet)")
        }

        let envelope = try Self.decodeMCPEnvelope(from: data)
        if let err = envelope["error"] as? [String: Any] {
            let code = err["code"] as? Int ?? 0
            let msg = err["message"] as? String ?? "未知错误"
            throw Self.mapTencentErrorCode(code, message: msg)
        }
        guard let result = envelope["result"] as? [String: Any] else {
            throw CloudDocsError.apiError("腾讯文档 MCP 响应缺少 result 字段")
        }
        return result
    }

    public nonisolated static func decodeMCPEnvelope(from data: Data) throws -> [String: Any] {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        // Streamable HTTP SSE format: `event: message\ndata: {...}\n\n`
        let raw = String(decoding: data, as: UTF8.self)
        var lastJSON: [String: Any]?
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("data:") else { continue }
            let jsonPart = trimmed.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !jsonPart.isEmpty, jsonPart != "[DONE]",
                  let d = jsonPart.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
            lastJSON = obj
        }
        if let lastJSON { return lastJSON }
        throw CloudDocsError.apiError("无法解析腾讯文档 MCP 响应：\(raw.prefix(180))")
    }

    private nonisolated static func extractToolText(from result: [String: Any]) -> String {
        if let content = result["content"] as? [[String: Any]] {
            let texts = content.compactMap { block -> String? in
                guard let text = block["text"] as? String, !text.isEmpty else { return nil }
                return text
            }
            if !texts.isEmpty { return texts.joined(separator: "\n") }
        }
        if let text = result["text"] as? String { return text }
        return ""
    }

    private nonisolated static func parseRemoteItems(from text: String) -> [TencentDocRemoteItem] {
        guard let data = text.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }
        var rawItems: [[String: Any]] = []
        if let arr = parsed as? [[String: Any]] {
            rawItems = arr
        } else if let obj = parsed as? [String: Any] {
            let nested = (obj["data"] as? [String: Any]) ?? obj
            rawItems = (nested["items"] as? [[String: Any]])
                ?? (nested["nodes"] as? [[String: Any]])
                ?? (nested["files"] as? [[String: Any]])
                ?? (nested["list"] as? [[String: Any]])
                ?? []
        }
        return rawItems.compactMap { item in
            let id = (item["file_id"] as? String)
                ?? (item["node_id"] as? String)
                ?? (item["id"] as? String)
                ?? ""
            guard !id.isEmpty else { return nil }
            let title = (item["title"] as? String)
                ?? (item["name"] as? String)
                ?? id
            let typeStr = ((item["type"] as? String) ?? (item["node_type"] as? String) ?? "").lowercased()
            let isFolder = (item["is_folder"] as? Bool) ?? (typeStr == "folder" || typeStr == "dir")
            let url = (item["url"] as? String)
                ?? (isFolder ? "https://docs.qq.com/folder/\(id)" : "https://docs.qq.com/doc/\(id)")
            let mod = item["modify_time"].map { "\($0)" }
                ?? item["updated_at"].map { "\($0)" }
                ?? ""
            return TencentDocRemoteItem(fileID: id, title: title, isFolder: isFolder, url: url, modifiedText: mod)
        }
    }

    private nonisolated static func mapTencentErrorCode(_ code: Int, message: String?) -> CloudDocsError {
        if code == 400006 {
            return .missingCredentials("腾讯文档 Token 鉴权失败（400006），请在 docs.qq.com 开放平台重新获取 Token")
        }
        if code == 400007 {
            return .apiError("腾讯文档 API 权限或每日调用额度不足（400007）：\(message ?? "")")
        }
        return .apiError("腾讯文档接口错误（\(code)）：\(message ?? "未知错误")")
    }

    private nonisolated static func inferTitle(from text: String) -> String? {
        for line in text.components(separatedBy: .newlines).prefix(6) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            return String(trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "# ")).prefix(80))
        }
        return nil
    }
}
