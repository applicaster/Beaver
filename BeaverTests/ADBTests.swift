import Testing
import Foundation
import Security
@testable import BeaverCore

/// D104: ADB's frames and Android's key format, byte for byte.
@Suite("ADB wire")
struct ADBTests {

    @Test("A packet's bytes: header, byte-sum checksum, magic, payload; header reads them back")
    func packetBytes() throws {
        let packet = ADBPacket(command: ADBPacket.cnxn, arg0: 0x01000001, arg1: 0x100000, payload: Data("host::\0".utf8))
        // The notes' example (wire-adb §a).
        #expect(hex(packet.encoded) == "434e584e01000001000010000700000032020000bcb1a7b1686f73743a3a00")
        let header = try ADBPacket.header(packet.encoded)
        #expect(header.command == ADBPacket.cnxn)
        #expect(header.arg0 == 0x01000001)
        #expect(header.arg1 == 0x100000)
        #expect(header.length == 7)
    }

    @Test("A short header, a wrong magic and a length over 1 MiB are refused")
    func headersAreChecked() throws {
        let good = ADBPacket(command: ADBPacket.okay, arg0: 1, arg1: 2, payload: Data()).encoded
        #expect(throws: ADBPacket.Malformed.self) { try ADBPacket.header(good.prefix(23)) }
        var magic = good
        magic[20] ^= 0x01
        #expect(throws: ADBPacket.Malformed.self) { try ADBPacket.header(magic) }
        var long = good
        long.replaceSubrange(12..<16, with: withUnsafeBytes(of: UInt32(ADBPacket.maxPayload + 1).littleEndian, Array.init))
        #expect(throws: ADBPacket.Malformed.self) { try ADBPacket.header(long) }
        long.replaceSubrange(12..<16, with: withUnsafeBytes(of: UInt32(ADBPacket.maxPayload).littleEndian, Array.init))
        #expect(try ADBPacket.header(long).length == ADBPacket.maxPayload)
    }

    @Test("Android's key struct equals python's bytes for a fixed modulus; the payload is base64, the label, one NUL")
    func androidKeyFormat() throws {
        // python3: random.seed(104); n = getrandbits(2048) | 1 << 2047 | 1;
        // struct.pack("<LL256s256sL", 64, (-pow(n, -1, 2**32)) % 2**32, n LE, pow(2, 4096, n) LE, 65537)
        let modulus = try #require(BigUInt(hex: """
            d784c5df6a2fea7c8fc16c114094e2b129cbd326d3fc3cb21fbabececd4286fdc91d1da49907b0d009cfb87b19abda1e0a003d8d918e7e14
            dc9bf8a52e018eeff621e7e84222dae03e6d3d6f894ce5987205e6187762a0b90a6cb16d68da32714c92ac60a0d923512beb42979f15cd1d
            f27cc2935283d36dfc36c8056421e6d341c52ba794de84de33fc3422dcbe01110f9489e6a53fa0cc5e6641cb5467820bc0e52aeda7c3a1c0
            138b59841e3ce26025a70552e53942601adccb0f2aac70eae998164b0447f9b4d1553cfdce84821d200764cab6bc4b0201b9ef9654a4f9d4
            641a7dc43a457647c54e6f4abb5e253d32a7cae9df32756005002635f5bffffb
            """)).bytes(count: 256)
        let python = try #require(Data(base64Encoded: """
            QAAAAM3MjCj7/7/1NSYABWB1Mt/pyqcyPSVeu0pvTsVHdkU6xH0aZNT5pFSW77kBAku8tspkByAdgoTO/TxV0bT5RwRLFpjp6nCsKg/L3BpgQjnl\
            UgWnJWDiPB6EWYsTwKHDp+0q5cALgmdUy0FmXsygP6XmiZQPEQG+3CI0/DPehN6UpyvFQdPmIWQFyDb8bdODUpPCfPIdzRWfl0LrK1Ej2aBgrJJM\
            cTLaaG2xbAq5oGJ3GOYFcpjlTIlvPW0+4NoiQujnIfbvjgEupfib3BR+jpGNPQAKHtqrGXu4zwnQsAeZpB0dyf2GQs3Ovrofsjz80ybTyymx4pRA\
            EWzBj3zqL2rfxYTXd9cK30JNfq9yeBxaLVRifqhowVEMFo389ZyxSXKZ1yZosyrxKnikmANq63mQdxGbwSoqtu6m838Gja68PyNRUaSgU7AI/2Ut\
            nWa+lh3Ngqrybks6Whb7T/PuKDwaFRLtuJCOrD/Xgjx+eyu52a8/0lBeEFcQD9CSnKzCWJJD5FvR/mOe5XlWU6qy63aJlZhPwHONgkQw/4b68mU4\
            VRogVPChMQ2KFC4FgW4VDa8F69vgrrsoak6X/dQU+yOf2Qr2OiergQcYoV2fhT6lalF4n7aoE7Uakxm+shWjhIJy3/KW8/iqwQVg+9WYdhz1QCtz\
            P635bYMmJajiG8dWIYInUQEAAQA=
            """))
        let ours = ADBKey.androidStruct(modulus: modulus, exponent: 65537)
        #expect(ours.count == 524)
        #expect(ours == python)
        #expect(ours[4..<8] == Data([0xcd, 0xcc, 0x8c, 0x28]))   // n0inv 0x288ccccd

        let payload = try ADBTests.key.publicKeyPayload(label: "beaver@test-mac")
        #expect(payload.count < 4096)
        #expect(payload.last == 0)
        let text = String(decoding: payload.dropLast(), as: UTF8.self)
        let parts = text.split(separator: " ")
        #expect(parts.count == 2)
        #expect(parts.last == "beaver@test-mac")
        #expect(Data(base64Encoded: String(parts[0]))?.count == 524)
        #expect(!text.contains("\0"))
    }

    @Test("A token is signed as a SHA-1 digest: Security verifies it against the key rebuilt from the struct")
    func signatureVerifies() throws {
        let key = ADBTests.key
        let token = Data((0..<20).map { UInt8($0 * 7) })
        let signature = try key.sign(token: token)
        #expect(signature.count == 256)
        let (modulus, exponent) = try key.publicKey()
        let android = ADBKey.androidStruct(modulus: modulus, exponent: exponent)
        let rebuilt = try #require(androidPublicKey(android))
        #expect(rebuilt.modulus == modulus && rebuilt.exponent == 65537)
        #expect(verifiesADB(signature, token: token, modulus: rebuilt.modulus))
        #expect(!verifiesADB(signature, token: Data(token.reversed()), modulus: rebuilt.modulus))
        for size in [19, 21, 0] {
            #expect(throws: ADBKey.Failure.self) { try key.sign(token: Data(count: size)) }
        }
        // The stored form signs the same: PKCS#1 v1.5 is deterministic.
        #expect(try ADBKey(der: key.der).sign(token: token) == signature)
        #expect(throws: ADBKey.Failure.self) { try ADBKey(der: Data("not a key".utf8)) }
    }

    /// One key for the tests that don't care which: RSA-2048 generation takes a moment.
    static let key: ADBKey = try! ADBKey.generate()
}

// MARK: - Helpers shared with AndroidRemoteTests

func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

/// PKCS#1 `RSAPublicKey { n, e }`: what `SecKeyCreateWithData` takes for an RSA public key.
func rsaPublicKeyDER(modulus: Data, exponent: UInt32) -> Data {
    func length(_ n: Int) -> [UInt8] { n < 0x80 ? [UInt8(n)] : n < 0x100 ? [0x81, UInt8(n)] : [0x82, UInt8(n >> 8), UInt8(n & 0xff)] }
    func integer(_ bytes: [UInt8]) -> [UInt8] {
        let trimmed = Array(bytes.drop { $0 == 0 })
        let body = trimmed.isEmpty || trimmed[0] >= 0x80 ? [0] + trimmed : trimmed
        return [0x02] + length(body.count) + body
    }
    let body = integer([UInt8](modulus)) + integer(withUnsafeBytes(of: exponent.bigEndian, Array.init))
    return Data([0x30] + length(body.count) + body)
}

/// n (big-endian) and e from Android's 524-byte key struct.
func androidPublicKey(_ data: Data) -> (modulus: Data, exponent: UInt32)? {
    guard data.count == 524 else { return nil }
    let bytes = [UInt8](data)
    return (Data(bytes[8..<264].reversed()), bytes[520..<524].reversed().reduce(0) { $0 << 8 | UInt32($1) })
}

/// What adbd does with a signature: `RSA_verify(NID_sha1, token, 20, …)` with every key it trusts.
func verifiesADB(_ signature: Data, token: Data, modulus: Data) -> Bool {
    let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
    guard let key = SecKeyCreateWithData(rsaPublicKeyDER(modulus: modulus, exponent: 65537) as CFData, attributes, nil) else {
        return false
    }
    return SecKeyVerifySignature(key, .rsaSignatureDigestPKCS1v15SHA1, token as CFData, signature as CFData, nil)
}
