import Foundation
import SwiftUI
import PhotosUI
import CoreTransferable
import UniformTypeIdentifiers
import QuickLookThumbnailing
import UIKit

struct ImportedMedia {
    let url: URL
    let kind: MediaKind
    let fileName: String
    let mimeType: String
}

enum MediaImportError: LocalizedError {
    case unsupported
    case empty

    var errorDescription: String? {
        switch self {
        case .unsupported: return "无法读取该项目，请重试"
        case .empty: return "导入的文件为空"
        }
    }
}

struct ImageTransfer: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .image) { item in
            SentTransferredFile(item.url)
        } importing: { received in
            let copy = try MediaImporter.copyToStaging(received.file)
            return ImageTransfer(url: copy)
        }
    }
}

struct MovieTransfer: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { item in
            SentTransferredFile(item.url)
        } importing: { received in
            let copy = try MediaImporter.copyToStaging(received.file)
            return MovieTransfer(url: copy)
        }
    }
}

enum MediaImporter {
    static let stagingDirectory: URL = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoUploaderStaging", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func copyToStaging(_ source: URL) throws -> URL {
        let dir = stagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = source.lastPathComponent.isEmpty ? "media" : source.lastPathComponent
        let dest = dir.appendingPathComponent(name)
        try FileManager.default.copyItem(at: source, to: dest)
        return dest
    }

    static func kind(of item: PhotosPickerItem) -> MediaKind {
        let types = item.supportedContentTypes
        if types.contains(where: { $0.conforms(to: .movie) || $0.conforms(to: .video) || $0.conforms(to: .audiovisualContent) }) {
            return .video
        }
        return .image
    }

    /// 把选中的相册项目复制到 App 的临时暂存目录，得到本地文件 URL。
    static func load(_ item: PhotosPickerItem) async throws -> ImportedMedia {
        let mediaKind = kind(of: item)
        let url: URL
        switch mediaKind {
        case .video:
            if let movie = try? await item.loadTransferable(type: MovieTransfer.self) {
                url = movie.url
            } else if let data = try? await item.loadTransferable(type: Data.self) {
                url = try writeTemporary(data: data, ext: sniffExtension(data: data, kind: .video))
            } else {
                throw MediaImportError.unsupported
            }
        case .image:
            if let image = try? await item.loadTransferable(type: ImageTransfer.self) {
                url = image.url
            } else if let data = try? await item.loadTransferable(type: Data.self) {
                url = try writeTemporary(data: data, ext: sniffExtension(data: data, kind: .image))
            } else {
                throw MediaImportError.unsupported
            }
        }
        let ext = url.pathExtension.lowercased()
        let type = UTType(filenameExtension: ext) ?? (mediaKind == .image ? .image : .movie)
        let mime = type.preferredMIMEType ?? (mediaKind == .image ? "image/jpeg" : "video/quicktime")
        return ImportedMedia(url: url, kind: mediaKind, fileName: url.lastPathComponent, mimeType: mime)
    }

    private static func writeTemporary(data: Data, ext: String) throws -> URL {
        let dir = stagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("media.\(ext)")
        try data.write(to: url, options: .atomic)
        return url
    }

    /// 根据文件头猜测扩展名，避免 Data 回退路径把 HEIC/PNG 误标成 jpg。
    static func sniffExtension(data: Data, kind: MediaKind) -> String {
        let bytes = [UInt8](data.prefix(12))
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return "jpg"
        }
        if bytes.count >= 4, bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 {
            return "png"
        }
        if bytes.count >= 12,
           bytes[4] == 0x66, bytes[5] == 0x74, bytes[6] == 0x79, bytes[7] == 0x70 {
            let brand = String(bytes: bytes[8..<12], encoding: .ascii)?.lowercased() ?? ""
            if brand.hasPrefix("heic") || brand.hasPrefix("heix") || brand.hasPrefix("mif1") {
                return "heic"
            }
            if brand == "qt  " {
                return "mov"
            }
            return "mp4"
        }
        return kind == .image ? "jpg" : "mov"
    }

    static func makeThumbnail(for url: URL, size: CGSize) async -> UIImage? {
        await withCheckedContinuation { (continuation: CheckedContinuation<UIImage?, Never>) in
            let request = QLThumbnailGenerator.Request(
                fileAt: url,
                size: size,
                scale: 1.0,
                representationTypes: .thumbnail
            )
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
                continuation.resume(returning: representation?.uiImage)
            }
        }
    }
}
