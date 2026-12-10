import Foundation

/// Cancellable upload transport. Delegate callbacks retain at most 200 response bytes.
/// Set `reuseSession: true` to reuse one URLSession across sequential files in a sweep, then call
/// `finish()` when the sweep ends.
final class LogUploadHTTP: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let responseLimit = 200
    private let lock = NSLock()
    private let configuration: URLSessionConfiguration
    private let reuseSession: Bool
    private var session: URLSession?
    private var done: DispatchSemaphore?
    private var task: URLSessionUploadTask?
    private var cancelled = false
    private var response: HTTPURLResponse?
    private var responseBytes = Data()
    private var result = LogUploader.Outcome.failed("no response")

    init(configuration: URLSessionConfiguration = .ephemeral, reuseSession: Bool = false) {
        self.configuration = configuration
        self.reuseSession = reuseSession
        super.init()
    }

    var bufferedResponseBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return responseBytes.count
    }

    func send(_ request: URLRequest, file: URL) -> LogUploader.Outcome {
        let semaphore = DispatchSemaphore(value: 0)
        let activeSession: URLSession
        lock.lock()
        if cancelled {
            let existing = session
            session = nil
            lock.unlock()
            existing?.invalidateAndCancel()
            return .failed("cancelled")
        }
        if let existing = session {
            activeSession = existing
        } else {
            let created = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            session = created
            activeSession = created
        }
        response = nil
        responseBytes.removeAll(keepingCapacity: true)
        result = .failed("no response")
        done = semaphore
        let upload = activeSession.uploadTask(with: request, fromFile: file)
        task = upload
        upload.resume()
        lock.unlock()

        semaphore.wait()

        lock.lock()
        task = nil
        done = nil
        let outcome = result
        let wasCancelled = cancelled
        let toInvalidate: URLSession?
        if !reuseSession || wasCancelled {
            toInvalidate = session
            session = nil
        } else {
            toInvalidate = nil
        }
        lock.unlock()
        if wasCancelled {
            toInvalidate?.invalidateAndCancel()
        } else {
            toInvalidate?.finishTasksAndInvalidate()
        }
        return outcome
    }

    func finish() {
        lock.lock()
        let active = session
        session = nil
        lock.unlock()
        active?.finishTasksAndInvalidate()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let activeTask = task
        let activeSession = session
        if activeTask == nil { session = nil }
        lock.unlock()
        activeTask?.cancel()
        if activeTask == nil { activeSession?.invalidateAndCancel() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        self.response = response as? HTTPURLResponse
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        responseBytes.append(contentsOf: data.prefix(Self.responseLimit - responseBytes.count))
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        if cancelled {
            result = .failed("cancelled")
        } else if let error {
            result = .failed(error.localizedDescription)
        } else if let response {
            let text = String(decoding: responseBytes, as: UTF8.self)
            result = (200..<300).contains(response.statusCode) ? .accepted : .failed("HTTP \(response.statusCode) \(text)")
        }
        let semaphore = done
        lock.unlock()
        semaphore?.signal()
    }

    /// The Authorization header must never follow a redirect.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
