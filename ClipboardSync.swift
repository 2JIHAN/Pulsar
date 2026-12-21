import AppKit
import Carbon.HIToolbox

// Owned by one negotiated Peer. Only changes after negotiation cross the connection.
final class ClipboardSync {
    static let start = Data([ClipboardPayload.messageType, 0])
    private let board: NSPasteboard
    private let send: (Data) -> Void
    private let worker = DispatchQueue(label: "Pulsar.clipboard", qos: .userInitiated)
    private var timer: Timer?
    private var seen: Int
    private var reading: Int?

    init(board: NSPasteboard, send: @escaping (Data) -> Void) {
        self.board = board
        self.send = send
        seen = board.changeCount
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
    deinit { timer?.invalidate() }

    private var safe: Bool {
        guard board.name == NSPasteboard.Name.general else { return true }
        guard !IsSecureEventInputEnabled(), let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session[kCGSessionOnConsoleKey as String] as? Bool == true
            && session[kCGSessionLoginDoneKey as String] as? Bool == true
            && session["CGSSessionScreenIsLocked"] as? Bool != true
    }
    func poll() {
        let count = board.changeCount
        guard count != seen, reading == nil else { return }
        guard safe else { seen = count; return }
        reading = count
        let name = board.name
        worker.async { [weak self] in
            guard self != nil else { return }
            let source = NSPasteboard(name: name)
            let packet = source.changeCount == count ? ClipboardPayload.read(from: source)?.wire : nil
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.reading = nil
                self.publish(packet, count: count)
            }
        }
    }
    private func publish(_ packet: Data?, count: Int) {
        guard count != seen, board.changeCount == count else { return }
        seen = count
        if let packet, !packet.isEmpty, safe { send(packet) }
    }
    // A quick local copy followed by remote Cmd-V can beat the next timer tick.
    func flushBeforePaste() {
        let count = board.changeCount
        guard count != seen else { return }
        guard safe else { seen = count; return }
        publish(ClipboardPayload.read(from: board)?.wire, count: count)
    }
    func receive(_ data: Data) {
        // Don't replace a newer local copy while it is still waiting to be sent.
        guard safe, board.changeCount == seen, let payload = ClipboardPayload.decode(data),
              board.changeCount == seen, payload.write(to: board) else { return }
        seen = board.changeCount
    }
}
