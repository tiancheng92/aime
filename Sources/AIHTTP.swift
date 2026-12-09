import Foundation

extension AIEndpoint {
    func models(apiKey: String, session: URLSession = AIHTTP.defaultSession) async throws -> [String] {
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AIError("请先填写 API Key。") }
        guard apiKey.rangeOfCharacter(from: .controlCharacters) == nil else { throw AIError("API Key 中含有无效字符。") }
        let base = try requestURL().deletingLastPathComponent().deletingLastPathComponent()
        let url = changedOrigin(from: AIEndpoint(baseURL: "https://openrouter.ai"))
            ? base.appendingPathComponent("models")
            : base.appendingPathComponent("models").appendingPathComponent("user")
        return try await AIHTTP.models(at: url, key: apiKey, outputModality: "text", service: "文本模型目录", session: session)
    }
}

enum AIHTTP {
    static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 75
        configuration.timeoutIntervalForResource = 90
        return URLSession(configuration: configuration)
    }()

    static func models(at url: URL, key: String?, outputModality: String, service: String, session: URLSession) async throws -> [String] {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        if let key { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let data = try await send(request, service: service, session: session)
        struct Catalog: Decodable {
            struct Model: Decodable {
                struct Architecture: Decodable { let output_modalities: [String]? }
                let id: String
                let architecture: Architecture?
            }
            let data: [Model]
        }
        guard let catalog = try? JSONDecoder().decode(Catalog.self, from: data) else {
            throw AIError("\(service)的数据格式无效。")
        }
        let ids = catalog.data.filter { model in
            (model.architecture?.output_modalities?.contains(outputModality) ?? true)
                && !model.id.isEmpty && model.id.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
        }.map(\.id)
        guard !ids.isEmpty else { throw AIError("\(service)中暂无可用模型。") }
        return Set(ids).sorted()
    }

    static func send(_ request: URLRequest, service: String, session: URLSession) async throws -> Data {
        try Task.checkCancellation()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: AIRedirectPolicy())
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            if (error as? URLError)?.code == .timedOut { throw AIError("\(service)请求超时。") }
            throw AIError("无法连接\(service)，请检查网络。")
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw AIError("\(service)未返回 HTTP 响应。") }
        guard (200..<300).contains(http.statusCode) else {
            let reason: String
            switch http.statusCode {
            case 300..<400: reason = "服务返回重定向，已停止发送"
            case 400: reason = "请求参数无效"
            case 401, 403: reason = "请检查访问权限或 API Key"
            case 402: reason = "账户余额不足"
            case 408, 504: reason = "请求超时"
            case 413: reason = "请求内容过大"
            case 429: reason = "请求过于频繁"
            case 503: reason = "服务繁忙"
            default: reason = "服务请求失败"
            }
            throw AIError("\(service)：\(reason)（HTTP \(http.statusCode)）。")
        }
        return data
    }
}
