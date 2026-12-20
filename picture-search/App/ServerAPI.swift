import Foundation

struct APIError: LocalizedError {
    let message: String
    let statusCode: Int?
    let permanent: Bool

    init(_ message: String, statusCode: Int? = nil, permanent: Bool = false) {
        self.message = message
        self.statusCode = statusCode
        self.permanent = permanent
    }

    var errorDescription: String? { message }

    static func invalidBaseURL() -> APIError {
        APIError("服务器地址无效，请到设置中填写形如 http://192.168.1.10:8000 的地址", permanent: true)
    }

    static func http(_ status: Int, body: Data?) -> APIError {
        var detail = ""
        if let body, let text = String(data: body, encoding: .utf8), !text.isEmpty {
            detail = "：" + String(text.prefix(200))
        }
        let isPermanent = (400..<500).contains(status) && status != 408 && status != 429
        return APIError("服务器返回 \(status)\(detail)", statusCode: status, permanent: isPermanent)
    }
}

struct ServerStatus: Decodable {
    let id: String?
    let received: Int64
    let size: Int64?
    let completed: Bool?
    let fileName: String?
}

struct ServerCompleteResult: Decodable {
    let fileName: String?
    let size: Int64?
}

struct UploadInitRequest: Encodable {
    let id: String
    let fileName: String
    let mimeType: String
    let size: Int64
    let chunkSize: Int
}

enum ServerAPI {
    private static func makeRequest(
        baseURL: URL,
        path: String,
        method: String,
        token: String,
        body: Data? = nil,
        contentType: String? = nil
    ) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.timeoutInterval = 30
        if !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "X-Upload-Token")
        }
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if let body {
            request.httpBody = body
        }
        return request
    }

    private static func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw APIError("服务器响应无效")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, body: data)
        }
        return data
    }

    /// 创建或恢复一个上传会话，返回服务器当前已收到的字节数。
    static func initUpload(settings: AppSettings, request: UploadInitRequest) async throws -> ServerStatus {
        guard let base = settings.serverBaseURL else { throw APIError.invalidBaseURL() }
        let body = try JSONEncoder().encode(request)
        let urlRequest = makeRequest(
            baseURL: base,
            path: "api/uploads",
            method: "POST",
            token: settings.token,
            body: body,
            contentType: "application/json"
        )
        let data = try await send(urlRequest)
        do {
            return try JSONDecoder().decode(ServerStatus.self, from: data)
        } catch {
            throw APIError("服务器响应格式不正确")
        }
    }

    static func status(settings: AppSettings, uploadID: String) async throws -> ServerStatus {
        guard let base = settings.serverBaseURL else { throw APIError.invalidBaseURL() }
        let request = makeRequest(
            baseURL: base,
            path: "api/uploads/\(uploadID)",
            method: "GET",
            token: settings.token
        )
        let data = try await send(request)
        do {
            return try JSONDecoder().decode(ServerStatus.self, from: data)
        } catch {
            throw APIError("服务器响应格式不正确")
        }
    }

    static func complete(settings: AppSettings, uploadID: String) async throws -> ServerCompleteResult {
        guard let base = settings.serverBaseURL else { throw APIError.invalidBaseURL() }
        let request = makeRequest(
            baseURL: base,
            path: "api/uploads/\(uploadID)/complete",
            method: "POST",
            token: settings.token,
            body: Data("{}".utf8),
            contentType: "application/json"
        )
        let data = try await send(request)
        return (try? JSONDecoder().decode(ServerCompleteResult.self, from: data)) ?? ServerCompleteResult(fileName: nil, size: nil)
    }

    static func deleteUpload(settings: AppSettings, uploadID: String) async {
        guard let base = settings.serverBaseURL else { return }
        let request = makeRequest(
            baseURL: base,
            path: "api/uploads/\(uploadID)",
            method: "DELETE",
            token: settings.token
        )
        _ = try? await URLSession.shared.data(for: request)
    }

    static func health(settings: AppSettings) async -> String {
        guard let base = settings.serverBaseURL else {
            return "请填写有效的服务器地址"
        }
        let request = makeRequest(baseURL: base, path: "api/health", method: "GET", token: settings.token)
        do {
            let data = try await send(request)
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               object["ok"] as? Bool == true {
                return "连接成功"
            }
            return "已连接，但响应格式不符合预期"
        } catch {
            return "连接失败：\(error.localizedDescription)"
        }
    }
}
