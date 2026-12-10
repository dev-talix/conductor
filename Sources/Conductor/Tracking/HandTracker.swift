import Vision
import CoreMedia
import CoreVideo

/// Wraps VNDetectHumanHandPoseRequest with optional dynamic ROI cropping, temporal hand-identity
/// stabilization, pre-recognition joint smoothing, and wrist carry. Call `detect` from the camera
/// queue; it is synchronous and takes a few milliseconds per frame on Apple silicon.
final class HandTracker {
    private let request: VNDetectHumanHandPoseRequest
    private let minimumJointConfidence: Float
    private var wrists = WristCarry()
    private var roi = HandROI()
    private var identity = HandIdentityTracker()
    private var smoother = JointSmoother()

    /// Controlled from the camera queue via `configure(dynamicROI:preRecognitionSmoothing:)`.
    private var dynamicROIEnabled = false
    private var preRecognitionSmoothing = true

    init(maximumHands: Int = 2, minimumJointConfidence: Float = 0.3) {
        request = VNDetectHumanHandPoseRequest()
        request.maximumHandCount = maximumHands
        self.minimumJointConfidence = minimumJointConfidence
    }

    func configure(dynamicROI: Bool, preRecognitionSmoothing: Bool) {
        if dynamicROIEnabled != dynamicROI {
            dynamicROIEnabled = dynamicROI
            roi.reset()
        }
        if self.preRecognitionSmoothing != preRecognitionSmoothing {
            self.preRecognitionSmoothing = preRecognitionSmoothing
            smoother.reset()
        }
    }

    func reset() {
        wrists = WristCarry()
        roi.reset()
        identity.reset()
        smoother.reset()
    }

    /// `time` is the frame's time on the clock the rest of the frame uses; a wrist that has left
    /// the picture is carried against it (see WristCarry).
    func detect(in sampleBuffer: CMSampleBuffer, at time: TimeInterval) -> [HandPose] {
        let handler = VNImageRequestHandler(cmSampleBuffer: sampleBuffer, orientation: .up, options: [:])
        return detect(using: handler, frameAspect: Self.aspectRatio(of: sampleBuffer), at: time)
    }

    /// Reuses an existing Vision request handler so hand and face detection share image conversion.
    func detect(using handler: VNImageRequestHandler, frameAspect: CGFloat = HandPose.baselineAspect,
                at time: TimeInterval) -> [HandPose] {
        let region = roi.nextRegion(enabled: dynamicROIEnabled)
        request.regionOfInterest = region
        do {
            try handler.perform([request])
        } catch {
            roi.reset()
            return []
        }
        let raw = (request.results ?? []).compactMap { convert($0, region: region, frameAspect: frameAspect) }
        // Stabilize hand identity and chirality BEFORE WristCarry so chirality flickers never
        // discard a carried wrist or swap left/right hands.
        let tracked = identity.update(raw, at: time)
        let smoothed = preRecognitionSmoothing ? smoother.smooth(tracked, at: time) : tracked
        let restored = wrists.restore(smoothed, at: time)
        roi.observe(hands: restored, usedRegion: region, enabled: dynamicROIEnabled)
        return restored
    }

    static func aspectRatio(of sampleBuffer: CMSampleBuffer) -> CGFloat {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return HandPose.baselineAspect }
        let width = CVPixelBufferGetWidth(pixels)
        let height = CVPixelBufferGetHeight(pixels)
        guard width > 0, height > 0 else { return HandPose.baselineAspect }
        return CGFloat(width) / CGFloat(height)
    }

    private func convert(_ observation: VNHumanHandPoseObservation, region: CGRect, frameAspect: CGFloat) -> HandPose? {
        guard let all = try? observation.recognizedPoints(.all) else { return nil }
        var joints: [HandJoint: CGPoint] = [:]
        var confidence: [HandJoint: Float] = [:]
        for joint in HandJoint.allCases {
            guard let point = all[joint.visionName], point.confidence >= minimumJointConfidence else { continue }
            joints[joint] = HandROI.remap(point.location, from: region)
            confidence[joint] = point.confidence
        }
        // A hand needs its wrist or, failing that, the index knuckle a carried wrist hangs from.
        guard joints[.wrist] != nil || joints[.indexMCP] != nil else { return nil }
        let chirality: Chirality
        switch observation.chirality {
        case .left: chirality = .left
        case .right: chirality = .right
        default: chirality = .unknown
        }
        return HandPose(joints: joints, confidence: confidence, chirality: chirality, frameAspect: frameAspect)
    }
}

extension HandJoint {
    var visionName: VNHumanHandPoseObservation.JointName {
        switch self {
        case .wrist: return .wrist
        case .thumbCMC: return .thumbCMC
        case .thumbMP: return .thumbMP
        case .thumbIP: return .thumbIP
        case .thumbTip: return .thumbTip
        case .indexMCP: return .indexMCP
        case .indexPIP: return .indexPIP
        case .indexDIP: return .indexDIP
        case .indexTip: return .indexTip
        case .middleMCP: return .middleMCP
        case .middlePIP: return .middlePIP
        case .middleDIP: return .middleDIP
        case .middleTip: return .middleTip
        case .ringMCP: return .ringMCP
        case .ringPIP: return .ringPIP
        case .ringDIP: return .ringDIP
        case .ringTip: return .ringTip
        case .littleMCP: return .littleMCP
        case .littlePIP: return .littlePIP
        case .littleDIP: return .littleDIP
        case .littleTip: return .littleTip
        }
    }

    /// Bones drawn in the preview overlay, as (parent, child) pairs.
    static let bones: [(HandJoint, HandJoint)] = [
        (.wrist, .thumbCMC), (.thumbCMC, .thumbMP), (.thumbMP, .thumbIP), (.thumbIP, .thumbTip),
        (.wrist, .indexMCP), (.indexMCP, .indexPIP), (.indexPIP, .indexDIP), (.indexDIP, .indexTip),
        (.wrist, .middleMCP), (.middleMCP, .middlePIP), (.middlePIP, .middleDIP), (.middleDIP, .middleTip),
        (.wrist, .ringMCP), (.ringMCP, .ringPIP), (.ringPIP, .ringDIP), (.ringDIP, .ringTip),
        (.wrist, .littleMCP), (.littleMCP, .littlePIP), (.littlePIP, .littleDIP), (.littleDIP, .littleTip),
        (.indexMCP, .middleMCP), (.middleMCP, .ringMCP), (.ringMCP, .littleMCP),
    ]
}
