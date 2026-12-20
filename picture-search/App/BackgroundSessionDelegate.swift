import Foundation

/// 后台 URLSession 的代理。回调发生在系统自己的队列上，
/// 这里只负责收集数据并转发，真正的状态修改由 UploadManager 在主线程完成。
final class BackgroundSessionDelegate: NSObject, URLSessionDataDelegate {
    var onProgress: ((Int, String?, Int64, Int64) -> Void)?
    var onComplete: ((Int, String?, Data?, URLResponse?, Error?) -> Void)?
    var onFinishEvents: (() -> Void)?

    private var responseBodies: [Int: Data] = [:]
    private let lock = NSLock()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        onProgress?(task.taskIdentifier, task.taskDescription, totalBytesSent, totalBytesExpectedToSend)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let data = try? Data(contentsOf: location)
        lock.lock()
        responseBodies[downloadTask.taskIdentifier] = data
        lock.unlock()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        responseBodies[dataTask.taskIdentifier, default: Data()].append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let body = responseBodies.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        onComplete?(task.taskIdentifier, task.taskDescription, body, task.response, error)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        onFinishEvents?()
    }
}
