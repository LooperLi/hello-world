import Foundation

enum MediaKind: String, Codable {
    case image
    case video

    var displayName: String {
        switch self {
        case .image: return "照片"
        case .video: return "视频"
        }
    }
}

enum UploadStatus: String, Codable {
    case queued
    case uploading
    case paused
    case failed
    case completed
}

struct UploadItem: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var displayName: String
    var kind: MediaKind
    var mimeType: String
    var fileSize: Int64
    var localFileName: String
    var thumbnailFileName: String?
    var status: UploadStatus = .queued
    /// 服务器已经确认收到的字节数（断点续传的起点）。
    var uploadedBytes: Int64 = 0
    /// 当前分片已经发送的字节数，仅用于进度显示。
    var inFlightBytes: Int64 = 0
    var serverUploadID: String?
    var serverFileName: String?
    var lastError: String?
    var createdAt: Date = Date()
    var retryCount: Int = 0

    var progress: Double {
        guard fileSize > 0 else { return 0 }
        let done = uploadedBytes + inFlightBytes
        return min(1, max(0, Double(done) / Double(fileSize)))
    }
}

struct AppSettings: Codable, Equatable {
    var serverURL: String = ""
    var token: String = ""
    var chunkSize: Int = 4 * 1024 * 1024
    var autoUpload: Bool = true
    var deleteCacheAfterUpload: Bool = true

    var normalizedServerURL: String {
        var value = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") {
            value.removeLast()
        }
        return value
    }

    /// 校验并返回服务器根地址，例：http://192.168.1.10:8000
    var serverBaseURL: URL? {
        guard let components = URLComponents(string: normalizedServerURL),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        return components.url
    }
}
