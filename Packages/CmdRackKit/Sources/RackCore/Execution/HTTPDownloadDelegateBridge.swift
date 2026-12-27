import Foundation
import Synchronization

struct DownloadTransportError: Error, LocalizedError, Sendable {
    let code: URLError.Code
    let underlyingMessage: String

    var errorDescription: String? { underlyingMessage }
}

/// Multiplexes `URLSessionDownloadDelegate` callbacks across concurrent tasks sharing a pooled HTTP/2 `URLSession`.
final class HTTPDownloadDelegateMultiplexer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    struct TaskState: @unchecked Sendable {
        let sourceURL: URL
        let destinationURL: URL
        let ifNoneMatch: String?
        let diskSpaceChecker: EphemeralHTTPFetcher.DiskSpaceChecker
        let nowProvider: @Sendable () -> Date
        let redirectValidator: (@Sendable (URL) throws(RackError) -> Void)?
        let onProgress: (@Sendable (HTTPDownloadProgress) -> Void)?
        var task: URLSessionDownloadTask
        var continuation: CheckedContinuation<HTTPDownloadResult, any Error>?
        var didCheckExpectedDiskSpace = false
        var bytesWritten: Int64 = 0
        var cancelled = false
        var isPublishing = false
    }

    private let tasks = Mutex<[Int: TaskState]>([:])

    func register(taskID: Int, state: TaskState) {
        tasks.withLock { $0[taskID] = state }
    }

    func cancel(taskID: Int) {
        let action: (URLSessionDownloadTask?, CheckedContinuation<HTTPDownloadResult, any Error>?) = tasks.withLock {
            map in
            guard var entry = map[taskID] else { return (nil, nil) }
            entry.cancelled = true
            if entry.isPublishing {
                map[taskID] = entry
                return (nil, nil)
            }
            map.removeValue(forKey: taskID)
            return (entry.task, entry.continuation)
        }
        action.0?.cancel()
        action.1?.resume(throwing: RackError.networkError(detail: "Download was cancelled."))
    }

    private func finish(taskID: Int, with result: Result<HTTPDownloadResult, any Error>) {
        let continuation = tasks.withLock { $0.removeValue(forKey: taskID)?.continuation }
        continuation?.resume(with: result)
    }

    // MARK: - URLSessionTaskDelegate

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let entrySnapshot = tasks.withLock { map -> (Bool, (@Sendable (URL) throws(RackError) -> Void)?) in
            guard let entry = map[task.taskIdentifier] else { return (true, nil) }
            return (entry.cancelled, entry.redirectValidator)
        }
        if entrySnapshot.0 {
            completionHandler(nil)
            return
        }
        guard let validator = entrySnapshot.1 else {
            completionHandler(request)
            return
        }
        guard let targetURL = request.url else {
            finish(
                taskID: task.taskIdentifier,
                with: .failure(RackError.networkError(detail: "HTTP redirect did not include a target URL."))
            )
            task.cancel()
            completionHandler(nil)
            return
        }
        do {
            try validator(targetURL)
            completionHandler(request)
        } catch {
            finish(taskID: task.taskIdentifier, with: .failure(error))
            task.cancel()
            completionHandler(nil)
        }
    }

    // MARK: - URLSessionDownloadDelegate

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let taskID = downloadTask.taskIdentifier
        let snapshot = tasks.withLock { map in
            guard var entry = map[taskID] else {
                return nil
                    as (Bool, URL, EphemeralHTTPFetcher.DiskSpaceChecker, (@Sendable (HTTPDownloadProgress) -> Void)?)?
            }
            entry.bytesWritten = totalBytesWritten
            let shouldCheck = totalBytesExpectedToWrite > 0 && !entry.didCheckExpectedDiskSpace
            if shouldCheck { entry.didCheckExpectedDiskSpace = true }
            map[taskID] = entry
            return (shouldCheck, entry.destinationURL, entry.diskSpaceChecker, entry.onProgress)
        }
        guard let (shouldCheck, destinationURL, checker, onProgress) = snapshot else { return }

        if shouldCheck {
            let parentDir = destinationURL.deletingLastPathComponent()
            let requiredAdditional: Int64 =
                if EphemeralHTTPFetcher.sharesVolume(FileManager.default.temporaryDirectory, parentDir) {
                    max(0, totalBytesExpectedToWrite - totalBytesWritten)
                } else {
                    totalBytesExpectedToWrite
                }
            do {
                let available = try checker(parentDir)
                if available < requiredAdditional {
                    downloadTask.cancel()
                    let detail =
                        "Insufficient disk space: required \(requiredAdditional) additional bytes, available \(available) bytes."
                    finish(taskID: taskID, with: .failure(RackError.ioError(path: destinationURL.path, detail: detail)))
                    return
                }
            } catch let rackError as RackError {
                downloadTask.cancel()
                finish(taskID: taskID, with: .failure(rackError))
                return
            } catch {
                downloadTask.cancel()
                finish(
                    taskID: taskID,
                    with: .failure(RackError.ioError(path: parentDir.path, detail: error.localizedDescription))
                )
                return
            }
        }

        let expected: Int64? = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        onProgress?(HTTPDownloadProgress(bytesWritten: totalBytesWritten, totalBytesExpected: expected))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let taskID = downloadTask.taskIdentifier
        let context = tasks.withLock { map -> (URL, URL, String?, @Sendable () -> Date, Int64)? in
            guard var entry = map[taskID], !entry.cancelled, entry.continuation != nil else { return nil }
            entry.isPublishing = true
            map[taskID] = entry
            return (entry.sourceURL, entry.destinationURL, entry.ifNoneMatch, entry.nowProvider, entry.bytesWritten)
        }
        guard let (sourceURL, destinationURL, ifNoneMatch, nowProvider, fallbackBytes) = context else { return }

        guard let httpResponse = downloadTask.response as? HTTPURLResponse else {
            let detail = "Received non-HTTP response for \(CredentialRedactor.redact(sourceURL.absoluteString))."
            finish(taskID: taskID, with: .failure(RackError.networkError(detail: detail)))
            return
        }

        let headers = EphemeralHTTPFetcher.extractHeaders(from: httpResponse)
        if httpResponse.statusCode == 304 {
            let etag = EphemeralHTTPFetcher.headerValue("ETag", in: headers) ?? ifNoneMatch
            finish(
                taskID: taskID,
                with: .success(
                    HTTPDownloadResult(fileURL: destinationURL, statusCode: 304, etag: etag, bytesWritten: 0))
            )
            return
        }
        if let statusError = EphemeralHTTPFetcher.validateHTTPStatus(
            httpResponse.statusCode,
            headers: headers,
            url: sourceURL,
            now: nowProvider()
        ) {
            finish(taskID: taskID, with: .failure(statusError))
            return
        }

        let result = EphemeralHTTPFetcher.commitStagedFile(
            from: location,
            to: destinationURL,
            statusCode: httpResponse.statusCode,
            etag: EphemeralHTTPFetcher.headerValue("ETag", in: headers),
            fallbackBytes: fallbackBytes
        )
        finish(taskID: taskID, with: result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let entry = tasks.withLock { $0.removeValue(forKey: task.taskIdentifier) }
        guard let entry, let continuation = entry.continuation else { return }

        if let error {
            if let urlError = error as? URLError {
                continuation.resume(
                    throwing: DownloadTransportError(
                        code: urlError.code, underlyingMessage: urlError.localizedDescription)
                )
            } else {
                continuation.resume(
                    throwing: RackError.networkError(detail: CredentialRedactor.redact(error.localizedDescription))
                )
            }
            return
        }
        if let httpResponse = task.response as? HTTPURLResponse {
            let headers = EphemeralHTTPFetcher.extractHeaders(from: httpResponse)
            if httpResponse.statusCode == 304 {
                let etag = EphemeralHTTPFetcher.headerValue("ETag", in: headers) ?? entry.ifNoneMatch
                continuation.resume(
                    returning: HTTPDownloadResult(
                        fileURL: entry.destinationURL,
                        statusCode: 304,
                        etag: etag,
                        bytesWritten: 0
                    )
                )
                return
            }
            if let statusError = EphemeralHTTPFetcher.validateHTTPStatus(
                httpResponse.statusCode,
                headers: headers,
                url: entry.sourceURL,
                now: entry.nowProvider()
            ) {
                continuation.resume(throwing: statusError)
                return
            }
        }
        continuation.resume(throwing: RackError.networkError(detail: "Download completed without file output."))
    }
}

private final class DownloadCancellationHandle: @unchecked Sendable {
    private struct State {
        var cancelled = false
        var multiplexer: HTTPDownloadDelegateMultiplexer?
        var taskID: Int?
    }

    private let state = Mutex(State())

    func attachAndStart(
        multiplexer: HTTPDownloadDelegateMultiplexer,
        task: URLSessionDownloadTask,
        taskState: HTTPDownloadDelegateMultiplexer.TaskState,
        continuation: CheckedContinuation<HTTPDownloadResult, any Error>
    ) {
        let shouldCancel = state.withLock { locked -> Bool in
            if locked.cancelled { return true }
            locked.multiplexer = multiplexer
            locked.taskID = task.taskIdentifier
            var mutableState = taskState
            mutableState.continuation = continuation
            multiplexer.register(taskID: task.taskIdentifier, state: mutableState)
            return false
        }
        if shouldCancel {
            task.cancel()
            continuation.resume(throwing: RackError.networkError(detail: "Download was cancelled."))
        } else {
            task.resume()
        }
    }

    func cancel() {
        let target = state.withLock { locked -> (HTTPDownloadDelegateMultiplexer?, Int?) in
            locked.cancelled = true
            let pair = (locked.multiplexer, locked.taskID)
            locked.multiplexer = nil
            locked.taskID = nil
            return pair
        }
        if let multiplexer = target.0, let taskID = target.1 {
            multiplexer.cancel(taskID: taskID)
        }
    }
}

func performStreamingDownload(
    using pooled: EphemeralHTTPFetcher.PooledDownloadSession,
    url: URL,
    to destinationURL: URL,
    headers: [String: String],
    ifNoneMatch: String?,
    timeoutTier: HTTPTimeoutTier,
    diskSpaceChecker: @escaping EphemeralHTTPFetcher.DiskSpaceChecker,
    nowProvider: @escaping @Sendable () -> Date,
    redirectValidator: (@Sendable (URL) throws(RackError) -> Void)?,
    onProgress: (@Sendable (HTTPDownloadProgress) -> Void)?
) async throws -> HTTPDownloadResult {
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.timeoutInterval = timeoutTier.requestTimeout
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    if let ifNoneMatch, !ifNoneMatch.isEmpty { request.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match") }

    let handle = DownloadCancellationHandle()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            let task = pooled.session.downloadTask(with: request)
            let taskState = HTTPDownloadDelegateMultiplexer.TaskState(
                sourceURL: url,
                destinationURL: destinationURL,
                ifNoneMatch: ifNoneMatch,
                diskSpaceChecker: diskSpaceChecker,
                nowProvider: nowProvider,
                redirectValidator: redirectValidator,
                onProgress: onProgress,
                task: task,
                continuation: nil
            )
            handle.attachAndStart(
                multiplexer: pooled.multiplexer,
                task: task,
                taskState: taskState,
                continuation: continuation
            )
        }
    } onCancel: {
        handle.cancel()
    }
}
