import XCTest
@testable import NinebotReadOnly

/// Test vectors were computed independently with Python (hashlib SHA-1)
/// plus OpenSSL AES-128-ECB, following the Encryption2 algorithm spec;
/// the Android/Java source was not executed.
final class Encryption2Tests: XCTestCase {
    private let testName = "TEST1234567890"

    func testEncryptInitialPrecommVector() throws {
        let encryption = try Encryption2(bluetoothName: testName)
        let plain = Data(hexString: "5AA5003E045B00")!
        let wire = try encryption.encryptInitial(plainFrame: plain)
        XCTAssertEqual(wire.hexString, "5AA500D6BC038F000062FF0000")
        let roundTrip = try encryption.decryptInitial(encryptedFrame: wire)
        XCTAssertEqual(roundTrip, plain)
    }

    func testEncryptFrameVectors() throws {
        var encryption = try Encryption2(bluetoothName: testName)
        let password = Data((0x00..<0x10).map { UInt8($0) })
        let auth = Data((0x10..<0x20).map { UInt8($0) })
        try encryption.establish(password16: password, auth16: auth)

        let plain = Data(hexString: "5AA50E3E045D00")! + Data(testName.utf8)
        XCTAssertEqual(
            plain.hexString,
            "5AA50E3E045D005445535431323334353637383930"
        )

        let wire2 = try encryption.encryptFrame(counter: 2, plainFrame: plain)
        XCTAssertEqual(
            wire2.hexString,
            "5AA50E1A180EEF0B56C57921651FF33AD59C336701E62D7A630002"
        )

        let wire3 = try encryption.encryptFrame(counter: 3, plainFrame: plain)
        XCTAssertEqual(
            wire3.hexString,
            "5AA50E665E90E91BA3AD42CA5E5A7FBDF9A783DF84C403DD350003"
        )
    }

    func testDecryptFrameRoundTripAndMac() throws {
        var encryption = try Encryption2(bluetoothName: testName)
        let password = Data((0x00..<0x10).map { UInt8($0) })
        let auth = Data((0x10..<0x20).map { UInt8($0) })
        try encryption.establish(password16: password, auth16: auth)

        let plain = Data(hexString: "5AA50E3E045D00")! + Data(testName.utf8)
        let wire = try encryption.encryptFrame(counter: 2, plainFrame: plain)
        let decoded = try encryption.decryptFrame(encryptedFrame: wire)
        XCTAssertEqual(decoded.counter, 2)
        XCTAssertTrue(decoded.macValid)
        XCTAssertEqual(decoded.plain, plain)

        var tampered = wire
        tampered[tampered.count - 7] ^= 0xFF
        let tamperedDecoded = try encryption.decryptFrame(encryptedFrame: tampered)
        XCTAssertFalse(tamperedDecoded.macValid)
    }

    func testLongNameFallbackPassword() throws {
        // Names longer than 16 chars use the last 16 ASCII bytes as the
        // pairing fallback password ("EFGHIJKLMNOPQRST" here). Verified
        // indirectly: pairing session must equal a session established
        // explicitly with that password.
        var pairing = try Encryption2(bluetoothName: "ABCDEFGHIJKLMNOPQRST")
        var explicit = try Encryption2(bluetoothName: "ABCDEFGHIJKLMNOPQRST")
        let auth = Data((0x10..<0x20).map { UInt8($0) })
        try pairing.establishPairing(auth16: auth)
        try explicit.establish(
            password16: Data("EFGHIJKLMNOPQRST".utf8),
            auth16: auth
        )
        let plain = Data(hexString: "5AA5003E045B00")!
        XCTAssertEqual(
            try pairing.encryptFrame(counter: 2, plainFrame: plain),
            try explicit.encryptFrame(counter: 2, plainFrame: plain)
        )
    }

    func testInvalidInputsThrow() throws {
        var encryption = try Encryption2(bluetoothName: testName)
        XCTAssertThrowsError(
            try encryption.encryptInitial(plainFrame: Data([0x00, 0x01, 0x02]))
        )
        XCTAssertThrowsError(
            try encryption.establish(password16: Data(count: 15), auth16: Data(count: 16))
        )
        let plain = Data(hexString: "5AA5003E045B00")!
        XCTAssertThrowsError(
            try encryption.encryptFrame(counter: 2, plainFrame: plain)
        )
    }
}

final class FrameBufferTests: XCTestCase {
    func testFragmentedAndCoalescedFrames() {
        var buffer = FrameBuffer()
        // Wire length = length byte + 13; here length 0 -> 13-byte frame.
        let frame = Data(hexString: "5AA500D6BC038F000062FF0000")!
        XCTAssertEqual(frame.count, 13)

        XCTAssertTrue(buffer.append(frame.prefix(5)).isEmpty)
        let completed = buffer.append(frame.suffix(8))
        XCTAssertEqual(completed, [frame])

        let coalesced = buffer.append(frame + frame)
        XCTAssertEqual(coalesced, [frame, frame])
    }

    func testResyncSkipsGarbage() {
        var buffer = FrameBuffer()
        let frame = Data(hexString: "5AA500D6BC038F000062FF0000")!
        let frames = buffer.append(Data([0x00, 0x11, 0x22]) + frame)
        XCTAssertEqual(frames, [frame])
    }
}
