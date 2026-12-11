import CommonCrypto
import CryptoKit
import Foundation

/// Encryption2 session cryptography, re-implemented in Swift from the
/// protocol behaviour of the MIT-licensed NinebotDebug Android project
/// (see NOTICE.md). Pure byte algorithm: SHA-1 key derivation, AES-128
/// single-block operations, XOR stream and a 4-byte MAC tag.
struct Encryption2 {
    enum EncryptionError: Error, LocalizedError {
        case invalidFrame
        case invalidLength(String)
        case sessionNotEstablished
        case counterOutOfRange
        case aesFailure

        var errorDescription: String? {
            switch self {
            case .invalidFrame: return "无效的 Ninebot 明文帧"
            case .invalidLength(let label): return "\(label) 必须为 16 字节"
            case .sessionNotEstablished: return "Encryption2 会话尚未建立"
            case .counterOutOfRange: return "Encryption2 计数器超出范围"
            case .aesFailure: return "AES 运算失败"
            }
        }
    }

    struct DecryptedFrame {
        let counter: Int
        let macValid: Bool
        let plain: Data
    }

    private static let apkConstant: [UInt8] = [
        0x97, 0xCF, 0xB8, 0x02, 0x84, 0x41, 0x43, 0xDE,
        0x56, 0x00, 0x2B, 0x3B, 0x34, 0x78, 0x0A, 0x5D
    ]

    private let first16: [UInt8]
    private let fallbackPassword: [UInt8]
    private let initialMask: [UInt8]
    private var sessionKey: [UInt8]?
    private var authParameter: [UInt8]?

    init(bluetoothName: String) throws {
        let ascii: [UInt8] = bluetoothName.unicodeScalars.map { scalar in
            scalar.value <= 0x7F ? UInt8(scalar.value) : UInt8(ascii: "?")
        }
        var padded = [UInt8](repeating: 0, count: 16)
        for index in 0..<min(16, ascii.count) {
            padded[index] = ascii[index]
        }
        first16 = padded
        if ascii.count > 16 {
            fallbackPassword = Array(ascii.suffix(16))
        } else {
            fallbackPassword = padded
        }
        let digest = Self.sha1(first16 + Self.apkConstant)
        initialMask = try Self.aesBlock(key: Array(digest.prefix(16)), block: Self.apkConstant)
    }

    mutating func establish(password16: Data, auth16: Data) throws {
        guard password16.count == 16 else { throw EncryptionError.invalidLength("password") }
        guard auth16.count == 16 else { throw EncryptionError.invalidLength("auth") }
        let digest = Self.sha1([UInt8](password16) + [UInt8](auth16))
        sessionKey = Array(digest.prefix(16))
        authParameter = [UInt8](auth16)
    }

    mutating func establishPairing(auth16: Data) throws {
        try establish(password16: Data(fallbackPassword), auth16: auth16)
    }

    func encryptInitial(plainFrame: Data) throws -> Data {
        let plain = [UInt8](plainFrame)
        try Self.requireFrame(plain)
        var encryptedBody = [UInt8]()
        encryptedBody.reserveCapacity(plain.count - 3)
        var sum = 0
        for index in 3..<plain.count {
            let value = Int(plain[index])
            encryptedBody.append(plain[index] ^ initialMask[(index - 3) & 15])
            sum = (sum + value) & 0xFFFF
        }
        let complemented = (~sum) & 0xFFFF
        let trailer: [UInt8] = [
            0, 0,
            UInt8(complemented & 0xFF),
            UInt8((complemented >> 8) & 0xFF),
            0, 0
        ]
        return Data(Array(plain.prefix(3)) + encryptedBody + trailer)
    }

    func decryptInitial(encryptedFrame: Data) throws -> Data {
        let encrypted = [UInt8](encryptedFrame)
        guard encrypted.count >= 9 else { throw EncryptionError.invalidFrame }
        var plain = Array(encrypted.dropLast(6))
        for index in 3..<plain.count {
            plain[index] ^= initialMask[(index - 3) & 15]
        }
        return Data(plain)
    }

    func encryptFrame(counter: Int, plainFrame: Data) throws -> Data {
        guard sessionKey != nil, authParameter != nil else {
            throw EncryptionError.sessionNotEstablished
        }
        let plain = [UInt8](plainFrame)
        try Self.requireFrame(plain)
        guard counter >= 1, counter <= 0xFFFF else {
            throw EncryptionError.counterOutOfRange
        }
        let encryptedBody = try counterXor(counter: counter, body: Array(plain.dropFirst(3)))
        let tag = try mac(counter: counter, plainFrame: plain)
        let counterBytes: [UInt8] = [UInt8((counter >> 8) & 0xFF), UInt8(counter & 0xFF)]
        return Data(Array(plain.prefix(3)) + encryptedBody + tag + counterBytes)
    }

    func decryptFrame(encryptedFrame: Data) throws -> DecryptedFrame {
        guard sessionKey != nil, authParameter != nil else {
            throw EncryptionError.sessionNotEstablished
        }
        let encrypted = [UInt8](encryptedFrame)
        guard encrypted.count >= 9 else { throw EncryptionError.invalidFrame }
        let counter = (Int(encrypted[encrypted.count - 2]) << 8) | Int(encrypted[encrypted.count - 1])
        let body = try counterXor(
            counter: counter,
            body: Array(encrypted[3..<(encrypted.count - 6)])
        )
        let plain = Array(encrypted.prefix(3)) + body
        let expectedMac = try mac(counter: counter, plainFrame: plain)
        var valid = true
        for index in 0..<4 {
            valid = valid && (expectedMac[index] == encrypted[encrypted.count - 6 + index])
        }
        return DecryptedFrame(counter: counter, macValid: valid, plain: Data(plain))
    }

    // MARK: - Internals

    private func counterXor(counter: Int, body: [UInt8]) throws -> [UInt8] {
        guard let sessionKey else { throw EncryptionError.sessionNotEstablished }
        let nonce = try makeNonce(counter: counter)
        var result = [UInt8](repeating: 0, count: body.count)
        var blockIndex = 1
        var offset = 0
        while offset < body.count {
            var block = [UInt8](repeating: 0, count: 16)
            block[0] = 1
            for index in 0..<nonce.count {
                block[1 + index] = nonce[index]
            }
            block[15] = UInt8(blockIndex & 0xFF)
            let mask = try Self.aesBlock(key: sessionKey, block: block)
            let count = min(16, body.count - offset)
            for index in 0..<count {
                result[offset + index] = body[offset + index] ^ mask[index]
            }
            offset += 16
            blockIndex += 1
        }
        return result
    }

    private func mac(counter: Int, plainFrame: [UInt8]) throws -> [UInt8] {
        guard let sessionKey else { throw EncryptionError.sessionNotEstablished }
        let nonce = try makeNonce(counter: counter)
        var block = [UInt8](repeating: 0, count: 16)
        block[0] = 0x59
        for index in 0..<nonce.count {
            block[1 + index] = nonce[index]
        }
        block[15] = UInt8((plainFrame.count - 3) & 0xFF)
        var state = try Self.aesBlock(key: sessionKey, block: block)

        let header = Self.padded(Array(plainFrame.prefix(3)))
        state = try Self.aesBlock(key: sessionKey, block: Self.xor(state, header))

        var offset = 3
        while offset < plainFrame.count {
            let length = min(16, plainFrame.count - offset)
            let bodyBlock = Self.padded(Array(plainFrame[offset..<(offset + length)]))
            state = try Self.aesBlock(key: sessionKey, block: Self.xor(state, bodyBlock))
            offset += 16
        }

        block[0] = 1
        block[15] = 0
        let mask = try Self.aesBlock(key: sessionKey, block: block)
        return (0..<4).map { state[$0] ^ mask[$0] }
    }

    private func makeNonce(counter: Int) throws -> [UInt8] {
        guard let authParameter else { throw EncryptionError.sessionNotEstablished }
        var nonce = [UInt8](repeating: 0, count: 13)
        nonce[2] = UInt8((counter >> 8) & 0xFF)
        nonce[3] = UInt8(counter & 0xFF)
        for index in 0..<8 {
            nonce[4 + index] = authParameter[index]
        }
        return nonce
    }

    private static func requireFrame(_ frame: [UInt8]) throws {
        guard frame.count >= 3, frame[0] == 0x5A, frame[1] == 0xA5 else {
            throw EncryptionError.invalidFrame
        }
    }

    private static func sha1(_ data: [UInt8]) -> [UInt8] {
        Array(Insecure.SHA1.hash(data: Data(data)))
    }

    private static func aesBlock(key: [UInt8], block: [UInt8]) throws -> [UInt8] {
        guard key.count == 16, block.count == 16 else {
            throw EncryptionError.aesFailure
        }
        var output = [UInt8](repeating: 0, count: 16)
        var outputLength = 0
        let status = CCCrypt(
            CCOperation(kCCEncrypt),
            CCAlgorithm(kCCAlgorithmAES),
            CCOptions(kCCOptionECBMode),
            key, key.count,
            nil,
            block, block.count,
            &output, output.count,
            &outputLength
        )
        guard status == CCCryptorStatus(kCCSuccess), outputLength == 16 else {
            throw EncryptionError.aesFailure
        }
        return output
    }

    private static func padded(_ source: [UInt8]) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: 16)
        for index in 0..<min(source.count, 16) {
            result[index] = source[index]
        }
        return result
    }

    private static func xor(_ left: [UInt8], _ right: [UInt8]) -> [UInt8] {
        zip(left, right).map { $0 ^ $1 }
    }
}

extension Data {
    init?(hexString: String) {
        let cleaned = hexString.filter { !$0.isWhitespace }
        guard cleaned.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(cleaned.count / 2)
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self = Data(bytes)
    }

    var hexString: String {
        map { String(format: "%02X", $0) }.joined()
    }
}
