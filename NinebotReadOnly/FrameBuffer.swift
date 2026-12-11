import Foundation

/// Reassembles Encryption2 wire frames from BLE notifications that may be
/// fragmented or coalesced. Wire length = length byte + 13
/// (3 header + body + 4 MAC + 2 counter + 4 trailer bytes accounted in the
/// original framing). Behaviour mirrors the Android project's
/// EncryptedNotificationBuffer, re-implemented here.
struct FrameBuffer {
    private var buffer = Data()

    mutating func reset() {
        buffer.removeAll(keepingCapacity: true)
    }

    mutating func append(_ value: Data) -> [Data] {
        buffer.append(value)
        let all = [UInt8](buffer)
        var frames: [Data] = []
        var offset = 0
        while all.count - offset >= 3 {
            if all[offset] != 0x5A || all[offset + 1] != 0xA5 {
                offset += 1
                continue
            }
            let wireLength = Int(all[offset + 2]) + 13
            if all.count - offset < wireLength {
                break
            }
            frames.append(Data(all[offset..<(offset + wireLength)]))
            offset += wireLength
        }
        if offset < all.count {
            buffer = Data(all[offset..<all.count])
        } else {
            buffer.removeAll(keepingCapacity: true)
        }
        return frames
    }
}
