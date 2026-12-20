import Foundation
import SwiftUI
import PhotosUI
import UIKit
import Combine

@MainActor
final class UploadManager: ObservableObject {
    static let shared = UploadManager()
    static let backgroundSessionIdentifier = "com.personal.PhotoUploader.background"

    @Published private(set) var items: [UploadItem] = []
    @Published private(set) var settings = AppSettings()
    @Published var isImporting = false
    @Published var importMessage: String?
    @Published var bannerMessage: String?

    var backgroundCompletionHandler: (() -> Void)?

    let rootDirectory: URL
    let mediaDirectory: URL
    let chunkDirectory: URL
    let thumbnailsDirectory: URL
    let queueFile: URL

    private let fileManager = FileManager.default
    private let settingsKey = "PhotoUploader.settings"

    private var backgroundSession: URLSession!
    private var backgroundDelegate: BackgroundSessionDelegate!
    private var activeTaskIDs: [UUID: Int] = [:]
    private var driving: Set<UUID> = []
    private var retryTasks: [UUID: Task<Void, Never>] = [:]

    private init() {
        let fm = FileManager.default
        let base = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fm.temporaryDirectory
        rootDirectory = base.appendingPathComponent("PhotoUploader", isDirectory: true)
        mediaDirectory = rootDirectory.appendingPathComponent("Media", isDirectory: true)
        chunkDirectory = rootDirectory.appendingPathComponent("Chunks", isDirectory: true)
        thumbnailsDirectory = rootDirectory.appendingPathComponent("Thumbnails", isDirectory: true)
        queueFile = rootDirectory.appendingPathComponent("queue.json")

        for dir in [rootDirectory, mediaDirectory, chunkDirectory, thumbnailsDirectory] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        loadSettings()
        loadQueue()

        let delegate = BackgroundSessionDelegate()
        backgroundDelegate = delegate
        let config = URLSessionConfiguration.background(withIdentifier: Self.backgroundSessionIdentifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.timeoutIntervalForRequest = 60 * 60
        config.timeoutIntervalForResource = 60 * 60 * 24
        backgroundSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

        delegate.onProgress = { [weak self] taskIdentifier, description, sent, _ in
            Task { @MainActor in
                self?.handleBackgroundProgress(taskIdentifier: taskIdentifier, description: description, sent: sent)
            }
        }
        delegate.onComplete = { [weak self] taskIdentifier, description, responseData, response, error in
            Task { @MainActor in
                self?.handleBackgroundCompletion(
                    taskIdentifier: taskIdentifier,
                    description: description,
                    responseData: responseData,
                    response: response,
                    error: error
                )
            }
        }
        delegate.onFinishEvents = { [weak self] in
            Task { @MainActor in
                self?.finishBackgroundEvents()
            }
        }
    }

    // MARK: - 路径

    func mediaDirectory(for id: UUID) -> URL {
        mediaDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func mediaURL(for item: UploadItem) -> URL {
        mediaDirectory(for: item.id).appendingPathComponent(item.localFileName)
    }

    func thumbnailURL(for item: UploadItem) -> URL? {
        guard let name = item.thumbnailFileName else { return nil }
        return thumbnailsDirectory.appendingPathComponent(name)
    }

    // MARK: - 设置

    private func loadSettings() {
        guard let data = UserDefaults.standard.data(forKey: settingsKey),
              let loaded = try? JSONDecoder().decode(AppSettings.self, from: data) else { return }
        settings = loaded
    }

    func updateSettings(_ newSettings: AppSettings) {
        settings = newSettings
        if let data = try? JSONEncoder().encode(newSettings) {
            UserDefaults.standard.set(data, forKey: settingsKey)
        }
    }

    func testConnection(_ candidate: AppSettings) async -> String {
        await ServerAPI.health(settings: candidate)
    }

    // MARK: - 队列持久化

    private func loadQueue() {
        guard let data = try? Data(contentsOf: queueFile),
              let decoded = try? JSONDecoder().decode([UploadItem].self, from: data) else { return }
        items = decoded.map { item in
            var copy = item
            copy.inFlightBytes = 0
            return copy
        }
    }

    private func saveQueue() {
        do {
            let data = try JSONEncoder().encode(items)
            try data.write(to: queueFile, options: .atomic)
        } catch {
            print("保存上传队列失败: \(error)")
        }
    }

    // MARK: - 导入媒体

    func importMedia(_ pickerItems: [PhotosPickerItem]) {
        guard !pickerItems.isEmpty, !isImporting else { return }
        isImporting = true
        importMessage = "正在导入 0/\(pickerItems.count)"

        Task { @MainActor in
            let total = pickerItems.count
            var newIDs: [UUID] = []
            var index = 0
            for pickerItem in pickerItems {
                index += 1
                self.importMessage = "正在导入 \(index)/\(total)"
                do {
                    let media = try await MediaImporter.load(pickerItem)
                    let item = try self.storeImportedMedia(media)
                    newIDs.append(item.id)
                } catch {
                    self.bannerMessage = "导入失败：\(error.localizedDescription)"
                }
            }
            self.isImporting = false
            self.importMessage = nil
            self.saveQueue()

            if !newIDs.isEmpty {
                if self.settings.autoUpload {
                    if self.settings.serverBaseURL == nil {
                        self.bannerMessage = "已添加到队列。请先在设置中填写服务器地址，然后点“全部开始”。"
                    } else {
                        for id in newIDs {
                            self.start(id)
                        }
                    }
                }
            }
        }
    }

    private func storeImportedMedia(_ media: ImportedMedia) throws -> UploadItem {
        let fm = fileManager
        let id = UUID()
        let folder = mediaDirectory(for: id)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        let localName = media.fileName.isEmpty ? "media.bin" : media.fileName
        let dest = folder.appendingPathComponent(localName)
        if fm.fileExists(atPath: dest.path) {
            try fm.removeItem(at: dest)
        }
        try fm.moveItem(at: media.url, to: dest)
        try? fm.removeItem(at: media.url.deletingLastPathComponent())

        let size = Int64((try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        guard size > 0 else {
            try? fm.removeItem(at: dest)
            throw MediaImportError.empty
        }

        let now = Date()
        let stamp = Self.fileStampFormatter.string(from: now)
        let shortID = String(id.uuidString.prefix(8)).lowercased()
        let rawExt = media.url.pathExtension
        let ext = rawExt.isEmpty ? (media.kind == .image ? "jpg" : "mov") : rawExt
        let prefix = media.kind == .image ? "IMG" : "VID"
        let displayName = "\(prefix)_\(stamp)_\(shortID).\(ext)"

        let item = UploadItem(
            id: id,
            displayName: displayName,
            kind: media.kind,
            mimeType: media.mimeType,
            fileSize: size,
            localFileName: localName,
            createdAt: now
        )
        items.insert(item, at: 0)
        generateThumbnail(itemID: id, sourceURL: dest)
        return item
    }

    private static let fileStampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter
    }()

    private func generateThumbnail(itemID: UUID, sourceURL: URL) {
        Task { [weak self] in
            let image = await MediaImporter.makeThumbnail(
                for: sourceURL,
                size: CGSize(width: 200, height: 200)
            )
            guard let jpeg = image?.jpegData(compressionQuality: 0.7), let self else { return }
            let name = "\(itemID.uuidString).jpg"
            let dest = self.thumbnailsDirectory.appendingPathComponent(name)
            try? jpeg.write(to: dest, options: .atomic)
            if let index = self.items.firstIndex(where: { $0.id == itemID }),
               self.items[index].thumbnailFileName == nil {
                self.items[index].thumbnailFileName = name
                self.saveQueue()
            }
        }
    }

    // MARK: - 队列控制

    func startAllQueued() {
        guard settings.serverBaseURL != nil else {
            bannerMessage = "请先在设置中填写服务器地址（例如 http://192.168.1.10:8000）"
            return
        }
        let ids = items
            .filter { $0.status == .queued || $0.status == .paused || $0.status == .failed }
            .map { $0.id }
        for id in ids {
            start(id)
        }
    }

    func pauseAll() {
        let ids = items
            .filter { $0.status == .uploading || $0.status == .queued }
            .map { $0.id }
        for id in ids {
            pause(id)
        }
    }

    func start(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        guard items[index].status != .completed else { return }
        guard settings.serverBaseURL != nil else {
            bannerMessage = "请先在设置中填写服务器地址（例如 http://192.168.1.10:8000）"
            return
        }
        retryTasks[id]?.cancel()
        retryTasks[id] = nil
        items[index].status = .uploading
        items[index].inFlightBytes = 0
        items[index].lastError = nil
        items[index].retryCount = 0
        saveQueue()
        Task { await self.drive(id: id) }
    }

    func pause(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        guard items[index].status == .uploading || items[index].status == .queued else { return }
        retryTasks[id]?.cancel()
        retryTasks[id] = nil
        items[index].status = .paused
        items[index].inFlightBytes = 0
        items[index].lastError = nil
        saveQueue()
        if let taskID = activeTaskIDs[id] {
            activeTaskIDs[id] = nil
            cancelBackgroundTask(id: taskID)
        }
    }

    func remove(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items[index]
        retryTasks[id]?.cancel()
        retryTasks[id] = nil
        if let taskID = activeTaskIDs[id] {
            activeTaskIDs[id] = nil
            cancelBackgroundTask(id: taskID)
        }
        items.remove(at: index)
        saveQueue()
        deleteLocalFiles(for: item)
        if let uploadID = item.serverUploadID, item.status != .completed {
            let snapshot = settings
            Task { await ServerAPI.deleteUpload(settings: snapshot, uploadID: uploadID) }
        }
    }

    func clearCompleted() {
        let completed = items.filter { $0.status == .completed }
        items.removeAll { $0.status == .completed }
        saveQueue()
        for item in completed {
            deleteLocalFiles(for: item)
        }
    }

    private func deleteLocalFiles(for item: UploadItem) {
        try? fileManager.removeItem(at: mediaDirectory(for: item.id))
        try? fileManager.removeItem(at: chunkDirectory.appendingPathComponent(item.id.uuidString, isDirectory: true))
        if let thumb = item.thumbnailFileName {
            try? fileManager.removeItem(at: thumbnailsDirectory.appendingPathComponent(thumb))
        }
    }

    // MARK: - 前后台协调

    func handleAppBecameActive() {
        Task { @MainActor in
            await self.refreshActiveTasks()
            for item in self.items where item.status == .uploading && self.activeTaskIDs[item.id] == nil {
                Task { await self.drive(id: item.id) }
            }
        }
    }

    private func refreshActiveTasks() async {
        let tasks = await allBackgroundTasks()
        var running: [UUID: Int] = [:]
        for task in tasks {
            guard let description = task.taskDescription,
                  let parsed = parseTaskDescription(description) else { continue }
            if task.state == .running || task.state == .suspended {
                running[parsed.id] = task.taskIdentifier
            }
        }
        activeTaskIDs = running
        for index in items.indices where items[index].status == .uploading && items[index].inFlightBytes > 0 {
            items[index].inFlightBytes = 0
        }
    }

    private func allBackgroundTasks() async -> [URLSessionTask] {
        await withCheckedContinuation { (continuation: CheckedContinuation<[URLSessionTask], Never>) in
            backgroundSession.getAllTasks { tasks in
                continuation.resume(returning: tasks)
            }
        }
    }

    private func cancelBackgroundTask(id: Int) {
        backgroundSession.getAllTasks { tasks in
            for task in tasks where task.taskIdentifier == id {
                task.cancel()
            }
        }
    }

    private func finishBackgroundEvents() {
        let handler = backgroundCompletionHandler
        backgroundCompletionHandler = nil
        handler?()
    }

    // MARK: - 上传驱动

    private func drive(id: UUID) async {
        if driving.contains(id) { return }
        driving.insert(id)
        defer { driving.remove(id) }

        guard let index = items.firstIndex(where: { $0.id == id }),
              items[index].status == .uploading else { return }
        if activeTaskIDs[id] != nil { return }

        let item = items[index]
        let localURL = mediaURL(for: item)
        guard fileManager.fileExists(atPath: localURL.path) else {
            markFailed(id: id, message: "本地文件不存在，请重新选择该媒体")
            return
        }

        let uploadID = item.serverUploadID ?? id.uuidString.lowercased()
        let initRequest = UploadInitRequest(
            id: uploadID,
            fileName: item.displayName,
            mimeType: item.mimeType,
            size: item.fileSize,
            chunkSize: settings.chunkSize
        )

        do {
            let serverStatus = try await ServerAPI.initUpload(settings: settings, request: initRequest)
            guard let current = items.firstIndex(where: { $0.id == id }),
                  items[current].status == .uploading else { return }
            items[current].serverUploadID = uploadID
            items[current].uploadedBytes = min(max(serverStatus.received, 0), items[current].fileSize)
            items[current].inFlightBytes = 0
            items[current].lastError = nil

            if serverStatus.completed == true {
                finishCompleted(index: current, serverFileName: serverStatus.fileName)
                return
            }
            saveQueue()
            if items[current].uploadedBytes >= items[current].fileSize {
                enqueueComplete(index: current)
            } else {
                enqueueNextChunk(index: current)
            }
        } catch {
            handleDriveError(id: id, error: error)
        }
    }

    private func enqueueNextChunk(index: Int) {
        let item = items[index]
        guard item.status == .uploading,
              let uploadID = item.serverUploadID,
              let base = settings.serverBaseURL else { return }
        if activeTaskIDs[item.id] != nil { return }

        let offset = item.uploadedBytes
        let remaining = item.fileSize - offset
        if remaining <= 0 {
            enqueueComplete(index: index)
            return
        }
        let length = min(Int64(settings.chunkSize), remaining)
        let sourceURL = mediaURL(for: item)
        let chunkFolder = chunkDirectory.appendingPathComponent(item.id.uuidString, isDirectory: true)
        let chunkURL = chunkFolder.appendingPathComponent("chunk-\(offset).part")

        do {
            try fileManager.createDirectory(at: chunkFolder, withIntermediateDirectories: true)
            let data = try readBytes(from: sourceURL, offset: offset, length: Int(length))
            guard Int64(data.count) == length else {
                throw APIError("读取本地文件失败：文件可能已被修改")
            }
            try data.write(to: chunkURL, options: .atomic)
        } catch {
            markFailed(id: item.id, message: "准备上传分片失败：\(error.localizedDescription)")
            return
        }

        guard var components = URLComponents(
            url: base.appendingPathComponent("api/uploads/\(uploadID)/chunks"),
            resolvingAgainstBaseURL: false
        ) else {
            markFailed(id: item.id, message: "服务器地址无效")
            return
        }
        components.queryItems = [URLQueryItem(name: "offset", value: "\(offset)")]
        guard let url = components.url else {
            markFailed(id: item.id, message: "服务器地址无效")
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.timeoutInterval = 60 * 60
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        if !settings.token.isEmpty {
            request.setValue(settings.token, forHTTPHeaderField: "X-Upload-Token")
        }

        let task = backgroundSession.uploadTask(with: request, fromFile: chunkURL)
        task.taskDescription = "chunk|\(item.id.uuidString)|\(offset)|\(length)"
        activeTaskIDs[item.id] = task.taskIdentifier
        if let current = items.firstIndex(where: { $0.id == item.id }) {
            items[current].inFlightBytes = 0
        }
        task.resume()
    }

    private func enqueueComplete(index: Int) {
        let item = items[index]
        guard item.status == .uploading,
              let uploadID = item.serverUploadID,
              let base = settings.serverBaseURL else { return }
        if activeTaskIDs[item.id] != nil { return }

        let folder = chunkDirectory.appendingPathComponent(item.id.uuidString, isDirectory: true)
        let bodyURL = folder.appendingPathComponent("complete.json")
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: bodyURL, options: .atomic)
        } catch {
            markFailed(id: item.id, message: "准备完成请求失败：\(error.localizedDescription)")
            return
        }

        var request = URLRequest(url: base.appendingPathComponent("api/uploads/\(uploadID)/complete"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !settings.token.isEmpty {
            request.setValue(settings.token, forHTTPHeaderField: "X-Upload-Token")
        }

        let task = backgroundSession.uploadTask(with: request, fromFile: bodyURL)
        task.taskDescription = "complete|\(item.id.uuidString)"
        activeTaskIDs[item.id] = task.taskIdentifier
        task.resume()
    }

    private func readBytes(from url: URL, offset: Int64, length: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        return try handle.read(upToCount: length) ?? Data()
    }

    // MARK: - 后台任务回调

    private struct ParsedTask {
        let id: UUID
        let kind: String
        let offset: Int64
        let length: Int64
    }

    private func parseTaskDescription(_ description: String?) -> ParsedTask? {
        guard let description else { return nil }
        let parts = description.split(separator: "|").map(String.init)
        if parts.count == 4, parts[0] == "chunk",
           let id = UUID(uuidString: parts[1]),
           let offset = Int64(parts[2]),
           let length = Int64(parts[3]) {
            return ParsedTask(id: id, kind: "chunk", offset: offset, length: length)
        }
        if parts.count == 2, parts[0] == "complete",
           let id = UUID(uuidString: parts[1]) {
            return ParsedTask(id: id, kind: "complete", offset: 0, length: 0)
        }
        return nil
    }

    private func handleBackgroundProgress(taskIdentifier: Int, description: String?, sent: Int64) {
        guard let parsed = parseTaskDescription(description), parsed.kind == "chunk" else { return }
        if let current = activeTaskIDs[parsed.id], current != taskIdentifier { return }
        guard let index = items.firstIndex(where: { $0.id == parsed.id }),
              items[index].status == .uploading else { return }
        let inFlight = min(parsed.length, max(0, sent))
        if items[index].inFlightBytes != inFlight {
            items[index].inFlightBytes = inFlight
        }
    }

    private func handleBackgroundCompletion(
        taskIdentifier: Int,
        description: String?,
        responseData: Data?,
        response: URLResponse?,
        error: Error?
    ) {
        guard let parsed = parseTaskDescription(description) else { return }
        let id = parsed.id

        // 只处理“当前”任务；暂停/重启后旧任务的回调直接忽略。
        if let current = activeTaskIDs[id] {
            if current != taskIdentifier { return }
        } else {
            activeTaskIDs[id] = taskIdentifier
        }
        if activeTaskIDs[id] == taskIdentifier {
            activeTaskIDs[id] = nil
        }

        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        guard items[index].status == .uploading else { return }
        items[index].inFlightBytes = 0

        if let error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            scheduleRetry(id: id, message: error.localizedDescription)
            return
        }

        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0

        if parsed.kind == "chunk" {
            if (200..<300).contains(statusCode) {
                let chunkFolder = chunkDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
                let chunkURL = chunkFolder.appendingPathComponent("chunk-\(parsed.offset).part")
                try? fileManager.removeItem(at: chunkURL)
                items[index].uploadedBytes = max(items[index].uploadedBytes, parsed.offset + parsed.length)
                items[index].retryCount = 0
                items[index].lastError = nil
                saveQueue()
                enqueueNextChunk(index: index)
            } else if statusCode == 409 {
                // 服务器已有不同的偏移量，重新握手后从服务器确认的位置续传。
                Task { await self.drive(id: id) }
            } else {
                handleDriveError(id: id, error: APIError.http(statusCode, body: responseData))
            }
        } else if parsed.kind == "complete" {
            if (200..<300).contains(statusCode) {
                var fileName: String?
                if let responseData,
                   let decoded = try? JSONDecoder().decode(ServerCompleteResult.self, from: responseData) {
                    fileName = decoded.fileName
                }
                finishCompleted(index: index, serverFileName: fileName)
            } else if statusCode == 409 {
                Task { await self.drive(id: id) }
            } else {
                handleDriveError(id: id, error: APIError.http(statusCode, body: responseData))
            }
        }
    }

    // MARK: - 完成 / 失败 / 重试

    private func finishCompleted(index: Int, serverFileName: String?) {
        guard items.indices.contains(index) else { return }
        items[index].status = .completed
        items[index].uploadedBytes = items[index].fileSize
        items[index].inFlightBytes = 0
        items[index].lastError = nil
        items[index].retryCount = 0
        if let serverFileName {
            items[index].serverFileName = serverFileName
        }
        let id = items[index].id
        retryTasks[id]?.cancel()
        retryTasks[id] = nil

        if settings.deleteCacheAfterUpload {
            try? fileManager.removeItem(at: mediaDirectory(for: id))
            try? fileManager.removeItem(at: chunkDirectory.appendingPathComponent(id.uuidString, isDirectory: true))
        }
        saveQueue()
    }

    private func markFailed(id: UUID, message: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].status = .failed
        items[index].inFlightBytes = 0
        items[index].lastError = message
        retryTasks[id]?.cancel()
        retryTasks[id] = nil
        if let taskID = activeTaskIDs[id] {
            activeTaskIDs[id] = nil
            cancelBackgroundTask(id: taskID)
        }
        saveQueue()
    }

    private func scheduleRetry(id: UUID, message: String) {
        guard let index = items.firstIndex(where: { $0.id == id }),
              items[index].status == .uploading else { return }
        let attempt = items[index].retryCount
        items[index].retryCount = attempt + 1
        items[index].inFlightBytes = 0
        items[index].lastError = message
        saveQueue()

        retryTasks[id]?.cancel()
        let delay = min(30.0, 2.0 * pow(2.0, Double(min(attempt, 4))))
        retryTasks[id] = Task { [weak self] in
            try? await Task<Never, Never>.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.retryNow(id: id)
        }
    }

    private func retryNow(id: UUID) {
        retryTasks[id] = nil
        guard let index = items.firstIndex(where: { $0.id == id }),
              items[index].status == .uploading,
              activeTaskIDs[id] == nil else { return }
        Task { await self.drive(id: id) }
    }

    private func handleDriveError(id: UUID, error: Error) {
        guard let index = items.firstIndex(where: { $0.id == id }),
              items[index].status == .uploading else { return }
        if let apiError = error as? APIError, apiError.permanent {
            markFailed(id: id, message: apiError.message)
            return
        }
        scheduleRetry(id: id, message: error.localizedDescription)
    }
}
