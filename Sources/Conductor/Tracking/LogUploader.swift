import CryptoKit
import Foundation

/// Sends finished gesture logs and gesture check reports to the upload server (see ingest/),
/// which files them in the recordings bucket for analysis. Opt in per Mac in Settings > Data.
/// The server address and token come from the app bundle (build-app.sh writes them from
/// CONDUCTOR_UPLOAD_URL and CONDUCTOR_UPLOAD_TOKEN); a build without them has no uploader.
///
/// A sweep looks at the log folder and sends every file it hasn't sent before, except the log
/// being written. A file counts as sent only once the server accepts it, so a failed or
/// interrupted upload is tried again on the next sweep (with exponential backoff in production).
/// Logs are gzipped on the way (about ten times smaller); reports go as they are. All of it runs
/// on its own queue, never the camera's.
final class LogUploader: @unchecked Sendable {
    struct Config: Equatable {
        var url: URL
        var token: String

        init(url: URL, token: String) {
            self.url = url
            self.token = token
        }

        /// Reads ConductorUploadURL and ConductorUploadToken from an Info.plist dictionary. Nil
        /// unless both are there.
        init?(info: [String: Any]) {
            guard let url = (info["ConductorUploadURL"] as? String).flatMap(URL.init(string:)),
                  let token = info["ConductorUploadToken"] as? String, !token.isEmpty else { return nil }
            self.init(url: url, token: token)
        }
    }

    /// The two kinds of file the server takes, named as its URL paths.
    enum Kind: String {
        case recordings, reports

        init?(fileName: String) {
            if fileName.hasPrefix("gestures-"), fileName.hasSuffix(".jsonl") {
                self = .recordings
            } else if fileName.hasPrefix("gesture-check-"), fileName.hasSuffix(".json") {
                self = .reports
            } else {
                return nil
            }
        }
    }

    enum Outcome: Equatable {
        case accepted
        case failed(String)
    }

    /// Delivers one request whose body is the file, and waits for the answer. Replaced in tests.
    typealias Send = (URLRequest, URL) -> Outcome

    /// The server (and the Workers platform) won't take a body past this; a recording that
    /// gzips bigger is skipped for good rather than tried again every sweep.
    static let maxBytes = 100 << 20
    static let maxBackoff: TimeInterval = 3600
    static let sentKey = "uploadedLogs"
    static let installKey = "installID"

    struct RetryPolicy {
        var backoffBase: TimeInterval = 0
        var now: () -> Date = Date.init
    }

    let config: Config
    let installID: String
    private let directory: URL
    private let defaults: UserDefaults
    private let version: String?
    private let send: Send?
    private let httpConfiguration: URLSessionConfiguration?
    private let retryPolicy: RetryPolicy
    private let control = NSLock()
    private var enabled = true
    private var generation: UInt64 = 0
    private var activeHTTP: LogUploadHTTP?
    private var pendingSweep: (generation: UInt64, active: URL?, force: Bool)?
    private var sweepScheduled = false
    /// Owned by `queue`: exponential backoff state for automatic sweeps.
    private var consecutiveFailures = 0
    private var nextAllowedSweep: Date = .distantPast
    private var scheduledRetry: DispatchWorkItem?
    /// Serial; tests block on it to wait for a sweep.
    let queue = DispatchQueue(label: "conductor.log-upload", qos: .utility)

    init(config: Config, directory: URL = GestureLog.directory, defaults: UserDefaults = .standard,
         version: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
         httpConfiguration: URLSessionConfiguration? = nil, retryPolicy: RetryPolicy = RetryPolicy(),
         send: Send? = nil) {
        self.config = config
        self.directory = directory
        self.defaults = defaults
        self.version = version
        self.send = send
        self.httpConfiguration = httpConfiguration
        self.retryPolicy = retryPolicy
        installID = Self.installID(in: defaults)
    }

    /// A random ID for this Mac's copy of the app, made once and kept. It groups a Mac's
    /// recordings on the server without naming anyone.
    static func installID(in defaults: UserDefaults) -> String {
        if let id = defaults.string(forKey: installKey) { return id }
        let id = UUID().uuidString.lowercased()
        defaults.set(id, forKey: installKey)
        return id
    }

    /// Takes effect before returning, even while the upload queue is blocked on a request.
    /// Disabling invalidates queued sweeps; enabling needs a fresh sweep to resume work.
    func setEnabled(_ enabled: Bool) {
        control.lock()
        if self.enabled != enabled {
            self.enabled = enabled
            generation &+= 1
            pendingSweep = nil
            scheduledRetry?.cancel()
            scheduledRetry = nil
        }
        let active = enabled ? nil : activeHTTP
        control.unlock()
        active?.cancel()
    }

    /// Coalesces requested sweeps so repeated requests cannot build an unbounded backlog.
    /// Pass `force: true` for user-triggered "Upload Now" to bypass exponential backoff.
    func sweep(excluding active: URL? = nil, force: Bool = false) {
        control.lock()
        guard enabled else { control.unlock(); return }
        let forced = force || (pendingSweep?.force ?? false)
        pendingSweep = (generation, active, forced)
        if !sweepScheduled {
            sweepScheduled = true
            queue.async { [self] in drainSweeps() }
        }
        control.unlock()
    }

    private func authorized(_ expected: UInt64) -> Bool {
        control.lock(); defer { control.unlock() }
        return enabled && generation == expected
    }

    private func drainSweeps() {
        while true {
            control.lock()
            guard let sweep = pendingSweep else {
                sweepScheduled = false
                control.unlock()
                return
            }
            pendingSweep = nil
            control.unlock()
            guard authorized(sweep.generation) else { continue }
            performSweep(excluding: sweep.active, generation: sweep.generation, force: sweep.force)
        }
    }

    private func performSweep(excluding active: URL?, generation: UInt64, force: Bool) {
        if force {
            control.lock()
            scheduledRetry?.cancel()
            scheduledRetry = nil
            control.unlock()
        } else if retryPolicy.backoffBase > 0 {
            let remaining = nextAllowedSweep.timeIntervalSince(retryPolicy.now())
            if remaining > 0 {
                scheduleRetry(after: remaining, generation: generation)
                return
            }
        }
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let present = Set(files.map(\.lastPathComponent))
        let stored = defaults.stringArray(forKey: Self.sentKey) ?? []
        var sent = Set(stored).intersection(present)
        func save() { defaults.set(Array(sent).sorted(), forKey: Self.sentKey) }
        if sent.count != stored.count { save() }

        let transport: LogUploadHTTP?
        if send == nil {
            let configuration = (httpConfiguration?.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 60
            configuration.timeoutIntervalForResource = 30 * 60
            let http = LogUploadHTTP(configuration: configuration, reuseSession: true)
            control.lock()
            guard enabled && self.generation == generation else { control.unlock(); return }
            activeHTTP = http
            control.unlock()
            transport = http
        } else {
            transport = nil
        }
        defer {
            if let transport {
                control.lock()
                if activeHTTP === transport { activeHTTP = nil }
                control.unlock()
                transport.finish()
            }
        }

        var hadFailure = false
        for file in files {
            guard authorized(generation) else { return }
            let name = file.lastPathComponent
            guard file.standardizedFileURL != active?.standardizedFileURL, !sent.contains(name),
                  let kind = Kind(fileName: name) else { continue }
            let outcome = upload(file, as: kind, generation: generation, transport: transport)
            // An opt-out while a request was running must not record that request as accepted.
            guard authorized(generation) else { return }
            switch outcome {
            case .accepted:
                control.lock()
                guard enabled && self.generation == generation else { control.unlock(); return }
                sent.insert(name)
                save()
                control.unlock()
                consecutiveFailures = 0
                nextAllowedSweep = .distantPast
            case .failed(let reason):
                hadFailure = true
                NSLog("Conductor: upload of \(name) failed: \(reason)")
            }
            if case .failed(let reason) = outcome, retryPolicy.backoffBase > 0, Self.shouldStopSweepAndBackoff(reason) {
                break
            }
        }
        if hadFailure, retryPolicy.backoffBase > 0 {
            consecutiveFailures += 1
            let delay = min(Self.maxBackoff, retryPolicy.backoffBase * pow(2.0, Double(consecutiveFailures - 1)))
            nextAllowedSweep = retryPolicy.now().addingTimeInterval(delay)
            scheduleRetry(after: delay, generation: generation)
        }
        guard authorized(generation) else { return }
        GestureLog.prune(directory: directory, excluding: active)
    }

    private func scheduleRetry(after delay: TimeInterval, generation: UInt64) {
        control.lock()
        guard enabled && self.generation == generation else { control.unlock(); return }
        scheduledRetry?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.authorized(generation) else { return }
            self.sweep()
        }
        scheduledRetry = item
        control.unlock()
        queue.asyncAfter(deadline: .now() + max(0.05, delay), execute: item)
    }

    private static func shouldStopSweepAndBackoff(_ reason: String) -> Bool {
        let lower = reason.lowercased()
        return lower.contains("offline") || lower.contains("timed out") || lower.contains("cannot connect")
            || lower.contains("network connection") || lower.contains("http 5") || lower.contains("http 429")
    }

    private func upload(_ file: URL, as kind: Kind, generation: UInt64, transport: LogUploadHTTP?) -> Outcome {
        var body = file
        var name = file.lastPathComponent
        var contentType = "application/json"
        defer { if body != file { try? FileManager.default.removeItem(at: body) } }
        if kind == .recordings {
            body = FileManager.default.temporaryDirectory.appending(path: "\(name).\(UUID().uuidString).gz")
            name += ".gz"
            contentType = "application/gzip"
            do {
                try Gzip.compress(file, to: body, isCancelled: { !self.authorized(generation) })
            } catch {
                return .failed("\(error)")
            }
        }
        let size = (try? body.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size > Self.maxBytes {
            NSLog("Conductor: \(name) is \(size >> 20) MB gzipped, over the \(Self.maxBytes >> 20) MB upload limit; not sending it")
            return .accepted
        }
        guard authorized(generation) else { return .failed("cancelled") }
        guard let digest = try? Self.sha256(of: body) else { return .failed("couldn't read \(name) to checksum it") }
        var request = URLRequest(url: config.url.appending(path: "\(kind.rawValue)/\(name)"))
        request.httpMethod = "PUT"
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        // The server has R2 check the body against this, and refuses a different file under a name
        // it already has.
        request.setValue(digest, forHTTPHeaderField: "X-Conductor-SHA256")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(installID, forHTTPHeaderField: "X-Conductor-Install")
        if let version { request.setValue(version, forHTTPHeaderField: "X-Conductor-Version") }
        request.setValue(ProcessInfo.processInfo.operatingSystemVersionString, forHTTPHeaderField: "X-Conductor-OS")
        if let send {
            guard authorized(generation) else { return .failed("cancelled") }
            return send(request, body)
        }
        guard let transport, authorized(generation) else { return .failed("cancelled") }
        return transport.send(request, file: body)
    }

    /// Hex SHA-256 of a file, read in pieces.
    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty { hasher.update(data: data) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
