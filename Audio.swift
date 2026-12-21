import Foundation
import AVFoundation
import AudioToolbox
import CoreAudio
import ScreenCaptureKit

// System sound, host -> viewer, on the same authenticated connection as video. Negotiated by
// QualityRequest.audio (viewer's decodable codecs, preferred first) and EffectiveQuality.audio (the host's choice).
enum AudioCodec: String, CaseIterable {
    case opus, aac
    static let sampleRate = 48000.0, channels: AVAudioChannelCount = 2, bitRate = 128_000
    static let pcm = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)!
    var formatID: AudioFormatID { self == .opus ? kAudioFormatOpus : kAudioFormatMPEG4AAC }
    var framesPerPacket: Int { self == .opus ? 960 : 1024 }
    // The explicit frames per packet matters: AVAudioFormat(settings:) reports 0 and the converter then misbehaves.
    var compressed: AVAudioFormat? {
        var asbd = AudioStreamBasicDescription(mSampleRate: Self.sampleRate, mFormatID: formatID, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: UInt32(framesPerPacket),
                                               mBytesPerFrame: 0, mChannelsPerFrame: UInt32(Self.channels), mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &asbd)
    }
    // Opus first: lower delay than AAC at the same bitrate. Both directions must exist on this Mac.
    static let supported: [AudioCodec] = allCases.filter { c in
        guard let f = c.compressed else { return false }
        return AVAudioConverter(from: pcm, to: f) != nil && AVAudioConverter(from: f, to: pcm) != nil
    }
    // Unknown names from newer peers are skipped, not rejected.
    static func known(_ names: [String]?) -> [AudioCodec] { (names ?? []).compactMap(AudioCodec.init(rawValue:)) }
    // Host: the viewer's first preference this host can encode.
    static func choose(_ names: [String]?, host: [AudioCodec] = supported) -> AudioCodec? { known(names).first { host.contains($0) } }
}

private func be32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
private func be64(_ v: UInt64) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
private func readBE(_ b: [UInt8], _ at: Int, _ n: Int) -> UInt64 { b[at..<at + n].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } }

// Host -> viewer [15][JSON]: decoder setup for one capture epoch. Sent before that epoch's first packet.
struct AudioConfig: Codable, Equatable {
    static let messageType: UInt8 = 15
    static let maxWireBytes = 8192, maxCookieBytes = 4096
    var epoch: UInt32
    var codec: String
    var sampleRate: Int
    var channels: Int
    var framesPerPacket: Int
    var magicCookie: Data
    init(epoch: UInt32, codec: AudioCodec, magicCookie: Data) {
        self.epoch = epoch; self.codec = codec.rawValue; sampleRate = Int(AudioCodec.sampleRate); channels = Int(AudioCodec.channels)
        framesPerPacket = codec.framesPerPacket; self.magicCookie = magicCookie
    }
    var resolved: AudioCodec? { AudioCodec(rawValue: codec) }
    var valid: Bool {
        guard let c = resolved else { return false }
        return sampleRate == Int(AudioCodec.sampleRate) && channels == Int(AudioCodec.channels) && framesPerPacket == c.framesPerPacket && magicCookie.count <= Self.maxCookieBytes
    }
    func wireMessage() -> Data { Data([Self.messageType]) + ((try? JSONEncoder().encode(self)) ?? Data()) }
    static func decodeWire(_ data: Data) -> AudioConfig? {
        guard data.first == messageType, data.count > 1, data.count <= maxWireBytes,
              let c = try? JSONDecoder().decode(AudioConfig.self, from: data.dropFirst()), c.valid else { return nil }
        return c
    }
}

// Host -> viewer [16][UInt32 BE epoch][UInt32 BE sequence][UInt64 BE timestamp in samples][one encoded packet].
// Not a video message: it is never counted by FrameAck.
struct AudioPacket: Equatable {
    static let messageType: UInt8 = 16
    static let headerBytes = 17, maxPayload = 4096
    var epoch: UInt32
    var sequence: UInt32
    var timestamp: UInt64
    var payload: Data
    func wireMessage() -> Data { Data([Self.messageType]) + be32(epoch) + be32(sequence) + be64(timestamp) + payload }
    static func decodeWire(_ data: Data) -> AudioPacket? {
        let b = [UInt8](data)
        guard b.count > headerBytes, b.count <= headerBytes + maxPayload, b[0] == messageType else { return nil }
        return AudioPacket(epoch: UInt32(readBE(b, 1, 4)), sequence: UInt32(readBE(b, 5, 4)), timestamp: readBE(b, 9, 8), payload: Data(b[headerBytes...]))
    }
}

// Host sender: one packet in the socket and one latest waiting. A newer packet replaces the waiting one, so a
// slow link drops old sound instead of building delay, and audio never counts against pendingControl.
struct AudioSendMailbox {
    private(set) var inFlight = false
    private(set) var pending: Data?
    private(set) var replaced = 0
    // Returns the packet to hand to the socket now, if any.
    mutating func offer(_ data: Data) -> Data? {
        guard inFlight else { inFlight = true; return data }
        if pending != nil { replaced += 1 }
        pending = data
        return nil
    }
    // The in-flight send completed; returns the next packet to send, if any.
    mutating func completed() -> Data? {
        guard let next = pending else { inFlight = false; return nil }
        pending = nil
        return next
    }
}

// Host capture queue -> main: at most one scheduled main drain and one latest packet waiting, so a blocked main
// thread never accumulates a backlog of stale sound.
struct AudioMainHandoff {
    private(set) var latest: Data?
    private(set) var scheduled = false
    private(set) var replaced = 0
    // True when the caller must schedule the (single) main drain.
    mutating func offer(_ data: Data) -> Bool {
        if latest != nil { replaced += 1 }
        latest = data
        guard !scheduled else { return false }
        scheduled = true
        return true
    }
    // Main drain: the latest packet, if any; the next offer schedules a new drain.
    mutating func take() -> Data? {
        defer { latest = nil; scheduled = false }
        return latest
    }
    mutating func clear() { latest = nil }
}

// Main -> viewer player queue. Never more than maxItems, even for a config-only burst: the oldest item goes first,
// except the newest config, which always survives. Packets orphaned from a dropped older config are stale and the
// gate ignores them.
enum AudioInboxItem { case config(AudioConfig), packet(AudioPacket) }
struct AudioInbox {
    static let maxItems = 8
    private(set) var items = [AudioInboxItem]()
    private(set) var drops = 0
    // True when the inbox was empty, i.e. the caller must schedule a drain.
    mutating func push(_ item: AudioInboxItem) -> Bool {
        let wasEmpty = items.isEmpty
        items.append(item)
        while items.count > Self.maxItems {
            let newestConfig = items.lastIndex { if case .config = $0 { return true }; return false }
            items.remove(at: newestConfig == 0 ? 1 : 0)
            drops += 1
        }
        return wasEmpty
    }
    mutating func takeAll() -> [AudioInboxItem] { defer { items = [] }; return items }
}

// Viewer engine (re)build timing, owned by the player queue. Builds are at least 500 ms apart; a request inside that
// window becomes one delayed build (later requests coalesce into it) instead of being dropped. Nothing builds after stop.
struct AudioEngineSchedule {
    enum Action: Equatable { case build, delayed(ns: UInt64), none }
    static let minGap: UInt64 = 500_000_000
    private(set) var nextAllowed: UInt64 = 0
    private(set) var pending = false
    private(set) var stopped = false
    mutating func request(now: UInt64) -> Action {
        guard !stopped, !pending else { return .none }
        if now >= nextAllowed { nextAllowed = now + Self.minGap; return .build }
        pending = true
        return .delayed(ns: nextAllowed - now)
    }
    // The delayed build is due; true when it should still run.
    mutating func fire(now: UInt64) -> Bool {
        guard pending, !stopped else { return false }
        pending = false; nextAllowed = now + Self.minGap
        return true
    }
    mutating func stop() { stopped = true; pending = false }
}

// Viewer: which config and packets are current. Older epochs and repeated or older sequences are ignored.
struct AudioReceiveGate {
    private(set) var config: AudioConfig?
    private var lastSequence: UInt32?
    // True when the decoder must be (re)built for this config.
    mutating func accept(_ c: AudioConfig) -> Bool {
        guard c.valid else { return false }
        if let old = config, c.epoch < old.epoch || c == old { return false }
        config = c; lastSequence = nil
        return true
    }
    mutating func accept(_ p: AudioPacket) -> Bool {
        guard let c = config, p.epoch == c.epoch, !p.payload.isEmpty else { return false }
        if let last = lastSequence, p.sequence <= last { return false }
        lastSequence = p.sequence
        return true
    }
}

// Viewer playout budget. Above the cap everything scheduled is flushed (the oldest sound goes) and playback
// restarts after a short prefill, so delay never accumulates past ~120 ms.
struct AudioPlayout {
    static let maxFrames = 5760, prefillFrames = 1920 // 120 ms and 40 ms at 48 kHz
    private(set) var scheduled = 0
    private(set) var generation = 0
    private(set) var started = false
    private(set) var flushes = 0
    mutating func admit(_ frames: Int) -> (flush: Bool, start: Bool) {
        var flush = false
        if scheduled + frames > Self.maxFrames { flush = true; flushes += 1; generation += 1; scheduled = 0; started = false }
        scheduled += frames
        let start = !started && scheduled >= Self.prefillFrames
        if start { started = true }
        return (flush, start)
    }
    // Completions from before a flush or rebuild carry an old generation and are ignored.
    mutating func consumed(_ frames: Int, generation g: Int) { if g == generation { scheduled = max(0, scheduled - frames) } }
    mutating func reset() { generation += 1; scheduled = 0; started = false }
}

// 48 kHz float PCM in any block size -> fixed-size encoded packets. Not thread-safe; one serial queue owns it.
final class AudioEncoder {
    let codec: AudioCodec
    private let converter: AVAudioConverter
    private let format: AVAudioFormat
    private var fifo: [[Float]] = [[], []]
    private var nextTimestamp: UInt64 = 0
    init(codec: AudioCodec) throws {
        guard let f = codec.compressed, let c = AVAudioConverter(from: AudioCodec.pcm, to: f) else { throw WireError.invalid }
        c.bitRate = AudioCodec.bitRate; c.primeMethod = .none
        self.codec = codec; converter = c; format = f
    }
    var magicCookie: Data { converter.magicCookie ?? Data() }
    // Returns the packets completed by this input. Other sample rates or non-float input are dropped.
    func encode(_ buffer: AVAudioPCMBuffer) -> [(payload: Data, timestamp: UInt64)] {
        let f = buffer.format, n = Int(buffer.frameLength)
        guard f.commonFormat == .pcmFormatFloat32, f.sampleRate == AudioCodec.sampleRate, f.channelCount >= 1, n > 0, let data = buffer.floatChannelData else { return [] }
        let channels = Int(f.channelCount)
        for c in 0..<2 {
            let source = min(c, channels - 1)
            if f.isInterleaved {
                let p = data[0]
                fifo[c].append(contentsOf: (0..<n).map { p[$0 * channels + source] })
            } else {
                fifo[c].append(contentsOf: UnsafeBufferPointer(start: data[source], count: n))
            }
        }
        var out = [(payload: Data, timestamp: UInt64)]()
        let frames = codec.framesPerPacket
        while fifo[0].count >= frames {
            let input = AVAudioPCMBuffer(pcmFormat: AudioCodec.pcm, frameCapacity: AVAudioFrameCount(frames))!
            input.frameLength = AVAudioFrameCount(frames)
            for c in 0..<2 {
                fifo[c].withUnsafeBufferPointer { input.floatChannelData![c].update(from: $0.baseAddress!, count: frames) }
                fifo[c].removeFirst(frames)
            }
            let stamp = nextTimestamp; nextTimestamp += UInt64(frames)
            let packet = AVAudioCompressedBuffer(format: format, packetCapacity: 1, maximumPacketSize: max(converter.maximumOutputPacketSize, AudioPacket.maxPayload))
            var supplied = false, error: NSError?
            let status = converter.convert(to: packet, error: &error) { _, s in
                if supplied { s.pointee = .noDataNow; return nil }
                supplied = true; s.pointee = .haveData; return input
            }
            guard status != .error, error == nil, packet.packetCount > 0 else { continue }
            let start = Int(packet.packetDescriptions?[0].mStartOffset ?? 0)
            let size = Int(packet.packetDescriptions?[0].mDataByteSize ?? packet.byteLength)
            guard size > 0, size <= AudioPacket.maxPayload else { continue }
            out.append((Data(bytes: packet.data.advanced(by: start), count: size), stamp))
        }
        return out
    }
}

// One encoded packet -> PCM. Not thread-safe; never called on the realtime render thread.
final class AudioDecoder {
    private let converter: AVAudioConverter
    private let format: AVAudioFormat
    init(config: AudioConfig) throws {
        guard config.valid, let f = config.resolved?.compressed, let c = AVAudioConverter(from: f, to: AudioCodec.pcm) else { throw WireError.invalid }
        if !config.magicCookie.isEmpty { c.magicCookie = config.magicCookie }
        c.primeMethod = .none
        converter = c; format = f
    }
    func decode(_ payload: Data) -> AVAudioPCMBuffer? {
        guard !payload.isEmpty, payload.count <= AudioPacket.maxPayload else { return nil }
        let input = AVAudioCompressedBuffer(format: format, packetCapacity: 1, maximumPacketSize: AudioPacket.maxPayload)
        payload.withUnsafeBytes { input.data.copyMemory(from: $0.baseAddress!, byteCount: payload.count) }
        input.byteLength = UInt32(payload.count); input.packetCount = 1
        input.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(payload.count))
        let out = AVAudioPCMBuffer(pcmFormat: AudioCodec.pcm, frameCapacity: 4096)!
        var used = false, error: NSError?
        let status = converter.convert(to: out, error: &error) { _, s in
            if used { s.pointee = .noDataNow; return nil }
            used = true; s.pointee = .haveData; return input
        }
        guard status != .error, error == nil, out.frameLength > 0 else { return nil }
        return out
    }
}

// Viewer: decodes on its own serial queue and plays through AVAudioEngine on the system default output.
// The engine is rebuilt when the default output device or the engine configuration changes. No input node is
// ever touched, so no microphone permission is involved.
final class AudioPlayer {
    private let queue = DispatchQueue(label: "Pulsar.audio.play", qos: .userInitiated)
    private let lock = NSLock()
    private var inbox = AudioInbox() // lock
    // Queue-owned.
    private var gate = AudioReceiveGate()
    private var decoder: AudioDecoder?
    private var playout = AudioPlayout()
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var observer: NSObjectProtocol?
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var schedule = AudioEngineSchedule()
    private var delayedBuild: DispatchWorkItem?
    private var buffers = 0, decodeFailures = 0, builds = 0, playedFrames = 0
    private static let defaultOutputAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

    func configure(_ c: AudioConfig) { push(.config(c)) }
    func receive(_ p: AudioPacket) { push(.packet(p)) }
    private func push(_ item: AudioInboxItem) {
        lock.lock(); let wasEmpty = inbox.push(item); lock.unlock()
        if wasEmpty { queue.async { self.drain() } }
    }
    private func drain() {
        lock.lock(); let items = inbox.takeAll(); lock.unlock()
        guard !schedule.stopped else { return }
        for item in items {
            switch item {
            case .config(let c):
                guard gate.accept(c) else { continue }
                decoder = try? AudioDecoder(config: c)
                if engine?.isRunning == true { node?.stop(); playout.reset() } else { requestBuild() }
            case .packet(let p):
                guard gate.accept(p), let decoder else { continue }
                // No running output (start failed or the device went away): retry, throttled; the decoder is kept.
                guard engine?.isRunning == true else { requestBuild(); continue }
                guard let pcm = decoder.decode(p.payload) else { decodeFailures += 1; continue }
                schedule(pcm)
            }
        }
    }
    private func schedule(_ pcm: AVAudioPCMBuffer) {
        guard let node, engine?.isRunning == true else { return }
        let step = playout.admit(Int(pcm.frameLength))
        if step.flush { node.stop() }
        let g = playout.generation, frames = Int(pcm.frameLength)
        node.scheduleBuffer(pcm, completionCallbackType: .dataConsumed) { [weak self] _ in
            self?.queue.async { self?.playout.consumed(frames, generation: g); self?.playedFrames += frames }
        }
        buffers += 1
        // A start failure leaves this engine unable to play; retire it and rebuild through the throttle.
        if step.start, let failure = PulsarStartPlayerNode(node) {
            StreamPerformanceLog.shared.record(["side": "audio", "event": "playerStartFailed", "error": failure])
            tearDownEngine()
            requestBuild()
        }
    }
    // Queue. Builds now, or once after the 500 ms gap; requests while one is pending coalesce into it.
    private func requestBuild() {
        switch schedule.request(now: TimedPing.now()) {
        case .build: buildEngine()
        case .delayed(ns: let ns):
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.delayedBuild = nil
                if self.schedule.fire(now: TimedPing.now()) { self.buildEngine() }
            }
            delayedBuild = work
            queue.asyncAfter(deadline: .now() + .nanoseconds(Int(ns)), execute: work)
        case .none: break
        }
    }
    private func buildEngine() {
        tearDownEngine()
        // Installed once, before the first start attempt, so a failed start still recovers on a device change.
        // A real default-output change always asks for a rebuild.
        if deviceListener == nil {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.requestBuild() }
            // A local copy: several players (old and new across a reconnect) must not share one inout static.
            var address = Self.defaultOutputAddress
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block) == noErr { deviceListener = block }
        }
        builds += 1
        let e = AVAudioEngine(), n = AVAudioPlayerNode()
        e.attach(n)
        e.connect(n, to: e.mainMixerNode, format: AudioCodec.pcm)
        e.prepare()
        do { try e.start() } catch {
            StreamPerformanceLog.shared.record(["side": "audio", "event": "outputStartFailed", "error": "\(error)"])
            return
        }
        engine = e; node = n; playout.reset()
        // A new engine picks up the current default output; stale completions die with the old generation.
        // Starting an engine can itself post a configuration change while it keeps running; only a change that
        // stopped this engine rebuilds, so a healthy start never loops.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: e, queue: nil) { [weak self] _ in
            self?.queue.async { guard let self, self.engine === e, !e.isRunning else { return }; self.requestBuild() }
        }
    }
    private func tearDownEngine() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        node?.stop(); engine?.stop()
        node = nil; engine = nil; playout.reset()
    }
    func stop() {
        lock.lock(); _ = inbox.takeAll(); lock.unlock()
        queue.async {
            self.schedule.stop()
            self.delayedBuild?.cancel(); self.delayedBuild = nil
            self.tearDownEngine()
            var address = Self.defaultOutputAddress
            if let l = self.deviceListener { AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, self.queue, l) }
            self.deviceListener = nil; self.decoder = nil
        }
    }
    struct Stats { var buffers: Int, flushes: Int, decodeFailures: Int, rebuilds: Int, inboxDrops: Int, scheduledFrames: Int, running: Bool, builds: Int, playedFrames: Int }
    func stats() -> Stats {
        queue.sync {
            lock.lock(); let drops = inbox.drops; lock.unlock()
            return Stats(buffers: buffers, flushes: playout.flushes, decodeFailures: decodeFailures, rebuilds: max(0, builds - 1), inboxDrops: drops, scheduledFrames: playout.scheduled, running: engine?.isRunning == true, builds: builds, playedFrames: playedFrames)
        }
    }
}

// Host: one audio-only ScreenCaptureKit stream per active peer, independent of every video stream, so video
// restarts never touch it. Own-process audio is excluded (a viewer on the same Mac would otherwise loop).
final class HostAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    // Main thread. `onConfig` fires once, before the first packet of this epoch.
    var onConfig: ((AudioConfig) -> Void)?
    var onPacket: ((Data) -> Void)?
    var onError: ((String) -> Void)?
    let epoch: UInt32
    private let queue = DispatchQueue(label: "Pulsar.audio.capture", qos: .userInitiated)
    private var stream: SCStream?
    private var stopped = false // main
    // Queue-owned.
    private let encoder: AudioEncoder
    private var sequence: UInt32 = 0
    private var configSent = false
    private let handoffLock = NSLock()
    private var handoff = AudioMainHandoff() // handoffLock
    init(codec: AudioCodec, epoch: UInt32) throws {
        encoder = try AudioEncoder(codec: codec); self.epoch = epoch
    }
    @MainActor func start() async throws {
        guard !stopped else { throw WireError.invalid }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !stopped, let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else { throw WireError.invalid }
        let config = SCStreamConfiguration()
        config.capturesAudio = true; config.excludesCurrentProcessAudio = true
        config.sampleRate = Int(AudioCodec.sampleRate); config.channelCount = Int(AudioCodec.channels)
        // The display filter is required, but no screen output is added; keep its video as small as allowed.
        config.width = 2; config.height = 2; config.minimumFrameInterval = CMTime(value: 1, timescale: 1); config.showsCursor = false
        let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        stream = s
        try await s.startCapture()
        if stopped { try? await s.stopCapture(); throw WireError.invalid }
    }
    func stop() {
        stopped = true
        handoffLock.lock(); handoff.clear(); handoffLock.unlock()
        if let s = stream { Task { try? await s.stopCapture() } }
        stream = nil
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.onError?("시스템 소리 캡처가 중단되었습니다.")
        }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, let pcm = Self.pcmBuffer(sampleBuffer) else { return }
        for packet in encoder.encode(pcm) { deliver(packet.payload, timestamp: packet.timestamp) }
    }
    // Capture queue (or a test's single thread). The config is its own main block, queued before the first packet
    // drain, so main FIFO keeps onConfig before onPacket. Packets then go through the latest-only hand-off.
    func deliver(_ payload: Data, timestamp: UInt64) {
        if !configSent {
            configSent = true
            let c = AudioConfig(epoch: epoch, codec: encoder.codec, magicCookie: encoder.magicCookie)
            DispatchQueue.main.async { [weak self] in guard let self, !self.stopped else { return }; self.onConfig?(c) }
        }
        sequence &+= 1
        let wire = AudioPacket(epoch: epoch, sequence: sequence, timestamp: timestamp, payload: payload).wireMessage()
        handoffLock.lock(); let schedule = handoff.offer(wire); handoffLock.unlock()
        guard schedule else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.handoffLock.lock(); let latest = self.handoff.take(); self.handoffLock.unlock()
            guard !self.stopped, let latest else { return }
            self.onPacket?(latest)
        }
    }
    static func pcmBuffer(_ sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let fd = CMSampleBufferGetFormatDescription(sample), let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd) else { return nil }
        let frames = CMSampleBufferGetNumSamples(sample)
        guard frames > 0, frames <= 48000, let format = AVAudioFormat(streamDescription: asbd),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList) == noErr else { return nil }
        return buffer
    }
}
