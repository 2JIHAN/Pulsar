import Darwin
import Foundation
import Network

// Main queue only. The caller has already authenticated the TCP session.
final class VideoSocket {
    let port: UInt16
    var onPacket: ((Data) -> Void)?

    private static let limit = 1200
    private var fd: Int32
    private var peer: sockaddr_in
    private var reader: DispatchSourceRead?
    private var buffer = [UInt8](repeating: 0, count: limit + 1)

    init?(connection: NWConnection, allowLoopback: Bool = false) {
        guard let path = connection.currentPath,
              var local = Self.address(path.localEndpoint, allowLoopback),
              let remote = Self.address(path.remoteEndpoint, allowLoopback) else { return nil }

        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socket >= 0 else { return nil }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard fcntl(socket, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(socket, F_SETFL, O_NONBLOCK) == 0,
              withAddress(&local, { Darwin.bind(socket, $0, length) }) == 0,
              withAddress(&local, { getsockname(socket, $0, &length) }) == 0,
              UInt16(bigEndian: local.sin_port) >= 49152 else {
            Darwin.close(socket)
            return nil
        }
        for var size: Int32 in [1048576, 524288, 262144, 131072] {
            if setsockopt(socket, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout.size(ofValue: size))) == 0 { break }
        }
        fd = socket
        peer = remote
        port = UInt16(bigEndian: local.sin_port)
    }

    private static func address(_ endpoint: NWEndpoint?, _ allowLoopback: Bool) -> sockaddr_in? {
        guard case let .hostPort(.ipv4(ip), _) = endpoint else { return nil }
        let bytes = ip.rawValue
        guard (bytes[0] == 100 && (64...127).contains(bytes[1])) ||
              (allowLoopback && ip == .loopback) else { return nil }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        return address
    }

    func connect(port: UInt16) -> Bool {
        guard fd >= 0, reader == nil, port >= 49152 else { return false }
        peer.sin_port = port.bigEndian
        let length = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard withAddress(&peer, { Darwin.connect(fd, $0, length) }) == 0 else {
            close()
            return false
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in self?.receive() }
        // Dispatch must finish with the descriptor before its number can be reused.
        source.setCancelHandler { [fd] in Darwin.close(fd) }
        reader = source
        source.activate()
        return true
    }

    func send(_ packet: Data) -> Bool {
        guard reader != nil, packet.count <= Self.limit else { return false }
        return packet.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) == $0.count }
    }

    private func receive() {
        for _ in 0..<64 {
            guard fd >= 0 else { return } // onPacket can close the socket.
            var sender = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withAddress(&sender) { address in
                buffer.withUnsafeMutableBytes { recvfrom(fd, $0.baseAddress, $0.count, 0, address, &length) }
            }
            if count < 0 { return }
            // UDP connect does not necessarily discard packets queued before it.
            guard count <= Self.limit, sender.sin_family == AF_INET,
                  sender.sin_addr.s_addr == peer.sin_addr.s_addr,
                  sender.sin_port == peer.sin_port else { continue }
            onPacket?(Data(buffer.prefix(count)))
        }
    }

    func close() {
        guard fd >= 0 else { return }
        if let reader { reader.cancel() } else { Darwin.close(fd) }
        fd = -1
        reader = nil
        onPacket = nil
    }

    deinit { close() }
}

private func withAddress<T>(_ address: inout sockaddr_in, _ body: (UnsafeMutablePointer<sockaddr>) -> T) -> T {
    withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1, body)
    }
}
