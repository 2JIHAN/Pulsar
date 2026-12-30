import Foundation

enum VideoFragments {
    static let payload = 1168
    static let maxFrame = 512 * 1024
    private static let header = 32

    static func count(_ bytes: Int) -> Int {
        guard (7...maxFrame).contains(bytes) else { return 0 }
        return (bytes + payload - 1) / payload
    }

    static func packet(_ data: Data, id: UInt64, index: Int, token: Data) -> Data {
        guard token.count == 16, id > 0, (0..<count(data.count)).contains(index) else { return Data() }
        let offset = index * payload
        let length = min(payload, data.count - offset)
        var result = Data(count: header + length)
        result.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            raw.copyBytes(from: token)
            raw.storeBytes(of: id.bigEndian, toByteOffset: 16, as: UInt64.self)
            raw.storeBytes(of: UInt32(data.count).bigEndian, toByteOffset: 24, as: UInt32.self)
            raw.storeBytes(of: UInt16(index).bigEndian, toByteOffset: 28, as: UInt16.self)
            let start = data.startIndex + offset
            let body = UnsafeMutableRawBufferPointer(rebasing: raw[header...])
            body.copyBytes(from: data[start..<(start + length)])
        }
        return result
    }

    static func parse(_ packet: Data, token: Data) -> (id: UInt64, bytes: Int, index: Int, body: Data)? {
        guard token.count == 16, (header + 1...header + payload).contains(packet.count),
              packet.prefix(16) == token else { return nil }
        return packet.withUnsafeBytes { raw in
            guard raw[30] == 0, raw[31] == 0 else { return nil }
            let id = UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 16, as: UInt64.self))
            let bytes = Int(UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 24, as: UInt32.self)))
            let index = Int(UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 28, as: UInt16.self)))
            guard id > 0, index < count(bytes),
                  packet.count == header + min(payload, bytes - index * payload) else { return nil }
            return (id, bytes, index, packet.dropFirst(header))
        }
    }
}

final class VideoAssembly {
    let bytes: Int
    private(set) var data: Data
    private var received: [Bool]
    private var remaining: Int

    init(bytes: Int) {
        self.bytes = bytes
        remaining = VideoFragments.count(bytes)
        precondition(remaining > 0)
        received = Array(repeating: false, count: remaining)
        data = Data(count: bytes)
    }

    func insert(index: Int, body: Data) -> Bool {
        guard received.indices.contains(index), !received[index] else { return false }
        let offset = index * VideoFragments.payload
        guard body.count == min(VideoFragments.payload, bytes - offset) else { return false }
        data.replaceSubrange(offset..<(offset + body.count), with: body)
        received[index] = true
        remaining -= 1
        return true
    }

    var complete: Bool { remaining == 0 }
    var missing: [Int] { received.indices.filter { !received[$0] } }
}
