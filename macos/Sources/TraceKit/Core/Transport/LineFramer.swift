import Foundation

struct LineFramer {
    static let maxFrame = 1 << 20
    private var buffer = Data()

    mutating func consume(_ bytes: Data) throws -> [Data] {
        var start = bytes.startIndex
        var frames: [Data] = []
        while let end = bytes[start...].firstIndex(of: 0x0A) {
            try append(bytes[start..<end])
            guard String(data: buffer, encoding: .utf8) != nil else {
                throw CoreClientError.protocolViolation
            }
            frames.append(buffer)
            buffer.removeAll(keepingCapacity: true)
            start = bytes.index(after: end)
        }
        try append(bytes[start...])
        return frames
    }

    private mutating func append(_ bytes: Data.SubSequence) throws {
        guard buffer.count + bytes.count <= Self.maxFrame else {
            throw CoreClientError.protocolViolation
        }
        buffer.append(bytes)
    }
}
