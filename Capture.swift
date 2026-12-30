import AppKit
import ScreenCaptureKit
import VideoToolbox
import ApplicationServices

// Periodic keyframes cost 25-100 P-frames each (measured: ~0.6-0.8 MB vs 8-33 KB at 1440p60 20 Mbps),
// a burst every interval that queues behind itself on a slow link. A 0.10 viewer asks for one when it
// needs it, so it only gets a 60 s safety keyframe that bounds any corruption nobody detected.
// 0.8/0.9 viewers never ask after a renderer failure, so they keep the 2 s interval.
func keyframeInterval(fps: Int, onDemand: Bool) -> (frames: Int, seconds: Int) {
    onDemand ? (fps * 60, 60) : (fps * 2, 2)
}
enum EncodedFrame { case message(Data), dropped, failed }
// Called once per second per stream. ACK peers use a share of the connection's bitrate ceiling.
// Congestion: captures arriving with both slots full, encoder-output -> send-done time
// over three frame intervals, or RTT above the 30 s minimum by max(20 ms, that minimum).
// Congestion cuts 30% (then holds 2 s so the queue can drain); 5 calm seconds start +5% of the ceiling per second.
struct BitrateController {
    let ceiling: Int, floor: Int
    private(set) var target: Int
    private var calm = 0, hold = 0
    private var rtts = [Double]()
    init(ceilingBps: Int, floorBps: Int = 500_000) {
        ceiling = ceilingBps; floor = min(ceilingBps, max(100_000, floorBps)); target = ceilingBps
    }
    // An asynchronous cut can land just before a regular tick. Include that partial second in the hold.
    mutating func cutForBlockedWindow() -> Bool {
        guard hold == 0, target > floor else { return false }
        target = max(floor, Int(Double(target) * 0.7))
        calm = 0; hold = 3
        return true
    }
    // Returns true when the target changed.
    mutating func update(skipped: Int, sendMs: Double?, rttMs: Double?, frameMs: Double, deliveryMs: Double? = nil) -> Bool {
        var rttRise = false
        if let r = rttMs {
            rtts.append(r); if rtts.count > 30 { rtts.removeFirst() }
            let base = rtts.min()!
            rttRise = r > base + max(20, base)
        }
        // ACK delay also includes viewer scheduling. Cut only when sustained delay
        // coincides with actual capture backpressure, not for one late ACK.
        let congested: Bool
        if let deliveryMs { congested = skipped >= 2 && deliveryMs > 3 * frameMs }
        else { congested = skipped >= 2 || rttRise || (sendMs ?? 0) > 3 * frameMs }
        let old = target, held = hold > 0
        if held { hold -= 1 }
        if congested {
            calm = 0
            if !held { target = max(floor, Int(Double(target) * 0.7)); hold = 2 }
        } else if let deliveryMs, deliveryMs > 3 * frameMs {
            // Delay alone cannot justify a cut, but it is not evidence of recovery.
            calm = 0
        } else {
            calm += 1
            if calm >= 5 { target = min(ceiling, target + max(250_000, ceiling / 20)) }
        }
        return target != old
    }
}
// Peak data rate in sixteenths of the average bitrate in bytes: 1.5x (as before 0.16) unless quality
// priority, which lets a scene change take 2.5x for a sharper first frame at some latency cost.
func peakSixteenths(_ priority: StreamPriority?) -> Int { priority == .quality ? 5 : 3 }
final class VideoEncoder {
    static let supportsHardwareHEVC: Bool = {
        var created: VTCompressionSession?
        let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        guard VTCompressionSessionCreate(allocator: nil, width: 1280, height: 720, codecType: kCMVideoCodecType_HEVC, encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created) == noErr, let s = created else { return false }
        defer { VTCompressionSessionInvalidate(s) }
        return VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel) == noErr
    }()

    private let session: VTCompressionSession
    let effectiveQuality: EffectiveQuality
    private let stream: UInt8?
    private let onOutput: (EncodedFrame) -> Void

    private static func makeSession(width: Int, height: Int, quality: EffectiveQuality, onDemandKeyframes: Bool) -> VTCompressionSession? {
        var created: VTCompressionSession?
        // Not low-latency rate control: measured at 1440p60 5 Mbps it dropped 184-186 of 300 frames
        // (normal control dropped none) for under 1 ms of encode time, which fights the adaptive bitrate.
        let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        let codec: CMVideoCodecType = quality.codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let imageAttrs: CFDictionary? = (quality.codec == .hevc && quality.chroma == .yuv444)
            ? [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange] as CFDictionary
            : nil
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: codec, encoderSpecification: spec, imageBufferAttributes: imageAttrs, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created) == noErr, let session = created else { return nil }
        let profile: CFString = quality.codec == .h264
            ? kVTProfileLevel_H264_High_AutoLevel
            : (quality.chroma == .yuv444 ? ("HEVC_Main444_AutoLevel" as CFString) : kVTProfileLevel_HEVC_Main_AutoLevel)
        let avgBitrate = quality.bitrateMbps * 1_000_000
        let peakBytesPerSecond = quality.bitrateMbps * 1_000_000 * peakSixteenths(quality.priority) / 16 // bytes/sec
        let fps = quality.fps.rawValue
        let keyframes = keyframeInterval(fps: fps, onDemand: onDemandKeyframes)
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: profile,
            kVTCompressionPropertyKey_AverageBitRate: avgBitrate,
            kVTCompressionPropertyKey_DataRateLimits: [peakBytesPerSecond, 1],
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: keyframes.frames,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: keyframes.seconds,
        ]
        guard VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary) == noErr else {
            VTCompressionSessionInvalidate(session)
            return nil
        }
        // Optional hints, set one by one so an encoder that rejects one still starts.
        if let priority = quality.priority {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: (priority == .speed) as CFBoolean)
            if priority == .speed { VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber) }
        }
        guard VTCompressionSessionPrepareToEncodeFrames(session) == noErr else {
            VTCompressionSessionInvalidate(session)
            return nil
        }
        return session
    }

    // onOutput runs on a VideoToolbox thread. `.dropped` is a frame the rate controller skipped, which
    // leaves the reference chain intact; `.failed` means the viewer needs a keyframe.
    init(width: Int, height: Int, quality: EffectiveQuality = .legacyDefaults, stream: UInt8? = nil, onDemandKeyframes: Bool = false, onOutput: @escaping (EncodedFrame) -> Void) throws {
        var resolved = quality
        func make(_ q: EffectiveQuality) -> VTCompressionSession? {
            Self.makeSession(width: width, height: height, quality: q, onDemandKeyframes: onDemandKeyframes)
        }
        var created = make(resolved)
        if created == nil, resolved.codec == .hevc && resolved.chroma == .yuv444 {
            resolved.chroma = .yuv420
            created = make(resolved)
        }
        guard let session = created else { throw WireError.invalid }
        self.session = session
        self.effectiveQuality = resolved
        self.stream = stream
        self.onOutput = onOutput
    }
    deinit { VTCompressionSessionInvalidate(session) }
    // Blocks until every submitted frame has been output, so a temporary property applies to them alone.
    func completeFrames() { VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) }
    // Live change; both properties are accepted mid-session (measured, output follows within a second).
    func setBitrate(_ bps: Int) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bps as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: [bps * peakSixteenths(effectiveQuality.priority) / 16, 1] as CFArray)
    }
    // `timing` (without the encode time) goes into the frame for 0.10 viewers; `capturedAt` is mach host time.
    func encode(_ pixel: CVImageBuffer, time: CMTime, keyframe: Bool, timing: FrameTiming? = nil, capturedAt: UInt64 = 0) -> Bool {
        let options = keyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let codec = effectiveQuality.codec, stream = stream
        return VTCompressionSessionEncodeFrame(session, imageBuffer: pixel, presentationTimeStamp: time, duration: .invalid, frameProperties: options, infoFlagsOut: nil) { [onOutput] status, flags, sample in
            guard status == noErr else { onOutput(.failed); return }
            // A frame the encoder drops arrives with .frameDropped; a 0.10 viewer re-asks for a keyframe after 2 s if needed.
            guard let sample else { onOutput(flags.contains(.frameDropped) ? .dropped : .failed); return }
            var t = timing
            t?.encodeTenthsMs = FrameTiming(encodeMs: hostTimeMs(since: capturedAt), skipped: 0, bitrateBps: 0).encodeTenthsMs
            onOutput(videoMessage(sample, codec: codec, stream: stream, timing: t).map { .message($0) } ?? .failed)
        } == noErr
    }
}
private let hostTimebase: mach_timebase_info_data_t = { var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return t }()
func hostTimeMs(since start: UInt64, now: UInt64 = mach_absolute_time()) -> Double {
    guard start > 0, now > start else { return 0 }
    return Double(now - start) * Double(hostTimebase.numer) / Double(hostTimebase.denom) / 1_000_000
}
final class DisplayModeLease {
    private let lock = NSLock()
    private var undo: (() -> Void)?
    private init(_ undo: (() -> Void)? = nil) { self.undo = undo }

    // Requests use backing pixels. An odd dimension cannot match a 2x mode exactly.
    static func matches(width: Int, height: Int, pixelWidth: Int, pixelHeight: Int,
                        requestedWidth: Int, requestedHeight: Int, scale: Int) -> Bool {
        (scale == 1 || scale == 2) && width > 0 && height > 0 &&
        pixelWidth == requestedWidth && pixelHeight == requestedHeight &&
        pixelWidth % scale == 0 && pixelHeight % scale == 0 &&
        width == pixelWidth / scale && height == pixelHeight / scale
    }

    // Compare the workspace in points, not the panel's backing pixels. A different
    // scale is preferable to a large change in window size or aspect ratio.
    static func distance(width: Int, height: Int, scale: Int, requestedWidth: Int, requestedHeight: Int, requestedScale: Int) -> Double {
        let x = log(Double(width) * Double(requestedScale) / Double(requestedWidth))
        let y = log(Double(height) * Double(requestedScale) / Double(requestedHeight))
        // For a smaller workspace, prefer a Retina backing that can supply the
        // requested pixels over upscaling a low-resolution capture.
        let undersized = width * scale < requestedWidth || height * scale < requestedHeight
        let penalty = (undersized ? 0.10 : 0) + (scale == requestedScale ? 0 : 0.05)
        return abs(x - y) + abs(x) + abs(y) + penalty
    }

    static func acquire(_ id: CGDirectDisplayID, width: Int, height: Int, scale: Int) -> DisplayModeLease? {
        func fits(_ mode: CGDisplayMode) -> Bool {
            matches(width: mode.width, height: mode.height, pixelWidth: mode.pixelWidth,
                    pixelHeight: mode.pixelHeight, requestedWidth: width, requestedHeight: height, scale: scale)
        }
        guard width > 0, height > 0, scale == 1 || scale == 2,
              let original = CGDisplayCopyDisplayMode(id) else { return nil }
        if fits(original) { return DisplayModeLease() }
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
              let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] else { return nil }
        func rank(_ mode: CGDisplayMode) -> (Double, Double) {
            let score = distance(width: mode.width, height: mode.height, scale: mode.pixelWidth / mode.width,
                                 requestedWidth: width, requestedHeight: height, requestedScale: scale)
            return (score, abs(mode.refreshRate - original.refreshRate))
        }
        let candidates = modes.filter {
            $0.width > 0 && $0.height > 0 && $0.isUsableForDesktopGUI() && $0.ioFlags & UInt32(kDisplayModeSafeFlag) != 0
        }

        func sameDisplay() -> Bool {
            CGDisplayIsOnline(id) != 0 && CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() == uuid
        }
        func restoreOriginal() {
            // Adding another virtual display can invalidate cached mode objects.
            let fresh = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode]
            let mode = fresh?.first { $0.width == original.width && $0.height == original.height &&
                $0.pixelWidth == original.pixelWidth && $0.pixelHeight == original.pixelHeight &&
                $0.ioFlags == original.ioFlags && abs($0.refreshRate - original.refreshRate) < 0.01 }
            _ = apply(mode ?? original, to: id)
        }
        guard sameDisplay() else { return nil }
        let w = width / scale, h = height / scale
        let exactWorkspace = { (m: CGDisplayMode) in m.width == w && m.height == h }
        let target = candidates.min(by: { rank($0) < rank($1) })
        var applied: CGDisplayMode?
        // A scaled 4K viewer sends 5120x2880 at 2x. Its desktop is 2560x1440,
        // even if the physical host can supply that workspace only at 1x.
        if width % scale == 0, height % scale == 0, !exactWorkspace(original),
           !candidates.contains(where: exactWorkspace),
           applyAdditionalMode(id, width: w, height: h) {
            guard sameDisplay() else { return nil }
            guard let mode = CGDisplayCopyDisplayMode(id), exactWorkspace(mode) else {
                restoreOriginal()
                return nil
            }
            applied = mode
        } else {
            guard let target, rank(target) < rank(original) else { return DisplayModeLease() }
            guard sameDisplay() else { return nil }
            let changed = apply(target, to: id)
            guard sameDisplay() else { return nil }
            if changed, let mode = CGDisplayCopyDisplayMode(id), mode.width == target.width,
               mode.height == target.height, mode.pixelWidth == target.pixelWidth,
               mode.pixelHeight == target.pixelHeight { applied = mode }
        }
        guard let applied else {
            restoreOriginal()
            return nil
        }
        return DisplayModeLease {
            guard sameDisplay(), let current = CGDisplayCopyDisplayMode(id), current.width == applied.width,
                  current.height == applied.height, current.pixelWidth == applied.pixelWidth,
                  current.pixelHeight == applied.pixelHeight,
                  current.ioDisplayModeID == applied.ioDisplayModeID,
                  current.refreshRate == applied.refreshRate else { return }
            restoreOriginal()
        }
    }

    // CoreGraphics omits some safe 1x modes. Only use the known 212-byte
    // description layout; an unavailable symbol or unknown layout falls back.
    private static func applyAdditionalMode(_ id: CGDirectDisplayID, width: Int, height: Int) -> Bool {
        let handle = UnsafeMutableRawPointer(bitPattern: -2)
        guard let countFn = dlsym(handle, "CGSGetNumberOfDisplayModes"),
              let readFn = dlsym(handle, "CGSGetDisplayModeDescriptionOfLength"),
              let setFn = dlsym(handle, "CGSConfigureDisplayMode") else { return false }
        let count = unsafeBitCast(countFn, to: (@convention(c) (UInt32, UnsafeMutablePointer<Int32>) -> Int32).self)
        let read = unsafeBitCast(readFn, to: (@convention(c) (UInt32, Int32, UnsafeMutableRawPointer, Int32) -> Int32).self)
        let set = unsafeBitCast(setFn, to: (@convention(c) (CGDisplayConfigRef, UInt32, Int32) -> Int32).self)
        var n: Int32 = 0
        guard count(id, &n) == 0, (1...4096).contains(n) else { return false }
        for i in 0..<n {
            var m = [UInt32](repeating: 0, count: 53)
            guard m.withUnsafeMutableBytes({ read(id, i, $0.baseAddress!, 212) }) == 0,
                  m[46] == 212, m[0] == i, m[49] == i, m[1] == 1,
                  m[48] & UInt32(kDisplayModeSafeFlag | kDisplayModeValidFlag) == UInt32(kDisplayModeSafeFlag | kDisplayModeValidFlag),
                  m[2] == width, m[3] == height, m[50] == width, m[51] == height,
                  Float(bitPattern: m[52]) == 1, m[9] >= 30 else { continue }
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
            guard set(config, id, i) == 0 else { CGCancelDisplayConfiguration(config); return false }
            return CGCompleteDisplayConfiguration(config, .forSession) == .success
        }
        return false
    }

    private static func apply(_ mode: CGDisplayMode, to id: CGDirectDisplayID) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        guard CGConfigureDisplayWithDisplayMode(config, id, mode, nil) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }

    func restore() {
        lock.lock()
        let action = undo
        undo = nil
        lock.unlock()
        action?()
    }
}

final class VirtualDisplay {
    static var isAvailable: Bool { PulsarVirtualDisplayAPIAvailable() }
    private var handle: NSObject?
    let displayID: CGDirectDisplayID
    let pixelWidth: Int
    let pixelHeight: Int
    let scale: Int

    init?(width: Int, height: Int, scale: Int) {
        guard Self.isAvailable,
              (640...6016).contains(width), (480...3384).contains(height),
              scale == 1 || scale == 2 else { return nil }
        let pointW = scale == 2 ? width / 2 : width
        let pointH = scale == 2 ? height / 2 : height
        let pixelW = pointW * scale
        let pixelH = pointH * scale

        var preIDs = [CGDirectDisplayID](repeating: 0, count: 32)
        var preCount: UInt32 = 0
        CGGetOnlineDisplayList(32, &preIDs, &preCount)
        let preList = preIDs.prefix(Int(preCount))

        var createdID: CGDirectDisplayID = 0
        guard let disp = PulsarCreateVirtualDisplay(UInt32(pixelW), UInt32(pixelH), UInt32(scale), &createdID),
              createdID != 0,
              !preList.contains(createdID) else { return nil }

        self.handle = disp
        self.displayID = createdID
        self.pixelWidth = pixelW
        self.pixelHeight = pixelH
        self.scale = scale

    }

    func destroy() { handle = nil }
    deinit { handle = nil }
}

// The corresponding surface is already held by lastPixel. Only replacement loses a frame.
struct CaptureSlots {
    private(set) var inFlight = 0
    private var pending: (time: CMTime, captured: UInt64)?
    var hasPending: Bool { pending != nil }

    mutating func offer(time: CMTime, captured: UInt64) -> Bool {
        guard inFlight < 2 else {
            pending = (time, captured)
            return false
        }
        inFlight += 1
        return true
    }

    mutating func release() -> (time: CMTime, captured: UInt64)? {
        if let pending {
            self.pending = nil
            return pending // Transfer the slot directly to the latest capture.
        }
        if inFlight > 0 { inFlight -= 1 }
        return nil
    }
}

final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
    var stream: SCStream?
    // Complete once the encoded output is released by the network or canceled before sending.
    var onFrame: ((Data, @escaping () -> Void) -> Void)?
    var onError: ((String) -> Void)?
    var rect = CGRect.zero
    var displayID: CGDirectDisplayID = 0
    var outputSize = (width: 0, height: 0)
    // Viewer screen id written into every frame; nil keeps the 0.8 wire format.
    var streamIndex: UInt8?
    var active = false
    private var stopped = false
    private let queue = DispatchQueue(label: "Pulsar.capture")
    private var encoder: VideoEncoder?
    // Owned by queue. Coalesce before encoding while two are in flight; dropping an
    // encoded frame would break the decoder's reference chain.
    private var slots = CaptureSlots()
    private var needsKeyframe = true
    // Owned by queue. `timing`: the viewer announced 0.10 timing support. `bitrate` is nil when the
    // viewer turned automatic adjustment off or is older than 0.10.
    private var timing = false
    private var bitrate: BitrateController?
    private var ceilingBps = 0, fps = 30
    private var skippedSinceFrame = 0, skippedThisSecond = 0, fullSlotsThisSecond = 0
    private var sendMsSum = 0.0, sendCount = 0
    private var feedbackWarmupTicks = 2
    // Owned by queue. ScreenCaptureKit sends nothing while the screen is still, so the last frame of an
    // animation stays as encoded mid-motion. After `refineDelay`
    // without a new frame, the newest frame is encoded once more at `refineBoost` times the bitrate.
    // Measured at 2560x1440 HEVC 4 Mbps: a scene change came out at 27-28 dB; one 3x refinement frame
    // raised it to 31 dB (4:2:0) and 37 dB (4:4:4), while unboosted repeats stayed near 31 dB.
    static let refineDelay = 0.2, refineBoost = 3
    private var lastPixel: CVImageBuffer?
    private var frameGeneration = 0
    private var keyframeRetryGeneration: Int?
    func requestKeyframe() {
        queue.async { [self] in
            // A failed encode leaves needsKeyframe set, but an idle screen has no
            // next capture. Coalesce requests per surface attempt, not per flag.
            guard self.active, self.keyframeRetryGeneration != self.frameGeneration else { return }
            self.keyframeRetryGeneration = self.frameGeneration
            self.needsKeyframe = true
            // ScreenCaptureKit need not deliver another frame on an idle desktop.
            // Reuse the last surface; a new capture supersedes this retry.
            let generation = self.frameGeneration
            self.queue.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                guard let self, self.needsKeyframe, self.frameGeneration == generation else { return }
                self.refine(generation)
            }
        }
    }
    // Live bitrate change: the running encoder and capture stay; the controller restarts from the new ceiling.
    func updateBitrate(ceilingBps: Int, floorBps: Int, adaptive: Bool) {
        queue.async {
            self.ceilingBps = ceilingBps
            self.bitrate = adaptive ? BitrateController(ceilingBps: ceilingBps, floorBps: floorBps) : nil
            self.encoder?.setBitrate(ceilingBps)
        }
    }
    func videoWindowBlocked() {
        queue.async {
            guard self.feedbackWarmupTicks == 0, self.slots.hasPending,
                  self.bitrate?.cutForBlockedWindow() == true, let b = self.bitrate else { return }
            self.encoder?.setBitrate(b.target)
            StreamPerformanceLog.shared.record(["side": "hostControl", "event": "blockedWindow", "targetBps": b.target,
                                                "stream": self.streamIndex.map(Int.init) ?? 0])
        }
    }
    // Called on main once per second; deliveryMs is ACK delay above the path minimum, not propagation RTT.
    func tick(rttMs: Double?, deliveryMs: Double? = nil, peakDeliveryMs: Double? = nil) {
        queue.async {
            let pressure = self.fullSlotsThisSecond, send = self.sendCount > 0 ? self.sendMsSum / Double(self.sendCount) : nil
            StreamPerformanceLog.shared.record(["side": "host", "stream": self.streamIndex.map(Int.init) ?? 0, "fps": self.fps,
                "skipped": self.skippedThisSecond, "sentFrames": self.sendCount, "encodeToSendMs": send ?? NSNull(), "deliveryCongestionMs": peakDeliveryMs ?? deliveryMs ?? NSNull(), "deliveryPressureMs": deliveryMs ?? NSNull(),
                "targetBps": self.bitrate?.target ?? self.ceilingBps, "inFlight": self.slots.inFlight])
            self.fullSlotsThisSecond = 0; self.skippedThisSecond = 0; self.sendMsSum = 0; self.sendCount = 0
            // Initial encoder/keyframe admission can skip frames on an otherwise idle link.
            let warmingUp = deliveryMs != nil && self.feedbackWarmupTicks > 0
            if self.feedbackWarmupTicks > 0 { self.feedbackWarmupTicks -= 1 }
            if self.bitrate?.update(skipped: warmingUp ? 0 : pressure, sendMs: send, rttMs: deliveryMs == nil ? rttMs : nil, frameMs: 1000 / Double(self.fps), deliveryMs: warmingUp ? 0 : deliveryMs) == true, let b = self.bitrate {
                self.encoder?.setBitrate(b.target)
            }
        }
    }
    // `targetDisplayID` nil captures the main display. A virtual target may need a moment to report its mode.
    @MainActor func start(request: QualityRequest? = nil, targetDisplayID: CGDirectDisplayID? = nil, isVirtual: Bool = false, fallbackPixelSize: (Int, Int)? = nil, bitrateCeilingBps: Int? = nil, bitrateFloorBps: Int = 500_000, clientScale: Int? = nil) async throws -> EffectiveQuality {
        guard !stopped else { throw WireError.invalid }
        let display: SCDisplay
        if let targetDisplayID {
            var matched: SCDisplay?
            for attempt in 0..<10 {
                guard !stopped else { throw WireError.invalid }
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                if let found = content.displays.first(where: { $0.displayID == targetDisplayID }) {
                    let mode = CGDisplayCopyDisplayMode(targetDisplayID)
                    if (mode?.pixelWidth ?? 0) > 0 || attempt == 9 {
                        matched = found
                        break
                    }
                }
                if attempt < 9 { try await Task.sleep(nanoseconds: 200_000_000) }
            }
            guard let matched else { throw WireError.invalid }
            display = matched
        } else {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard !stopped else { throw WireError.invalid }
            guard let found = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else { throw WireError.invalid }
            display = found
        }
        guard !stopped else { throw WireError.invalid }
        rect = CGDisplayBounds(display.displayID)
        displayID = display.displayID
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        let modeW = mode?.pixelWidth ?? 0, modeH = mode?.pixelHeight ?? 0
        let width = Double(modeW > 0 ? modeW : (fallbackPixelSize?.0 ?? display.width))
        let height = Double(modeH > 0 ? modeH : (fallbackPixelSize?.1 ?? display.height))
        var targetQuality = request.map { EffectiveQuality.resolve($0, hostHEVCEncode: VideoEncoder.supportsHardwareHEVC, virtualDisplay: isVirtual) } ?? .legacyDefaults
        // A 1x viewer screen shows chroma at full size: at 2560x1440 HEVC, 4:2:0 kept colored text near
        // 31 dB even at 16 Mbps, while 4:4:4 reached 37 dB at 4 Mbps with one refinement frame. 2x screens
        // hide the half-resolution chroma, so they keep the requested format. Viewers that can decode HEVC
        // already accept 4:4:4 (the quality preset), and startWith falls back to 4:2:0 if encoding fails.
        if clientScale == 1, targetQuality.codec == .hevc, targetQuality.chroma == .yuv420 { targetQuality.chroma = .yuv444 }
        let bounds = request == nil ? (1920.0, 1200.0) : targetQuality.maxResolution.maxBounds
        let scaled = MaxResolutionOption.scaledSize(displayWidth: width, displayHeight: height, bounds: bounds)
        outputSize = scaled

        func startWith(_ quality: EffectiveQuality) async throws -> EffectiveQuality {
            let encoder = try VideoEncoder(width: scaled.width, height: scaled.height, quality: quality, stream: streamIndex, onDemandKeyframes: quality.timing) { [weak self] out in self?.deliver(out) }
            let actual = encoder.effectiveQuality
            let config = SCStreamConfiguration()
            config.width = scaled.width
            config.height = scaled.height
            config.pixelFormat = actual.chroma == .yuv444 ? kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(actual.fps.rawValue))
            // One surface stays held as `lastPixel` for refinement, on top of the two in flight.
            config.queueDepth = 5; config.showsCursor = capturesCursor(request); config.capturesAudio = false
            let adaptive = request?.adaptive == true
            queue.sync {
                self.encoder = encoder; self.needsKeyframe = true; self.slots = CaptureSlots()
                self.fullSlotsThisSecond = 0
                self.lastPixel = nil; self.frameGeneration += 1
                self.timing = actual.timing; self.fps = actual.fps.rawValue; self.ceilingBps = bitrateCeilingBps ?? actual.bitrateMbps * 1_000_000
                self.bitrate = adaptive ? BitrateController(ceilingBps: self.ceilingBps, floorBps: bitrateFloorBps) : nil
                self.feedbackWarmupTicks = 2
                self.skippedSinceFrame = 0; self.skippedThisSecond = 0; self.sendMsSum = 0; self.sendCount = 0
            }
            if let bitrateCeilingBps { encoder.setBitrate(bitrateCeilingBps) }
            let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            stream = s; active = true
            do {
                try await s.startCapture()
                StreamPerformanceLog.shared.record(["side": "configuration", "stream": self.streamIndex.map(Int.init) ?? 0,
                    "width": scaled.width, "height": scaled.height, "codec": String(describing: actual.codec),
                    "chroma": String(describing: actual.chroma), "fps": actual.fps.rawValue,
                    "ceilingBps": self.ceilingBps, "adaptive": adaptive,
                    "priority": actual.priority.map { String(describing: $0) } ?? "legacy"])
                if stopped { try? await s.stopCapture(); throw WireError.invalid }
                return actual
            } catch {
                active = false; stream = nil
                throw error
            }
        }

        do {
            return try await startWith(targetQuality)
        } catch where targetQuality.chroma == .yuv444 && !stopped {
            var fallback = targetQuality; fallback.chroma = .yuv420
            return try await startWith(fallback)
        }
    }
    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        stopped = true; active = false
        if let s = stream { Task { try? await s.stopCapture() } }
        stream = nil
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // A capture stopped on purpose (live restart, screen switch) must not report into the new session.
        DispatchQueue.main.async { [weak self] in guard let self, !self.stopped else { return }; self.onError?("화면 캡처가 중단되었습니다.") }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let encoder, let pixel = CMSampleBufferGetImageBuffer(sampleBuffer),
              let info = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = info.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue else { return }
        lastPixel = pixel; frameGeneration += 1
        let generation = frameGeneration
        queue.asyncAfter(deadline: .now() + Self.refineDelay) { [weak self] in self?.refine(generation) }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        // displayTime is mach host time of the screen update; arrival time stands in if it is missing.
        let captured = (info.first?[.displayTime] as? UInt64).flatMap { $0 > 0 && $0 <= mach_absolute_time() ? $0 : nil } ?? mach_absolute_time()
        let displaced = slots.hasPending
        guard slots.offer(time: time, captured: captured) else {
            fullSlotsThisSecond += 1 // Even a subsequently recovered frame encountered pressure.
            if displaced {
                skippedSinceFrame += 1; skippedThisSecond += 1
            }
            return
        }
        submit(pixel, encoder: encoder, time: time, captured: captured)
    }
    private func releaseSlot() {
        guard let next = slots.release() else { return }
        guard active, let pixel = lastPixel, let encoder else {
            _ = slots.release() // Return the reservation we cannot use.
            return
        }
        submit(pixel, encoder: encoder, time: next.time, captured: next.captured)
    }
    private func submit(_ pixel: CVImageBuffer, encoder: VideoEncoder, time: CMTime, captured: UInt64) {
        let t = timing ? FrameTiming(encodeMs: 0, skipped: skippedSinceFrame, bitrateBps: bitrate?.target ?? ceilingBps) : nil
        if encoder.encode(pixel, time: time, keyframe: needsKeyframe, timing: t, capturedAt: captured) {
            needsKeyframe = false; skippedSinceFrame = 0
        } else { needsKeyframe = true; releaseSlot() }
    }
    // Queue. Runs once per still period; waits for the in-flight frames so it is never skipped itself.
    private func refine(_ generation: Int) {
        guard generation == frameGeneration, active, let encoder, let pixel = lastPixel else { return }
        guard slots.inFlight == 0 else {
            queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.refine(generation) }
            return
        }
        let time = CMClockGetTime(CMClockGetHostTimeClock()), captured = mach_absolute_time()
        guard slots.offer(time: time, captured: captured) else { return }
        frameGeneration += 1 // Supersede any other delayed refinement of this same surface.
        let target = bitrate?.target ?? ceilingBps
        encoder.setBitrate(target * Self.refineBoost)
        submit(pixel, encoder: encoder, time: time, captured: captured)
        encoder.completeFrames()
        encoder.setBitrate(target)
    }
    private func deliver(_ out: EncodedFrame) {
        guard case .message(let message) = out else {
            queue.async { if case .failed = out { self.needsKeyframe = true }; self.releaseSlot() }
            return
        }
        let encoded = mach_absolute_time()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.active, let onFrame = self.onFrame else {
                self.queue.async { self.needsKeyframe = true; self.releaseSlot() }
                return
            }
            onFrame(message) {
                let ms = hostTimeMs(since: encoded)
                self.queue.async { self.sendMsSum += ms; self.sendCount += 1; self.releaseSlot() }
            }
        }
    }
}
// 0.11 viewers draw the cursor themselves from CursorUpdate; older ones need it in the video.
func capturesCursor(_ request: QualityRequest?) -> Bool { request?.cursor != true }

@_silgen_name("CGSCurrentCursorSeed") private func CGSCurrentCursorSeed() -> Int32
@_silgen_name("CGSMainConnectionID") private func CGSMainConnectionID() -> Int32
@_silgen_name("CGSGetCursorScale") private func CGSGetCursorScale(_ cid: Int32, _ scale: UnsafeMutablePointer<Float>) -> Int32
// The Pointer Size setting as WindowServer applies it to system cursors (1 when unreadable).
func systemCursorScale() -> Double {
    var s: Float = 1
    return CGSGetCursorScale(CGSMainConnectionID(), &s) == 0 && s.isFinite && s >= 1 ? Double(s) : 1
}
// Deprecated and unavailable to Swift, but on macOS 27.2.1 it still reads the window server's global
// state: measured 0 while another process hid the cursor or it was hidden until the mouse moves, 1 otherwise.
@_silgen_name("CGCursorIsVisible") private func CGCursorIsVisibleGlobal() -> Int32

// Standard AppKit cursors, matched by rendered image on the host and recreated natively on the viewer.
let standardCursors: [String: NSCursor] = {
    var all: [String: NSCursor] = [
    "arrow": .arrow, "iBeam": .iBeam, "pointingHand": .pointingHand, "openHand": .openHand, "closedHand": .closedHand,
    "crosshair": .crosshair, "resizeLeftRight": .resizeLeftRight, "resizeUpDown": .resizeUpDown, "resizeLeft": .resizeLeft,
    "resizeRight": .resizeRight, "resizeUp": .resizeUp, "resizeDown": .resizeDown, "operationNotAllowed": .operationNotAllowed,
    "dragCopy": .dragCopy, "dragLink": .dragLink, "contextualMenu": .contextualMenu, "disappearingItem": .disappearingItem,
    "iBeamVertical": .iBeamCursorForVerticalLayout,
]
    // macOS 15 cursors: window-edge resize, column/row resize, zoom. Names carry the position and direction.
    if #available(macOS 15.0, *) {
        all["zoomIn"] = .zoomIn; all["zoomOut"] = .zoomOut
        let positions: [(String, NSCursor.FrameResizePosition)] = [("Top", .top), ("Left", .left), ("Bottom", .bottom), ("Right", .right),
            ("TopLeft", .topLeft), ("TopRight", .topRight), ("BottomLeft", .bottomLeft), ("BottomRight", .bottomRight)]
        let directions: [(String, NSCursor.FrameResizeDirection.Set)] = [("All", .all), ("Inward", .inward), ("Outward", .outward)]
        for (p, position) in positions { for (d, direction) in directions { all["frame\(p)\(d)"] = NSCursor.frameResize(position: position, directions: direction) } }
        all["columnAll"] = .columnResize; all["columnLeft"] = .columnResize(directions: .left); all["columnRight"] = .columnResize(directions: .right)
        all["rowAll"] = .rowResize; all["rowUp"] = .rowResize(directions: .up); all["rowDown"] = .rowResize(directions: .down)
    }
    return all
}()
extension CursorUpdate.Image {
    // At most 2x and at most 256 px on the long side; a 1x viewer screen downsamples.
    // 4x so the viewer can show it at Parsec's size (2x the pointer-scaled image) without blurring.
    static func renderScale(width: Double, height: Double) -> Double { min(4, Double(CursorUpdate.maxPixels) / max(1, width, height)) }
    // NSCursor.currentSystem is the cursor any app has set (measured with another process setting
    // I-beam and resize cursors). Its image has 1x to 10x representations, so it is redrawn at a bounded size.
    // `pointScale` is the host's Accessibility pointer size: WindowServer enlarges the host cursor by it,
    // but NSCursor.currentSystem reports the unscaled image, so the viewer would otherwise draw it smaller.
    init?(cursor: NSCursor, pointScale: Double = 1) {
        let k = min(4, max(1, pointScale))
        let size = NSSize(width: cursor.image.size.width * k, height: cursor.image.size.height * k)
        guard size.width >= 1, size.height >= 1 else { return nil }
        let scale = Self.renderScale(width: size.width, height: size.height)
        let pw = max(1, Int((size.width * scale).rounded())), ph = max(1, Int((size.height * scale).rounded()))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pw, pixelsHigh: ph, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        // The point size must be set before the context is made: the context takes its scale from it, and a
        // context made first drew the cursor into only the lower-left 1/scale of the bitmap.
        rep.size = size
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        cursor.image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        self.init(png: png, pixelWidth: pw, pixelHeight: ph, width: size.width, height: size.height, hotX: cursor.hotSpot.x * k, hotY: cursor.hotSpot.y * k)
        guard valid else { return nil }
    }
    // Viewer side. nil when the PNG does not decode to the announced pixel size.
    // `scale` enlarges image and hotspot together, so the arrow tip stays on the click point.
    // A standard cursor comes back as this Mac's own; others are redrawn at 2x pixels for the scaled size,
    // because macOS sizes a cursor from its pixels per point rather than the image's point size alone.
    func cursor(scale: Double = 1) -> NSCursor? {
        guard valid, let rep = NSBitmapImageRep(data: png), rep.pixelsWide == pixelWidth, rep.pixelsHigh == pixelHeight else { return nil }
        if let system, let c = standardCursors[system] { return c }
        let size = NSSize(width: width * scale, height: height * scale)
        rep.size = NSSize(width: width, height: height)
        guard let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: max(1, Int((size.width * 2).rounded())), pixelsHigh: max(1, Int((size.height * 2).rounded())),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        out.size = size   // before the context, as in init(cursor:)
        guard let context = NSGraphicsContext(bitmapImageRep: out) else { return nil }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        rep.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: size); image.addRepresentation(out)
        return NSCursor(image: image, hotSpot: NSPoint(x: hotX * scale, y: hotY * scale))
    }
}
// Host: polls the system cursor at 60 Hz while a 0.11 viewer is connected. The seed changes with the
// shape (~0.04 ms per read); the image is only fetched and encoded when it does (~0.5 ms).
// Like Parsec, the image and hotspot go out unscaled; the viewer's own Pointer Size setting enlarges it
// there as it does every cursor. Scaling it here as well moved the arrow tip off the click point.
// Cursor warps by host apps are not reported; the viewer's own pointer position stays authoritative.
final class CursorTracker {
    static let standardByHash: [String: String] = Dictionary(standardCursors.compactMap { name, c in
        CursorUpdate.Image(cursor: c).map { (fnv1a64($0.png), name) } }, uniquingKeysWith: { a, _ in a })
    var send: ((CursorUpdate) -> Void)?
    private var timer: Timer?
    private var seed: Int32?
    private var shape: (hash: String, image: CursorUpdate.Image)?
    private var sentHash: String?, sentVisible: Bool?, sentWidth: Double?
    func start() {
        stop()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.tick() }
    }
    func stop() { timer?.invalidate(); timer = nil; seed = nil; shape = nil; sentHash = nil; sentVisible = nil; sentWidth = nil }
    private func tick() {
        let s = CGSCurrentCursorSeed()
        if s != seed, let c = NSCursor.currentSystem, var image = CursorUpdate.Image(cursor: c) {
            image.pointerScale = systemCursorScale()
            let hash = fnv1a64(image.png)
            image.system = Self.standardByHash[hash]
            seed = s; shape = (hash, image)
        }
        // Always visible: the host reports "hidden" while it hides the cursor until the mouse moves (after
        // typing), and remote moves do not always end that, which left the viewer with no cursor at all.
        // Point width of the screen under the cursor: the viewer sizes image cursors by how wide it draws that screen.
        let mouse = NSEvent.mouseLocation
        let width = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }).map { Double($0.frame.width) }
        guard let shape, let u = CursorUpdate.next(hash: shape.hash, image: shape.image, visible: true, sentHash: sentHash, sentVisible: sentVisible, width: width, sentWidth: sentWidth) else { return }
        sentHash = u.hash; sentVisible = u.visible; sentWidth = u.screenWidth
        send?(u)
    }
}
final class InputInjector {
    var postEvent: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
    // DockSwipe replays go where Dock reads them, like ThunderControl's receiver.
    var postDock: (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) }
    // The DockSwipe stream being replayed; cancelled by release() so Dock is not left mid-swipe.
    private(set) var dock: DockGesture?
    private func post(_ event: CGEvent?) { if let event = event { postEvent(event) } }
    private var lastClick: (button: UInt16, time: TimeInterval, point: CGPoint, count: Int64)?
    private var scrollRest: (lines: Bool, dx: Double, dy: Double) = (false, 0, 0)
    // Host display bounds per viewer screen id. Each stream maps 0...1 into its own display.
    var rects = [Int: CGRect]()
    var keys = Set<UInt16>()
    var buttons = Set<UInt16>()
    var modifiers = Set<UInt16>()
    var lastPoint = CGPoint.zero
    func apply(_ m: InputMessage) {
        guard m.valid else { return }
        if m.kind == .release { release(); return }
        // Keyboard events can arrive before the first display bounds are available.
        let isKey = m.kind == .keyDown || m.kind == .keyUp || m.kind == .flags
        let rect = rects[m.screen ?? 0] ?? .zero
        // Gesture streams left open by a disconnect are not ended synthetically.
        if m.kind == .gesture { post(gestureEvent(m, hostBuild: osBuild, rect: rect)); return }
        guard let point = isKey ? CGPoint.zero : normalizedPoint(x: m.x, y: m.y, rect: rect) else { return }
        let flags = CGEventFlags(rawValue: m.flags & 0x00ff0000)
        var event: CGEvent?
        switch m.kind {
        case .move:
            let type: CGEventType = buttons.contains(0) ? .leftMouseDragged : buttons.contains(1) ? .rightMouseDragged : buttons.isEmpty ? .mouseMoved : .otherMouseDragged
            event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: CGMouseButton(rawValue: UInt32(buttons.contains(0) ? 0 : buttons.contains(1) ? 1 : buttons.contains(2) ? 2 : 0)) ?? .left)
            lastPoint = point
        case .down, .up:
            guard m.code <= 2 else { return }
            let down = m.kind == .down
            if down { buttons.insert(m.code) } else { buttons.remove(m.code) }
            let type: CGEventType = m.code == 0 ? (down ? .leftMouseDown : .leftMouseUp) : m.code == 1 ? (down ? .rightMouseDown : .rightMouseUp) : (down ? .otherMouseDown : .otherMouseUp)
            event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: CGMouseButton(rawValue: UInt32(m.code))!)
            // Without a click state every click is a single click, so double and triple clicks never register.
            // Counted here from arrival time and position so viewers of any version get them.
            if down {
                let now = ProcessInfo.processInfo.systemUptime
                let again = lastClick.map { $0.button == m.code && now - $0.time <= NSEvent.doubleClickInterval && hypot($0.point.x - point.x, $0.point.y - point.y) <= 4 } ?? false
                lastClick = (m.code, now, point, again ? lastClick!.count + 1 : 1)
            }
            event?.setIntegerValueField(.mouseEventClickState, value: lastClick?.button == m.code ? lastClick!.count : 1)
            lastPoint = point
        case .scroll:
            // Notched wheels scroll by lines (sending their line deltas as pixels moved 1 px per notch).
            // Trackpad pixel deltas are fractional; the remainder carries over instead of being dropped.
            let lines = m.lines == true
            scrollRest = (lines == scrollRest.lines ? scrollRest : (lines, 0, 0))
            scrollRest.dx += m.dx; scrollRest.dy += m.dy
            var wx = Int32(scrollRest.dx), wy = Int32(scrollRest.dy)
            if lines, wx == 0, wy == 0 { wx = m.dx > 0 ? 1 : m.dx < 0 ? -1 : 0; wy = m.dy > 0 ? 1 : m.dy < 0 ? -1 : 0 }
            scrollRest.dx -= Double(wx); scrollRest.dy -= Double(wy)
            event = CGEvent(scrollWheelEvent2Source: nil, units: lines ? .line : .pixel, wheelCount: 2, wheel1: wy, wheel2: wx, wheel3: 0)
            event?.setIntegerValueField(.scrollWheelEventIsContinuous, value: lines ? 0 : 1)
            event?.location = point
        case .keyDown, .keyUp:
            if m.kind == .keyDown { keys.insert(m.code) } else { keys.remove(m.code) }
            event = CGEvent(keyboardEventSource: nil, virtualKey: m.code, keyDown: m.kind == .keyDown)
        case .flags:
            let masks: [UInt16: CGEventFlags] = [54: .maskCommand, 55: .maskCommand, 56: .maskShift, 60: .maskShift, 58: .maskAlternate, 61: .maskAlternate, 59: .maskControl, 62: .maskControl, 63: .maskSecondaryFn]
            if let mask = masks[m.code], flags.contains(mask) { modifiers.insert(m.code) } else { modifiers.remove(m.code) }
            event = CGEvent(keyboardEventSource: nil, virtualKey: m.code, keyDown: false); event?.type = .flagsChanged
        case .release, .gesture: break
        }
        event?.flags = flags; post(event)
    }
    func applyDock(_ d: DockGesture) {
        guard d.valid else { return }
        if d.phase == 1 { if let old = dock { postDockEvent(old.cancelled) } }
        else if dock?.motion != d.motion { return }
        dock = d.terminal ? nil : d
        postDockEvent(d)
    }
    private func postDockEvent(_ d: DockGesture) {
        guard let event = d.event() else { return }
        event.location = CGEvent(source: nil)?.location ?? lastPoint
        postDock(event)
    }
    func release() {
        if let d = dock { dock = nil; postDockEvent(d.cancelled) }
        for key in keys { post(CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false)) }
        for b in buttons {
            let type: CGEventType = b == 0 ? .leftMouseUp : b == 1 ? .rightMouseUp : .otherMouseUp
            post(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: lastPoint, mouseButton: CGMouseButton(rawValue: UInt32(b))!))
        }
        for key in modifiers {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false)
            event?.flags = []; event?.type = .flagsChanged; post(event)
        }
        keys.removeAll(); buttons.removeAll(); modifiers.removeAll()
    }
}
