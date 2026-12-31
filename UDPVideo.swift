import Foundation

// Main queue only. The negotiated transport authenticates and demultiplexes these payloads.
final class UDPVideo {
    private enum Kind: UInt8 { case fragment = 1, ack, missing, probe, reset, resetAck }
    // Kind, frame ID, frame byte count, fragment index. A missing bitmap for even
    // the largest frame fits in one datagram (one bit per fragment, low bit first).
    private static let chunk = 1170 - 15
    private static func count(_ bytes: Int) -> Int { (bytes + chunk - 1) / chunk }
    private let send: (Data) -> Bool
    private let deliver: (Data, UInt64) -> Void
    private let acknowledge: (UInt64) -> Void
    private let recover: (UInt64) -> Void
    private let refresh: () -> Void
    private(set) var packets = 0
    private(set) var repairs = 0
    private(set) var receivedThrough: UInt64 = 0
    private var closed = false

    private final class Flight {
        let id: UInt64
        let data: Data
        let count: Int
        var next = 0
        var retry = [Int]()
        var finished: TimeInterval?
        var sent: (() -> Void)?
        init(_ id: UInt64, _ data: Data, _ sent: @escaping () -> Void) {
            self.id = id; self.data = data; self.sent = sent
            count = UDPVideo.count(data.count)
        }
        func release() {
            let callback = sent; sent = nil; callback?()
        }
    }
    private var flights = [Flight]()
    private var barrier: UInt64?
    var waitingForReset: Bool { barrier != nil }
    private var pacing = false
    private var checking = false

    private final class Frame {
        var data: Data
        var missing: Data
        var remaining: Int
        init(_ size: Int) {
            data = Data(count: size)
            remaining = UDPVideo.count(size)
            missing = Data(repeating: 255, count: (remaining + 7) / 8)
        }
    }
    private var frames = [UInt64: Frame]()
    private var allocated = 0
    private var requested: UInt64?

    init(send: @escaping (Data) -> Bool, deliver: @escaping (Data, UInt64) -> Void,
         acknowledge: @escaping (UInt64) -> Void, recover: @escaping (UInt64) -> Void,
         refresh: @escaping () -> Void) {
        self.send = send; self.deliver = deliver; self.acknowledge = acknowledge
        self.recover = recover; self.refresh = refresh
    }

    private func header(_ kind: Kind, _ id: UInt64) -> Data {
        var data = Data([kind.rawValue])
        withUnsafeBytes(of: id.bigEndian) { data.append(contentsOf: $0) }
        return data
    }

    func transmit(_ data: Data, id: UInt64, sent: @escaping () -> Void) {
        guard !closed, id > 0, !data.isEmpty, data.count <= PacketParser.limit else { sent(); return }
        // Peer normally imposes a stricter byte budget, except for one large keyframe.
        guard flights.count < VideoSendWindow.maxFrames,
              flights.reduce(data.count, { $0 + $1.data.count }) <= PacketParser.limit else {
            abandon(through: id); sent(); return
        }
        flights.append(Flight(id, data, sent))
        if !checking { checking = true; scheduleCheck() }
        if !pacing { pump() }
    }

    // A single burst budget covers both original data and retransmissions. Completion
    // can synchronously enqueue another frame, which must share this same budget.
    private func pump() {
        pacing = true
        for _ in 0..<16 {
            guard !closed, barrier == nil,
                  let f = flights.first(where: { !$0.retry.isEmpty || $0.next < $0.count }) else {
                pacing = false; return
            }
            let index: Int
            if let i = f.retry.popLast() { index = i; repairs += 1 }
            else { index = f.next; f.next += 1; packets += 1 }
            let start = f.data.startIndex + index * Self.chunk
            var packet = header(.fragment, f.id)
            withUnsafeBytes(of: UInt32(f.data.count).bigEndian) { packet.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(index).bigEndian) { packet.append(contentsOf: $0) }
            packet.append(f.data[start..<min(f.data.endIndex, start + Self.chunk)])
            // A local nonblocking send failure is a lost datagram, just like path loss.
            _ = send(packet)
            if f.next == f.count && f.finished == nil {
                f.finished = ProcessInfo.processInfo.systemUptime
                f.release()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1)) { [weak self] in self?.pump() }
    }

    private func scheduleCheck() {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(45)) { [weak self] in
            guard let self, !self.closed else { return }
            self.check(now: ProcessInfo.processInfo.systemUptime)
            if self.barrier != nil || !self.flights.isEmpty { self.scheduleCheck() }
            else { self.checking = false }
        }
    }

    // Probe the oldest unacknowledged frame even when no more video is generated.
    // Start the loss deadline after pacing, with room for a full keyframe retransmit.
    fileprivate func check(now: TimeInterval) {
        if let barrier { _ = send(header(.reset, barrier)); return }
        guard let first = flights.first, let finished = first.finished, let newest = flights.last else { return }
        if now - finished > 0.2 + Double(first.count) / 5000 { abandon(through: newest.id) }
        else if first.retry.isEmpty { _ = send(header(.probe, first.id)) }
    }

    private func abandon(through id: UInt64) {
        barrier = id
        let old = flights; flights = []
        refresh()
        for f in old { f.release() }
        if !closed, barrier == id { _ = send(header(.reset, id)) }
    }

    func receive(_ data: Data, host: Bool) {
        guard let first = data.first, let kind = Kind(rawValue: first) else { return }
        switch kind {
        case .ack, .missing, .resetAck: guard host else { return }
        case .fragment, .probe, .reset: guard !host else { return }
        }
        receive(data)
    }

    func receive(_ data: Data) {
        guard !closed, (9...1170).contains(data.count), let kind = Kind(rawValue: data[data.startIndex]) else { return }
        let id = data.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: 1, as: UInt64.self)) }
        guard id > 0, id < UInt64.max else { return }
        let body = data.dropFirst(9)
        switch kind {
        case .fragment: insert(body, id: id)
        case .ack:
            guard body.isEmpty, barrier == nil, let end = flights.firstIndex(where: { $0.id == id }),
                  flights[end].next == flights[end].count else { return }
            flights.removeFirst(end + 1)
            receivedThrough = id
            acknowledge(id)
        case .missing:
            guard barrier == nil, let f = flights.first(where: { $0.id == id }),
                  f.next == f.count, f.retry.isEmpty,
                  body.isEmpty || body.count == (f.count + 7) / 8 else { return }
            for i in (0..<f.count).reversed() {
                if body.isEmpty || body[body.startIndex + i / 8] & (1 << (i % 8)) != 0 { f.retry.append(i) }
            }
            if !pacing { pump() }
        case .probe:
            guard body.isEmpty else { return }
            if id <= receivedThrough { _ = send(header(.ack, receivedThrough)) }
            else { requestMissing() }
        case .reset:
            guard body.isEmpty else { return }
            if id > receivedThrough {
                guard id - receivedThrough <= UInt64(VideoSendWindow.maxFrames) else { return }
                frames.removeAll(); allocated = 0; requested = nil
                receivedThrough = id
                recover(id)
            }
            // Duplicate barriers must recover a lost reset ACK without clearing newer frames.
            if !closed { _ = send(header(.resetAck, id)) }
        case .resetAck:
            guard body.isEmpty, barrier == id else { return }
            barrier = nil; receivedThrough = id
            acknowledge(id)
            if !pacing { pump() }
        }
    }

    private func insert(_ body: Data, id: UInt64) {
        guard id > receivedThrough, id - receivedThrough <= UInt64(VideoSendWindow.maxFrames), body.count > 6 else { return }
        let (size, index) = body.withUnsafeBytes { raw in
            (Int(UInt32(bigEndian: raw.loadUnaligned(as: UInt32.self))),
             Int(UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt16.self))))
        }
        let offset = index * Self.chunk
        guard (1...PacketParser.limit).contains(size), offset < size,
              body.count - 6 == min(Self.chunk, size - offset) else { return }
        if frames[id] == nil {
            guard allocated + size <= PacketParser.limit else { return }
            allocated += size; frames[id] = Frame(size)
        }
        let mask = UInt8(1 << (index % 8))
        guard let frame = frames[id], frame.data.count == size, frame.missing[index / 8] & mask != 0 else { return }
        frame.missing[index / 8] &= ~mask
        frame.data.replaceSubrange(offset..<(offset + body.count - 6), with: body.dropFirst(6))
        frame.remaining -= 1; packets += 1
        if frame.remaining == 0 && id == receivedThrough + 1 {
            while !closed, receivedThrough < UInt64.max, let next = frames[receivedThrough + 1], next.remaining == 0 {
                receivedThrough += 1
                frames.removeValue(forKey: receivedThrough); allocated -= next.data.count
                requested = nil
                deliver(next.data, receivedThrough)
            }
            if !closed { _ = send(header(.ack, receivedThrough)) }
        }
        // Give reordered datagrams a short grace period. Repeated requests are
        // driven by probes rather than unbounded receiver-side timers.
        guard !closed, id > receivedThrough, requested == nil,
              id > receivedThrough + 1 || index == Self.count(size) - 1 else { return }
        let head = receivedThrough + 1
        requested = head
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(3)) { [weak self] in
            guard let self, !self.closed, self.requested == head else { return }
            self.requestMissing()
        }
    }

    private func requestMissing() {
        let id = receivedThrough + 1
        var packet = header(.missing, id)
        if let frame = frames[id] { packet.append(frame.missing) }
        _ = send(packet)
    }

    func close() {
        closed = true; barrier = nil; requested = nil
        frames.removeAll(); allocated = 0
        let old = flights; flights = []
        for f in old { f.release() }
    }
}

// Synchronous loopback with a manual watchdog tick: no sockets, sleeps or run loop.
func testUDPVideo() {
    var outbound = [Data](), inbound = [Data]()
    var delivered = [UInt64](), recovered = [UInt64](), acked = [UInt64]()
    var refreshed = 0, completed = 0
    let frame = Data(repeating: 42, count: 2700)
    let tx = UDPVideo(send: { precondition($0.count <= 1170); outbound.append($0); return true },
                      deliver: { _, _ in preconditionFailure() }, acknowledge: { acked.append($0) },
                      recover: { _ in preconditionFailure() }, refresh: { refreshed += 1 })
    let rx = UDPVideo(send: { inbound.append($0); return true },
                      deliver: { precondition($0 == frame); delivered.append($1) },
                      acknowledge: { _ in preconditionFailure() }, recover: { recovered.append($0) },
                      refresh: { preconditionFailure() })
    func write(_ id: UInt64) { tx.transmit(frame, id: id) { completed += 1 } }
    write(1)
    rx.receive(outbound[2]); rx.receive(outbound[0]); rx.receive(outbound[0])
    tx.check(now: 0)
    rx.receive(outbound.removeLast()); tx.receive(inbound.removeLast())
    precondition(tx.repairs == 1 && outbound.last == outbound[1])
    rx.receive(outbound.removeLast()); inbound.removeAll() // Lose the cumulative ACK.
    tx.check(now: 0)
    rx.receive(outbound.removeLast()); tx.receive(inbound.removeLast())
    precondition(delivered == [1] && acked == [1])
    outbound.removeAll(); write(2); write(3)
    for p in outbound.suffix(3) { rx.receive(p) }
    precondition(delivered == [1])
    tx.check(now: .infinity)
    let reset = outbound.removeLast()
    rx.receive(reset, host: true)
    for badID in [UInt64.max, UInt64(VideoSendWindow.maxFrames) + 2] {
        rx.receive(reset.prefix(1) + withUnsafeBytes(of: badID.bigEndian) { Data($0) }, host: false)
    }
    precondition(recovered.isEmpty && inbound.isEmpty)
    rx.receive(reset, host: false); inbound.removeAll() // Lose the reset ACK.
    write(4); precondition(outbound.count == 6 && completed == 3 && refreshed == 1)
    tx.check(now: .infinity); rx.receive(outbound.removeLast(), host: false); tx.receive(inbound.removeLast(), host: true)
    for p in outbound.prefix(6) { rx.receive(p) }
    rx.receive(outbound[6]); rx.receive(reset); tx.receive(inbound.removeLast())
    for p in outbound.suffix(2) { rx.receive(p) }
    tx.receive(inbound.removeLast())
    precondition(recovered == [3] && delivered == [1, 4] && acked == [1, 3, 4] && completed == 4)
    tx.close(); rx.close()
}
