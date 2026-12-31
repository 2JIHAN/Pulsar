import Foundation
import Network
import Security
import Darwin
import CoreGraphics
import CoreMedia
import AppKit

enum WireError: Error { case invalid }
struct ConnectionCode: Codable {
    let host: String
    let port: UInt16
    let token: String
    var secret: Data { Data(stride(from: 0, to: token.count, by: 2).map { i in UInt8(token.dropFirst(i).prefix(2), radix: 16)! }) }
    var text: String { "remotecontrol1:" + (try! JSONEncoder().encode(self)).base64EncodedString() }
    static func parse(_ text: String) throws -> ConnectionCode {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count < 2048, text.hasPrefix("remotecontrol1:"),
              let data = Data(base64Encoded: String(text.dropFirst(15))),
              let c = try? JSONDecoder().decode(Self.self, from: data),
              c.port > 0, !c.host.isEmpty, c.host.count <= 255,
              c.host.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.:-_%").contains($0) }),
              c.token.count == 64, c.token.allSatisfy({ $0.isHexDigit && $0.isASCII }) else { throw WireError.invalid }
        return c
    }
    static func randomToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw WireError.invalid }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
struct PacketParser {
    static let limit = 8 * 1024 * 1024
    var buffer = Data()
    mutating func feed(_ bytes: Data) throws -> [Data] {
        guard buffer.count + bytes.count <= Self.limit + 65540 else { throw WireError.invalid }
        buffer.append(bytes)
        var packets = [Data]()
        while buffer.count >= 4 {
            let n = buffer.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard n > 0, n <= Self.limit else { throw WireError.invalid }
            guard buffer.count >= n + 4 else { break }
            packets.append(Data(buffer.dropFirst(4).prefix(n)))
            buffer.removeFirst(n + 4)
        }
        // Data.removeFirst keeps the consumed storage alive; bound it even when a partial packet remains.
        if buffer.isEmpty { buffer = Data() }
        else if buffer.startIndex >= 1_048_576 {
            buffer = buffer.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: $0.count) }
        }
        return packets
    }
    static func frame(_ data: Data) -> Data {
        precondition(!data.isEmpty && data.count <= limit)
        var n = UInt32(data.count).bigEndian
        return withUnsafeBytes(of: &n) { Data($0) } + data
    }
}
struct InputMessage: Codable {
    enum Kind: String, Codable { case move, down, up, scroll, keyDown, keyUp, flags, release, gesture }
    var kind: Kind
    var x: Double = 0
    var y: Double = 0
    var code: UInt16 = 0
    var flags: UInt64 = 0
    var dx: Double = 0
    var dy: Double = 0
    // Gesture only: the viewer's serialized CGEvent and the OS build that produced it.
    var data: Data? = nil
    var build: String? = nil
    // Client screen whose stream the coordinates belong to. 0.8 viewers omit it and mean stream 0.
    var screen: Int? = nil
    // Scroll only, 0.14+: a notched mouse wheel (deltas in lines). Absent means pixel deltas, as before.
    var lines: Bool? = nil
    static let gestureDataLimit = 64 * 1024
    var valid: Bool {
        guard x.isFinite && y.isFinite && (0...1).contains(x) && (0...1).contains(y) && dx.isFinite && dy.isFinite && abs(dx) <= 1000 && abs(dy) <= 1000 && code <= 255,
              screen.map({ (0..<maxScreenStreams).contains($0) }) ?? true else { return false }
        guard kind == .gesture else { return data == nil && build == nil }
        guard let data, let build else { return false }
        return !data.isEmpty && data.count <= Self.gestureDataLimit && !build.isEmpty && build.count <= 32
    }
}
let osBuild: String? = {
    var size = 0
    guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 1 else { return nil }
    var bytes = [CChar](repeating: 0, count: size)
    guard sysctlbyname("kern.osversion", &bytes, &size, nil, 0) == 0 else { return nil }
    return String(cString: bytes)
}()
// Ported from ThunderControl NativeGesture.swift. Classifies only; the original event bytes are replayed.
struct NativeGestureDescriptor: Equatable {
    enum Kind { case pinch, rotate, swipe, smartMagnify }
    enum Phase { case none, mayBegin, began, changed, ended, cancelled }
    let kind: Kind
    let phase: Phase
    var valid: Bool { kind == .smartMagnify ? phase == .none : (phase != .none || kind == .swipe) }
    static func decode(_ event: CGEvent) -> NativeGestureDescriptor? {
        guard event.type.rawValue == 29 || event.type.rawValue == 30, let native = NSEvent(cgEvent: event) else { return nil }
        let kind: Kind
        switch event.getIntegerValueField(CGEventField(rawValue: 110)!) {
        case 8:
            guard native.type == .magnify, native.magnification.isFinite, abs(native.magnification) <= 4 else { return nil }
            kind = .pinch
        case 5:
            guard native.type == .rotate, native.rotation.isFinite, abs(native.rotation) <= 360 else { return nil }
            kind = .rotate
        case 16:
            let direction = event.getIntegerValueField(CGEventField(rawValue: 115)!)
            guard native.type == .swipe, [Int64(1), 2, 4, 8].contains(direction), native.deltaX.isFinite, native.deltaY.isFinite,
                  abs(native.deltaX) <= 1, abs(native.deltaY) <= 1, native.deltaX != 0 || native.deltaY != 0 else { return nil }
            kind = .swipe
        case 22:
            guard native.type == .smartMagnify else { return nil }
            kind = .smartMagnify
        default: return nil
        }
        // Public NSEvent phase semantics, not IOHID numeric phases.
        let phase: Phase
        switch native.phase {
        case []: phase = .none
        case .mayBegin: phase = .mayBegin
        case .began: phase = .began
        case .changed: phase = .changed
        case .ended: phase = .ended
        case .cancelled: phase = .cancelled
        default: return nil
        }
        let result = Self(kind: kind, phase: phase)
        return result.valid ? result : nil
    }
}
// CGEvent's serialized layout is private and can change between OS builds, so the bytes are
// only recreated when both Macs run the identical build.
func gestureEvent(_ m: InputMessage, hostBuild: String?, rect: CGRect) -> CGEvent? {
    guard m.kind == .gesture, m.valid, let data = m.data, m.build == hostBuild,
          let point = normalizedPoint(x: m.x, y: m.y, rect: rect),
          let event = CGEvent(withDataAllocator: nil, data: data as CFData),
          NativeGestureDescriptor.decode(event) != nil else { return nil }
    event.location = point
    return event
}
func normalizedPoint(x: Double, y: Double, rect: CGRect) -> CGPoint? {
    guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y), rect.width > 0, rect.height > 0 else { return nil }
    return CGPoint(x: rect.minX + x * max(0, rect.width - 1), y: rect.minY + y * max(0, rect.height - 1))
}
func tlsParameters(secret: Data) -> NWParameters {
    let tls = NWProtocolTLS.Options()
    let options = tls.securityProtocolOptions
    sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
    sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
    sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: 0xCCAC)!)
    let key = secret.withUnsafeBytes { DispatchData(bytes: $0) }
    let identity = Data("RemoteControl-v1".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
    sec_protocol_options_add_pre_shared_key(options, key as __DispatchData, identity as __DispatchData)
    sec_protocol_options_set_tls_tickets_enabled(options, false)
    let p = NWParameters(tls: tls, tcp: tcpOptions())
    p.allowLocalEndpointReuse = true
    return p
}
// Nagle would hold the tail of each frame and small input/ping packets until the previous
// segment is acknowledged, adding up to one round trip per frame.
func tcpOptions() -> NWProtocolTCP.Options {
    let t = NWProtocolTCP.Options()
    t.noDelay = true
    return t
}
func plainParameters() -> NWParameters { NWParameters(tls: nil, tcp: tcpOptions()) }
// Same-account Macs connect over Tailscale without TLS: WireGuard already encrypts and
// authenticates each node, and the host checks the source IP's owner with `tailscale whois`.
let tailnetPort: UInt16 = 47700
// The plain listener must only be reachable on the Tailscale interface, never on the LAN.
func tailnetBindAddress(_ ips: [String]) -> String? {
    ips.first { ip in
        let p = ip.split(separator: ".").compactMap { Int($0) }
        return p.count == 4 && p[0] == 100 && (64...127).contains(p[1])
    }
}
func plainListener(address: String, port: UInt16) throws -> NWListener {
    let p = plainParameters()
    p.allowLocalEndpointReuse = true
    p.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port) ?? .any)
    return try NWListener(using: p)
}
func whoisLogin(_ data: Data) -> String? {
    struct Profile: Decodable { var LoginName: String? }
    struct Whois: Decodable { var UserProfile: Profile? }
    guard let login = (try? JSONDecoder().decode(Whois.self, from: data))?.UserProfile?.LoginName, !login.isEmpty else { return nil }
    return login
}
// Fails closed: no whois answer, unparseable output or an unknown own login all reject.
func tailnetAllows(whois: Data?, selfLogin: String?) -> Bool {
    guard let whois, let selfLogin, !selfLogin.isEmpty, let login = whoisLogin(whois) else { return false }
    return login == selfLogin
}
enum PeerKind: Equatable { case owner, guest }

func hostAllowsInput(peerKind: PeerKind, guestInputAllowed: Bool, accessibilityTrusted: Bool = true) -> Bool {
    guard accessibilityTrusted else { return false }
    switch peerKind {
    case .owner: return true
    case .guest: return guestInputAllowed
    }
}

struct HostPreferences {
    static let allowRemoteAccessKey = "allowRemoteAccess"
    static let legacyAutoShareKey = "autoShare"
    static let legacyAllowInputKey = "allowRemoteInput"
    static let allowGuestInputKey = "allowGuestInput"
    static let preventSleepKey = "preventSleep"

    static func allowRemoteAccess(_ d: UserDefaults = .standard) -> Bool {
        if d.object(forKey: allowRemoteAccessKey) != nil {
            return d.bool(forKey: allowRemoteAccessKey)
        }
        if d.object(forKey: legacyAutoShareKey) != nil || d.object(forKey: legacyAllowInputKey) != nil {
            let migrated = d.bool(forKey: legacyAutoShareKey) || d.bool(forKey: legacyAllowInputKey)
            d.set(migrated, forKey: allowRemoteAccessKey)
            return migrated
        }
        return true
    }

    static func setAllowRemoteAccess(_ enabled: Bool, _ d: UserDefaults = .standard) {
        d.set(enabled, forKey: allowRemoteAccessKey)
    }

    static func allowGuestInput(_ d: UserDefaults = .standard) -> Bool {
        d.object(forKey: allowGuestInputKey) as? Bool ?? false
    }

    static func setAllowGuestInput(_ enabled: Bool, _ d: UserDefaults = .standard) {
        d.set(enabled, forKey: allowGuestInputKey)
    }

    static func preventSleep(_ d: UserDefaults = .standard) -> Bool {
        d.object(forKey: preventSleepKey) as? Bool ?? true
    }

    static func setPreventSleep(_ enabled: Bool, _ d: UserDefaults = .standard) {
        d.set(enabled, forKey: preventSleepKey)
    }
}

// Viewer -> host [14][UInt64 BE count]: how many video messages (types 4 and 8, all streams together) this
// connection has received and the app has consumed, as one contiguous prefix in wire order. Only sent after
// the host echoed EffectiveQuality.ack. TCP keeps order and the negotiated host never drops a sent frame, so
// both ends count the same messages without a per-frame id.
enum FrameAck {
    static let messageType: UInt8 = 14
    static func wire(_ count: UInt64) -> Data { Data([messageType]) + withUnsafeBytes(of: count.bigEndian) { Data($0) } }
    static func decode(_ data: Data) -> UInt64? {
        guard data.count == 9, data.first == messageType else { return nil }
        return data.dropFirst().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
}
// Host-side delivery state for one negotiated connection, read once a second on main.
struct VideoDeliveryMetrics: Equatable {
    var outstandingFrames: Int
    var outstandingBytes: Int
    var queuedFrames: Int
    // Queueing above the path's own delay: the larger of the worst ACK excess over the minimum RTT in the
    // last second and how far the oldest unacknowledged frame is past that minimum. 200 ms of pure
    // propagation alone reads 0 here, so the bitrate controller does not cut for distance.
    var congestionMs: Double
    // Median ACK excess, raised for a queued send blocked beyond the jitter allowance.
    var pressureMs: Double
    var minimumRttMs: Double?
    var ledgerFull: Bool
}
// Sender ledger of frames handed to the socket and not yet acknowledged. Pure; `now` is injected (uptime ns).
// The window is a bandwidth-delay product sized from the minimum ACK RTT, not the current (possibly
// bloated) one, so a full send buffer cannot inflate its own allowance.
struct VideoSendWindow {
    static let seedRttNs: UInt64 = 200_000_000
    static let stallNs: UInt64 = 10_000_000_000
    static let minFrames = 4, maxFrames = 64
    static let minBytes = 128 * 1024, maxBytes = 2 * 1024 * 1024
    static let maxWireFrame = PacketParser.limit + 4
    private static let rttBucketNs: UInt64 = 5_000_000_000
    var fps: Int, streams: Int, bitrateBps: Int
    var burstMultiplier: Double
    private(set) var sent: UInt64 = 0
    private(set) var acked: UInt64 = 0
    private(set) var outstandingBytes = 0
    private var ledger = [(at: UInt64, bytes: Int)]()
    private var lastProgress: UInt64
    // Minimum over two 5 s buckets, so the minimum follows a route change within 5-10 s.
    private var rttBucketStart: UInt64
    private var rttMinCurrent: UInt64?
    private var rttMinPrevious: UInt64?
    private var excess = [(at: UInt64, ns: UInt64)]()
    init(fps: Int, streams: Int, bitrateBps: Int, burstMultiplier: Double = 1.5, now: UInt64 = TimedPing.now()) {
        self.fps = fps; self.streams = streams; self.bitrateBps = bitrateBps; self.burstMultiplier = burstMultiplier
        lastProgress = now; rttBucketStart = now
    }
    var outstandingFrames: Int { ledger.count }
    var minimumRttNs: UInt64? { [rttMinCurrent, rttMinPrevious].compactMap { $0 }.min() }
    private var rttNs: UInt64 { minimumRttNs ?? Self.seedRttNs }
    // Frames in flight for every stream over one minimum RTT plus 250 ms of ACK jitter. Measured on a
    // 9 ms path whose ACKs spiked to 130-460 ms: two frame intervals of slack (7 frames for two
    // 60 fps streams) filled with ~7 KB outstanding and skipped 6-26 frames a second during animations.
    // The byte budget still bounds real queueing, so this only stops tiny frames from starving.
    static let jitterSlackSeconds = 0.25
    var frameBudget: Int {
        let f = Double(max(1, fps)), total = f * Double(max(1, streams))
        let need = Int((total * (Double(rttNs) / 1e9 + Self.jitterSlackSeconds)).rounded(.up)) + 1
        return min(Self.maxFrames, max(Self.minFrames, need))
    }
    var byteBudget: Int {
        let bdp = Double(max(0, bitrateBps)) / 8 * (Double(rttNs) / 1e9 + 0.05) * burstMultiplier
        return max(Self.minBytes, min(Self.maxBytes, Int(bdp)))
    }
    // A modest overshoot must not strand tiny deltas for an entire ACK round trip.
    // Keep the frame cap and never extend the hard byte limit or admit a second large frame.
    func canSend(_ bytes: Int) -> Bool {
        guard bytes > 0, bytes <= Self.maxWireFrame else { return false }
        if ledger.isEmpty { return true }
        guard ledger.count < frameBudget else { return false }
        let budget = byteBudget
        if outstandingBytes + bytes <= budget { return true }
        let first = ledger[0].bytes
        return first > budget && first <= budget + budget / 4 && bytes <= 4096
            && outstandingBytes + bytes <= min(Self.maxBytes, first + 16 * 1024)
    }
    mutating func register(_ bytes: Int, now: UInt64 = TimedPing.now()) {
        sent += 1; ledger.append((now, bytes)); outstandingBytes += bytes
    }
    // False is a protocol violation: an ACK beyond what was sent, or one going backwards. Equal is a no-op.
    mutating func acknowledge(_ count: UInt64, now: UInt64 = TimedPing.now()) -> Bool {
        guard count <= sent, count >= acked else { return false }
        guard count > acked else { return true }
        let n = Int(count - acked)
        let newest = ledger[n - 1].at
        outstandingBytes -= ledger[..<n].reduce(0) { $0 + $1.bytes }
        ledger.removeFirst(n)
        acked = count; lastProgress = now
        let rtt = now > newest ? now - newest : 0
        if now - min(now, rttBucketStart) >= Self.rttBucketNs {
            rttMinPrevious = now - min(now, rttBucketStart) >= 2 * Self.rttBucketNs ? nil : rttMinCurrent
            rttMinCurrent = nil; rttBucketStart = now
        }
        rttMinCurrent = min(rttMinCurrent ?? rtt, rtt)
        excess.removeAll { now - min(now, $0.at) > 1_000_000_000 }
        if excess.count >= 512 { excess.removeFirst() }
        excess.append((now, rtt - min(rtt, rttNs)))
        return true
    }
    func congestionNs(now: UInt64 = TimedPing.now()) -> UInt64 {
        let recent = excess.filter { now - min(now, $0.at) <= 1_000_000_000 }.map(\.ns).max() ?? 0
        let oldest = ledger.first.map { now - min(now, $0.at) } ?? 0
        return max(recent, oldest - min(oldest, rttNs))
    }
    func pressureNs(now: UInt64 = TimedPing.now()) -> UInt64 {
        let samples = excess.filter { now - min(now, $0.at) <= 1_000_000_000 }.map(\.ns).sorted()
        if samples.isEmpty {
            // No ACK for a full sample window is sustained blockage, not an isolated late frame.
            let oldest = ledger.first.map { now - min(now, $0.at) } ?? 0
            return oldest - min(oldest, rttNs)
        }
        return samples[(samples.count - 1) / 2]
    }
    // Unacknowledged frames and no ACK progress for 10 s: the viewer is not consuming or the counts diverged.
    func stalled(now: UInt64 = TimedPing.now()) -> Bool {
        guard let first = ledger.first else { return false }
        return now - min(now, max(lastProgress, first.at)) >= Self.stallNs
    }
    func metrics(queued: Int, headBytes: Int?, now: UInt64 = TimedPing.now()) -> VideoDeliveryMetrics {
        // Earlier fast ACKs can hide a blocked send until the one-second sample window expires.
        var pressure = pressureNs(now: now)
        if queued > 0, let first = ledger.first {
            let age = now - min(now, first.at)
            let pending = age - min(age, rttNs)
            if pending > UInt64(Self.jitterSlackSeconds * 1e9) { pressure = max(pressure, pending) }
        }
        return VideoDeliveryMetrics(outstandingFrames: ledger.count, outstandingBytes: outstandingBytes, queuedFrames: queued,
                             congestionMs: Double(congestionNs(now: now)) / 1_000_000, pressureMs: Double(pressure) / 1_000_000, minimumRttMs: minimumRttNs.map { Double($0) / 1_000_000 },
                             ledgerFull: headBytes.map { !canSend($0) } ?? (ledger.count >= frameBudget || outstandingBytes >= byteBudget))
    }
}
// Viewer side: video messages are numbered in arrival order and may be consumed out of order across
// screens; only the contiguous consumed prefix is acknowledged.
struct VideoReceiveLedger {
    static let maxHeld = 4096
    private(set) var received: UInt64 = 0
    private(set) var consumed: UInt64 = 0
    private var done = Set<UInt64>()
    mutating func skip(through n: UInt64) {
        guard n > received else { return }
        received = n; consumed = n; done.removeAll()
    }
    mutating func receive() -> UInt64 { received += 1; return received }
    // Repeated or unknown ordinals are ignored. False when too many frames finished behind one still held.
    mutating func complete(_ ordinal: UInt64) -> Bool {
        guard ordinal > consumed, ordinal <= received else { return true }
        done.insert(ordinal)
        while done.remove(consumed + 1) != nil { consumed += 1 }
        return done.count <= Self.maxHeld
    }
}

// Threading: Network.framework callbacks run on `networkQueue`, which alone owns the packet parser and
// video parsing. Everything else (state, callbacks, flow control) is main-thread only; network results
// and send completions hop to main before touching it.
final class Peer {
    let connection: NWConnection
    var onPacket: ((Data) -> Void)?
    // Video messages (types 4 and 8), parsed off main. The closure passed along must be called once the frame
    // is consumed (enqueued or dropped); it retires the frame for FrameAck. When nil, video goes to onPacket
    // and counts as consumed as soon as onPacket returns.
    var onVideo: ((VideoFrame, @escaping () -> Void) -> Void)?
    var onReady: (() -> Void)?
    var onClose: (() -> Void)?
    var failure: NWError?
    var ready = false
    var closed = false
    var lastReceive = Date()
    // Uptime (ns) when the first byte of the packet being delivered to onPacket/onVideo arrived, so a large
    // frame's receive time includes its transfer, not just the last chunk.
    private(set) var packetStart: UInt64 = 0
    var pendingControl = 0
    private(set) var clipboard: ClipboardSync?
    private var checkedClipboardOwner = false
    func acceptClipboardOffer(board: NSPasteboard = .general, authorize: (@escaping (Bool) -> Void) -> Void) {
        guard greet, ready, !closed, !checkedClipboardOwner else { return }
        checkedClipboardOwner = true
        authorize { [weak self] allowed in
            guard let self, allowed, self.ready, !self.closed else { return }
            self.send(ClipboardSync.start)
            self.startClipboard(board)
        }
    }
    func hostClipboardPacket(_ data: Data, board: NSPasteboard = .general) {
        guard greet, kind == .owner, ready, !closed else { return }
        if data == ClipboardSync.start { startClipboard(board) }
        else { clipboard?.receive(data) }
    }
    private func startClipboard(_ board: NSPasteboard) {
        guard clipboard == nil else { return }
        clipboard = ClipboardSync(board: board) { [weak self] data in self?.send(data) }
    }
    // Plain TCP is "ready" as soon as a SYN completes, which a port probe also does, so both
    // ends exchange a hello first and only then count as ready.
    static let hello = Data("PULSAR1".utf8)
    let greet: Bool
    let kind: PeerKind
    private(set) var connected = false
    let networkQueue = DispatchQueue(label: "Pulsar.peer.network", qos: .userInteractive)
    // Network queue only.
    private var netParser = PacketParser()
    private var netPacketStart: UInt64 = 0
    private var netHelloSeen: Bool
    private var netLivenessPosted: UInt64 = 0
    private struct Inbound { let packet: Data; let start: UInt64; let hello: Bool; let video: VideoFrame? }
    // Viewer side: counted from the first video message, ACKs sent only once enabled.
    private var inbound = VideoReceiveLedger()
    private(set) var videoAcknowledgementsEnabled = false
    private var ackInFlight = false
    private var ackSent: UInt64 = 0
    private var tcpReceived: UInt64 = 0
    private var receiptSent: UInt64 = 0
    private(set) var consumedVideoCount: UInt64 = 0
    // Host side: nil until configured; `window` nil after configuring means the legacy unbounded path.
    private(set) var videoAck: Bool?
    private var window: VideoSendWindow?
    private(set) var lane: VideoLane?
    var nextVideoID: UInt64 { inbound.received + 1 }
    var sentVideoCount: UInt64 { window?.sent ?? 0 }
    var videoBudgetBps: Int { window?.bitrateBps ?? 0 }
    private(set) var udp: UDPSession?
    var udpActive: Bool { udp?.active == true }
    var authorizeUDP: ((@escaping (Bool) -> Void) -> Void)?
    var onRefreshVideo: (() -> Void)?
    private var needsSync = Set<UInt8>()
    func openUDPSession(allowLoopback: Bool = false, fallback: Bool = false) {
        guard udp == nil, lane == nil, ready, !closed, greet, sentVideoCount == 0, nextVideoID == 1,
              kind == .owner ? videoAck == true : videoAcknowledgementsEnabled else { return }
        guard let session = UDPSession(peer: self, allowLoopback: allowLoopback, fallback: fallback) else { close(); return }
        udp = session; session.begin()
    }
    private func negotiateUDP(_ data: Data) {
        if let udp { udp.accept(data); return }
        guard kind == .guest, greet, data.count == 19 || (data.count == 20 && data.last == 1), let authorizeUDP else { close(); return }
        self.authorizeUDP = nil
        authorizeUDP { [weak self] ok in
            guard let self, !self.closed else { return }
            guard ok else { self.close(); return }
            self.enableVideoAcknowledgements(true)
            self.openUDPSession(fallback: data.count == 20)
            self.udp?.accept(data)
        }
    }
    func receiveUDPControl(_ packet: Data) {
        guard udpActive, !closed, let type = packet.first, ![4, 8, VideoLane.type, UDPSession.offer, FrameAck.messageType].contains(type) else { close(); return }
        packetStart = TimedPing.now()
        onPacket?(packet)
    }
    func noteConsumed(_ n: UInt64) {
        if n <= sentVideoCount { consumedVideoCount = max(n, consumedVideoCount) }
    }
    func skipVideo(through n: UInt64) { inbound.skip(through: n) }
    func refreshVideo() {
        needsSync = Set((0..<maxScreenStreams).map { UInt8($0) })
        let pending = queued; queued.removeAll()
        onRefreshVideo?()
        for frame in pending { frame.sent() }
        StreamPerformanceLog.shared.record(["side":"udpSession", "event":"refresh"])
    }
    func sendLatestMove(_ data: Data) {
        if let udp { udp.submit(data, latest: true) } else { send(data) }
    }
    private var bulkInFlight = false
    private var writingUDP = false
    func openVideoLane(allowLoopback: Bool = false) {
        guard udp == nil, lane == nil, ready, !closed, greet,
              kind == .owner ? videoAck == true : videoAcknowledgementsEnabled else { return }
        lane = VideoLane(peer: self, allowLoopback: allowLoopback)
    }
    func receiveVideoMessage(_ data: Data, start: UInt64, datagram: Bool = false) {
        guard !closed, let frame = try? VideoFrame.parse(data) else { close(); return }
        packetStart = start
        deliver(Inbound(packet: data, start: start, hello: false, video: frame), datagram: datagram)
    }
    var onVideoBlocked: (() -> Void)?
    private var watchedSend: UInt64?
    private var queued = [(data: Data, valid: () -> Bool, sent: () -> Void)]()
    // Each Capture holds at most two unsent outputs; more means a caller bug, so close instead of growing.
    static let maxQueuedFrames = 24
    init(_ connection: NWConnection, greet: Bool = false, kind: PeerKind = .guest) {
        self.connection = connection
        self.greet = greet
        self.kind = kind
        netHelloSeen = !greet
    }
    func start() {
        connection.stateUpdateHandler = { [weak self] state in DispatchQueue.main.async { self?.handle(state) } }
        connection.start(queue: networkQueue)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in if let self = self, !self.ready { self.close(reason: "handshakeTimeout") } }
    }
    private func handle(_ state: NWConnection.State) {
        guard !closed else { return }
        if let udp, udp.paired {
            switch state {
            case .failed, .cancelled: udp.tcpLost()
            default: break
            }
            return
        }
        switch state {
        case .ready where greet:
            connected = true
            connection.send(content: PacketParser.frame(Self.hello), completion: .contentProcessed { [weak self] e in
                if e != nil { DispatchQueue.main.async { self?.close(reason: "helloSendFailed") } }
            })
            receive()
        case .ready: connected = true; ready = true; onReady?(); receive()
        case .failed(let error): failure = error; close(reason: "tcpFailed")
        case .cancelled: close(reason: "tcpCancelled")
        case .waiting(let error): if case .tls = error { failure = error; close(reason: "tlsFailed") }
        default: break
        }
    }
    func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            self?.ingest(data, complete: complete, error: error)
        }
    }
    // Network queue. Complete packets go to main as one batch, and main re-arms the receive after
    // delivering it, so at most one batch waits on main. A chunk that completes nothing re-arms here.
    private func ingest(_ data: Data?, complete: Bool, error: NWError?) {
        var batch = [Inbound](), fault = false
        let now = TimedPing.now()
        let got = data.map { !$0.isEmpty } ?? false
        if let data, got {
            var start = netParser.buffer.isEmpty ? now : netPacketStart
            do {
                for packet in try netParser.feed(data) {
                    if !netHelloSeen {
                        guard packet == Self.hello else { fault = true; break }
                        netHelloSeen = true
                        batch.append(Inbound(packet: packet, start: start, hello: true, video: nil)); start = now; continue
                    }
                    let video = packet.first == 4 || packet.first == 8 ? try? VideoFrame.parse(packet) : nil
                    batch.append(Inbound(packet: packet, start: start, hello: false, video: video)); start = now
                }
                netPacketStart = start
            } catch { fault = true }
        }
        if batch.isEmpty, !fault, !complete, error == nil {
            // A large frame still arriving keeps the peer alive without a main hop per chunk.
            if got, now - min(now, netLivenessPosted) >= 250_000_000 {
                netLivenessPosted = now
                DispatchQueue.main.async { [weak self] in if let self, !self.closed { self.lastReceive = Date() } }
            }
            receive(); return
        }
        DispatchQueue.main.async { [weak self] in self?.publish(batch, got: got, fault: fault, complete: complete, error: error) }
    }
    private func publish(_ batch: [Inbound], got: Bool, fault: Bool, complete: Bool, error: NWError?) {
        guard !closed else { return }
        if let udp, udp.paired, !udp.hasTCP { return }
        if got, udp?.paired != true { lastReceive = Date() }
        for item in batch {
            guard !closed else { return }
            if let udp, udp.paired {
                guard udp.hasTCP else { return }
                udp.receiveTCP(item.packet)
                continue
            }
            packetStart = item.start
            if item.hello { ready = true; onReady?() }
            else { deliver(item) }
            if let udp, udp.paired, !udp.hasTCP { return }
        }
        guard !closed else { return }
        if let udp, udp.paired, fault || complete || error != nil { udp.tcpLost(); return }
        if fault { close(reason: "invalidPacket") } else if complete || error != nil { if let error { failure = error }; close(reason: error == nil ? "tcpEOF" : "tcpReceiveFailed") } else { receive() }
    }
    // Both renderer completion and a contiguous receipt prove delivery. They can
    // arrive in either order. Only completion must be monotonic on the TCP stream.
    func receivedVideo(through n: UInt64) {
        guard let w = window, n <= w.sent else { close(); return }
        guard n > w.acked else { return }
        guard window?.acknowledge(n) == true else { close(); return }
        lane?.acknowledged(n)
        if n == sentVideoCount { bulkInFlight = false }
        pumpVideo()
    }
    private func deliver(_ item: Inbound, datagram: Bool = false) {
        let packet = item.packet
        if packet.first == UDPSession.offer { negotiateUDP(packet); return }
        if packet.first == VideoLane.type {
            guard let lane else { close(); return }
            lane.handle(packet); return
        }
        if packet.first == FrameAck.messageType {
            // Only a host that negotiated ACKs accepts them; anything malformed or inconsistent closes.
            guard let n = FrameAck.decode(packet), n >= consumedVideoCount else { close(); return }
            consumedVideoCount = n
            receivedVideo(through: n); return
        }
        guard packet.first == 4 || packet.first == 8 else { onPacket?(packet); return }
        let ordinal = inbound.receive()
        if !datagram && lane != nil { confirmTCPReceipt() }
        guard let onVideo else { onPacket?(packet); retire(ordinal); return }
        guard let frame = item.video else { close(); return }
        onVideo(frame) { [weak self] in
            if Thread.isMainThread { self?.retire(ordinal) } else { DispatchQueue.main.async { self?.retire(ordinal) } }
        }
    }
    func confirmTCPReceipt() {
        tcpReceived = inbound.received
        sendAck()
    }
    private func retire(_ ordinal: UInt64) {
        guard !closed else { return }
        guard inbound.complete(ordinal) else { close(); return }
        sendAck()
    }
    // Viewer: call with EffectiveQuality.ack. Frames consumed before this are covered by the first ACK.
    func enableVideoAcknowledgements(_ enabled: Bool) {
        videoAcknowledgementsEnabled = enabled
        sendAck()
    }
    // One ACK in flight; the newest count goes out when it completes. Kept out of pendingControl, whose
    // cap would close a peer whose uplink is briefly slow.
    private func sendAck() {
        guard videoAcknowledgementsEnabled, ready, !closed, !ackInFlight else { return }
        if let udp {
            if inbound.consumed > ackSent { ackSent = inbound.consumed; udp.consumed(ackSent) }
            return
        }
        let packet: Data
        if tcpReceived > max(receiptSent, inbound.consumed) {
            receiptSent = tcpReceived; packet = VideoLane.receipt(tcpReceived)
        } else if inbound.consumed > ackSent {
            ackSent = inbound.consumed; packet = FrameAck.wire(ackSent)
        } else { return }
        ackInFlight = true
        connection.send(content: PacketParser.frame(packet), completion: .contentProcessed { [weak self] e in
            DispatchQueue.main.async {
                guard let self else { return }
                self.ackInFlight = false
                if e != nil { self.close() } else { self.sendAck() }
            }
        })
    }
    private var audioMailbox = AudioSendMailbox()
    // Host: audio packets go through a one-in-flight, one-latest mailbox (AudioSendMailbox), never pendingControl.
    func sendAudio(_ data: Data) {
        if let udp { udp.sendAudio(data); return }
        guard ready, !closed, let next = audioMailbox.offer(data) else { return }
        transmitAudio(next)
    }
    private func transmitAudio(_ data: Data) {
        connection.send(content: PacketParser.frame(data), completion: .contentProcessed { [weak self] error in
            DispatchQueue.main.async {
                guard let self, !self.closed else { return }
                if error != nil { self.close(); return }
                if let next = self.audioMailbox.completed() { self.transmitAudio(next) }
            }
        })
    }
    func send(_ data: Data) {
        guard ready, !closed else { return }
        if let udp { udp.submit(data); return }
        sendHandshake(data)
    }
    func sendHandshake(_ data: Data) {
        guard ready, !closed, !udpActive else { return }
        guard pendingControl < 64 else { close(reason: "controlOverflow"); return }
        pendingControl += 1
        connection.send(content: PacketParser.frame(data), completion: .contentProcessed { [weak self] error in
            DispatchQueue.main.async {
                guard let self = self else { return }; self.pendingControl -= 1
                if error != nil && !self.udpActive { self.close(reason: "controlSendFailed") }
            }
        })
    }
    // Host: before capture starts. `ack` false keeps the legacy path; the first call fixes the mode for this
    // connection (a negotiated peer never falls back to unbounded sends). Later calls only retune the window.
    // `bitrateBps` is the whole connection's ceiling.
    func configureVideoFlow(ack: Bool, fps: Int, streams: Int, bitrateBps: Int, burstMultiplier: Double = 1.5) {
        if videoAck == nil {
            videoAck = ack
            guard ack else { return }
            window = VideoSendWindow(fps: fps, streams: streams, bitrateBps: bitrateBps, burstMultiplier: burstMultiplier)
            watchVideoProgress()
        } else if videoAck == true, ack {
            window?.fps = fps; window?.streams = streams; window?.bitrateBps = bitrateBps; window?.burstMultiplier = burstMultiplier
            pumpVideo()
        }
    }
    var videoMetrics: VideoDeliveryMetrics? {
        window?.metrics(queued: queued.count, headBytes: queued.first.map { $0.data.count + 4 })
    }
    // Every encoded frame must arrive or the H.264 reference chain breaks, so frames are never dropped
    // here. `sent` fires once: when the socket took the bytes, when `valid` turns false before sending,
    // or when the peer closes. Negotiated peers queue frames until the ACK window has room.
    func frame(_ data: Data, valid: @escaping () -> Bool = { true }, sent: @escaping () -> Void) {
        guard ready, !closed else { sent(); return }
        guard window != nil else {
            sendVideoTCP(data, sent: sent)
            return
        }
        guard !data.isEmpty, data.count <= PacketParser.limit else { sent(); close(); return }
        if !needsSync.isEmpty, data.count >= 3 {
            let stream: UInt8 = data.first == 8 ? data[1] : 0
            if needsSync.contains(stream) {
                guard data[data.first == 8 ? 2 : 1] & 1 != 0 else { sent(); return }
                needsSync.remove(stream)
            }
        }
        queued.append((data, valid, sent))
        if queued.count > Self.maxQueuedFrames {
            // Stopped streams (rapid screen switches) may leave stale frames anywhere in the queue.
            let all = queued; queued = []
            for f in all { if f.valid() { queued.append(f) } else { f.sent() } }
        }
        guard queued.count <= Self.maxQueuedFrames else { close(); return }
        pumpVideo()
    }
    // Counts a frame only when it is handed to the socket. The send completion releases the encoder
    // slot; only the viewer's ACK frees the window.
    func pumpVideo() {
        if let udp, !udp.active { return }
        if lane?.waitingForTCP(window?.outstandingFrames ?? 0) == true { return }
        while ready, !closed, !writingUDP, lane?.replaying != true, let head = queued.first {
            if !head.valid() { queued.removeFirst(); head.sent(); continue }
            let bytes = head.data.count + 4
            // Very large keyframes cross TCP alone, after all preceding UDP frames
            // are retired. The next delta must not overtake this reference frame.
            let bulk = lane?.active == true && head.data.count > VideoFragments.maxFrame
            guard !bulkInFlight, !bulk || window?.outstandingFrames == 0, window?.canSend(bytes) == true else {
                // Probe once per blocked head, not on every capture or every ACK.
                if let w = window, watchedSend != w.sent, onVideoBlocked != nil {
                    let sent = w.sent, acked = w.acked
                    watchedSend = sent
                    let delay = Double(w.minimumRttNs ?? VideoSendWindow.seedRttNs) / 1e9 + VideoSendWindow.jitterSlackSeconds
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self, !self.closed, self.window?.sent == sent, self.window?.acked == acked,
                              self.queued.first?.valid() == true else { return }
                        self.onVideoBlocked?()
                    }
                }
                return
            }
            queued.removeFirst()
            window?.register(bytes)
            if let udp {
                writingUDP = true
                udp.video.transmit(head.data, id: sentVideoCount) { [weak self] in
                    self?.writingUDP = false
                    head.sent()
                    self?.pumpVideo()
                }
                return
            }
            bulkInFlight = bulk
            guard let lane, lane.active else { sendVideoTCP(head.data, sent: head.sent); continue }
            if bulk {
                lane.reliable(head.data, id: sentVideoCount, sent: head.sent)
            } else {
                writingUDP = true
                lane.transmit(head.data, id: sentVideoCount) { [weak self] in
                    self?.writingUDP = false
                    head.sent()
                    self?.pumpVideo()
                }
            }
            return
        }
    }
    func sendVideoTCP(_ data: Data, sent: @escaping () -> Void) {
        connection.send(content: PacketParser.frame(data), completion: .contentProcessed { [weak self] error in
            DispatchQueue.main.async { if error != nil { self?.close() }; sent() }
        })
    }
    // Once a second: pump eligible frames, and close when frames sit unacknowledged for 10 s while the
    // viewer still sends other packets (it is alive but not consuming, or the counts diverged).
    func checkVideoProgress() {
        guard !closed, window != nil else { return }
        pumpVideo()
        if window?.stalled() == true, Date().timeIntervalSince(lastReceive) < 10 { close(reason: "videoAckStall") }
    }
    private func watchVideoProgress() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, !self.closed else { return }
            self.checkVideoProgress(); self.watchVideoProgress()
        }
    }
    func close(reason: String = "local") {
        guard !closed else { return }
        closed = true
        StreamPerformanceLog.shared.record(["side": "transport", "event": "close", "reason": reason,
            "ready": ready, "connected": connected, "udpActive": udpActive,
            "silenceMs": Int(Date().timeIntervalSince(lastReceive) * 1000),
            "error": failure.map { String(describing: $0) } ?? ""])
        ready = false
        clipboard = nil
        udp?.close(); udp = nil
        lane?.close(); lane = nil
        connection.cancel()
        let pending = queued; queued = []
        for f in pending { f.sent() }
        onClose?(); onClose = nil
    }
}
// Keeps one authenticated peer. A newly authenticated peer replaces the active one because a
// viewer reconnecting after a network stall arrives before the host notices the old socket died.
final class HostPeers {
    private(set) var peers = [Peer]()
    private(set) var active: Peer?
    var onActive: ((Peer) -> Void)?
    var onInactive: (() -> Void)?
    var onPacket: ((Peer, Data) -> Void)?
    private var authorizing = 0
    func accept(_ c: NWConnection, greet: Bool = false, kind: PeerKind = .guest) {
        guard peers.filter({ $0 !== active }).count < 3 else { c.cancel(); return }
        let p = Peer(c, greet: greet, kind: kind); peers.append(p)
        p.onReady = { [weak self, weak p] in
            guard let self, let p else { return }
            self.active?.close()
            self.active = p
            self.onActive?(p)
        }
        p.onPacket = { [weak self, weak p] data in guard let self, let p, self.active === p else { return }; self.onPacket?(p, data) }
        p.onClose = { [weak self, weak p] in
            guard let self, let p else { return }
            self.peers.removeAll { $0 === p }
            if self.active === p { self.active = nil; self.onInactive?() }
        }
        p.start()
    }
    // `authorize` answers on the main queue whether the source IP belongs to this Mac's account.
    // Nothing is read from the connection until then.
    func acceptTailnet(_ c: NWConnection, authorize: @escaping (String, @escaping (Bool) -> Void) -> Void) {
        guard authorizing < 3, case .hostPort(let host, _) = c.endpoint else { c.cancel(); return }
        authorizing += 1
        let ip = "\(host)".split(separator: "%").first.map(String.init) ?? ""
        authorize(ip) { [weak self] ok in
            guard let self else { c.cancel(); return }
            self.authorizing -= 1
            if ok { self.accept(c, greet: true, kind: .owner) } else { c.cancel() }
        }
    }
    func closeAll() { for p in peers { p.close() }; peers.removeAll(); active = nil }
}
// A connection code dials with its TLS key; a same-account Tailscale Mac dials plain TCP (secret nil).
struct DialTarget: Equatable {
    let host: String
    let port: UInt16
    let secret: Data?
    init(_ c: ConnectionCode) { host = c.host; port = c.port; secret = c.secret }
    init(tailnet host: String) { self.host = host; port = tailnetPort; secret = nil }
}
// Holds the target while the user wants a connection, so any close the user did not ask for redials.
struct ViewerSession {
    enum Decision: Equatable { case idle, wrongCode, refused, retry(attempt: Int), giveUp }
    static let retryDelay: TimeInterval = 2, retryWindow: TimeInterval = 120, silenceLimit: TimeInterval = 6, refusalLimit = 3
    private(set) var target: DialTarget?
    private(set) var generation = 0
    private(set) var attempts = 0
    private(set) var nextRetryDelay = Self.retryDelay
    private var lastImmediateRetry: Date?
    private var established = false
    private var refusals = 0
    private var live = false
    private var since: Date?
    mutating func start(_ t: DialTarget) { stop(); target = t }
    mutating func stop() {
        target = nil; generation += 1; attempts = 0; refusals = 0; live = false; since = nil
        established = false; lastImmediateRetry = nil; nextRetryDelay = Self.retryDelay
    }
    // TCP hello rules out an account refusal, but a failed UDP upgrade must
    // still count toward the original reconnect deadline.
    mutating func greeted() { live = true }
    mutating func connected() { established = true; live = true; attempts = 0; refusals = 0; since = nil }
    // `refused`: TCP connected but the host closed before its hello, which is what a whois rejection looks like.
    mutating func closed(failure: NWError?, refused: Bool = false, now: Date = Date()) -> Decision {
        guard target != nil else { return .idle }
        let wasLive = live; live = false
        // Only an attempt that never finished the handshake can be a PSK mismatch.
        if !wasLive, case .tls = failure { stop(); return .wrongCode }
        if !wasLive && refused {
            refusals += 1
            if refusals >= Self.refusalLimit { stop(); return .refused }
        } else { refusals = 0 }
        let start = since ?? now; since = start
        guard now.timeIntervalSince(start) < Self.retryWindow else { stop(); return .giveUp }
        // A peer that repeatedly connects and immediately drops must not spin the dialer.
        nextRetryDelay = Self.retryDelay
        if established, now.timeIntervalSince(lastImmediateRetry ?? .distantPast) >= Self.retryDelay {
            nextRetryDelay = 0
            lastImmediateRetry = now
        }
        established = false
        attempts += 1
        return .retry(attempt: attempts)
    }
}
func localAddresses() -> [(String, String)] {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return [] }
    defer { freeifaddrs(list) }
    var result = [(String, String)]()
    var node = list
    while let p = node {
        defer { node = p.pointee.ifa_next }
        guard let a = p.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET), (p.pointee.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(a, socklen_t(a.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            let ip = String(cString: host)
            let first = ip.split(separator: ".").prefix(2).compactMap { Int($0) }
            let tail = first.count == 2 && first[0] == 100 && (64...127).contains(first[1])
            result.append((tail ? "Tailscale \(ip)" : "LAN \(ip)", ip))
        }
    }
    return result
}

enum CodecPreference: String, Codable, CaseIterable {
    case auto, h264, hevc
}
enum ResolvedCodec: String, Codable, CaseIterable {
    case h264, hevc
    var label: String { self == .hevc ? "HEVC" : "H.264" }
}
enum ChromaOption: String, Codable, CaseIterable {
    case yuv420 = "420"
    case yuv444 = "444"
}
enum BitrateOption: Int, Codable, CaseIterable {
    case auto = 0
    case mbps5 = 5
    case mbps10 = 10
    case mbps20 = 20
    case mbps35 = 35
    case mbps50 = 50
    var mbps: Int { self == .auto ? 8 : rawValue }
    static let allowedMbps = Set([5, 8, 10, 20, 35, 50])
}
enum MaxResolutionOption: String, Codable, CaseIterable {
    case p1080 = "1080p"
    case p1440 = "1440p"
    case native = "native"
    var label: String {
        switch self {
        case .p1080: return "1080p"
        case .p1440: return "1440p"
        case .native: return "원본"
        }
    }
    var maxBounds: (width: Double, height: Double) {
        switch self {
        case .p1080: return (1920, 1080)
        case .p1440: return (2560, 1440)
        case .native: return (3840, 2400)
        }
    }
    func scaledSize(displayWidth: Double, displayHeight: Double) -> (width: Int, height: Int) {
        Self.scaledSize(displayWidth: displayWidth, displayHeight: displayHeight, bounds: maxBounds)
    }
    static func scaledSize(displayWidth: Double, displayHeight: Double, bounds: (width: Double, height: Double)) -> (width: Int, height: Int) {
        let w = max(2, displayWidth), h = max(2, displayHeight)
        let scale = min(1, min(bounds.width / w, bounds.height / h))
        return (max(2, Int(w * scale) / 2 * 2), max(2, Int(h * scale) / 2 * 2))
    }
}
// Speed keeps frames small and out at once; quality lets scene changes take bigger frames.
enum StreamPriority: String, Codable, CaseIterable { case speed, quality
    var label: String { self == .speed ? "속도 우선" : "품질 우선" }
}
enum FPSOption: Int, Codable, CaseIterable {
    case fps30 = 30
    case fps60 = 60
}

struct VirtualDisplayRequest: Codable, Equatable {
    var enabled: Bool
    var width: Int
    var height: Int
    var scale: Int

    var valid: Bool {
        (640...6016).contains(width) && (480...3384).contains(height) && (scale == 1 || scale == 2)
    }

    static func forScreen(_ screen: NSScreen? = nil, enabled: Bool) -> VirtualDisplayRequest {
        let s = screen ?? NSScreen.main ?? NSScreen.screens.first
        let scale = (s?.backingScaleFactor ?? 2.0) >= 2.0 ? 2 : 1
        let frame = s?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let rawW = Int((frame.width * CGFloat(scale)).rounded())
        let rawH = Int((frame.height * CGFloat(scale)).rounded())
        let w = min(6016, max(640, (rawW / 2) * 2))
        let h = min(3384, max(480, (rawH / 2) * 2))
        return VirtualDisplayRequest(enabled: enabled, width: w, height: h, scale: scale)
    }
}

struct StreamQualityPreferences: Equatable {
    var codec: CodecPreference = .auto
    var chroma: ChromaOption = .yuv420
    var bitrate: BitrateOption = .auto
    var maxResolution: MaxResolutionOption = .p1080
    var fps: FPSOption = .fps30
    var edgeReturn: Bool = true
    var remoteSide: EdgeSide = .right
    var adaptiveBitrate: Bool = true
    var priority: StreamPriority = .speed
    // Off: every screen of this Mac shows the remote. On: only the screen holding the Pulsar window when connecting.
    var activeScreenOnly: Bool = false

    private static let priorityKey = "quality.priority"
    private static let codecKey = "quality.codec"
    private static let chromaKey = "quality.chroma"
    private static let bitrateKey = "quality.bitrate"
    private static let resolutionKey = "quality.maxResolution"
    private static let fpsKey = "quality.fps"
    // A new key: 0.8 saved the old default (on) whenever any quality control changed.
    private static let edgeReturnKey = "session.edgeReturn"
    private static let adaptiveKey = "quality.adaptiveBitrate"
    private static let activeScreenKey = "session.activeScreenOnly"

    static func load(_ d: UserDefaults = .standard) -> StreamQualityPreferences {
        var p = StreamQualityPreferences()
        if let raw = d.string(forKey: codecKey), let v = CodecPreference(rawValue: raw) { p.codec = v }
        if let raw = d.string(forKey: chromaKey), let v = ChromaOption(rawValue: raw) { p.chroma = v }
        if d.object(forKey: bitrateKey) != nil, let v = BitrateOption(rawValue: d.integer(forKey: bitrateKey)) { p.bitrate = v }
        if let raw = d.string(forKey: resolutionKey), let v = MaxResolutionOption(rawValue: raw) { p.maxResolution = v }
        if d.object(forKey: fpsKey) != nil, let v = FPSOption(rawValue: d.integer(forKey: fpsKey)) { p.fps = v }
        p.remoteSide = EdgeSide(rawValue: d.string(forKey: "session.remoteSide") ?? "") ?? .right
        if d.object(forKey: edgeReturnKey) != nil { p.edgeReturn = d.bool(forKey: edgeReturnKey) }
        if d.object(forKey: adaptiveKey) != nil { p.adaptiveBitrate = d.bool(forKey: adaptiveKey) }
        if let raw = d.string(forKey: priorityKey), let v = StreamPriority(rawValue: raw) { p.priority = v }
        p.activeScreenOnly = d.bool(forKey: activeScreenKey)
        return p
    }
    func save(_ d: UserDefaults = .standard) {
        d.set(codec.rawValue, forKey: Self.codecKey)
        d.set(chroma.rawValue, forKey: Self.chromaKey)
        d.set(bitrate.rawValue, forKey: Self.bitrateKey)
        d.set(maxResolution.rawValue, forKey: Self.resolutionKey)
        d.set(fps.rawValue, forKey: Self.fpsKey)
        d.set(remoteSide.rawValue, forKey: "session.remoteSide")
        d.set(edgeReturn, forKey: Self.edgeReturnKey)
        d.set(adaptiveBitrate, forKey: Self.adaptiveKey)
        d.set(priority.rawValue, forKey: Self.priorityKey)
        d.set(activeScreenOnly, forKey: Self.activeScreenKey)
    }
    func request(hevcDecode: Bool, virtualDisplay: VirtualDisplayRequest? = nil, screens: [ClientScreen]? = nil, dockGesture: String? = nil) -> QualityRequest {
        QualityRequest(codec: codec, chroma: codec == .h264 ? .yuv420 : chroma, bitrate: bitrate, maxResolution: maxResolution, fps: fps, hevcDecode: hevcDecode, virtualDisplay: virtualDisplay, screens: screens,
                       timing: true, adaptive: adaptiveBitrate, cursor: true, dockGesture: dockGesture, priority: priority, ack: true,
                       audio: AudioCodec.supported.isEmpty ? nil : AudioCodec.supported.map(\.rawValue), live: true, revision: 0)
    }
}

let maxScreenStreams = 4

// One viewer screen as the viewer sees it. Frames are in global Cocoa points.
struct ClientScreen: Codable, Equatable {
    var id: Int
    var isMain: Bool
    var x: Double, y: Double, width: Double, height: Double
    var pixelWidth: Int, pixelHeight: Int
    var scale: Int
    // nil follows the host's mapping rule; "virtual" or a host display id is a remembered choice.
    var show: String? = nil
    var frame: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    var valid: Bool {
        [x, y, width, height].allSatisfy(\.isFinite) && abs(x) <= 100_000 && abs(y) <= 100_000
            && (100.0...20_000).contains(width) && (100.0...20_000).contains(height)
            && (1...16_384).contains(pixelWidth) && (1...16_384).contains(pixelHeight) && (scale == 1 || scale == 2)
            && (0..<maxScreenStreams).contains(id) && (show.map { !$0.isEmpty && $0.count <= 64 } ?? true)
    }
    static func validList(_ list: [ClientScreen]) -> Bool {
        (1...maxScreenStreams).contains(list.count) && list.allSatisfy(\.valid)
            && list.map(\.id).sorted() == Array(0..<list.count) && list.filter(\.isMain).count == 1
    }
    // NSScreen.screens[0] holds the menu bar, like the host's CGMainDisplayID.
    static func list(_ screens: [NSScreen], preferred: NSScreen?) -> [ClientScreen] {
        // The first stream sets a shared host display's mode. Keep the menu-bar
        // screen marked as main for layout memory and separate host displays.
        var ordered = screens
        if let preferred, let index = ordered.firstIndex(of: preferred), index > 0 {
            ordered.remove(at: index)
            ordered.insert(preferred, at: 0)
        }
        return ordered.prefix(maxScreenStreams).enumerated().map { i, s in
            let scale = s.backingScaleFactor >= 2 ? 2 : 1, f = s.frame
            return ClientScreen(id: i, isMain: s == screens.first, x: f.minX, y: f.minY, width: f.width, height: f.height,
                                pixelWidth: Int((f.width * CGFloat(scale)).rounded()), pixelHeight: Int((f.height * CGFloat(scale)).rounded()), scale: scale)
        }
    }
}

enum ScreenSource: Equatable {
    case physical(String), virtual
    static let virtualWire = "virtual"
    init?(wire: String) {
        guard !wire.isEmpty, wire.count <= 64 else { return nil }
        self = wire == Self.virtualWire ? .virtual : .physical(wire)
    }
    var wire: String { if case .physical(let id) = self { return id }; return Self.virtualWire }
}

struct HostDisplay: Equatable {
    var cgID: CGDirectDisplayID
    var id: String
    var name: String
    var isMain: Bool
    var bounds: CGRect
    var vendor: UInt32
    var mirrorOf: CGDirectDisplayID
    var active = true
    static let pulsarVendor: UInt32 = 0x5055, thunderControlVendor: UInt32 = 505
    // A mirror shows another display's pixels, and another remote tool's virtual screen is nobody's monitor.
    static func streamable(_ all: [HostDisplay]) -> [HostDisplay] {
        all.filter { $0.mirrorOf == 0 && $0.active && $0.vendor != pulsarVendor && $0.vendor != thunderControlVendor }
    }
    static func online() -> [HostDisplay] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32); var count: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &count) == .success else { return [] }
        let names = Dictionary(NSScreen.screens.compactMap { s in
            (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { ($0.uint32Value, s.localizedName) }
        }, uniquingKeysWith: { a, _ in a })
        return ids.prefix(Int(count)).enumerated().map { i, d in
            // The ColorSync UUID survives reconnects and reboots, unlike the CGDirectDisplayID.
            let uuid = CGDisplayCreateUUIDFromDisplayID(d).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String }
            return HostDisplay(cgID: d, id: uuid ?? "\(CGDisplayVendorNumber(d))-\(CGDisplayModelNumber(d))-\(CGDisplaySerialNumber(d))-\(d)",
                               name: names[d] ?? "디스플레이 \(i + 1)", isMain: CGDisplayIsMain(d) != 0, bounds: CGDisplayBounds(d),
                               vendor: CGDisplayVendorNumber(d), mirrorOf: CGDisplayMirrorsDisplay(d), active: CGDisplayIsActive(d) != 0)
        }
    }
}

struct ScreenAssignment: Equatable {
    var sources: [Int: ScreenSource]
    var unused: [String]
}
// Remembered choices first, then host main -> client main, then the closest horizontal offsets from main.
// `host` must already be streamable displays.
func mapScreens(client: [ClientScreen], host: [HostDisplay]) -> ScreenAssignment {
    var sources = [Int: ScreenSource](), used = Set<String>()
    let known = Set(host.map(\.id))
    for c in client.sorted(by: { $0.id < $1.id }) {
        guard let wire = c.show, let s = ScreenSource(wire: wire) else { continue }
        switch s {
        case .virtual: continue
        case .physical(let id) where known.contains(id) && !used.contains(id): sources[c.id] = s; used.insert(id)
        case .physical: break
        }
    }
    let hostMain = host.first(where: \.isMain) ?? host.first
    if client.count == 1 {
        if sources[client[0].id] == nil {
            sources[client[0].id] = hostMain.map { .physical($0.id) }
        }
        return ScreenAssignment(sources: sources, unused: host.map(\.id).filter { !used.contains($0) && sources[client[0].id] != .physical($0) })
    }
    guard let clientMain = client.first(where: \.isMain) else { return ScreenAssignment(sources: sources, unused: []) }
    if let hm = hostMain, sources[clientMain.id] == nil, !used.contains(hm.id) { sources[clientMain.id] = .physical(hm.id); used.insert(hm.id) }
    if let hm = hostMain {
        func offset(_ r: CGRect, from main: CGRect) -> Double { Double((r.minX - main.minX) / max(1, main.width)) }
        var pairs = [(distance: Double, client: Int, host: Int)]()
        for c in client where sources[c.id] == nil {
            for (hi, h) in host.enumerated() where !used.contains(h.id) {
                pairs.append((abs(offset(c.frame, from: clientMain.frame) - offset(h.bounds, from: hm.bounds)), c.id, hi))
            }
        }
        for p in pairs.sorted(by: { ($0.distance, $0.client, $0.host) < ($1.distance, $1.client, $1.host) })
        where sources[p.client] == nil && !used.contains(host[p.host].id) {
            sources[p.client] = .physical(host[p.host].id); used.insert(host[p.host].id)
        }
    }
    for c in client where sources[c.id] == nil {
        sources[c.id] = hostMain.map { .physical($0.id) }
    }
    return ScreenAssignment(sources: sources, unused: host.map(\.id).filter { !used.contains($0) })
}

// Host -> viewer: what each viewer screen shows, and every host display it can switch to.
struct ScreenMap: Codable, Equatable {
    static let messageType: UInt8 = 7
    static let maxWireBytes = 8192
    enum Kind: String, Codable { case physical, virtual }
    struct Entry: Codable, Equatable {
        var clientScreenId: Int
        var kind: Kind
        var hostDisplayName: String
        var hostDisplayId: String
        var pixelWidth: Int
        var pixelHeight: Int
    }
    struct Display: Codable, Equatable { var id: String; var name: String }
    var screens: [Entry]
    var switchable: [Display]
    func wireMessage() -> Data { Data([Self.messageType]) + ((try? JSONEncoder().encode(self)) ?? Data()) }
    static func decodeWire(_ data: Data) -> ScreenMap? {
        guard data.first == messageType, data.count > 1, data.count <= maxWireBytes,
              let m = try? JSONDecoder().decode(ScreenMap.self, from: data.dropFirst()),
              (1...maxScreenStreams).contains(m.screens.count), m.switchable.count <= 16,
              Set(m.screens.map(\.clientScreenId)).count == m.screens.count else { return nil }
        func text(_ s: String, _ limit: Int) -> Bool { !s.isEmpty && s.count <= limit }
        for e in m.screens {
            guard (0..<maxScreenStreams).contains(e.clientScreenId), text(e.hostDisplayName, 128), text(e.hostDisplayId, 64),
                  (e.kind == .virtual) == (e.hostDisplayId == ScreenSource.virtualWire),
                  (2...16_384).contains(e.pixelWidth), (2...16_384).contains(e.pixelHeight) else { return nil }
        }
        guard m.switchable.allSatisfy({ text($0.id, 64) && text($0.name, 128) && $0.id != ScreenSource.virtualWire }) else { return nil }
        return m
    }
}
// Viewer -> host: show another source on one viewer screen.
struct ScreenSwitch: Codable, Equatable {
    static let messageType: UInt8 = 10
    var clientScreenId: Int
    var show: String
    func wireMessage() -> Data { Data([Self.messageType]) + ((try? JSONEncoder().encode(self)) ?? Data()) }
    static func decodeWire(_ data: Data) -> ScreenSwitch? {
        guard data.first == messageType, data.count > 1, data.count <= 512,
              let s = try? JSONDecoder().decode(ScreenSwitch.self, from: data.dropFirst()),
              (0..<maxScreenStreams).contains(s.clientScreenId), ScreenSource(wire: s.show) != nil else { return nil }
        return s
    }
}
// Viewer -> host: [11][stream]. Sent when a hidden screen becomes visible again and, from 0.10, whenever
// the viewer has no usable decoder state (renderer failed, or a delta frame arrived before a keyframe).
enum KeyframeRequest {
    static let messageType: UInt8 = 11
    static func wire(_ stream: Int) -> Data { Data([messageType, UInt8(stream)]) }
    static func decode(_ data: Data) -> Int? {
        guard data.count == 2, data.first == messageType, Int(data[data.startIndex + 1]) < maxScreenStreams else { return nil }
        return Int(data[data.startIndex + 1])
    }
}

// Host -> viewer [12][JSON], only to viewers that announced `cursor`. Sent when the shape (hash of the
// PNG) or the visibility changes; `image` rides along only with a new shape.
struct CursorUpdate: Codable, Equatable {
    static let messageType: UInt8 = 12
    static let maxPixels = 256, maxPNGBytes = 256 * 1024, maxWireBytes = 360 * 1024
    struct Image: Codable, Equatable {
        var png: Data
        var pixelWidth: Int, pixelHeight: Int
        // Points, hotspot from the top-left. The viewer draws it at this point size, so it looks the same size as on the host.
        var width: Double, height: Double
        var hotX: Double, hotY: Double
        // 0.13.2+: the host's Pointer Size (WindowServer cursor scale). macOS applies that setting only to
        // system cursors, not to an app's own NSCursor, so the viewer applies it itself.
        var pointerScale: Double? = nil
        // 0.14+: name of a standard AppKit cursor this image matches. The viewer shows its own copy of that
        // cursor, which macOS draws at the viewer's Pointer Size like any system cursor (Parsec does the same).
        var system: String? = nil
        var valid: Bool {
            func ratio(_ px: Int, _ pt: Double) -> Bool { (0.5...4).contains(Double(px) / pt) }
            return (1...CursorUpdate.maxPixels).contains(pixelWidth) && (1...CursorUpdate.maxPixels).contains(pixelHeight)
                && (8...CursorUpdate.maxPNGBytes).contains(png.count) && png.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
                && [width, height, hotX, hotY].allSatisfy(\.isFinite) && width >= 1 && height >= 1 && ratio(pixelWidth, width) && ratio(pixelHeight, height)
                && (0...width).contains(hotX) && (0...height).contains(hotY)
                && (pointerScale.map { $0.isFinite && (0.5...8).contains($0) } ?? true)
                && (system.map { (1...40).contains($0.count) && $0.allSatisfy { $0.isASCII && $0.isLetter } } ?? true)
        }
    }
    var visible: Bool
    var hash: String
    var image: Image? = nil
    // 0.13+: point width of the host display under the cursor. The viewer scales the cursor by how wide
    // that display is drawn here, so it keeps the size it has in the video (Parsec sends a host-pixel image).
    var screenWidth: Double? = nil
    func wireMessage() -> Data { Data([Self.messageType]) + ((try? JSONEncoder().encode(self)) ?? Data()) }
    static func decodeWire(_ data: Data) -> CursorUpdate? {
        guard data.first == messageType, data.count > 1, data.count <= maxWireBytes,
              let u = try? JSONDecoder().decode(CursorUpdate.self, from: data.dropFirst()),
              u.hash.count == 16, u.hash.allSatisfy({ $0.isHexDigit && $0.isASCII }), u.image?.valid ?? true,
              u.screenWidth.map({ $0.isFinite && (64...20000).contains($0) }) ?? true else { return nil }
        return u
    }
    // Host side: nil when the viewer already shows this shape and visibility.
    static func next(hash: String, image: Image, visible: Bool, sentHash: String?, sentVisible: Bool?, width: Double? = nil, sentWidth: Double? = nil) -> CursorUpdate? {
        if hash != sentHash { return CursorUpdate(visible: visible, hash: hash, image: image, screenWidth: width) }
        return visible == sentVisible && width == sentWidth ? nil : CursorUpdate(visible: visible, hash: hash, screenWidth: width)
    }
}
func fnv1a64(_ data: Data) -> String {
    var h: UInt64 = 0xcbf29ce484222325
    for b in data { h = (h ^ UInt64(b)) &* 0x100000001b3 }
    return String(format: "%016llx", h)
}

// Type 3 is the keepalive. Older peers send and expect exactly [3]; peers that both announced `timing`
// also send [3][0][UInt64 BE sender uptime ns] and answer with the same bytes and kind 1, so the
// sender measures a round trip on its own clock. It rides behind video in the same TCP stream, so it
// includes queueing, which is what the bitrate controller needs to see.
enum TimedPing {
    static func ping(_ t: UInt64) -> Data { wire(kind: 0, t) }
    static func pong(_ t: UInt64) -> Data { wire(kind: 1, t) }
    private static func wire(kind: UInt8, _ t: UInt64) -> Data { Data([3, kind]) + withUnsafeBytes(of: t.bigEndian) { Data($0) } }
    static func decode(_ data: Data) -> (pong: Bool, time: UInt64)? {
        let b = [UInt8](data)
        guard b.count == 10, b[0] == 3, b[1] <= 1 else { return nil }
        return (b[1] == 1, b[2...].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) })
    }
    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    // Milliseconds since an uptime stamp; nil for one from the future or older than a minute.
    static func msSince(_ t: UInt64, now: UInt64 = now()) -> Double? {
        guard t <= now, now - t < 60_000_000_000 else { return nil }
        return Double(now - t) / 1_000_000
    }
}

// Viewer screen layout -> remembered choice per host, keyed by sizes and offsets from the main screen.
enum ScreenLayoutMemory {
    static func entry(_ s: ClientScreen, main: ClientScreen) -> String {
        "\(Int(s.width))x\(Int(s.height))@\(Int(s.x - main.x)),\(Int(s.y - main.y))"
    }
    static func signature(_ screens: [ClientScreen]) -> String {
        guard let main = screens.first(where: \.isMain) else { return "" }
        return screens.map { entry($0, main: main) }.sorted().joined(separator: ";")
    }
    static func key(host: String, screens: [ClientScreen]) -> String { "screenLayout.\(host)|\(signature(screens))" }
    static func load(host: String, screens: [ClientScreen], _ d: UserDefaults = .standard) -> [Int: String] {
        guard let main = screens.first(where: \.isMain), let saved = d.dictionary(forKey: key(host: host, screens: screens)) as? [String: String] else { return [:] }
        var out = [Int: String]()
        for s in screens { if let v = saved[entry(s, main: main)], ScreenSource(wire: v) != nil { out[s.id] = v } }
        return out
    }
    static func save(host: String, screens: [ClientScreen], choices: [Int: String], _ d: UserDefaults = .standard) {
        guard let main = screens.first(where: \.isMain) else { return }
        var out = [String: String]()
        for s in screens { if let v = choices[s.id] { out[entry(s, main: main)] = v } }
        d.set(out, forKey: key(host: host, screens: screens))
    }
}

struct QualityRequest: Codable, Equatable {
    static let messageType: UInt8 = 5
    // 0.8 hosts reject requests over 512 bytes, which more than two screens can exceed.
    static let maxWireBytes = 2048
    var codec: CodecPreference
    var chroma: ChromaOption
    var bitrate: BitrateOption
    var maxResolution: MaxResolutionOption
    var fps: FPSOption
    var hevcDecode: Bool
    var virtualDisplay: VirtualDisplayRequest? = nil
    var screens: [ClientScreen]? = nil
    // 0.10 viewers set `timing`: they read frame timing headers, answer timed pings and ask for a
    // keyframe whenever they lose decoder state, so the host may stop periodic keyframes.
    // `adaptive` lets the host lower the bitrate below `bitrate` on a congested link. Older viewers omit both.
    var timing: Bool? = nil
    var adaptive: Bool? = nil
    // 0.11 viewers set `cursor`: they draw the host cursor from CursorUpdate, so the host leaves it out
    // of the video. `dockGesture` is the viewer's OS build when it can capture DockSwipe events.
    var cursor: Bool? = nil
    var dockGesture: String? = nil
    // 0.16 viewers: speed or quality priority for the host encoder. Absent keeps the 0.15 encoder settings.
    var priority: StreamPriority? = nil
    // 0.18 viewers: they acknowledge consumed video with FrameAck once the host echoes `ack`.
    var ack: Bool? = nil
    // 0.19 viewers: audio codec names they can decode, preferred first (unknown names are skipped).
    // `live`: later QualityRequests on this connection change quality in place, each with a higher `revision`.
    var audio: [String]? = nil
    var live: Bool? = nil
    var revision: UInt32? = nil
    // A distinct key keeps 0.23.0 peers on their original TCP/FrameAck path.
    var udpVideo2: Bool? = nil
    var udpSession: Bool? = nil
    var tcpRecovery: Bool? = nil

    func wireMessage() -> Data {
        let json = (try? JSONEncoder().encode(self)) ?? Data()
        return Data([Self.messageType]) + json
    }
    enum LiveChange: Equatable { case none, bitrate, restart, reconnect }
    // Bitrate and adaptation retune the running encoder; encoder shape restarts video capture only; anything
    // else (screens, virtual display, capabilities) needs a new connection.
    static func liveChange(from a: QualityRequest, to b: QualityRequest) -> LiveChange {
        var rest = b
        rest.codec = a.codec; rest.chroma = a.chroma; rest.maxResolution = a.maxResolution; rest.fps = a.fps; rest.priority = a.priority
        rest.bitrate = a.bitrate; rest.adaptive = a.adaptive; rest.revision = a.revision
        guard rest == a else { return .reconnect }
        if a.codec != b.codec || a.chroma != b.chroma || a.maxResolution != b.maxResolution || a.fps != b.fps || a.priority != b.priority { return .restart }
        if a.bitrate != b.bitrate || a.adaptive != b.adaptive { return .bitrate }
        return .none
    }
    static func isNewer(_ incoming: UInt32?, than current: UInt32?) -> Bool { (incoming ?? 0) > (current ?? 0) }
    // Viewer: the next live request, taking only the live-changeable fields from the saved preferences.
    func withLiveSettings(_ p: StreamQualityPreferences) -> QualityRequest {
        var r = self
        r.codec = p.codec; r.chroma = p.codec == .h264 ? .yuv420 : p.chroma; r.bitrate = p.bitrate; r.maxResolution = p.maxResolution
        r.fps = p.fps; r.adaptive = p.adaptiveBitrate; r.priority = p.priority
        r.revision = (revision ?? 0) &+ 1
        return r
    }
    static func decodeWire(_ data: Data) -> QualityRequest? {
        guard data.first == messageType, data.count > 1, data.count <= maxWireBytes,
              let req = try? JSONDecoder().decode(QualityRequest.self, from: data.dropFirst()) else { return nil }
        if let vd = req.virtualDisplay, !vd.valid { return nil }
        if let s = req.screens, !ClientScreen.validList(s) { return nil }
        if let b = req.dockGesture, b.isEmpty || b.count > 32 { return nil }
        if let a = req.audio, a.count > 16 || a.contains(where: { $0.isEmpty || $0.count > 32 }) { return nil }
        return req
    }
}

struct EffectiveQuality: Codable, Equatable {
    static let messageType: UInt8 = 6
    static let maxWireBytes = 512
    var codec: ResolvedCodec
    var chroma: ChromaOption
    var bitrateMbps: Int
    var maxResolution: MaxResolutionOption
    var fps: FPSOption
    var virtualDisplay: Bool = false
    // The host honours the viewer's `timing`: frames carry FrameTiming and timed pings are answered.
    var timing: Bool = false
    // The host sends CursorUpdate and captures without the cursor.
    var cursor: Bool = false
    // The host replays DockGesture messages: both Macs run the same OS build and the bridge works here.
    var dockGesture: Bool = false
    // The encoder priority the host applied; nil from hosts before 0.16 or for viewers that sent none.
    var priority: StreamPriority? = nil
    // The host flow-controls video with the viewer's FrameAck; the viewer may send them from now on.
    var ack: Bool = false
    // 0.19: the audio codec the host sends (unknown names mean no audio here), whether later QualityRequests
    // apply live, and the request revision this answers.
    var clipboard: Bool? = nil
    var audio: String? = nil
    var live: Bool = false
    var revision: UInt32? = nil
    var udpVideo2: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case codec, chroma, bitrateMbps, maxResolution, fps, virtualDisplay, timing, cursor, dockGesture, priority, ack, clipboard, audio, live, revision, udpVideo2
    }

    init(codec: ResolvedCodec, chroma: ChromaOption, bitrateMbps: Int, maxResolution: MaxResolutionOption, fps: FPSOption, virtualDisplay: Bool = false, timing: Bool = false, cursor: Bool = false, dockGesture: Bool = false, ack: Bool = false) {
        self.codec = codec
        self.chroma = chroma
        self.bitrateMbps = bitrateMbps
        self.maxResolution = maxResolution
        self.fps = fps
        self.virtualDisplay = virtualDisplay
        self.timing = timing
        self.cursor = cursor
        self.dockGesture = dockGesture
        self.ack = ack
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        codec = try c.decode(ResolvedCodec.self, forKey: .codec)
        chroma = try c.decode(ChromaOption.self, forKey: .chroma)
        bitrateMbps = try c.decode(Int.self, forKey: .bitrateMbps)
        maxResolution = try c.decode(MaxResolutionOption.self, forKey: .maxResolution)
        fps = try c.decode(FPSOption.self, forKey: .fps)
        virtualDisplay = try c.decodeIfPresent(Bool.self, forKey: .virtualDisplay) ?? false
        timing = try c.decodeIfPresent(Bool.self, forKey: .timing) ?? false
        cursor = try c.decodeIfPresent(Bool.self, forKey: .cursor) ?? false
        dockGesture = try c.decodeIfPresent(Bool.self, forKey: .dockGesture) ?? false
        priority = try c.decodeIfPresent(StreamPriority.self, forKey: .priority)
        ack = try c.decodeIfPresent(Bool.self, forKey: .ack) ?? false
        clipboard = try c.decodeIfPresent(Bool.self, forKey: .clipboard)
        audio = try c.decodeIfPresent(String.self, forKey: .audio)
        live = try c.decodeIfPresent(Bool.self, forKey: .live) ?? false
        revision = try c.decodeIfPresent(UInt32.self, forKey: .revision)
        udpVideo2 = try c.decodeIfPresent(Bool.self, forKey: .udpVideo2)
    }

    static let legacyDefaults = EffectiveQuality(codec: .h264, chroma: .yuv420, bitrateMbps: 8, maxResolution: .p1080, fps: .fps30)

    var summary: String {
        let codecPart = chroma == .yuv444 ? "\(codec.label) 4:4:4" : codec.label
        let vdPart = virtualDisplay ? " · 가상 화면" : ""
        let priorityPart = priority.map { " · \($0.label)" } ?? ""
        return "\(codecPart) · \(maxResolution.label) · \(fps.rawValue)fps · \(bitrateMbps)Mbps\(vdPart)\(priorityPart)"
    }

    static func resolve(_ req: QualityRequest, hostHEVCEncode: Bool, hostHEVC444Encode: Bool = true, virtualDisplay: Bool = false,
                        hostBuild: String? = osBuild, hostDockGesture: Bool = DockGesture.supported) -> EffectiveQuality {
        let canHEVC = hostHEVCEncode && req.hevcDecode
        let resolvedCodec: ResolvedCodec = (req.codec != .h264 && canHEVC) ? .hevc : .h264
        let resolvedChroma: ChromaOption = (resolvedCodec == .hevc && req.chroma == .yuv444 && hostHEVC444Encode) ? .yuv444 : .yuv420
        let mbps = BitrateOption.allowedMbps.contains(req.bitrate.mbps) ? req.bitrate.mbps : 8
        var q = EffectiveQuality(codec: resolvedCodec, chroma: resolvedChroma, bitrateMbps: mbps, maxResolution: req.maxResolution, fps: req.fps, virtualDisplay: virtualDisplay, timing: req.timing ?? false,
                                cursor: req.cursor ?? false, dockGesture: hostDockGesture && req.dockGesture != nil && req.dockGesture == hostBuild, ack: req.ack ?? false)
        q.priority = req.priority
        return q
    }

    func wireMessage() -> Data {
        let json = (try? JSONEncoder().encode(self)) ?? Data()
        return Data([Self.messageType]) + json
    }
    static func decodeWire(_ data: Data) -> EffectiveQuality? {
        guard data.first == messageType, data.count > 1, data.count <= maxWireBytes,
              let q = try? JSONDecoder().decode(EffectiveQuality.self, from: data.dropFirst()),
              BitrateOption.allowedMbps.contains(q.bitrateMbps),
              !(q.codec == .h264 && q.chroma == .yuv444), q.audio.map({ !$0.isEmpty && $0.count <= 32 }) ?? true else { return nil }
        return q
    }
}

// Message type 4: [4][flags: bit 0 = keyframe, bit 1 = HEVC, bit 2 = timing][timing only: 5 bytes FrameTiming][keyframe only: UInt16 BE length + parameter sets (H.264: SPS,PPS; HEVC: VPS,SPS,PPS)]
// [one access unit as AVCC/HVCC NAL units, each prefixed by a UInt32 BE length].
// Message type 8 is the same with a stream byte (viewer screen id, 0...3) before the flags; only sent to
// viewers that listed their screens, so 0.8 viewers keep receiving type 4.
// The timing bit is only set for viewers that announced `timing`; 0.8/0.9 parsers reject flags above 3.
// FrameTiming: [UInt16 BE capture->encoded in 0.1 ms][UInt8 frames skipped since the previous frame][UInt16 BE target bitrate in 0.1 Mbps].
struct FrameTiming: Equatable {
    var encodeTenthsMs: UInt16
    var skipped: UInt8
    var bitrateTenthsMbps: UInt16
    init(encodeMs: Double, skipped: Int, bitrateBps: Int) {
        encodeTenthsMs = UInt16(min(65535, max(0, (encodeMs * 10).rounded())))
        self.skipped = UInt8(min(255, max(0, skipped)))
        bitrateTenthsMbps = UInt16(min(65535, max(1, bitrateBps / 100_000)))
    }
    var encodeMs: Double { Double(encodeTenthsMs) / 10 }
    var bitrateMbps: Double { Double(bitrateTenthsMbps) / 10 }
    var bytes: [UInt8] { [UInt8(encodeTenthsMs >> 8), UInt8(encodeTenthsMs & 0xff), skipped, UInt8(bitrateTenthsMbps >> 8), UInt8(bitrateTenthsMbps & 0xff)] }
}
struct VideoFrame: Equatable {
    var codec: ResolvedCodec = .h264
    var keyframe: Bool
    var parameterSets: [Data]
    var avcc: Data
    var stream: UInt8? = nil
    var timing: FrameTiming? = nil
    var message: Data {
        let flags: UInt8 = (keyframe ? 1 : 0) | (codec == .hevc ? 2 : 0) | (timing == nil ? 0 : 4)
        var data = stream.map { Data([8, $0, flags]) } ?? Data([4, flags])
        if let timing { data += timing.bytes }
        for p in parameterSets { data += [UInt8(p.count >> 8), UInt8(p.count & 0xff)] + p }
        return data + avcc
    }
    static func parse(_ data: Data) throws -> VideoFrame {
        let b = [UInt8](data)
        guard b.count >= 7, b.count <= PacketParser.limit, b[0] == 4 || b[0] == 8 else { throw WireError.invalid }
        let stream: UInt8? = b[0] == 8 ? b[1] : nil
        let f = stream == nil ? 1 : 2
        guard b.count >= f + 6, (stream ?? 0) < UInt8(maxScreenStreams), b[f] <= 7 else { throw WireError.invalid }
        let keyframe = (b[f] & 1) != 0
        let codec: ResolvedCodec = (b[f] & 2) != 0 ? .hevc : .h264
        var i = f + 1
        var timing: FrameTiming?
        if (b[f] & 4) != 0 {
            guard b.count >= i + 5 + 5 else { throw WireError.invalid }
            var t = FrameTiming(encodeMs: 0, skipped: 0, bitrateBps: 0)
            t.encodeTenthsMs = UInt16(b[i]) << 8 | UInt16(b[i + 1]); t.skipped = b[i + 2]; t.bitrateTenthsMbps = UInt16(b[i + 3]) << 8 | UInt16(b[i + 4])
            guard t.bitrateTenthsMbps > 0 else { throw WireError.invalid }
            timing = t; i += 5
        }
        var parameterSets = [Data]()
        if keyframe {
            let expectedTypes: [UInt8] = codec == .hevc ? [32, 33, 34] : [7, 8]
            for type in expectedTypes {
                guard i + 2 <= b.count else { throw WireError.invalid }
                let n = Int(b[i]) << 8 | Int(b[i + 1]); i += 2
                let minLen = codec == .hevc ? 2 : 1
                guard n >= minLen, n <= 1024, n <= b.count - i else { throw WireError.invalid }
                let nalType = codec == .hevc ? (b[i] >> 1) & 0x3f : b[i] & 0x1f
                guard nalType == type else { throw WireError.invalid }
                parameterSets.append(Data(b[i..<i + n])); i += n
            }
        }
        let start = i
        var units = 0
        guard i < b.count else { throw WireError.invalid }
        while i < b.count {
            guard i + 4 <= b.count else { throw WireError.invalid }
            let n = b[i..<i + 4].reduce(0) { ($0 << 8) | Int($1) }; i += 4
            units += 1
            guard n > 0, n <= b.count - i, units <= 256 else { throw WireError.invalid }
            i += n
        }
        return VideoFrame(codec: codec, keyframe: keyframe, parameterSets: parameterSets, avcc: Data(b[start...]), stream: stream, timing: timing)
    }
}
// Encoder output -> wire message. Returns nil for anything the viewer parser would reject.
func videoMessage(_ sample: CMSampleBuffer, codec: ResolvedCodec = .h264, stream: UInt8? = nil, timing: FrameTiming? = nil) -> Data? {
    guard let block = CMSampleBufferGetDataBuffer(sample), let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
    let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
    let keyframe = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
    var count = 0
    var headerLength: Int32 = 0
    let expectedCount = codec == .hevc ? 3 : 2
    let metaStatus: OSStatus = codec == .hevc
        ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &headerLength)
        : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &headerLength)
    guard metaStatus == noErr, headerLength == 4 else { return nil }
    var parameterSets = [Data]()
    if keyframe {
        guard count == expectedCount else { return nil }
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let s: OSStatus = codec == .hevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            guard s == noErr, let pointer else { return nil }
            parameterSets.append(Data(bytes: pointer, count: size))
        }
    }
    let length = CMBlockBufferGetDataLength(block)
    guard length > 0, length <= PacketParser.limit else { return nil }
    var avcc = Data(count: length)
    guard avcc.withUnsafeMutableBytes({ CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }) == noErr else { return nil }
    let message = VideoFrame(codec: codec, keyframe: keyframe, parameterSets: parameterSets, avcc: avcc, stream: stream, timing: timing).message
    return (try? VideoFrame.parse(message)) == nil ? nil : message
}
// Validates dimensions from the SPS before anything is decoded.
func videoFormat(_ frame: VideoFrame) -> CMVideoFormatDescription? {
    var format: CMFormatDescription?
    let status: OSStatus
    switch frame.codec {
    case .h264:
        guard frame.parameterSets.count == 2 else { return nil }
        let sps = frame.parameterSets[0], pps = frame.parameterSets[1]
        status = sps.withUnsafeBytes { s in pps.withUnsafeBytes { p in
            CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!], parameterSetSizes: [sps.count, pps.count], nalUnitHeaderLength: 4, formatDescriptionOut: &format)
        } }
    case .hevc:
        guard frame.parameterSets.count == 3 else { return nil }
        let vps = frame.parameterSets[0], sps = frame.parameterSets[1], pps = frame.parameterSets[2]
        status = vps.withUnsafeBytes { v in sps.withUnsafeBytes { s in pps.withUnsafeBytes { p in
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 3, parameterSetPointers: [v.bindMemory(to: UInt8.self).baseAddress!, s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!], parameterSetSizes: [vps.count, sps.count, pps.count], nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
        } } }
    }
    guard status == noErr, let format else { return nil }
    let size = CMVideoFormatDescriptionGetDimensions(format)
    guard size.width >= 2, size.width <= 3840, size.height >= 2, size.height <= 2400 else { return nil }
    return format
}
func videoSample(_ frame: VideoFrame, format: CMVideoFormatDescription) -> CMSampleBuffer? {
    var size = frame.avcc.count
    var block: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: size, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block,
          frame.avcc.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: size) }) == noErr else { return nil }
    var sample: CMSampleBuffer?
    guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample,
          let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) else { return nil }
    let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
    CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    if !frame.keyframe { CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()) }
    return sample
}
