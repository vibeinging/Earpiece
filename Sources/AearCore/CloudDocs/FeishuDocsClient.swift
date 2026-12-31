import CryptoKit
import Foundation
#if canImport(Network)
import Network
#endif
#if canImport(AppKit)
import AppKit
#endif

public protocol CLICommandRunning: Sendable {
    func run(executable: String, arguments: [String], timeoutSeconds: TimeInterval) async throws -> (exitCode: Int32, stdout: String, stderr: String)
}

public struct ProcessCLIRunner: CLICommandRunning {
    public init() {}

    public func run(
        executable: String,
        arguments: [String],
        timeoutSeconds: TimeInterval = 30
    ) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executable)
                proc.arguments = arguments
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                var env = ProcessInfo.processInfo.environment
                let extraPath = "/opt/homebrew/bin:/usr/local/bin:\((NSHomeDirectory() as NSString).appendingPathComponent(".local/bin"))"
                env["PATH"] = extraPath + ":" + (env["PATH"] ?? "/usr/bin:/bin")
                proc.environment = env

                do {
                    try proc.run()
                } catch {
                    continuation.resume(throwing: CloudDocsError.commandFailed("启动命令失败：\(error.localizedDescription)"))
                    return
                }

                let deadline = DispatchTime.now() + timeoutSeconds
                let group = DispatchGroup()
                var outData = Data()
                var errData = Data()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }

                let waitDone = DispatchSemaphore(value: 0)
                DispatchQueue.global(qos: .utility).async {
                    proc.waitUntilExit()
                    waitDone.signal()
                }
                if waitDone.wait(timeout: deadline) == .timedOut {
                    proc.terminate()
                    continuation.resume(throwing: CloudDocsError.commandFailed("飞书 CLI 调用超时（>\(Int(timeoutSeconds))s）"))
                    return
                }
                _ = group.wait(timeout: .now() + 2)
                let stdout = String(decoding: outData, as: UTF8.self)
                let stderr = String(decoding: errData, as: UTF8.self)
                continuation.resume(returning: (proc.terminationStatus, stdout, stderr))
            }
        }
    }
}

public struct FeishuOAuthToken: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAtMS: Int64
    public var userName: String

    public init(accessToken: String, refreshToken: String = "", expiresAtMS: Int64 = 0, userName: String = "") {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAtMS = expiresAtMS
        self.userName = userName
    }
}

public struct LarkCLIStatus: Equatable, Sendable {
    public var available: Bool
    public var executablePath: String?
    public var userAvailable: Bool
    public var botAvailable: Bool
    public var userName: String?
    public var appID: String?

    public init(
        available: Bool = false,
        executablePath: String? = nil,
        userAvailable: Bool = false,
        botAvailable: Bool = false,
        userName: String? = nil,
        appID: String? = nil
    ) {
        self.available = available
        self.executablePath = executablePath
        self.userAvailable = userAvailable
        self.botAvailable = botAvailable
        self.userName = userName
        self.appID = appID
    }
}

public struct FeishuRemoteSpace: Equatable, Sendable, Identifiable {
    public var id: String { spaceID }
    public var spaceID: String
    public var name: String
    public var description: String

    public init(spaceID: String, name: String, description: String = "") {
        self.spaceID = spaceID
        self.name = name
        self.description = description
    }
}

public struct FeishuRemoteDocItem: Equatable, Sendable, Identifiable {
    public var id: String { token }
    public var token: String
    public var objType: String
    public var title: String
    public var url: String
    public var modifiedText: String

    public init(token: String, objType: String, title: String, url: String, modifiedText: String = "") {
        self.token = token
        self.objType = objType
        self.title = title
        self.url = url
        self.modifiedText = modifiedText
    }
}

public struct FeishuFetchedDocument: Equatable, Sendable {
    public var docID: String
    public var title: String
    public var sourceURL: String
    public var markdown: String
    public var modifiedText: String

    public init(docID: String, title: String, sourceURL: String, markdown: String, modifiedText: String = "") {
        self.docID = docID
        self.title = title
        self.sourceURL = sourceURL
        self.markdown = markdown
        self.modifiedText = modifiedText
    }
}

/// Dual-transport Feishu/Lark cloud document reader:
/// 1) Zero-config local `lark-cli` reuse when installed and authenticated on the Mac;
/// 2) Built-in pure-Swift Feishu OpenAPI v1/v2 + OAuth 2.0 PKCE loopback login (no CLI required).
public actor FeishuDocsClient {
    private let httpTransport: LLMHTTPTransport
    private let cliRunner: CLICommandRunning
    private let cliPathResolver: @Sendable () -> String?
    private let loadSecret: @Sendable (String) -> String?
    private let saveSecret: @Sendable (String, String) -> Void
    private var cachedCLIStatus: LarkCLIStatus?

    public init(
        httpTransport: LLMHTTPTransport = URLSessionLLMTransport(),
        cliRunner: CLICommandRunning = ProcessCLIRunner(),
        cliPathResolver: @escaping @Sendable () -> String? = { FeishuDocsClient.findLocalLarkCLI() },
        loadSecret: @escaping @Sendable (String) -> String? = { KeychainSecret.load(account: $0) },
        saveSecret: @escaping @Sendable (String, String) -> Void = { value, account in
            _ = KeychainSecret.save(value, account: account)
        }
    ) {
        self.httpTransport = httpTransport
        self.cliRunner = cliRunner
        self.cliPathResolver = cliPathResolver
        self.loadSecret = loadSecret
        self.saveSecret = saveSecret
    }

    public nonisolated static func findLocalLarkCLI() -> String? {
        let home = NSHomeDirectory() as NSString
        var candidates = [
            "/opt/homebrew/bin/lark-cli",
            "/usr/local/bin/lark-cli",
            home.appendingPathComponent(".local/bin/lark-cli"),
        ]
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = (String(dir) as NSString).appendingPathComponent("lark-cli")
                if !candidates.contains(candidate) { candidates.append(candidate) }
            }
        }
        let fm = FileManager.default
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    public func probeLarkCLI(forceRefresh: Bool = false) async -> LarkCLIStatus {
        if !forceRefresh, let cachedCLIStatus { return cachedCLIStatus }
        guard let exe = cliPathResolver() else {
            let status = LarkCLIStatus(available: false)
            cachedCLIStatus = status
            return status
        }
        do {
            let res = try await cliRunner.run(executable: exe, arguments: ["auth", "status"], timeoutSeconds: 8)
            guard res.exitCode == 0,
                  let data = Self.extractJSONData(from: res.stdout),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                let status = LarkCLIStatus(available: false, executablePath: exe)
                cachedCLIStatus = status
                return status
            }
            let identities = obj["identities"] as? [String: Any]
            let userObj = identities?["user"] as? [String: Any]
            let botObj = identities?["bot"] as? [String: Any]
            let userAvailable = (userObj?["available"] as? Bool) ?? false
            let botAvailable = (botObj?["available"] as? Bool) ?? false
            let userName = userObj?["userName"] as? String
            let appID = obj["appId"] as? String
            let status = LarkCLIStatus(
                available: userAvailable || botAvailable,
                executablePath: exe,
                userAvailable: userAvailable,
                botAvailable: botAvailable,
                userName: userName,
                appID: appID
            )
            cachedCLIStatus = status
            return status
        } catch {
            let status = LarkCLIStatus(available: false, executablePath: exe)
            cachedCLIStatus = status
            return status
        }
    }

    // MARK: - Unified Operations (auto-selects local lark-cli vs native OpenAPI)

    public func fetchDocument(link: ParsedCloudDocLink, config: CloudDocsConfiguration) async throws -> FeishuFetchedDocument {
        if config.preferLocalLarkCLI {
            let cli = await probeLarkCLI()
            if cli.available, let exe = cli.executablePath {
                return try await fetchViaCLI(exe: exe, identity: cli.userAvailable ? "user" : "auto", link: link)
            }
        }
        return try await fetchViaOpenAPI(link: link, config: config)
    }

    public func listWikiSpaces(config: CloudDocsConfiguration) async throws -> [FeishuRemoteSpace] {
        if config.preferLocalLarkCLI {
            let cli = await probeLarkCLI()
            if cli.available, let exe = cli.executablePath {
                let args = ["wiki", "+space-list", "--as", cli.userAvailable ? "user" : "auto", "--format", "json"]
                let res = try await cliRunner.run(executable: exe, arguments: args, timeoutSeconds: 20)
                if res.exitCode == 0, let data = Self.extractJSONData(from: res.stdout) {
                    return Self.parseWikiSpaces(from: data)
                }
            }
        }
        let token = try await resolveOpenAPIToken(config: config)
        let data = try await openAPIGet(
            path: "/open-apis/wiki/v2/spaces?page_size=50",
            token: token,
            brand: config.feishuBrand
        )
        return Self.parseWikiSpaces(from: data)
    }

    public func listWikiNodes(spaceID: String, config: CloudDocsConfiguration, limit: Int = 50) async throws -> [FeishuRemoteDocItem] {
        if config.preferLocalLarkCLI {
            let cli = await probeLarkCLI()
            if cli.available, let exe = cli.executablePath {
                let args = ["wiki", "+node-list", "--space-id", spaceID, "--as", cli.userAvailable ? "user" : "auto", "--format", "json"]
                let res = try await cliRunner.run(executable: exe, arguments: args, timeoutSeconds: 25)
                if res.exitCode == 0, let data = Self.extractJSONData(from: res.stdout) {
                    return Array(Self.parseWikiNodes(from: data, brand: config.feishuBrand).prefix(limit))
                }
            }
        }
        let token = try await resolveOpenAPIToken(config: config)
        var collected: [FeishuRemoteDocItem] = []
        var pageToken: String? = nil
        while collected.count < limit {
            var path = "/open-apis/wiki/v2/spaces/\(spaceID)/nodes?page_size=50"
            if let pageToken, !pageToken.isEmpty {
                path += "&page_token=\(pageToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? pageToken)"
            }
            let data = try await openAPIGet(path: path, token: token, brand: config.feishuBrand)
            let batch = Self.parseWikiNodes(from: data, brand: config.feishuBrand)
            collected.append(contentsOf: batch)
            let (hasMore, nextToken) = Self.parsePagination(from: data)
            if !hasMore || nextToken == nil { break }
            pageToken = nextToken
        }
        return Array(collected.prefix(limit))
    }

    public func listDriveFolder(folderToken: String, config: CloudDocsConfiguration, limit: Int = 50) async throws -> [FeishuRemoteDocItem] {
        if config.preferLocalLarkCLI {
            let cli = await probeLarkCLI()
            if cli.available, let exe = cli.executablePath {
                let params = #"{"folder_token":"\#(folderToken)","page_size":50}"#
                let args = ["api", "GET", "/open-apis/drive/v1/files", "--as", cli.userAvailable ? "user" : "auto", "--params", params]
                let res = try await cliRunner.run(executable: exe, arguments: args, timeoutSeconds: 20)
                if res.exitCode == 0, let data = Self.extractJSONData(from: res.stdout) {
                    return Array(Self.parseDriveFiles(from: data, brand: config.feishuBrand).prefix(limit))
                }
            }
        }
        let token = try await resolveOpenAPIToken(config: config)
        let encoded = folderToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? folderToken
        let data = try await openAPIGet(
            path: "/open-apis/drive/v1/files?folder_token=\(encoded)&page_size=\(min(limit, 50))",
            token: token,
            brand: config.feishuBrand
        )
        return Array(Self.parseDriveFiles(from: data, brand: config.feishuBrand).prefix(limit))
    }

    public func searchDocs(query: String, config: CloudDocsConfiguration, limit: Int = 10) async throws -> [FeishuRemoteDocItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if config.preferLocalLarkCLI {
            let cli = await probeLarkCLI()
            if cli.available, let exe = cli.executablePath {
                let args = ["drive", "+search", "--query", trimmed, "--as", cli.userAvailable ? "user" : "auto", "--format", "json"]
                let res = try await cliRunner.run(executable: exe, arguments: args, timeoutSeconds: 20)
                if res.exitCode == 0, let data = Self.extractJSONData(from: res.stdout) {
                    return Array(Self.parseSearchHits(from: data, brand: config.feishuBrand).prefix(limit))
                }
            }
        }
        let token = try await resolveOpenAPIToken(config: config)
        let payload: [String: Any] = [
            "search_key": trimmed,
            "count": min(max(1, limit), 20),
            "offset": 0,
            "docs_types": ["docx", "doc", "sheet", "wiki"],
        ]
        let data = try await openAPIPost(
            path: "/open-apis/suite/docs-api/search/object",
            token: token,
            brand: config.feishuBrand,
            jsonBody: payload
        )
        return Array(Self.parseSearchHits(from: data, brand: config.feishuBrand).prefix(limit))
    }

    // MARK: - Browser OAuth 2.0 PKCE Login

    #if canImport(Network) && canImport(AppKit)
    public func authorizeInBrowser(appID: String, appSecret: String, brand: String = "feishu") async throws -> FeishuOAuthToken {
        let cleanID = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSecret = appSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty, !cleanSecret.isEmpty else {
            throw CloudDocsError.missingCredentials("请先填写飞书应用的 App ID 和 App Secret")
        }

        let state = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let verifier = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let challengeData = Data(SHA256.hash(data: Data(verifier.utf8)))
        let challenge = challengeData.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        let redirectURI = "http://127.0.0.1:24682/feishu/oauth/callback"
        let authHost = brand == "lark" ? "https://accounts.larksuite.com" : "https://accounts.feishu.cn"
        let scope = "drive:drive:readonly docx:document:readonly wiki:wiki:readonly sheets:spreadsheet:readonly offline_access"
        var comps = URLComponents(string: "\(authHost)/open-apis/authen/v1/authorize")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: cleanID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        guard let authURL = comps.url else {
            throw CloudDocsError.apiError("无法构造飞书授权地址")
        }

        let code = try await waitForOAuthCallback(port: 24682, expectedState: state, openURL: authURL)
        let token = try await exchangeOAuthCode(
            code: code,
            verifier: verifier,
            redirectURI: redirectURI,
            appID: cleanID,
            appSecret: cleanSecret,
            brand: brand
        )
        if let encoded = try? JSONEncoder().encode(token), let text = String(data: encoded, encoding: .utf8) {
            saveSecret(text, CloudDocsConfiguration.feishuOAuthTokenKeychainAccount)
        }
        saveSecret(cleanSecret, CloudDocsConfiguration.feishuAppSecretKeychainAccount)
        return token
    }

    private func waitForOAuthCallback(port: UInt16, expectedState: String, openURL: URL) async throws -> String {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw CloudDocsError.apiError("无效的本地 OAuth 回调端口")
        }
        let listener = try NWListener(using: params, on: nwPort)

        return try await withCheckedThrowingContinuation { continuation in
            let queue = DispatchQueue(label: "com.four.earpiece.feishu-oauth")
            final class CallbackGate: @unchecked Sendable {
                private let lock = NSLock()
                private var finished = false
                private let listener: NWListener
                private let continuation: CheckedContinuation<String, Error>
                init(listener: NWListener, continuation: CheckedContinuation<String, Error>) {
                    self.listener = listener
                    self.continuation = continuation
                }
                func finish(_ result: Result<String, Error>) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !finished else { return }
                    finished = true
                    listener.cancel()
                    continuation.resume(with: result)
                }
            }
            let gate = CallbackGate(listener: listener, continuation: continuation)

            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    DispatchQueue.main.async {
                        NSWorkspace.shared.open(openURL)
                    }
                case .failed(let err):
                    gate.finish(.failure(CloudDocsError.apiError("启动本地 OAuth 回调监听失败：\(err.localizedDescription)")))
                default:
                    break
                }
            }

            listener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                    guard let data, let req = String(data: data, encoding: .utf8),
                          let firstLine = req.components(separatedBy: "\r\n").first else {
                        conn.cancel()
                        return
                    }
                    let parts = firstLine.split(separator: " ")
                    guard parts.count >= 2,
                          let url = URL(string: "http://127.0.0.1\(parts[1])"),
                          url.path == "/feishu/oauth/callback",
                          let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
                        let notFound = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        conn.send(content: Data(notFound.utf8), completion: .contentProcessed { _ in conn.cancel() })
                        return
                    }
                    let stateVal = items.first(where: { $0.name == "state" })?.value
                    let codeVal = items.first(where: { $0.name == "code" })?.value
                    let ok = stateVal == expectedState && (codeVal?.isEmpty == false)
                    let html = ok
                        ? "<html><meta charset='utf-8'><body style='font-family:-apple-system;padding:40px;text-align:center'><h2>✅ 耳返飞书授权成功</h2><p>可以关闭此页面，回到耳返继续使用。</p></body></html>"
                        : "<html><meta charset='utf-8'><body style='font-family:-apple-system;padding:40px;text-align:center'><h2>❌ 飞书授权未完成</h2><p>请回到耳返重试。</p></body></html>"
                    let body = Data(html.utf8)
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                    conn.send(content: Data(resp.utf8) + body, completion: .contentProcessed { _ in conn.cancel() })
                    if ok, let codeVal {
                        gate.finish(.success(codeVal))
                    } else {
                        gate.finish(.failure(CloudDocsError.oauthCancelled))
                    }
                }
            }

            listener.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 300) {
                gate.finish(.failure(CloudDocsError.oauthCancelled))
            }
        }
    }
    #endif

    // MARK: - Private CLI Helpers

    private func fetchViaCLI(exe: String, identity: String, link: ParsedCloudDocLink) async throws -> FeishuFetchedDocument {
        if link.kind == .spreadsheet {
            return try await fetchSheetViaCLI(exe: exe, identity: identity, link: link)
        }
        let target = link.rawURL.isEmpty ? link.tokenOrID : link.rawURL
        let args = ["docs", "+fetch", "--doc", target, "--doc-format", "markdown", "--as", identity]
        let res = try await cliRunner.run(executable: exe, arguments: args, timeoutSeconds: 30)
        guard res.exitCode == 0 else {
            let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw CloudDocsError.commandFailed("飞书 CLI 拉取失败：\(err.isEmpty ? res.stdout.prefix(200) : Substring(err.prefix(200)))")
        }
        let rawOut = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if let jsonData = Self.extractJSONData(from: rawOut),
           let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {
            let dataObj = (obj["data"] as? [String: Any]) ?? obj
            let title = (dataObj["title"] as? String)
                ?? (obj["title"] as? String)
                ?? Self.inferMarkdownTitle(from: (dataObj["content"] as? String) ?? (dataObj["markdown"] as? String) ?? "")
                ?? link.tokenOrID
            let content = (dataObj["content"] as? String)
                ?? (dataObj["markdown"] as? String)
                ?? (obj["content"] as? String)
                ?? rawOut
            let mod = (dataObj["revision_id"].map { "\($0)" }) ?? (dataObj["obj_edit_time"].map { "\($0)" }) ?? ""
            return FeishuFetchedDocument(
                docID: link.tokenOrID,
                title: title,
                sourceURL: link.rawURL,
                markdown: content.trimmingCharacters(in: .whitespacesAndNewlines),
                modifiedText: mod
            )
        }
        let title = Self.inferMarkdownTitle(from: rawOut) ?? link.tokenOrID
        return FeishuFetchedDocument(
            docID: link.tokenOrID,
            title: title,
            sourceURL: link.rawURL,
            markdown: rawOut
        )
    }

    private func fetchSheetViaCLI(exe: String, identity: String, link: ParsedCloudDocLink) async throws -> FeishuFetchedDocument {
        let metaRes = try await cliRunner.run(
            executable: exe,
            arguments: ["api", "GET", "/open-apis/sheets/v3/spreadsheets/\(link.tokenOrID)/sheets/query", "--as", identity],
            timeoutSeconds: 20
        )
        guard metaRes.exitCode == 0, let metaData = Self.extractJSONData(from: metaRes.stdout) else {
            throw CloudDocsError.commandFailed("飞书表格读取失败：\(metaRes.stderr.prefix(160))")
        }
        let sheets = Self.parseSheetMetas(from: metaData)
        var sections: [String] = []
        for sheet in sheets.prefix(6) {
            let valRes = try await cliRunner.run(
                executable: exe,
                arguments: ["api", "GET", "/open-apis/sheets/v2/spreadsheets/\(link.tokenOrID)/values/\(sheet.sheetID)", "--as", identity],
                timeoutSeconds: 20
            )
            if valRes.exitCode == 0, let valData = Self.extractJSONData(from: valRes.stdout) {
                let table = Self.renderSheetValuesAsMarkdown(title: sheet.title, data: valData)
                if !table.isEmpty { sections.append(table) }
            }
        }
        let body = sections.isEmpty ? "（空表格或无可读单元格）" : sections.joined(separator: "\n\n")
        return FeishuFetchedDocument(
            docID: link.tokenOrID,
            title: sheets.first?.title ?? link.tokenOrID,
            sourceURL: link.rawURL,
            markdown: body
        )
    }

    // MARK: - Private Native OpenAPI Helpers

    private func baseHost(for brand: String) -> String {
        brand == "lark" ? "https://open.larksuite.com" : "https://open.feishu.cn"
    }

    private func exchangeOAuthCode(
        code: String, verifier: String, redirectURI: String,
        appID: String, appSecret: String, brand: String
    ) async throws -> FeishuOAuthToken {
        let url = URL(string: "\(baseHost(for: brand))/open-apis/authen/v2/oauth/token")!
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "grant_type": "authorization_code",
            "client_id": appID,
            "client_secret": appSecret,
            "code": code,
            "redirect_uri": redirectURI,
            "code_verifier": verifier,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await httpTransport.send(req)
        guard (200...299).contains(resp.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = obj["access_token"] as? String, !accessToken.isEmpty else {
            let snippet = String(decoding: data.prefix(200), as: UTF8.self)
            throw CloudDocsError.apiError("飞书 OAuth 换取 Token 失败：\(snippet)")
        }
        let refreshToken = (obj["refresh_token"] as? String) ?? ""
        let expiresIn = (obj["expires_in"] as? Int64) ?? Int64((obj["expires_in"] as? Int) ?? 7200)
        return FeishuOAuthToken(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAtMS: DayTime.nowMS() + expiresIn * 1000
        )
    }

    private func resolveOpenAPIToken(config: CloudDocsConfiguration) async throws -> String {
        let appID = config.feishuAppID.trimmingCharacters(in: .whitespacesAndNewlines)
        let appSecret = (loadSecret(CloudDocsConfiguration.feishuAppSecretKeychainAccount) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if let rawStored = loadSecret(CloudDocsConfiguration.feishuOAuthTokenKeychainAccount)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !rawStored.isEmpty {
            if let data = rawStored.data(using: .utf8),
               let token = try? JSONDecoder().decode(FeishuOAuthToken.self, from: data) {
                let now = DayTime.nowMS()
                if token.expiresAtMS == 0 || token.expiresAtMS > now + 120_000 {
                    return token.accessToken
                }
                if !token.refreshToken.isEmpty, !appID.isEmpty, !appSecret.isEmpty {
                    let refreshed = try await refreshOAuthToken(
                        refreshToken: token.refreshToken,
                        appID: appID,
                        appSecret: appSecret,
                        brand: config.feishuBrand
                    )
                    if let encoded = try? JSONEncoder().encode(refreshed),
                       let text = String(data: encoded, encoding: .utf8) {
                        saveSecret(text, CloudDocsConfiguration.feishuOAuthTokenKeychainAccount)
                    }
                    return refreshed.accessToken
                }
                return token.accessToken
            }
            // Plain user_access_token pasted directly by the user.
            return rawStored.replacingOccurrences(of: "Bearer ", with: "")
        }

        if !appID.isEmpty, !appSecret.isEmpty {
            let url = URL(string: "\(baseHost(for: config.feishuBrand))/open-apis/auth/v3/tenant_access_token/internal")!
            var req = URLRequest(url: url, timeoutInterval: 20)
            req.httpMethod = "POST"
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["app_id": appID, "app_secret": appSecret])
            let (data, resp) = try await httpTransport.send(req)
            guard (200...299).contains(resp.statusCode),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tenantToken = obj["tenant_access_token"] as? String, !tenantToken.isEmpty else {
                let snippet = String(decoding: data.prefix(200), as: UTF8.self)
                throw CloudDocsError.apiError("获取飞书 tenant_access_token 失败：\(snippet)")
            }
            return tenantToken
        }

        throw CloudDocsError.missingCredentials("未检测到已登录的本机 lark-cli，且尚未配置飞书应用凭证或 OAuth 授权。请在「备战与 AI → 飞书文档」中完成授权。")
    }

    private func refreshOAuthToken(
        refreshToken: String, appID: String, appSecret: String, brand: String
    ) async throws -> FeishuOAuthToken {
        let url = URL(string: "\(baseHost(for: brand))/open-apis/authen/v2/oauth/token")!
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token",
            "client_id": appID,
            "client_secret": appSecret,
            "refresh_token": refreshToken,
        ])
        let (data, resp) = try await httpTransport.send(req)
        guard (200...299).contains(resp.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = obj["access_token"] as? String, !accessToken.isEmpty else {
            throw CloudDocsError.missingCredentials("飞书 OAuth 刷新失败，请重新点击「飞书扫码授权」")
        }
        let nextRefresh = (obj["refresh_token"] as? String) ?? refreshToken
        let expiresIn = (obj["expires_in"] as? Int64) ?? Int64((obj["expires_in"] as? Int) ?? 7200)
        return FeishuOAuthToken(
            accessToken: accessToken,
            refreshToken: nextRefresh,
            expiresAtMS: DayTime.nowMS() + expiresIn * 1000
        )
    }

    private func openAPIGet(path: String, token: String, brand: String) async throws -> Data {
        guard let url = URL(string: baseHost(for: brand) + path) else {
            throw CloudDocsError.apiError("无效的飞书接口地址：\(path)")
        }
        var req = URLRequest(url: url, timeoutInterval: 25)
        req.httpMethod = "GET"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await httpTransport.send(req)
        guard (200...299).contains(resp.statusCode) else {
            let snippet = String(decoding: data.prefix(200), as: UTF8.self)
            throw CloudDocsError.apiError("飞书接口 HTTP \(resp.statusCode)：\(snippet)")
        }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let code = obj["code"] as? Int, code != 0 {
            let msg = (obj["msg"] as? String) ?? "未知错误"
            throw CloudDocsError.apiError("飞书接口错误(\(code))：\(msg)")
        }
        return data
    }

    private func openAPIPost(path: String, token: String, brand: String, jsonBody: [String: Any]) async throws -> Data {
        guard let url = URL(string: baseHost(for: brand) + path) else {
            throw CloudDocsError.apiError("无效的飞书接口地址：\(path)")
        }
        var req = URLRequest(url: url, timeoutInterval: 25)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        let (data, resp) = try await httpTransport.send(req)
        guard (200...299).contains(resp.statusCode) else {
            let snippet = String(decoding: data.prefix(200), as: UTF8.self)
            throw CloudDocsError.apiError("飞书接口 HTTP \(resp.statusCode)：\(snippet)")
        }
        return data
    }

    private func fetchViaOpenAPI(link: ParsedCloudDocLink, config: CloudDocsConfiguration) async throws -> FeishuFetchedDocument {
        let token = try await resolveOpenAPIToken(config: config)
        var targetToken = link.tokenOrID
        var targetKind = link.kind
        var resolvedTitle = ""
        var modifiedText = ""

        if link.kind == .wiki {
            let encoded = link.tokenOrID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? link.tokenOrID
            let nodeData = try await openAPIGet(
                path: "/open-apis/wiki/v2/spaces/get_node?token=\(encoded)",
                token: token,
                brand: config.feishuBrand
            )
            if let obj = try? JSONSerialization.jsonObject(with: nodeData) as? [String: Any],
               let dataObj = obj["data"] as? [String: Any],
               let node = dataObj["node"] as? [String: Any] {
                if let objToken = node["obj_token"] as? String, !objToken.isEmpty {
                    targetToken = objToken
                }
                if let objType = node["obj_type"] as? String {
                    targetKind = (objType == "sheet") ? .spreadsheet : .document
                }
                resolvedTitle = (node["title"] as? String) ?? ""
                if let editTime = node["obj_edit_time"] {
                    modifiedText = "\(editTime)"
                }
            }
        }

        if targetKind == .spreadsheet {
            let metaData = try await openAPIGet(
                path: "/open-apis/sheets/v3/spreadsheets/\(targetToken)/sheets/query",
                token: token,
                brand: config.feishuBrand
            )
            let sheets = Self.parseSheetMetas(from: metaData)
            var sections: [String] = []
            for sheet in sheets.prefix(6) {
                let valData = try await openAPIGet(
                    path: "/open-apis/sheets/v2/spreadsheets/\(targetToken)/values/\(sheet.sheetID)",
                    token: token,
                    brand: config.feishuBrand
                )
                let table = Self.renderSheetValuesAsMarkdown(title: sheet.title, data: valData)
                if !table.isEmpty { sections.append(table) }
            }
            let title = resolvedTitle.isEmpty ? (sheets.first?.title ?? targetToken) : resolvedTitle
            return FeishuFetchedDocument(
                docID: link.tokenOrID,
                title: title,
                sourceURL: link.rawURL,
                markdown: sections.isEmpty ? "（空表格）" : sections.joined(separator: "\n\n"),
                modifiedText: modifiedText
            )
        }

        // Fetch docx blocks with pagination
        var allBlocks: [[String: Any]] = []
        var pageToken: String? = nil
        for _ in 0..<10 {
            var path = "/open-apis/docx/v1/documents/\(targetToken)/blocks?page_size=500"
            if let pageToken, !pageToken.isEmpty {
                path += "&page_token=\(pageToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? pageToken)"
            }
            let blockData = try await openAPIGet(path: path, token: token, brand: config.feishuBrand)
            if let obj = try? JSONSerialization.jsonObject(with: blockData) as? [String: Any],
               let dataObj = obj["data"] as? [String: Any],
               let items = dataObj["items"] as? [[String: Any]] {
                allBlocks.append(contentsOf: items)
            }
            let (hasMore, next) = Self.parsePagination(from: blockData)
            if !hasMore || next == nil { break }
            pageToken = next
        }

        let (blockTitle, rendered) = Self.renderDocxBlocksAsMarkdown(allBlocks)
        var markdown = rendered
        if markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let rawData = try await openAPIGet(
                path: "/open-apis/docx/v1/documents/\(targetToken)/raw_content",
                token: token,
                brand: config.feishuBrand
            )
            if let obj = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
               let dataObj = obj["data"] as? [String: Any],
               let content = dataObj["content"] as? String {
                markdown = content
            }
        }
        let finalTitle = !resolvedTitle.isEmpty ? resolvedTitle : (!blockTitle.isEmpty ? blockTitle : targetToken)
        return FeishuFetchedDocument(
            docID: link.tokenOrID,
            title: finalTitle,
            sourceURL: link.rawURL,
            markdown: markdown.trimmingCharacters(in: .whitespacesAndNewlines),
            modifiedText: modifiedText
        )
    }

    // MARK: - Deterministic Parsers & Markdown Renderers (Testable)

    public nonisolated static func renderDocxBlocksAsMarkdown(_ blocks: [[String: Any]]) -> (title: String, markdown: String) {
        var pageTitle = ""
        var lines: [String] = []
        for block in blocks {
            let type = block["block_type"] as? Int ?? 0
            switch type {
            case 1: // page
                let text = extractElementsText(from: block["page"] as? [String: Any])
                if !text.isEmpty { pageTitle = text }
            case 2: // paragraph
                let text = extractElementsText(from: block["text"] as? [String: Any])
                if !text.isEmpty { lines.append(text) }
            case 3...8: // heading1..heading6
                let level = type - 2
                let key = "heading\(level)"
                let text = extractElementsText(from: block[key] as? [String: Any])
                if !text.isEmpty {
                    lines.append("\(String(repeating: "#", count: level)) \(text)")
                }
            case 9...11: // heading7..heading9
                let level = type - 2
                let key = "heading\(level)"
                let text = extractElementsText(from: block[key] as? [String: Any])
                if !text.isEmpty { lines.append("###### \(text)") }
            case 12: // bullet
                let text = extractElementsText(from: block["bullet"] as? [String: Any])
                if !text.isEmpty { lines.append("- \(text)") }
            case 13: // ordered
                let text = extractElementsText(from: block["ordered"] as? [String: Any])
                if !text.isEmpty { lines.append("1. \(text)") }
            case 14: // code
                let text = extractElementsText(from: block["code"] as? [String: Any])
                if !text.isEmpty { lines.append("```\n\(text)\n```") }
            case 15: // quote
                let text = extractElementsText(from: block["quote"] as? [String: Any])
                if !text.isEmpty { lines.append("> \(text)") }
            case 17: // todo
                let todoObj = block["todo"] as? [String: Any]
                let done = (todoObj?["style"] as? [String: Any])?["done"] as? Bool ?? false
                let text = extractElementsText(from: todoObj)
                if !text.isEmpty { lines.append("- [\(done ? "x" : " ")] \(text)") }
            case 19: // callout
                let text = extractElementsText(from: block["callout"] as? [String: Any])
                if !text.isEmpty { lines.append("> \(text)") }
            default:
                break
            }
        }
        return (pageTitle, lines.joined(separator: "\n\n"))
    }

    private nonisolated static func extractElementsText(from container: [String: Any]?) -> String {
        guard let elements = container?["elements"] as? [[String: Any]] else { return "" }
        var out = ""
        for el in elements {
            if let run = el["text_run"] as? [String: Any], let content = run["content"] as? String {
                out += content
            } else if let doc = el["mention_doc"] as? [String: Any], let title = doc["title"] as? String {
                out += title
            } else if let eq = el["equation"] as? [String: Any], let content = eq["content"] as? String {
                out += content
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func parseSheetMetas(from data: Data) -> [(sheetID: String, title: String)] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = obj["data"] as? [String: Any],
              let sheets = dataObj["sheets"] as? [[String: Any]] else { return [] }
        return sheets.compactMap { s in
            guard let id = s["sheet_id"] as? String, !id.isEmpty else { return nil }
            let title = (s["title"] as? String) ?? id
            return (id, title)
        }
    }

    private nonisolated static func renderSheetValuesAsMarkdown(title: String, data: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = obj["data"] as? [String: Any],
              let valueRange = dataObj["valueRange"] as? [String: Any],
              let rows = valueRange["values"] as? [[Any]], !rows.isEmpty else { return "" }
        var lines = ["## \(title)"]
        for (idx, row) in rows.prefix(120).enumerated() {
            let cells = row.prefix(24).map { cell -> String in
                if cell is NSNull { return "" }
                return "\(cell)".replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "|", with: "\\|")
            }
            if cells.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) { continue }
            lines.append("| " + cells.joined(separator: " | ") + " |")
            if idx == 0 {
                lines.append("| " + cells.map { _ in "---" }.joined(separator: " | ") + " |")
            }
        }
        return lines.count > 1 ? lines.joined(separator: "\n") : ""
    }

    private nonisolated static func parseWikiSpaces(from data: Data) -> [FeishuRemoteSpace] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let items = ((obj["data"] as? [String: Any])?["items"] as? [[String: Any]])
            ?? (obj["items"] as? [[String: Any]])
            ?? (obj["spaces"] as? [[String: Any]])
            ?? []
        return items.compactMap { item in
            guard let id = item["space_id"] as? String, !id.isEmpty else { return nil }
            let name = (item["name"] as? String) ?? id
            let desc = (item["description"] as? String) ?? ""
            return FeishuRemoteSpace(spaceID: id, name: name, description: desc)
        }
    }

    private nonisolated static func parseWikiNodes(from data: Data, brand: String) -> [FeishuRemoteDocItem] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let items = ((obj["data"] as? [String: Any])?["items"] as? [[String: Any]])
            ?? (obj["items"] as? [[String: Any]])
            ?? (obj["nodes"] as? [[String: Any]])
            ?? []
        let webHost = brand == "lark" ? "https://larksuite.com" : "https://feishu.cn"
        return items.compactMap { item in
            let nodeToken = (item["node_token"] as? String) ?? ""
            let objToken = (item["obj_token"] as? String) ?? nodeToken
            let objType = ((item["obj_type"] as? String) ?? "docx").lowercased()
            guard !objToken.isEmpty, ["docx", "doc", "sheet", "wiki"].contains(objType) else { return nil }
            let title = (item["title"] as? String) ?? objToken
            let url = !nodeToken.isEmpty ? "\(webHost)/wiki/\(nodeToken)" : "\(webHost)/docx/\(objToken)"
            let mod = item["obj_edit_time"].map { "\($0)" } ?? ""
            return FeishuRemoteDocItem(token: !nodeToken.isEmpty ? nodeToken : objToken, objType: !nodeToken.isEmpty ? "wiki" : objType, title: title, url: url, modifiedText: mod)
        }
    }

    private nonisolated static func parseDriveFiles(from data: Data, brand: String) -> [FeishuRemoteDocItem] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let items = ((obj["data"] as? [String: Any])?["files"] as? [[String: Any]])
            ?? (obj["files"] as? [[String: Any]])
            ?? []
        let webHost = brand == "lark" ? "https://larksuite.com" : "https://feishu.cn"
        return items.compactMap { item in
            guard let token = item["token"] as? String, !token.isEmpty else { return nil }
            let type = ((item["type"] as? String) ?? "").lowercased()
            guard ["docx", "doc", "sheet", "wiki"].contains(type) else { return nil }
            let name = (item["name"] as? String) ?? token
            let url = (item["url"] as? String) ?? "\(webHost)/\(type == "sheet" ? "sheets" : type)/\(token)"
            let mod = item["modified_time"].map { "\($0)" } ?? ""
            return FeishuRemoteDocItem(token: token, objType: type, title: name, url: url, modifiedText: mod)
        }
    }

    private nonisolated static func parseSearchHits(from data: Data, brand: String) -> [FeishuRemoteDocItem] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let dataObj = (obj["data"] as? [String: Any]) ?? obj
        let items = (dataObj["docs_entities"] as? [[String: Any]])
            ?? (dataObj["files"] as? [[String: Any]])
            ?? (dataObj["items"] as? [[String: Any]])
            ?? []
        let webHost = brand == "lark" ? "https://larksuite.com" : "https://feishu.cn"
        return items.compactMap { item in
            let token = (item["docs_token"] as? String) ?? (item["token"] as? String) ?? ""
            guard !token.isEmpty else { return nil }
            let type = ((item["docs_type"] as? String) ?? (item["type"] as? String) ?? "docx").lowercased()
            let title = (item["title"] as? String) ?? (item["name"] as? String) ?? token
            let url = (item["url"] as? String) ?? "\(webHost)/\(type == "sheet" ? "sheets" : type)/\(token)"
            return FeishuRemoteDocItem(token: token, objType: type, title: title, url: url)
        }
    }

    private nonisolated static func parsePagination(from data: Data) -> (hasMore: Bool, nextToken: String?) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = obj["data"] as? [String: Any] else { return (false, nil) }
        let hasMore = (dataObj["has_more"] as? Bool) ?? false
        let token = dataObj["page_token"] as? String
        return (hasMore, token?.isEmpty == true ? nil : token)
    }

    private nonisolated static func extractJSONData(from output: String) -> Data? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = trimmed.data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: direct)) != nil {
            return direct
        }
        guard let start = trimmed.firstIndex(of: "{"), let end = trimmed.lastIndex(of: "}"), start <= end else {
            return nil
        }
        let slice = String(trimmed[start...end])
        return slice.data(using: .utf8)
    }

    private nonisolated static func inferMarkdownTitle(from text: String) -> String? {
        for line in text.components(separatedBy: .newlines).prefix(10) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("#") {
                let title = trimmed.drop(while: { $0 == "#" || $0 == " " }).trimmingCharacters(in: .whitespaces)
                if !title.isEmpty { return String(title.prefix(80)) }
            }
        }
        return nil
    }
}
