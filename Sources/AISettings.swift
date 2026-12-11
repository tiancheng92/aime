import Foundation
import CryptoKit
import Security
import SQLite3

struct AIError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

final class AIRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // A redirect could send text, audio or credentials to another service.
        completionHandler(nil)
    }
}

enum AIProvider: String, Codable, CaseIterable {
    case compatible, deepSeek
    var title: String { self == .deepSeek ? "DeepSeek" : "通用 OpenAI 兼容接口" }
}

enum SentenceMode: String, Codable, CaseIterable {
    case off, localOnly, cloudOnly, localFirst, cloudFirst

    var allowsLocal: Bool { self == .localOnly || self == .localFirst || self == .cloudFirst }
    var allowsCloud: Bool { usesCloudForAutomaticSuggestions || self == .localFirst }
    var usesCloudForAutomaticSuggestions: Bool { self == .cloudOnly || self == .cloudFirst }

    var title: String {
        switch self {
        case .off: return "关闭"
        case .localOnly: return "仅本机"
        case .cloudOnly: return "仅云端"
        case .localFirst: return "本机优先"
        case .cloudFirst: return "云端优先"
        }
    }
}

enum DictationProvider: String, Codable, CaseIterable {
    case apple, cloud
    var title: String { self == .apple ? "Apple 设备端" : "大模型" }
}

enum DictationRoute: Equatable {
    case apple, deepSeek, openRouter(String)
}

struct AIEndpoint: Codable, Equatable {
    var baseURL: String
    var model = ""
    var sealedKey: Data?

    private var origin: String? {
        guard let url = URL(string: baseURL), let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else {
            return nil
        }
        return "\(scheme)://\(host):\(url.port ?? (scheme == "https" ? 443 : 80))"
    }

    func changedOrigin(from original: AIEndpoint) -> Bool { origin != original.origin }

    func requestURL() throws -> URL {
        guard let parts = URLComponents(string: baseURL), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let url = parts.url else {
            throw AIError("接口地址须为包含主机名的 HTTP 或 HTTPS 基础地址。")
        }
        return url.path.hasSuffix("/chat/completions") ? url : url.appendingPathComponent("chat/completions")
    }
}

struct AIConfiguration: Codable, Equatable {
    var provider: AIProvider = .compatible
    var compatible = AIEndpoint(baseURL: "https://api.openai.com/v1")
    var deepSeek = AIEndpoint(baseURL: "https://api.deepseek.com")
    var automaticEnabled = false
    var manualEnabled = true
    // Missing only in pre-local-suggestion settings. Preserve both cloud trigger switches.
    private var savedSentenceMode: SentenceMode? = .localFirst
    var sentenceMode: SentenceMode {
        get { savedSentenceMode ?? (manualEnabled || automaticEnabled ? .cloudOnly : .off) }
        set { savedSentenceMode = newValue }
    }
    var minimumLength = 4
    var delay = 0.5
    private var savedDictationProvider: String?
    var dictationProvider: DictationProvider {
        get {
            if savedDictationProvider == "deepSeek" { return provider == .deepSeek ? .cloud : .apple }
            return savedDictationProvider.flatMap(DictationProvider.init(rawValue:)) ?? .apple
        }
        set {
            if savedDictationProvider == "deepSeek", savedDeepSeekDictation == nil { savedDeepSeekDictation = true }
            savedDictationProvider = newValue == .apple ? nil : newValue.rawValue
        }
    }
    private var savedDeepSeekDictation: Bool?
    var deepSeekDictationEnabled: Bool {
        get { savedDeepSeekDictation ?? (savedDictationProvider == "deepSeek") }
        set { savedDeepSeekDictation = newValue }
    }
    private var savedOpenRouterDictationModel: String?
    var openRouterDictationModel: String {
        get { savedOpenRouterDictationModel ?? "" }
        set {
            let model = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            savedOpenRouterDictationModel = model.isEmpty ? nil : model
        }
    }
    // Older SQLite settings blobs have no language pair.
    private var savedLanguages: TranslationLanguages?
    var translationLanguages: TranslationLanguages {
        get { savedLanguages ?? TranslationLanguages() }
        set { savedLanguages = newValue == TranslationLanguages() ? nil : newValue }
    }

    subscript(_ provider: AIProvider) -> AIEndpoint {
        get { provider == .deepSeek ? deepSeek : compatible }
        set { if provider == .deepSeek { deepSeek = newValue } else { compatible = newValue } }
    }

    var isConfigured: Bool { !self[provider].model.isEmpty }

    var isOfficialDictationEndpoint: Bool {
        let endpoint = self[provider]
        let official = provider == .deepSeek ? "https://api.deepseek.com" : "https://openrouter.ai"
        return !endpoint.changedOrigin(from: AIEndpoint(baseURL: official)) && (try? endpoint.requestURL()) != nil
    }

    var dictationRoute: DictationRoute { dictationRoute(hasKey: self[provider].sealedKey != nil) }

    func dictationRoute(hasKey: Bool) -> DictationRoute {
        guard dictationProvider == .cloud, isOfficialDictationEndpoint, hasKey else { return .apple }
        if provider == .deepSeek { return deepSeekDictationEnabled ? .deepSeek : .apple }
        let model = openRouterDictationModel
        guard !model.isEmpty, model.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
        else { return .apple }
        return .openRouter(model)
    }
}

struct TranslationLanguages: Codable, Equatable {
    var first = "简体中文"
    var second = "英语"
}

extension Notification.Name {
    static let aiConfigurationChanged = Notification.Name("aimeAIConfigurationChanged")
}

private func readLegacyKeychainKey() throws -> SymmetricKey {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "local.ai-ime.inputmethod.AIPinyin",
        kSecAttrAccount as String: "ai-settings-encryption-v1",
        kSecReturnData as String: true
    ]
    var result: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
          let data = result as? Data, data.count == 32 else {
        throw AIError("迁移旧 API Key 需要读取本机钥匙串。请允许访问后重试。")
    }
    return SymmetricKey(data: data)
}

final class AISettings: @unchecked Sendable {
    static let shared = AISettings(databaseURL: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AIME/settings.sqlite3"))

    let databaseURL: URL
    private let legacyKey: @Sendable () throws -> SymmetricKey
    private let lock = NSLock()
    private var db: OpaquePointer?
    private var cached = AIConfiguration()
    private var revision: Int64 = 0
    private var failure: Error?
    private var observer: NSObjectProtocol?
    private static let diskChanged = Notification.Name("io.github.tiancheng92.inputmethod.aime.aiSettingsChanged")

    init(databaseURL: URL, legacyKey: (@Sendable () throws -> SymmetricKey)? = nil) {
        self.databaseURL = databaseURL
        self.legacyKey = legacyKey ?? readLegacyKeychainKey
        do {
            try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try Self.protectDatabase(at: databaseURL)
            guard let directory = realpath(databaseURL.deletingLastPathComponent().path, nil) else {
                throw AIError("无法打开 AI 设置目录。")
            }
            defer { free(directory) }
            let file = URL(fileURLWithPath: String(cString: directory)).appendingPathComponent(databaseURL.lastPathComponent)
            guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else {
                throw AIError("无法打开 AI 设置数据库。")
            }
            sqlite3_busy_timeout(db, 1500)
            try execute("""
                CREATE TABLE IF NOT EXISTS ai_settings (id INTEGER PRIMARY KEY CHECK(id=1), revision INTEGER NOT NULL, config BLOB NOT NULL);
                CREATE TABLE IF NOT EXISTS ai_encryption_key (id INTEGER PRIMARY KEY CHECK(id=1), material BLOB NOT NULL CHECK(length(material)=32));
                """)
            try reload()
            observer = DistributedNotificationCenter.default().addObserver(
                forName: Self.diskChanged, object: databaseURL.path, queue: .main
            ) { [weak self] _ in self?.receivedUpdate() }
        } catch { failure = error }
    }

    deinit {
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
        sqlite3_close(db)
    }

    func configuration() throws -> AIConfiguration {
        try lock.withLock {
            if let failure { throw failure }
            return cached
        }
    }

    private static func protectDatabase(at url: URL) throws {
        // Only open a new file here: closing another fd for an active SQLite file can release its POSIX locks.
        let created = open(url.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        if created >= 0 { close(created) }
        else if errno != EEXIST { throw AIError("无法创建 AI 设置数据库文件。") }
        // SQLite uses the database mode for new journals, WAL and SHM. Restrict existing files as well.
        for suffix in ["", "-journal", "-wal", "-shm"] {
            if fchmodat(AT_FDCWD, url.path + suffix, 0o600, AT_SYMLINK_NOFOLLOW) != 0 {
                if !suffix.isEmpty, errno == ENOENT { continue }
                throw AIError("无法限制 AI 设置数据库文件权限。")
            }
        }
    }

    private func storedKey() throws -> SymmetricKey? {
        let row = try prepare("SELECT material FROM ai_encryption_key WHERE id=1")
        defer { sqlite3_finalize(row) }
        let status = sqlite3_step(row)
        if status == SQLITE_DONE { return nil }
        guard status == SQLITE_ROW, sqlite3_column_bytes(row, 0) == 32, let bytes = sqlite3_column_blob(row, 0) else {
            throw AIError("无法读取 SQLite 中的 AI 设置密钥。")
        }
        return SymmetricKey(data: Data(bytes: bytes, count: 32))
    }

    private func encryptionKey(for snapshot: AIConfiguration) throws -> SymmetricKey {
        if let existing = try lock.withLock({ try storedKey() }) { return existing }
        // Keychain authorization can wait for the user. Keep it outside both the lock and the transaction.
        let hasLegacyKey = AIProvider.allCases.contains { snapshot[$0].sealedKey != nil }
        let candidate: SymmetricKey
        if hasLegacyKey {
            do { candidate = try legacyKey() }
            catch {
                if let existing = try lock.withLock({ try storedKey() }) { return existing }
                throw error
            }
        } else { candidate = SymmetricKey(size: .bits256) }
        return try lock.withLock {
            try execute("BEGIN IMMEDIATE")
            var committed = false
            defer { if !committed { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }
            if let existing = try storedKey() { return existing }
            let current = try readSettings().config
            for provider in AIProvider.allCases {
                if let cipher = current[provider].sealedKey {
                    _ = try Self.decrypt(cipher, using: candidate, for: provider)
                }
            }
            let insert = try prepare("INSERT INTO ai_encryption_key (id,material) VALUES (1,?)")
            defer { sqlite3_finalize(insert) }
            let bound = candidate.withUnsafeBytes {
                sqlite3_bind_blob(insert, 1, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            guard bound == SQLITE_OK, sqlite3_step(insert) == SQLITE_DONE else { throw AIError("无法保存 AI 设置密钥。") }
            try execute("COMMIT")
            committed = true
            return candidate
        }
    }

    private static func decrypt(_ cipher: Data, using key: SymmetricKey, for provider: AIProvider) throws -> String {
        guard let box = try? AES.GCM.SealedBox(combined: cipher),
              let bytes = try? AES.GCM.open(box, using: key, authenticating: Data(provider.rawValue.utf8)),
              let text = String(data: bytes, encoding: .utf8) else { throw AIError("无法解密已保存的 API Key。") }
        return text
    }

    func apiKey(for provider: AIProvider, in config: AIConfiguration) throws -> String {
        guard let cipher = config[provider].sealedKey else { return "" }
        return try Self.decrypt(cipher, using: encryptionKey(for: config), for: provider)
    }

    func deepSeekDictationKey(in config: AIConfiguration) throws -> String {
        guard config.dictationRoute == .deepSeek else { throw AIError("当前听写配置未启用 DeepSeek 官方语音识别。") }
        return try apiKey(for: .deepSeek, in: config)
    }

    func openRouterDictationKey(in config: AIConfiguration) throws -> String {
        guard case .openRouter = config.dictationRoute else { throw AIError("当前听写配置未启用 OpenRouter 官方语音识别。") }
        return try apiKey(for: .compatible, in: config)
    }

    func verifyDictationUpload(using config: AIConfiguration) throws {
        // A different process can revoke the route or replace its key before its notification arrives.
        let current = try lock.withLock { try readSettings().config }
        guard current.dictationRoute == config.dictationRoute,
              current[current.provider].sealedKey == config[config.provider].sealedKey else { throw CancellationError() }
    }

    func save(_ draft: AIConfiguration, replacing original: AIConfiguration, keys: [AIProvider: String]) throws {
        var next = draft
        let first = draft.translationLanguages.first.trimmingCharacters(in: .whitespacesAndNewlines)
        let second = draft.translationLanguages.second.trimmingCharacters(in: .whitespacesAndNewlines)
        guard [first, second].allSatisfy({ !$0.isEmpty && $0.rangeOfCharacter(from: .controlCharacters) == nil }),
              first.caseInsensitiveCompare(second) != .orderedSame else { throw AIError("请填写两种不同的翻译语言。") }
        next.translationLanguages = TranslationLanguages(first: first, second: second)
        guard next.minimumLength > 0, next.delay >= 0, next.delay.isFinite,
              next.delay < Double(Int64.max) / 1_000_000_000 else { throw AIError("字数须为正整数，停顿时间须为有效的非负秒数。") }
        for provider in AIProvider.allCases {
            next[provider].baseURL = next[provider].baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            next[provider].model = next[provider].model.trimmingCharacters(in: .whitespacesAndNewlines)
            if !next[provider].baseURL.isEmpty || !next[provider].model.isEmpty { _ = try next[provider].requestURL() }
            if original[provider].sealedKey != nil, keys[provider] == nil,
               next[provider].changedOrigin(from: original[provider]) {
                throw AIError("\(provider.title)的服务器已更换，请重新填写或清除该服务的 API Key。")
            }
            if let text = keys[provider] {
                if text.isEmpty { next[provider].sealedKey = nil }
                else {
                    guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                        throw AIError("API Key 中含有无效字符。")
                    }
                    let key = try encryptionKey(for: original)
                    next[provider].sealedKey = try AES.GCM.seal(Data(text.utf8), using: key,
                                                               authenticating: Data(provider.rawValue.utf8)).combined
                }
            }
        }
        if next.sentenceMode.usesCloudForAutomaticSuggestions && next.automaticEnabled && !next.isConfigured {
            throw AIError("已开启自动云端建议，请先在「AI 服务」选择模型。")
        }
        let changed = try lock.withLock {
            if let failure { throw failure }
            try reload()
            guard original == cached else { throw AIError("设置已更新，请重新打开窗口后编辑。") }
            if next == cached { return false }
            let sql = """
            INSERT INTO ai_settings (id,revision,config) VALUES (1,1,?)
            ON CONFLICT(id) DO UPDATE SET revision=revision+1, config=excluded.config WHERE revision=?
            """
            let statement = try prepare(sql)
            defer { sqlite3_finalize(statement) }
            let bytes = try JSONEncoder().encode(next)
            let bound = bytes.withUnsafeBytes { buffer in
                sqlite3_bind_blob(statement, 1, buffer.baseAddress, Int32(buffer.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            guard bound == SQLITE_OK, sqlite3_bind_int64(statement, 2, revision) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_DONE, sqlite3_changes(db) == 1 else {
                throw AIError("设置未保存，请重新打开窗口后重试。")
            }
            cached = next
            revision += 1
            return true
        }
        guard changed else { return }
        NotificationCenter.default.post(name: .aiConfigurationChanged, object: self)
        DistributedNotificationCenter.default().postNotificationName(Self.diskChanged, object: databaseURL.path,
                                                                      userInfo: nil, deliverImmediately: true)
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw AIError("无法更新 AI 设置数据库。") }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard let db, sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw AIError("无法读取 AI 设置数据库。")
        }
        return statement
    }

    private func reload() throws {
        (revision, cached) = try readSettings()
    }

    private func readSettings() throws -> (revision: Int64, config: AIConfiguration) {
        let statement = try prepare("SELECT revision, config FROM ai_settings WHERE id=1")
        defer { sqlite3_finalize(statement) }
        let status = sqlite3_step(statement)
        if status == SQLITE_DONE { return (0, AIConfiguration()) }
        guard status == SQLITE_ROW, let bytes = sqlite3_column_blob(statement, 1) else { throw AIError("AI 设置数据不可用。") }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
        return (sqlite3_column_int64(statement, 0), try JSONDecoder().decode(AIConfiguration.self, from: data))
    }

    private func receivedUpdate() {
        let changed = lock.withLock {
            let old = revision
            do { try reload(); failure = nil } catch { failure = error; return true }
            return old != revision
        }
        if changed { NotificationCenter.default.post(name: .aiConfigurationChanged, object: self) }
    }
}
