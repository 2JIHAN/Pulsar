import Foundation

// Video only. Both endpoints come from the existing owner-verified Tailscale connection.
// TCP carries the mode barriers. UDP cannot create a session or deliver input/control.
final class VideoLane {
    static let type: UInt8 = 18
    private enum Control: UInt8 { case port = 1, challenge, confirmed, begin, resume, piece, ready, receipt }
    private enum Phase { case opening, probing, confirmed, starting, draining, active, idle, closed }
    private weak var peer: Peer?
    private let socket: VideoSocket
    private let sender: Bool
    private var phase = Phase.opening
    private var token = Data()
    var active: Bool { phase == .active }
    private(set) var repairs = 0
    private(set) var packets = 0
    private(set) var receivedThrough: UInt64 = 0
    var available: Bool { phase != .closed }
    private var retryDelay = 1
    private var enabled = true
    private var checking = false
    private(set) var replaying = false
    private var tcpFrame = Data()
    private var tcpStart: UInt64 = 0
    private static let pieceBytes = 16 * 1024
    private struct Flight {
        let data: Data
        let at = TimedPing.now()
        var attempts = 0
        var written = false
    }
    private var flights = [UInt64: Flight]()
    private var parts = [UInt64: VideoAssembly]()
    private var allocated = 0
    private var highest: UInt64 = 0
    private var requested: UInt64?
    private var firstByte: UInt64 = 0

    init?(peer: Peer, allowLoopback: Bool) {
        guard let socket = VideoSocket(connection: peer.connection, allowLoopback: allowLoopback) else { return nil }
        self.socket = socket; self.peer = peer; sender = peer.kind == .owner
        socket.onPacket = { [weak self] data in self?.receive(data) }
        if !sender { control(.port, be(socket.port)) }
    }
    // The host owns the retry clock. TCP remains usable throughout the probe.
    // Each attempt has a fresh token, including on the same connected UDP socket.
    private func challenge() {
        guard sender, enabled, !replaying, phase == .idle else { return }
        token = withUnsafeBytes(of: UUID().uuid) { Data($0) }
        phase = .probing
        control(.challenge, be(socket.port) + token)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, token] in
            guard let self, self.token == token, !self.active, self.phase != .idle, self.available else { return }
            self.fallback("probeTimeout")
        }
    }
    private func retry() {
        guard enabled, phase == .idle else { return }
        let delay = retryDelay
        retryDelay = min(16, delay * 2)
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self, token] in
            guard let self, self.token == token, self.phase == .idle else { return }
            self.challenge()
        }
    }
    // After ready, stop adding TCP frames just long enough to retire the tail.
    // Otherwise the first UDP delta could overtake its TCP reference.
    func waitingForTCP(_ outstanding: Int) -> Bool {
        guard phase == .draining else { return false }
        guard outstanding == 0 else { return true }
        phase = .active; log("udp")
        return false
    }
    static func receipt(_ n: UInt64) -> Data {
        Data([type, Control.receipt.rawValue]) + withUnsafeBytes(of: n.bigEndian) { Data($0) }
    }
    private func be<T: FixedWidthInteger>(_ n: T) -> Data { withUnsafeBytes(of: n.bigEndian) { Data($0) } }
    private func number(_ bytes: Data) -> UInt64 { bytes.reduce(0) { ($0 << 8) | UInt64($1) } }
    private func control(_ action: Control, _ body: Data = Data()) { peer?.send(Data([Self.type, action.rawValue]) + body) }
    func handle(_ packet: Data) {
        guard packet.count >= 2, let action = Control(rawValue: packet[packet.startIndex + 1]), let peer else { return }
        let body = packet.dropFirst(2)
        switch action {
        case .port where sender && phase == .opening && body.count == 2:
            guard socket.connect(port: UInt16(number(body))) else { close(); return }
            phase = .idle; challenge()
        case .challenge where !sender && (phase == .opening || phase == .idle) && body.count == 18:
            if phase == .opening && !socket.connect(port: UInt16(number(body.prefix(2)))) { close(); return }
            phase = .probing; token = Data(body.suffix(16))
            probe(3)
        case .confirmed where sender && phase == .confirmed && body == token:
            phase = .starting; control(.begin)
        case .begin where !sender && phase == .confirmed && body.isEmpty:
            phase = .active; log("ready"); control(.ready, token)
        case .ready where sender && phase == .starting && body == token:
            phase = .draining; peer.pumpVideo()
        case .resume where !sender && body.isEmpty && available:
            log("tcp"); resetUDP()
            // The path may have lost receipts rather than video. Reconfirm the
            // contiguous prefix over TCP without waiting for decoder completion.
            peer.confirmTCPReceipt()
        case .receipt where sender && body.count == 8:
            peer.receivedVideo(through: number(body))
        case .piece where !sender:
            guard body.count > 12, body.count <= Self.pieceBytes + 12 else { peer.close(); return }
            let id = number(body.prefix(8))
            // A lost UDP receipt may cause replay of a frame already at the renderer.
            if id < peer.nextVideoID { return }
            let length = Int(number(body.dropFirst(8).prefix(4)))
            guard id == peer.nextVideoID, (7...PacketParser.limit).contains(length),
                  body.count - 12 == min(Self.pieceBytes, length - tcpFrame.count) else { peer.close(); return }
            if tcpFrame.isEmpty { tcpStart = peer.packetStart }
            tcpFrame.append(body.dropFirst(12))
            if tcpFrame.count == length {
                let frame = tcpFrame; tcpFrame = Data()
                peer.receiveVideoMessage(frame, start: tcpStart)
            }
        default: break
        }
    }
    private func probe(_ left: Int) {
        guard phase == .probing, left > 0 else { return }
        _ = socket.send(token)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self, token] in
            if self?.token == token { self?.probe(left - 1) }
        }
    }
    private func receive(_ packet: Data) {
        guard token.count == 16, packet.prefix(16) == token else { return }
        if packet.count == 16 {
            if sender && (phase == .probing || phase == .confirmed) {
                phase = .confirmed; _ = socket.send(token)
            } else if !sender && phase == .probing {
                phase = .confirmed; control(.confirmed, token)
            }
            return
        }
        guard packet.count >= 24 else { return }
        let id = number(packet.dropFirst(16).prefix(8))
        if sender {
            guard active, flights[id] != nil else { return }
            if packet.count == 25 && packet.last == 1 {
                receivedThrough = max(receivedThrough, id); retryDelay = 1
                peer?.receivedVideo(through: id)
            } else if packet.count.isMultiple(of: 2) { repair(id, packet.dropFirst(24)) }
            return
        }
        guard active, let peer else { return }
        if id < peer.nextVideoID {
            if packet.count == 24 && id <= receivedThrough { _ = socket.send(token + be(receivedThrough) + Data([1])) }
            return
        }
        guard id - peer.nextVideoID < UInt64(VideoSendWindow.maxFrames) else { return }
        if packet.count == 24 {
            highest = max(highest, id); requestMissing(); return
        }
        guard let f = VideoFragments.parse(packet, token: token) else { return }
        if parts[id] == nil {
            guard allocated + f.bytes <= VideoSendWindow.maxBytes else { return }
            allocated += f.bytes; parts[id] = VideoAssembly(bytes: f.bytes)
        }
        guard let part = parts[id], part.bytes == f.bytes, part.insert(index: f.index, body: f.body) else { return }
        packets += 1
        if firstByte == 0 { firstByte = TimedPing.now() }
        highest = max(highest, id)
        if part.complete { drain() }
        if id > peer.nextVideoID || (!part.complete && f.index == VideoFragments.count(f.bytes) - 1) { requestMissing() }
    }
    private func drain() {
        guard active, let peer else { return }
        var delivered = false
        while active, let part = parts[peer.nextVideoID], part.complete {
            parts.removeValue(forKey: peer.nextVideoID); allocated -= part.bytes
            requested = nil; delivered = true
            peer.receiveVideoMessage(part.data, start: firstByte, datagram: true)
            firstByte = parts.isEmpty ? 0 : TimedPing.now()
        }
        if delivered && active {
            receivedThrough = peer.nextVideoID - 1
            _ = socket.send(token + be(receivedThrough) + Data([1]))
            if highest >= peer.nextVideoID { requestMissing() }
        }
    }
    // Wait briefly for reordered fragments. Whole-frame loss is signaled by a
    // higher frame ID or the sender's tail probe, even if the desktop goes idle.
    private func requestMissing() {
        guard active, let id = peer?.nextVideoID, id <= highest, requested != id else { return }
        requested = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.002) { [weak self] in
            guard let self, self.active, self.requested == id, self.peer?.nextVideoID == id else { return }
            var request = self.token + self.be(id)
            if let part = self.parts[id] {
                for i in part.missing { request.append(self.be(UInt16(i))) }
            }
            _ = self.socket.send(request)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) { [weak self] in
                guard let self, self.requested == id else { return }
                self.requested = nil; self.requestMissing()
            }
        }
    }
    func transmit(_ data: Data, id: UInt64, sent: @escaping () -> Void) {
        flights[id] = Flight(data: data)
        write(id, from: 0, sent: sent)
        if !checking { checking = true; checkProgress() }
    }
    // Limit the burst from an I-frame. The capture slot stays occupied through the final fragment.
    private func write(_ id: UInt64, from offset: Int, sent: @escaping () -> Void) {
        guard active, let frame = flights[id]?.data else { sent(); return }
        let count = VideoFragments.count(frame.count), end = min(count, offset + 20)
        for i in offset..<end {
            guard socket.send(VideoFragments.packet(frame, id: id, index: i, token: token)) else { fallback("send"); sent(); return }
            packets += 1
        }
        if end == count { flights[id]?.written = true; sent(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.001) { [weak self] in
            guard let self else { sent(); return }
            self.write(id, from: end, sent: sent)
        }
    }
    private func repair(_ id: UInt64, _ list: Data) {
        guard let f = flights[id], f.written, f.attempts < 2 else { return }
        let count = VideoFragments.count(f.data.count)
        var indices = IndexSet()
        if list.isEmpty { indices.insert(integersIn: 0..<count) }
        else {
            for pos in stride(from: list.startIndex, to: list.endIndex, by: 2) {
                let i = Int(list[pos]) * 256 + Int(list[pos + 1])
                guard i < count else { return }
                indices.insert(i)
            }
        }
        guard indices.count <= 64 else { fallback("burst"); return }
        flights[id]?.attempts += 1
        for i in indices {
            guard socket.send(VideoFragments.packet(f.data, id: id, index: i, token: token)) else { fallback("repair"); return }
            repairs += 1
        }
    }
    func acknowledged(_ id: UInt64) {
        if !flights.isEmpty { flights = flights.filter { $0.key > id } }
    }
    private func checkProgress() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self, token] in
            guard let self, self.token == token, self.active else { return }
            guard let id = self.flights.keys.min(), let f = self.flights[id] else { self.checking = false; return }
            let age = TimedPing.msSince(f.at) ?? 0
            let rtt = self.peer?.videoMetrics?.minimumRttMs ?? 50
            let transfer = Double(f.data.count) * 8000 / Double(max(1_000_000, self.peer?.videoBudgetBps ?? 0))
            if age > max(100, 4 * rtt + 45 + transfer) { self.fallback("timeout"); return }
            if f.written && age > max(30, 2 * rtt) { _ = self.socket.send(self.token + self.be(id)) }
            self.checkProgress()
        }
    }
    private func resetUDP() {
        phase = .idle; checking = false
        flights.removeAll(); parts.removeAll(); allocated = 0
        highest = 0; requested = nil; firstByte = 0
    }
    func fallback(_ reason: String, retryEnabled: Bool = true) {
        guard sender, available, let peer else { return }
        enabled = retryEnabled
        guard phase != .opening, !replaying else { return }
        if phase == .idle { challenge(); return }
        let pending = flights.sorted { $0.key < $1.key }
        replaying = !pending.isEmpty
        control(.resume); log(reason); resetUDP()
        func replay(_ i: Int) {
            guard !peer.closed else { return }
            guard i < pending.count else {
                replaying = false; retry(); peer.pumpVideo(); return
            }
            reliable(pending[i].value.data, id: pending[i].key) { replay(i + 1) }
        }
        replay(0)
    }
    // Bound each TCP submission so audio and control can run between pieces.
    // These messages are only used by peers that negotiated the lane.
    func reliable(_ frame: Data, id: UInt64, offset: Int = 0, sent: @escaping () -> Void) {
        guard let peer, !peer.closed, offset < frame.count else { sent(); return }
        let end = min(frame.count, offset + Self.pieceBytes)
        var wire = Data([Self.type, Control.piece.rawValue]) + be(id) + be(UInt32(frame.count))
        wire.append(frame[frame.startIndex + offset..<frame.startIndex + end])
        peer.sendVideoTCP(wire) { self.reliable(frame, id: id, offset: end, sent: sent) }
    }
    private func log(_ event: String) {
        StreamPerformanceLog.shared.record(["side": "videoLane", "sender": sender, "event": event, "packets": packets, "repairs": repairs])
    }
    func close() {
        resetUDP(); phase = .closed; socket.close()
    }
}
