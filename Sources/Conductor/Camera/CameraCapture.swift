import AVFoundation
import Foundation

/// Thin AVCaptureSession wrapper. All session mutations run serialized on `queue`, and frames
/// arrive on `queue` through `onFrame`.
final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    let queue = DispatchQueue(label: "com.talix.conductor.camera", qos: .userInteractive)
    var onFrame: ((CMSampleBuffer) -> Void)?
    /// Runs on the capture queue with the dropped frame's timing and AVFoundation's reason.
    var onDroppedFrame: ((CMSampleBuffer, String?) -> Void)?
    /// Runs on the capture queue when the active camera fails, disconnects without fallback, or recovers.
    var onError: ((String?) -> Void)?
    /// Runs on the capture queue only when the active camera device actually changed.
    var onDeviceChanged: ((AVCaptureDevice?) -> Void)?

    private let output = AVCaptureVideoDataOutput()
    private let useBGRAForBenchmark: Bool
    private var configured = false
    private var wantsRunning = false
    private var input: AVCaptureDeviceInput?
    private var preferredDeviceID: String?
    private var resolution: Settings.CameraResolution = .standard480p
    private var preferHighFrameRate = false
    private var idleFrameRateRequested = false
    private var hardwareIdleActive = false
    private var observers: [NSObjectProtocol] = []
    private var _pixelFormat: OSType?
    private let formatLock = NSLock()

    var pixelFormat: OSType? {
        formatLock.lock(); defer { formatLock.unlock() }
        return _pixelFormat
    }

    private func setPixelFormat(_ format: OSType?) {
        formatLock.lock()
        _pixelFormat = format
        formatLock.unlock()
    }

    enum SetupError: Error { case noCamera, cannotAddInput, cannotAddOutput, unsupportedPixelFormat }

    /// CONDUCTOR_CAMERA_BGRA=1 keeps the old format for a local camera comparison.
    init(useBGRAForBenchmark: Bool = ProcessInfo.processInfo.environment["CONDUCTOR_CAMERA_BGRA"] == "1") {
        self.useBGRAForBenchmark = useBGRAForBenchmark
        super.init()
        installObservers()
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    static func preferredPixelFormat(from available: [OSType], useBGRAForBenchmark: Bool = false) -> OSType? {
        let preferences = useBGRAForBenchmark ? [kCVPixelFormatType_32BGRA] : [
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_32BGRA,
        ]
        return preferences.first(where: available.contains)
    }

    static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    /// Every connected camera, built-in first.
    static func availableDevices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video, position: .unspecified).devices
    }

    /// The camera to use: the chosen one if it's connected, otherwise a front-facing one, otherwise
    /// the first available.
    static func preferredDevice(id: String? = nil) -> AVCaptureDevice? {
        let devices = availableDevices()
        if let id, let chosen = devices.first(where: { $0.uniqueID == id }) { return chosen }
        return devices.first(where: { $0.position == .front }) ?? devices.first
    }

    static func isBuiltIn(id: String?) -> Bool {
        preferredDevice(id: id)?.deviceType == .builtInWideAngleCamera
    }

    /// Configures the capture session on `queue` so session state is never raced across threads.
    /// Resolves `device` on the caller's thread before entering `queue` to avoid stalling frames.
    func configure(deviceID: String?, resolution: Settings.CameraResolution = .standard480p,
                   preferHighFrameRate: Bool = false) throws {
        let resolvedDevice = Self.preferredDevice(id: deviceID)
        try queue.sync {
            preferredDeviceID = deviceID
            if configured {
                if let resolvedDevice, resolvedDevice.uniqueID != input?.device.uniqueID {
                    _ = switchDeviceOwned(to: resolvedDevice, notify: false)
                }
                applyCaptureSettingsOwned(resolution: resolution, preferHighFrameRate: preferHighFrameRate)
                return
            }
            guard let device = resolvedDevice else { throw SetupError.noCamera }
            self.resolution = resolution
            self.preferHighFrameRate = preferHighFrameRate
            session.beginConfiguration()
            defer { session.commitConfiguration() }

            let deviceInput = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(deviceInput) else { throw SetupError.cannotAddInput }
            session.addInput(deviceInput)
            self.input = deviceInput

            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(output) else {
                session.removeInput(deviceInput)
                self.input = nil
                throw SetupError.cannotAddOutput
            }
            session.addOutput(output)
            // Negotiate preset AFTER adding input and output so canSetSessionPreset checks the
            // actual camera's capabilities instead of failing input attachment on VGA-only cameras.
            reconcileSessionPresetLocked(for: resolution)
            guard let format = Self.preferredPixelFormat(from: output.availableVideoPixelFormatTypes,
                                                         useBGRAForBenchmark: useBGRAForBenchmark) else {
                session.removeOutput(output)
                session.removeInput(deviceInput)
                self.input = nil
                throw SetupError.unsupportedPixelFormat
            }
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format]
            setPixelFormat(format)
            configureActiveDeviceOwned(device, preferHighFrameRate: preferHighFrameRate)
            configured = true
        }
    }

    static func sessionPreset(for resolution: Settings.CameraResolution) -> AVCaptureSession.Preset {
        switch resolution {
        case .standard480p: return .vga640x480
        case .hd720p: return .hd1280x720
        }
    }

    /// Updates capture resolution and high-frame-rate preference while running.
    func applyCaptureSettings(resolution: Settings.CameraResolution, preferHighFrameRate: Bool) {
        queue.async { [self] in
            applyCaptureSettingsOwned(resolution: resolution, preferHighFrameRate: preferHighFrameRate)
        }
    }

    /// Reconciles `session.sessionPreset` to match `resolution` (falling back to 640×480 when HD
    /// is unsupported). Call inside `session.beginConfiguration() / commitConfiguration()`.
    private func reconcileSessionPresetLocked(for resolution: Settings.CameraResolution) {
        let targetPreset = Self.sessionPreset(for: resolution)
        if session.sessionPreset != targetPreset, session.canSetSessionPreset(targetPreset) {
            session.sessionPreset = targetPreset
        } else if !session.canSetSessionPreset(targetPreset),
                  session.sessionPreset != .vga640x480,
                  session.canSetSessionPreset(.vga640x480) {
            session.sessionPreset = .vga640x480
        }
    }

    private func applyCaptureSettingsOwned(resolution: Settings.CameraResolution, preferHighFrameRate: Bool) {
        let targetPreset = Self.sessionPreset(for: resolution)
        let settingsChanged = self.resolution != resolution || self.preferHighFrameRate != preferHighFrameRate
        let presetMismatch = session.sessionPreset != targetPreset && session.canSetSessionPreset(targetPreset)
        self.resolution = resolution
        self.preferHighFrameRate = preferHighFrameRate
        guard configured, settingsChanged || presetMismatch else { return }
        if session.sessionPreset != targetPreset {
            session.beginConfiguration()
            reconcileSessionPresetLocked(for: resolution)
            session.commitConfiguration()
        }
        if let device = input?.device, !idleFrameRateRequested {
            configureActiveDeviceOwned(device, preferHighFrameRate: preferHighFrameRate)
        }
    }

    /// Applies the active frame-rate ceiling while leaving `activeVideoMaxFrameDuration` at
    /// `.invalid` so auto-exposure can still slow shutter speed in dim lighting.
    private func applyActiveFrameRateLocked(_ device: AVCaptureDevice, preferHighFrameRate: Bool) {
        if preferHighFrameRate {
            let targetFps: Double = 60
            let supports60 = device.activeFormat.videoSupportedFrameRateRanges.contains {
                $0.minFrameRate <= targetFps && targetFps <= $0.maxFrameRate
            }
            if supports60 {
                device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(targetFps))
                device.activeVideoMaxFrameDuration = .invalid
                return
            }
        }
        device.activeVideoMinFrameDuration = .invalid
        device.activeVideoMaxFrameDuration = .invalid
    }

    /// Negotiates up to 60 fps when supported (without capping low-light auto-exposure) and ensures
    /// continuous auto-exposure and auto-focus stay active where supported on macOS.
    private func configureActiveDeviceOwned(_ device: AVCaptureDevice, preferHighFrameRate: Bool) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            applyActiveFrameRateLocked(device, preferHighFrameRate: preferHighFrameRate)
        } catch {
            // Device refused lock; keep default capture settings.
        }
    }

    /// Swaps the camera on a configured session without stopping it. Runs on the camera queue so it
    /// can't interleave with start, stop, or failover.
    /// Resolve the device on the caller's thread (`preferredDevice`): discovery can be slow, and
    /// this queue also carries frames.
    func switchDevice(to device: AVCaptureDevice?, preferredID: String? = nil) {
        queue.async { [self] in
            preferredDeviceID = preferredID
            guard configured, let device else { return }
            _ = switchDeviceOwned(to: device, notify: false)
        }
    }

    /// Camera queue only. Returns true only when the session input actually switched to `device`.
    @discardableResult
    private func switchDeviceOwned(to device: AVCaptureDevice, notify: Bool) -> Bool {
        guard device.uniqueID != input?.device.uniqueID else { return false }
        guard let newInput = try? AVCaptureDeviceInput(device: device) else {
            onError?("Couldn't switch camera to \(device.localizedName).")
            return false
        }
        session.beginConfiguration()
        if let input { session.removeInput(input) }
        var switched = false
        if session.canAddInput(newInput) {
            session.addInput(newInput)
            reconcileSessionPresetLocked(for: resolution)
            if let format = Self.preferredPixelFormat(from: output.availableVideoPixelFormatTypes,
                                                      useBGRAForBenchmark: useBGRAForBenchmark) {
                output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format]
                setPixelFormat(format)
                input = newInput
                idleFrameRateRequested = false
                hardwareIdleActive = false
                switched = true
            } else {
                session.removeInput(newInput)
                if let input { session.addInput(input) }
            }
        } else if let input {
            session.addInput(input)
        }
        session.commitConfiguration()
        if switched {
            if let device = input?.device {
                configureActiveDeviceOwned(device, preferHighFrameRate: preferHighFrameRate)
            }
            onError?(nil)
            if notify { onDeviceChanged?(input?.device) }
        } else {
            onError?("Couldn't switch camera to \(device.localizedName).")
        }
        return switched
    }

    /// Camera queue only. Drops hardware frame rate to 5 fps while idle (when the camera supports
    /// it) to save sensor and USB bus power, restoring default capture rate as soon as a hand
    /// returns. Returns true when hardware rate limiting is active so callers skip redundant
    /// software frame skipping.
    @discardableResult
    func setIdleFrameRateOwned(_ idle: Bool) -> Bool {
        guard configured, let device = input?.device else {
            idleFrameRateRequested = false
            hardwareIdleActive = false
            return false
        }
        guard idle != idleFrameRateRequested else { return hardwareIdleActive }
        idleFrameRateRequested = idle
        let targetFps: Double = 5
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if idle {
                let supportsLowFps = device.activeFormat.videoSupportedFrameRateRanges.contains {
                    $0.minFrameRate <= targetFps && targetFps <= $0.maxFrameRate
                }
                if supportsLowFps {
                    let duration = CMTime(value: 1, timescale: CMTimeScale(targetFps))
                    device.activeVideoMinFrameDuration = duration
                    device.activeVideoMaxFrameDuration = duration
                    hardwareIdleActive = true
                } else {
                    hardwareIdleActive = false
                }
            } else {
                hardwareIdleActive = false
                applyActiveFrameRateLocked(device, preferHighFrameRate: preferHighFrameRate)
            }
        } catch {
            // Some external/Continuity cameras reject frame-duration locks; software frame skipping runs instead.
            hardwareIdleActive = false
        }
        return hardwareIdleActive
    }

    /// Both checks run on the queue, in order. Checking `isRunning` before queueing raced: a stop
    /// right after a start saw "not running yet" and did nothing, leaving the camera on.
    func start() {
        queue.async { [self] in
            wantsRunning = true
            guard configured, input != nil else { return }
            _ = setIdleFrameRateOwned(false)
            if !session.isRunning { session.startRunning() }
        }
    }

    func stop() {
        queue.async { [self] in
            wantsRunning = false
            _ = setIdleFrameRateOwned(false)
            if session.isRunning { session.stopRunning() }
        }
    }

    /// Pure decision helper for camera recovery: only restarts capture when the user intends
    /// tracking to be running and an active input exists.
    static func shouldRestartSession(wantsRunning: Bool, isRunning: Bool, hasInput: Bool) -> Bool {
        wantsRunning && !isRunning && hasInput
    }

    private func restartIfWanted() {
        if Self.shouldRestartSession(wantsRunning: wantsRunning, isRunning: session.isRunning, hasInput: input != nil) {
            session.startRunning()
        }
    }

    private func handleDisconnected(deviceID disconnectedID: String?, fallback: AVCaptureDevice?) {
        guard configured, let currentID = input?.device.uniqueID,
              disconnectedID == nil || disconnectedID == currentID else { return }
        if let fallback, fallback.uniqueID != currentID, switchDeviceOwned(to: fallback, notify: true) {
            restartIfWanted()
        } else {
            session.beginConfiguration()
            if let input { session.removeInput(input) }
            input = nil
            idleFrameRateRequested = false
            hardwareIdleActive = false
            session.commitConfiguration()
            if wantsRunning {
                onError?("Camera disconnected. Reconnect a camera to resume tracking.")
            }
        }
    }

    private func handleConnected(candidate: AVCaptureDevice?) {
        guard configured, let candidate else { return }
        if input == nil || (preferredDeviceID != nil && candidate.uniqueID == preferredDeviceID && input?.device.uniqueID != preferredDeviceID) {
            if switchDeviceOwned(to: candidate, notify: true) {
                restartIfWanted()
            }
        }
    }

    private func installObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { [weak self] note in
            let disconnectedID = (note.object as? AVCaptureDevice)?.uniqueID
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self else { return }
                let fallback = Self.preferredDevice(id: nil)
                self.queue.async { self.handleDisconnected(deviceID: disconnectedID, fallback: fallback) }
            }
        })
        observers.append(center.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self, self.configured else { return }
                let desiredID = self.preferredDeviceID
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    let candidate = Self.preferredDevice(id: desiredID)
                    self?.queue.async { self?.handleConnected(candidate: candidate) }
                }
            }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            let message = error?.localizedDescription ?? "Camera error"
            self?.queue.async { [weak self] in
                guard let self, self.configured, self.wantsRunning else { return }
                self.onError?("Camera error: \(message)")
                self.restartIfWanted()
            }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self, self.wantsRunning else { return }
                self.onError?("Camera is busy in another app.")
            }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self else { return }
                if self.wantsRunning { self.onError?(nil) }
                self.restartIfWanted()
            }
        })
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        onFrame?(sampleBuffer)
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let reason = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason,
                                     attachmentModeOut: nil) as? String
        onDroppedFrame?(sampleBuffer, reason)
    }
}
