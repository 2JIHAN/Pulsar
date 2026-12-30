import Foundation

// One instance per session, confined to main. Sequence numbers count fragments,
// so even a maximum clipboard packet needs only one receive window plus assembly.
final class UDPControl {
    private enum Kind: UInt8 { case more = 1, end, ack, move }
    private static let window: UInt64 = 64
    private static let payload = 1170 - 9
    private struct Fragment {
        let wire: Data
        var retryAt: TimeInterval = 0
    }
    private let send: (Data) -> Bool
    private let deliver: (Data) -> Void
    private let failed: () -> Void
    private var timer: DispatchSourceTimer?
    private var closed = false
    fileprivate var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    // [base, unsent) contains holes for selectively acknowledged fragments.
    private var base: UInt64 = 1, unsent: UInt64 = 1, tail: UInt64 = 1
    private var outgoing = [UInt64: Fragment]()
    private var sendProgress: TimeInterval?
    private var budget = 32
    private var ackBudget = 128
    private var pumping = false
    private var moveID: UInt64 = 0
    private var pendingMove: Data?
    private var moveBlockedSince: TimeInterval?

    private var expected: UInt64 = 1
    private var incoming = [UInt64: Data]()
    private var assembly = Data()
    private var receiveProgress: TimeInterval?
    private var lastMove: UInt64 = 0
    private var futureMove: (after: UInt64, payload: Data)?

    init(send: @escaping (Data) -> Bool, deliver: @escaping (Data) -> Void, failed: @escaping () -> Void) {
        self.send = send
        self.deliver = deliver
        self.failed = failed
    }

    private func header(_ kind: Kind, _ seq: UInt64) -> Data {
        var data = Data([kind.rawValue])
        withUnsafeBytes(of: seq.bigEndian) { data.append(contentsOf: $0) }
        return data
    }

    func submit(_ data: Data, latest: Bool = false) {
        guard !closed else { return }
        guard !data.isEmpty, data.count <= PacketParser.limit else { return fail() }
        if latest {
            guard data.count <= 1170 - 17, moveID < .max else { return fail() }
            moveID += 1
            var wire = header(.move, tail - 1)
            withUnsafeBytes(of: moveID.bigEndian) { wire.append(contentsOf: $0) }
            wire.append(data)
            pendingMove = wire
        } else {
            let count = (data.count + Self.payload - 1) / Self.payload
            // Cap both retained bytes and metadata, including thousands of tiny key events.
            guard outgoing.count + count <= 2 * ((PacketParser.limit + Self.payload - 1) / Self.payload),
                  tail <= UInt64.max - UInt64(count) else { return fail() }
            pendingMove = nil
            moveBlockedSince = nil
            if base == tail { sendProgress = now() }
            for offset in stride(from: 0, to: data.count, by: Self.payload) {
                var wire = header(offset + Self.payload < data.count ? .more : .end, tail)
                wire.append(data.dropFirst(offset).prefix(Self.payload))
                outgoing[tail] = Fragment(wire: wire)
                tail += 1
            }
        }
        pump()
    }

    private func pump() {
        guard !closed, !pumping else { return }
        pumping = true
        defer { pumping = false; updateTimer() }
        let time = now()
        // Publish the send cursor before calling out: a loopback peer can ACK inline.
        while !closed, budget > 0, unsent < tail, unsent - base < Self.window {
            let seq = unsent
            guard let fragment = outgoing[seq] else { return fail() }
            outgoing[seq]?.retryAt = time + 0.12
            unsent += 1
            budget -= 1
            if !send(fragment.wire) {
                if !closed, outgoing[seq] != nil { unsent = seq }
                return
            }
        }
        if !closed, budget > 0, let move = pendingMove {
            budget -= 1
            let fence = tail
            pendingMove = nil
            if send(move) {
                moveBlockedSince = nil
            } else if !closed, pendingMove == nil, tail == fence {
                pendingMove = move
                if moveBlockedSince == nil { moveBlockedSince = time }
            }
        }
    }

    private func updateTimer() {
        guard !closed else { return }
        if base == tail, pendingMove == nil, receiveProgress == nil, budget == 32, ackBudget == 128 {
            timer?.cancel()
            timer = nil
        } else if timer == nil {
            let source = DispatchSource.makeTimerSource(queue: .main)
            source.schedule(deadline: .now() + .milliseconds(5), repeating: .milliseconds(5))
            source.setEventHandler { [weak self] in self?.tick() }
            timer = source
            source.resume()
        }
    }

    fileprivate func tick() {
        guard !closed else { return }
        let time = now()
        if time - (sendProgress ?? time) >= 8 || time - (receiveProgress ?? time) >= 8 ||
            time - (moveBlockedSince ?? time) >= 8 { return fail() }
        budget = 32
        ackBudget = 128
        for seq in base..<unsent {
            guard !closed, budget > 0 else { break }
            guard let fragment = outgoing[seq], fragment.retryAt <= time else { continue }
            outgoing[seq]?.retryAt = time + 0.12
            budget -= 1
            if !send(fragment.wire) { break }
        }
        pump()
    }

    func receive(_ data: Data) {
        guard !closed, (9...1170).contains(data.count), let kind = Kind(rawValue: data.first!) else { return }
        let seq = data.dropFirst().prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        switch kind {
        case .ack:
            guard data.count == 9, seq >= base, seq < unsent, outgoing.removeValue(forKey: seq) != nil else { return }
            if seq == base {
                while base < unsent, outgoing[base] == nil { base += 1 }
                sendProgress = base == tail ? nil : now()
                pump()
            }
        case .move:
            guard data.count > 17, seq >= expected - 1 else { return }
            let id = data.dropFirst(9).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            guard id > lastMove else { return }
            lastMove = id
            futureMove = (seq, Data(data.dropFirst(17)))
            flushMove()
            if futureMove != nil, receiveProgress == nil {
                receiveProgress = now()
                updateTimer()
            }
        case .more, .end:
            guard seq > 0, seq < .max, data.count > 9, kind == .end || data.count == 1170 else { return }
            if seq >= expected {
                guard seq - expected < Self.window else { return }
                if incoming[seq] == nil { incoming[seq] = Data(data) }
                if receiveProgress == nil { receiveProgress = now() }
                while !closed, let part = incoming.removeValue(forKey: expected) {
                    guard assembly.count + part.count - 9 <= PacketParser.limit else { return fail() }
                    expected += 1
                    assembly.append(part.dropFirst(9))
                    receiveProgress = now()
                    if part.first == Kind.end.rawValue {
                        let packet = assembly
                        assembly = Data()
                        deliver(packet)
                        flushMove()
                    }
                }
                if incoming.isEmpty && assembly.isEmpty && futureMove == nil { receiveProgress = nil }
            }
            // Even duplicate ACK responses are bounded. A dropped ACK costs one retry.
            if !closed, ackBudget > 0 {
                ackBudget -= 1
                _ = send(header(.ack, seq))
            }
            updateTimer()
        }
    }

    private func flushMove() {
        guard !closed, let move = futureMove, move.after < expected else { return }
        futureMove = nil
        if move.after == expected - 1 && assembly.isEmpty { deliver(move.payload) }
    }

    private func fail() {
        guard !closed else { return }
        close()
        failed()
    }

    func close() {
        closed = true
        timer?.cancel()
        timer = nil
        outgoing.removeAll()
        incoming.removeAll()
        assembly = Data()
        pendingMove = nil
        futureMove = nil
    }
}

// Simulated time and explicit delivery; no sockets, sleeps or run loop.
func testUDPControl() {
    var time = 0.0, failures = 0
    var wire = [Data](), acks = [Data](), received = [Data]()
    var writable = true
    let tx = UDPControl(send: { data in
        precondition(data.count <= 1170)
        guard writable else { return false }
        wire.append(data)
        return true
    }, deliver: { _ in preconditionFailure() }, failed: { failures += 1 })
    let rx = UDPControl(send: { acks.append($0); return true }, deliver: { received.append($0) }, failed: { failures += 1 })
    tx.now = { time }; rx.now = { time }
    defer { tx.close(); rx.close() }

    let large = Data(repeating: 7, count: 2500), key = Data([1]), click = Data([2])
    tx.submit(large)
    tx.submit(key)
    precondition(wire.count == 4)
    let first = wire
    wire.removeAll()
    for i in [3, 2, 0, 2] { rx.receive(first[i]) }
    precondition(received.isEmpty)
    acks.forEach(tx.receive); acks.removeAll()
    time += 0.2; tx.tick()
    precondition(wire == [first[1]])
    rx.receive(wire.removeFirst())
    precondition(received == [large, key])
    acks.removeAll() // Lose the ACK, not the packet.
    time += 0.2; tx.tick()
    precondition(wire == [first[1]])
    rx.receive(wire.removeFirst())
    acks.forEach(tx.receive); acks.removeAll()
    precondition(received == [large, key])

    tx.submit(Data([3]), latest: true)
    tx.submit(click)
    tx.submit(Data([4]), latest: true)
    tx.submit(Data([5]), latest: true)
    let events = wire
    wire.removeAll()
    for i in [3, 2, 1, 0, 3] { rx.receive(events[i]) }
    precondition(received == [large, key, click, Data([5])])
    acks.forEach(tx.receive); acks.removeAll()
    writable = false
    tx.submit(Data([6]), latest: true)
    tx.submit(Data([7]), latest: true)
    writable = true; tx.tick()
    precondition(wire.count == 1)
    rx.receive(wire.removeFirst())
    precondition(received.last == Data([7]))

    let maximum = Data(repeating: 42, count: PacketParser.limit)
    tx.submit(maximum)
    precondition(!wire.isEmpty && wire.count <= 32)
    for _ in 0..<300 {
        let batch = wire
        wire.removeAll()
        rx.tick()
        batch.reversed().forEach(rx.receive)
        acks.reversed().forEach(tx.receive); acks.removeAll()
        time += 0.005; tx.tick()
        if received.last == maximum { break }
    }
    precondition(received.count == 6 && received.last == maximum && failures == 0 && wire.isEmpty)
    tx.submit(key)
    time += 9; tx.tick(); tx.tick()
    tx.submit(key)
    precondition(failures == 1 && wire.count == 1)
    rx.close(); rx.receive(wire[0])
    precondition(received.count == 6 && acks.isEmpty)
    print("PASS UDP control selective retry, ordering, duplicates, move fences, max packet and timeout")
}
