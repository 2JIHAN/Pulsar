import Foundation

// Only a verified tailnet pair may upgrade. TCP binds the ephemeral ports and
// session nonce to the authenticated peers. Neither UDP endpoint is discovered.
final class UDPSession {
    static let offer: UInt8 = 19
    private enum Channel: UInt8 { case probe, ready, control, video, sound, consumed, bye }
    private weak var peer: Peer?
    private let socket: VideoSocket
    private let host: Bool
    private var token = Data()
    private(set) var paired = false
    private(set) var active = false
    private var pending = [(Data, Bool)]()
    private var pendingBytes = 0
    private var audioID: UInt32 = 0
    private var audioParts = [Int: Data]()
    private var audioCount = 0
    private lazy var control = UDPControl(send: { [weak self] in self?.write(.control, $0) ?? false }, deliver: { [weak self] in
        self?.peer?.receiveUDPControl($0)
    }, failed: { [weak self] in self?.peer?.close() })
    private(set) lazy var video = UDPVideo(send: { [weak self] in self?.write(.video, $0) ?? false }, deliver: { [weak self] data, id in
        guard let p = self?.peer, p.nextVideoID == id else { self?.peer?.close(); return }
        p.receiveVideoMessage(data, start: TimedPing.now(), datagram: true)
    }, acknowledge: { [weak self] n in self?.peer?.receivedVideo(through: n) }, recover: { [weak self] n in
        self?.peer?.skipVideo(through: n)
    }, refresh: { [weak self] in self?.peer?.refreshVideo() })

    init?(peer: Peer, allowLoopback: Bool) {
        guard let socket = VideoSocket(connection: peer.connection, allowLoopback: allowLoopback) else { return nil }
        self.socket = socket; self.peer = peer; host = peer.kind == .owner
        socket.onPacket = { [weak self] in self?.receive($0) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, !self.active else { return }
            self.peer?.close()
        }
    }
    private var header: Data { Data([Self.offer, UInt8(socket.port >> 8), UInt8(truncatingIfNeeded: socket.port)]) }
    func begin() {
        guard host else { return }
        token = withUnsafeBytes(of: UUID().uuid) { Data($0) }
        peer?.sendHandshake(header + token)
    }
    func accept(_ data: Data) {
        guard !paired, data.count == (host ? 3 : 19), socket.connect(port: UInt16(data[1]) << 8 | UInt16(data[2])) else { peer?.close(); return }
        paired = true
        if host { probe() } else {
            token = Data(data.suffix(16))
            peer?.sendHandshake(header)
        }
    }
    private func probe() {
        guard !active, peer != nil else { return }
        _ = write(.probe)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in self?.probe() }
    }
    private func write(_ channel: Channel, _ body: Data = Data()) -> Bool {
        guard paired, body.count <= 1170 else { return false }
        return socket.send(token + Data([channel.rawValue]) + body)
    }
    private func receive(_ data: Data) {
        guard let peer, !peer.closed, paired, data.count >= 17, data.prefix(16) == token,
              let channel = Channel(rawValue: data[16]) else { return }
        let body = Data(data.dropFirst(17))
        if channel == (host ? .ready : .probe), body.isEmpty {
            if !host { _ = write(.ready) }
            guard !active else { return }
            active = true
            peer.connection.cancel()
            peer.lastReceive = Date()
            StreamPerformanceLog.shared.record(["side":"udpSession", "event":"active", "sender":host])
            let batch = pending; pending = []; pendingBytes = 0
            for (d, latest) in batch { submit(d, latest: latest) }
            peer.pumpVideo()
            return
        }
        guard active else { return }
        peer.lastReceive = Date()
        switch channel {
        case .control: control.receive(body)
        case .video: video.receive(body, host: host)
        case .sound where !host: receiveAudio(body)
        case .consumed where host && body.count == 8: peer.noteConsumed(body.reduce(0) { $0 << 8 | UInt64($1) })
        case .bye: peer.close()
        default: break
        }
    }
    func submit(_ data: Data, latest: Bool = false) {
        guard peer != nil else { return }
        if active { control.submit(data, latest: latest); return }
        if latest && pending.last?.1 == true { pendingBytes -= pending.removeLast().0.count }
        guard pending.count < 512, pendingBytes + data.count <= PacketParser.limit else { peer?.close(); return }
        pending.append((data, latest)); pendingBytes += data.count
    }
    func consumed(_ n: UInt64) { _ = write(.consumed, withUnsafeBytes(of: n.bigEndian) { Data($0) }) }
    // Audio is disposable. Keep only fragments of the newest packet, independent of input retries.
    func sendAudio(_ data: Data) {
        guard active, host, !data.isEmpty, data.count <= AudioPacket.maxPayload + AudioPacket.headerBytes else { return }
        audioID &+= 1
        let id = withUnsafeBytes(of: audioID.bigEndian) { Data($0) }
        let count = (data.count + 1159) / 1160
        for i in 0..<count {
            _ = write(.sound, id + Data([UInt8(i), UInt8(count)]) + data.dropFirst(i * 1160).prefix(1160))
        }
    }
    private func receiveAudio(_ data: Data) {
        guard data.count > 6, data.count <= 1166 else { return }
        let id = data.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let i = Int(data[4]), count = Int(data[5])
        guard id >= audioID, i < count, count <= 4 else { return }
        if id > audioID { audioID = id; audioParts.removeAll(); audioCount = count }
        guard count == audioCount else { return }
        audioParts[i] = Data(data.dropFirst(6))
        if audioParts.count == count {
            audioCount = 0
            let packet = (0..<count).reduce(into: Data()) { $0.append(audioParts[$1]!) }
            guard packet.first == AudioPacket.messageType else { return }
            peer?.receiveUDPControl(packet)
        }
    }
    func close() {
        if active { for _ in 0..<3 { _ = write(.bye) } }
        active = false; peer = nil; socket.close(); control.close(); video.close()
    }
}
