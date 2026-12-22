//
//  CompanionCodecTests.swift
//  BeaverTests
//
//  D104: the Apple TV Companion protocol's pure parts. Every expected value comes from
//  plans/2026-12-12-tv-remote-wire-companion.md ("notes") or from pyatv 0.18.0 / srptools 1.0.1
//  run in a scratch script ("pyatv: <function>"), pasted as hex so a mistake here can't agree
//  with a mistake in the code. CryptoKit signs Ed25519 with randomness and pyatv doesn't, so
//  for sealed messages that carry a signature the test compares every byte but the signature's
//  and the tag's, and checks the signature itself.
//
//  The TV's side of pairing (`SRPServer`, `TVSetup`, `TVVerify`) lives here too: it is what the
//  fake Apple TV answers a real client with.
//

import CryptoKit
import Foundation
import Testing
@testable import BeaverCore

extension Data {
    /// Hex with any whitespace; a typo is a test failure, not a crash.
    init(testHex hex: String) {
        let digits = hex.filter { !$0.isWhitespace }.compactMap(\.hexDigitValue)
        if digits.count % 2 != 0 || digits.count != hex.filter({ !$0.isWhitespace }).count { Issue.record("bad hex \(hex.prefix(20))") }
        self.init(stride(from: 0, to: digits.count - 1, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) })
    }
}

// MARK: - The TV's side

/// srptools' `SRPServerSession`, with the client's helpers: B = (k·v + g^b) mod N, S = (A·v^u)^b mod N.
struct SRPServer {
    let salt: Data
    let publicKey: Data
    private let b: BigUInt, v: BigUInt, B: BigUInt
    private(set) var proof = Data(), sessionKey = Data()
    private var expectedClientProof = Data()

    init(code: String, salt: Data, privateKey: Data) {
        let N = SRPClient.prime
        self.salt = salt
        v = SRPClient.generator.power(SRPClient.passwordHash(salt: salt, username: "Pair-Setup", password: code), modulus: N)
        b = BigUInt(bytes: privateKey)
        B = (SRPClient.multiplier * v + SRPClient.generator.power(b, modulus: N)) % N
        publicKey = B.bytes
    }

    mutating func process(clientPublicKey: Data) {
        let N = SRPClient.prime
        let A = BigUInt(bytes: clientPublicKey)
        let u = SRPClient.scrambler(A, B)
        let S = ((A * v.power(u, modulus: N)) % N).power(b, modulus: N)
        sessionKey = SRPClient.hash(S.bytes)
        expectedClientProof = SRPClient.clientProof(username: "Pair-Setup", salt: salt, A: A, B: B, K: sessionKey)
        proof = SRPClient.serverProof(A: A, clientProof: expectedClientProof, K: sessionKey)
    }

    func verify(clientProof: Data) -> Bool { !expectedClientProof.isEmpty && clientProof == expectedClientProof }
}

struct TVSideError: Error {}

/// The Apple TV's half of pair-setup (pyatv `protocols/companion/server_auth.py`), checking what pyatv's fake doesn't:
/// the client's M5 signature.
struct TVSetup {
    typealias Tag = HAPPairing.Tag
    let tv: HAPPairing.Identity
    /// What M6 names the TV as: opaque bytes, `tv.pairingID`'s unless a test says otherwise.
    var id: Data
    private var srp: SRPServer

    init(code: String, salt: Data, srpKey: Data, tv: HAPPairing.Identity) {
        self.tv = tv
        id = Data(tv.pairingID.utf8)
        srp = SRPServer(code: code, salt: salt, privateKey: srpKey)
    }

    var m2: Data {
        TLV8.encode([(Tag.state, Data([2])), (Tag.salt, srp.salt), (Tag.publicKey, srp.publicKey), (0x1B, Data([1]))])
    }

    var sessionKey: Data { srp.sessionKey }

    /// The TV's proof, or HAP's Authentication error for a wrong code.
    mutating func m4(answering m3: Data) throws -> Data {
        let items = try TLV8.decode(m3)
        guard items[Tag.state] == Data([3]), let a = items[Tag.publicKey], let proof = items[Tag.proof] else { throw TVSideError() }
        srp.process(clientPublicKey: a)
        guard srp.verify(clientProof: proof) else { return TLV8.encode([(Tag.error, Data([2])), (Tag.state, Data([4]))]) }
        return TLV8.encode([(Tag.proof, srp.proof), (Tag.state, Data([4]))])
    }

    /// M6, and the client the TV now knows.
    func m6(answering m5: Data) throws -> (message: Data, client: HAPPairing.Peer) {
        let client = try Self.client(in: m5, sessionKey: sessionKey)
        return (try Self.m6(sessionKey: sessionKey, tv: tv, id: id), client)
    }

    /// The client's identifier and key from M5, its signature checked.
    static func client(in m5: Data, sessionKey: Data) throws -> HAPPairing.Peer {
        let items = try TLV8.decode(m5)
        guard items[Tag.state] == Data([5]), let sealed = items[Tag.encryptedData] else { throw TVSideError() }
        let key = HAPPairing.hkdf(sessionKey, salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info")
        let inner = try TLV8.decode(try HAPPairing.open(sealed, key: key, label: "PS-Msg05"))
        guard let id = inner[Tag.identifier], let publicKey = inner[Tag.publicKey], let signature = inner[Tag.signature] else { throw TVSideError() }
        let deviceX = HAPPairing.hkdf(sessionKey, salt: "Pair-Setup-Controller-Sign-Salt", info: "Pair-Setup-Controller-Sign-Info")
        guard HAPPairing.isValid(signature, for: deviceX + id + publicKey, publicKey: publicKey) else { throw TVSideError() }
        return HAPPairing.Peer(identifier: id, publicKey: publicKey)
    }

    static func m6(sessionKey: Data, tv: HAPPairing.Identity, id: Data? = nil, signingSeed: Data? = nil) throws -> Data {
        let accessoryX = HAPPairing.hkdf(sessionKey, salt: "Pair-Setup-Accessory-Sign-Salt", info: "Pair-Setup-Accessory-Sign-Info")
        let id = id ?? Data(tv.pairingID.utf8)
        let signature = try HAPPairing.sign(accessoryX + id + tv.publicKey, seed: signingSeed ?? tv.seed)
        let inner = TLV8.encode([(Tag.identifier, id), (Tag.publicKey, tv.publicKey), (Tag.signature, signature),
                                 (Tag.name, OPACK.pack(["name": "Living Room", "model": "AppleTV14,1"]))])
        let key = HAPPairing.hkdf(sessionKey, salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info")
        return TLV8.encode([(Tag.state, Data([6])), (Tag.encryptedData, try HAPPairing.seal(inner, key: key, label: "PS-Msg06"))])
    }
}

/// The Apple TV's half of pair-verify, which, unlike pyatv's fake, refuses a client it didn't pair with.
struct TVVerify {
    typealias Tag = HAPPairing.Tag
    let m2: Data
    /// The TV's cipher: known once M2 is made, used once M3 checked out.
    let cipher: HAPPairing.FrameCipher
    private let shared: Data, key: Data, clientEphemeral: Data, tvEphemeral: Data

    init(answering m1: Data, ephemeral: Curve25519.KeyAgreement.PrivateKey, tv: HAPPairing.Identity, id: Data? = nil) throws {
        let items = try TLV8.decode(m1)
        guard items[Tag.state] == Data([1]), let clientEphemeral = items[Tag.publicKey] else { throw TVSideError() }
        self.clientEphemeral = clientEphemeral
        tvEphemeral = ephemeral.publicKey.rawRepresentation
        shared = try HAPPairing.sharedSecret(ephemeral, clientEphemeral)
        key = HAPPairing.hkdf(shared, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info")
        cipher = HAPPairing.FrameCipher(encryptKey: HAPPairing.hkdf(shared, salt: "", info: "ServerEncrypt-main"),
                                        decryptKey: HAPPairing.hkdf(shared, salt: "", info: "ClientEncrypt-main"))
        let id = id ?? Data(tv.pairingID.utf8)
        let signature = try HAPPairing.sign(tvEphemeral + id + clientEphemeral, seed: tv.seed)
        let sealed = try HAPPairing.seal(TLV8.encode([(Tag.identifier, id), (Tag.signature, signature)]), key: key, label: "PV-Msg02")
        m2 = TLV8.encode([(Tag.state, Data([2])), (Tag.publicKey, tvEphemeral), (Tag.encryptedData, sealed)])
    }

    /// M4, and the TV's cipher when the client is one it paired with.
    func m4(answering m3: Data, clients: [HAPPairing.Peer]) throws -> (message: Data, cipher: HAPPairing.FrameCipher?) {
        let items = try TLV8.decode(m3)
        guard items[Tag.state] == Data([3]), let sealed = items[Tag.encryptedData] else { throw TVSideError() }
        let inner = try TLV8.decode(try HAPPairing.open(sealed, key: key, label: "PV-Msg03"))
        guard let id = inner[Tag.identifier], let signature = inner[Tag.signature] else { throw TVSideError() }
        guard let client = clients.first(where: { $0.identifier == id }),
              HAPPairing.isValid(signature, for: clientEphemeral + id + tvEphemeral, publicKey: client.publicKey) else {
            // HAP's answer to an unknown client (see `HAPPairing.checkVerifyM4`).
            return (TLV8.encode([(Tag.error, Data([2])), (Tag.state, Data([4]))]), nil)
        }
        return (TLV8.encode([(Tag.state, Data([4]))]), cipher)
    }
}

// MARK: - Tests

// SRP is heavy in a debug build: one at a time leaves the other suites their CPU.
@Suite("Companion codecs", .serialized)
struct CompanionCodecTests {
    typealias Tag = HAPPairing.Tag

    // MARK: OPACK

    @Test
    func opackNotesVectors() throws {
        // Notes §3 example 1, as pyatv packs it (with a back-reference `a1`); Beaver writes the repeat literally.
        let hidC: OPACK.Value = ["_i": "_hidC", "_t": 2, "_c": ["_hBtS": 1, "_hidC": 6], "_x": 1234]
        let withPointer = Data(testHex: "e4 425f69 455f68696443 425f74 0a 425f63 e2 455f6842745309 a1 0e 425f78 31d204")
        #expect(try OPACK.unpack(withPointer) == hidC)
        let literal = Data(testHex: "e4 425f69 455f68696443 425f74 0a 425f63 e2 455f6842745309 455f68696443 0e 425f78 31d204")
        #expect(OPACK.pack(hidC) == literal)
        #expect(try OPACK.unpack(literal) == hidC)
        #expect(hidC["_c"]?["_hidC"] == .int(6))
        #expect(hidC["_nope"] == nil)

        let m1: OPACK.Value = ["_pd": .data(Data(testHex: "000100060101")), "_pwTy": 1]
        #expect(OPACK.pack(m1) == Data(testHex: "e2 435f7064 76 000100060101 455f7077547909"))

        let interest: OPACK.Value = ["_i": "_interest", "_t": 1, "_c": ["_regEvents": ["_iMC"]], "_x": 70000]
        let interestBytes = Data(testHex: "e4 425f69 495f696e746572657374 425f74 09 425f63 e1 4a5f7265674576656e7473 d1 445f694d43 425f78 32 70110100")
        #expect(OPACK.pack(interest) == interestBytes)
        #expect(try OPACK.unpack(interestBytes) == interest)

        let skip: OPACK.Value = ["_mcc": 7, "_skpS": -10.0]
        #expect(OPACK.pack(skip) == Data(testHex: "e2 445f6d6363 0f 455f736b7053 36 00000000000024c0"))

        #expect(try OPACK.unpack(Data(testHex: "d4 43666f6f 43626172 a0 a1")) == ["foo", "bar", "foo", "bar"])
        #expect(OPACK.pack(["foo", "bar", "foo", "bar"]) == Data(testHex: "d4 43666f6f 43626172 43666f6f 43626172"))
        #expect(try OPACK.unpack(Data(testHex: "df 4161 03")) == ["a"])
    }

    @Test
    func opackEachTagBothWays() throws {
        // pyatv: opack.pack
        let cases: [(OPACK.Value, String)] = [
            (.null, "04"), (true, "01"), (false, "02"),
            (.uuid(UUID(uuidString: "12345678-9abc-def0-1234-56789abcdef0")!), "05 123456789abcdef0123456789abcdef0"),
            (1.5, "36 000000000000f83f"),
            ("é", "42 c3a9"),
            (.string(String(repeating: "x", count: 33)), "61 21" + String(repeating: "78", count: 33)),
            (.string(String(repeating: "a", count: 256)), "62 0001" + String(repeating: "61", count: 256)),
            (.data(Data(repeating: 1, count: 33)), "91 21" + String(repeating: "01", count: 33)),
            (.data(Data(repeating: 2, count: 256)), "92 0001" + String(repeating: "02", count: 256)),
            (.array((0..<15).map { .int($0) }), "df 08090a0b0c0d0e0f1011121314151603"),
            (.dictionary((0..<15).map { .init(key: .string(String($0)), value: .int(Int64($0))) }),
             "ef 413008 413109 41320a 41330b 41340c 41350d 41360e 41370f 413810 413911 42313012 42313113 42313214 42313315 42313416 03"),
            (["_c": [:], "_t": 3], "e2 425f63 e0 425f74 0b"),
        ]
        for (value, hex) in cases {
            #expect(OPACK.pack(value) == Data(testHex: hex), "\(hex.prefix(12))")
            #expect(try OPACK.unpack(Data(testHex: hex)) == value, "\(hex.prefix(12))")
        }
        // Decode only: −1, float32, absolute time, 3-byte string length, pyatv's 4-byte data length, a long back-reference.
        #expect(try OPACK.unpack(Data(testHex: "07")) == .int(-1))
        #expect(try OPACK.unpack(Data(testHex: "35 0000c03f")) == .double(1.5))
        #expect(try OPACK.unpack(Data(testHex: "06 0000000000005940")) == .date(Date(timeIntervalSinceReferenceDate: 100)))
        #expect(OPACK.pack(.date(Date(timeIntervalSinceReferenceDate: 100))) == Data(testHex: "06 0000000000005940"))
        #expect(try OPACK.unpack(Data(testHex: "63 030000 616263")) == "abc")
        #expect(try OPACK.unpack(Data(testHex: "93 02000000 abcd")) == .data(Data([0xab, 0xcd])))
        #expect(try OPACK.unpack(Data(testHex: "d3 4161 4162 c1 01")) == ["a", "b", "b"])
        // Sized ints are in the back-reference table; small ints, containers and booleans aren't.
        #expect(try OPACK.unpack(Data(testHex: "d4 30 7f 09 01 a0")) == [127, 1, true, 127])
    }

    @Test
    func opackIntegersAreSigned() throws {
        // The notes' rule (#2957): the smallest of int8/16/32/64 whose signed range holds the value; little-endian.
        let cases: [(Int64, String)] = [
            (0, "08"), (39, "2f"), (40, "30 28"), (127, "30 7f"), (128, "31 8000"), (-1, "30 ff"), (-128, "30 80"),
            (-129, "31 7fff"), (32767, "31 ff7f"), (32768, "32 00800000"), (0xFF80, "32 80ff0000"),
            (Int64(Int32.max), "32 ffffff7f"), (1 << 31, "33 0000008000000000"), (1 << 32, "33 0000000001000000"),
            (Int64.min, "33 0000000000000080"), (Int64.max, "33 ffffffffffffff7f"),
        ]
        for (number, hex) in cases {
            #expect(OPACK.pack(.int(number)) == Data(testHex: hex), "\(number)")
            #expect(try OPACK.unpack(Data(testHex: hex)) == .int(number), "\(number)")
        }
        // What tvOS answers for pyatv's XID 0xFF80 (notes §3): `30 80` reads −128.
        #expect(try OPACK.unpack(Data(testHex: "31 80ff")) == .int(-128))
    }

    @Test
    func opackRefusesWhatItCantRead() {
        let bad = [
            "", "e1 4161", "45 5f68", "91 ff 00", "df 4161", "ef 4161", "a0", "d2 4161 a5", "c1", "c2 0000",
            "00", "03", "34 00", "6f 6100", "41 ff", "94 ffffffffffffffff", "64 ffffffff 61",
            "05 0102", "33 01", "36 00",
        ]
        for hex in bad {
            #expect(throws: OPACK.Failure.self, "\(hex)") { try OPACK.unpack(Data(testHex: hex)) }
        }
        let deepest = Data(repeating: 0xD1, count: OPACK.depthLimit) + Data([0x08])
        #expect((try? OPACK.unpack(deepest)) != nil)
        #expect(throws: OPACK.Failure.tooDeep) { try OPACK.unpack(Data(repeating: 0xD1, count: OPACK.depthLimit + 1) + Data([0x08])) }
        #expect(throws: OPACK.Failure.tooDeep) { try OPACK.unpack(Data(repeating: 0xE1, count: 1000)) }
        // A 100 000-deep endless array is refused at the limit, not by the stack.
        #expect(throws: OPACK.Failure.tooDeep) { try OPACK.unpack(Data(repeating: 0xDF, count: 100_000)) }
    }

    // MARK: TLV8

    @Test
    func tlv8SplitsAndJoins() throws {
        #expect(HAPPairing.setupM1 == Data(testHex: "000100 060101"))
        let long = Data((0..<600).map { UInt8($0 % 251) })
        let encoded = TLV8.encode([(Tag.state, Data([3])), (Tag.publicKey, long), (Tag.proof, Data())])
        #expect(encoded.count == 3 + 3 * 2 + 600 + 2)
        #expect(encoded[3...4] == Data([0x03, 0xFF]) && encoded[260...261] == Data([0x03, 0xFF]) && encoded[517...518] == Data([0x03, 90]))
        let decoded = try TLV8.decode(encoded)
        #expect(decoded == [Tag.state: Data([3]), Tag.publicKey: long, Tag.proof: Data()])
        #expect(try TLV8.decode(Data()) == [:])
        #expect(throws: (any Error).self) { try TLV8.decode(Data([0x06])) }
        #expect(throws: (any Error).self) { try TLV8.decode(Data([0x06, 0x02, 0x01])) }
    }

    // MARK: SRP

    private static let salt = Data(1...16)
    private static let notesA = Data(testHex: """
        c95341372ca4d0b469f87c0ae37bda635713223b577ef5e8d64a959a54e5395722fea50e71bbd44306055760924a64885805ae13545fcfc7e65f4e7b75c765a1
        12d267f79bffb8353d96ae81cfa64ca7eb687a5dba4cf223b21e1362489ca3e056254b25f610c00643490ea19944f6d3d0872bdcc5fc338bebc8936f30b69592
        4e117f364a4cfc3898eeaa1a4bb98957df8eb046eba3cf42558138ca616a1dc7991426292dd258693bbd4c11816e3064e4a7c536f7255ae61735db25e3cf0349
        eb8b3e9848d0aa572b0f809d8983f1b280581aba96104422fcf088b698f8d899115a5653cc473e87f5e45552a5a126c8b7fc273bd2cd12bfb15ff3501a572b17
        608f16c33f6e971081f3af1be37a0a96748f60d204e935f6a5d2a71303aea434b45bcb9ab6b4444208d3fdf7a00c07a3ba2a09b56b578170c78ba1573ca26924
        06ba8d461e43bb3d160f0024a388d7234236537e29c3604f666c69d7244eae29a0e8b9fa5ee490890e5892973fa535707fbe8f06e90dcbb99c7b39b5eb2b45fb
        """)
    private static let notesB = Data(testHex: """
        8a68cfc16b39274055a396a1a40a759507f18481c85d4411bb79b271d4a4aba06cf71fdf0caa2fb36ac6b38244d5d9276d50e3384303ddecd30025bf257d9ddb
        2993ce493d0d8445b63f00b722d850bcf9e0a3392cf1224a67c96cceebfb246f531c96b7c3805b88491c282e082b7988cc2a4bfc7a46518be930607382da2f7d
        56285784ad468ac2166fe49bce3278568eefd46a4a88060f10d1a760a3a7d201c790dee6fd10fb3f96bce4964ca1e39f3d0b5ed2d8dba704554d2979d62fe2d2
        3199f115fab5c5d443711cfff89021e9197a0896143f070dbcec089a6f32367f9835c62022816f0ce5b2d9436b644cee64db289f528ee0ec08492a3a864b68cf
        dc5b5c23d594e2634000b89481392d6dfceff67183a86921321bf67a8180d89efb319bd50f094545830fadcc79d1ee1b7a4d85e74a934f93e06b214ce1f72eaf
        ebd7d39f2818fd728f0bad1a9480c8c7bcd02128b27528eecc1377924a67279191d3210f64c290ba376b50ec5b62e098ba1c2d0f91a276c65935461eb57be4ed
        """)
    private static let notesK = Data(testHex: "9479a5eb47bd1d3ca04e97a69a1ad26291c86fb18a16eaf17466e23f40e6a816600ad2ce5c42e0655a011707c2a442a382e68687afa805ea2fe0a524da9f5299")
    private static let notesM1 = Data(testHex: "2e173d16f4c026ebf0738e47a88b0a89d53436fa4276e89fa2912977095060894c19d4d54864532aba34443bb1878b3dd9ff640903d237d7d4f0680e2882dbfd")
    private static let notesM2 = Data(testHex: "638d54dc96af41842d272fd4495889b19d58c655c3782cdd4fc27f26e67455bbef188c9e003a8d3081f953731ce1d6d19b2684e746a42270a145c978310206c9")

    @Test
    func srpConstants() {
        // Notes §4 "Precomputed constants".
        #expect(SRPClient.multiplier == BigUInt(hex: "a9c2e2559bf0ebb53f0cbbf62282906bede7f2182f00678211fbd5bde5b285033a4993503b87397f9be5ec02080fedbc0835587ad039060879b8621e8c3659e0"))
        #expect(SRPClient.prime.bytes.count == 384)
        // x for the notes' salt and PIN 1111.
        #expect(SRPClient.passwordHash(salt: Self.salt, username: "Pair-Setup", password: "1111")
                == BigUInt(hex: "430c95770d3e2060db8331782c648dba7e073b13ad6cb0dfa7ace5f6abac25e1e5ff3aac1a5e9713edf1ea434b60cb0f9af4fcf2347effcc7a88ca70cd0f782d"))
        #expect(SRPClient.scrambler(BigUInt(bytes: Self.notesA), BigUInt(bytes: Self.notesB))
                == BigUInt(hex: "938b50b41f468f62790e46a42953dde34a004394c513d29ffbdd65ac4ee388ba2916f2891b0b82ca36bcd989dfee988e19a13d370171e3bb587fb0c5ceb20f65"))
    }

    /// Notes §4 "Full vector" (a = 32×11, b = 32×aa, salt 01…10, PIN 1111), through the pair-setup messages.
    @Test
    func pairSetupClientAgainstTheNotesVector() throws {
        let m2 = TLV8.encode([(Tag.state, Data([2])), (Tag.salt, Self.salt), (Tag.publicKey, Self.notesB), (0x1B, Data([1]))])
        let (m3, srp) = try HAPPairing.setupM3(answering: m2, code: "1111", srpKey: Data(repeating: 0x11, count: 32))
        #expect(try TLV8.decode(m3) == [Tag.state: Data([3]), Tag.publicKey: Self.notesA, Tag.proof: Self.notesM1])
        #expect(srp.publicKey == Self.notesA && srp.proof == Self.notesM1 && srp.sessionKey == Self.notesK)

        try HAPPairing.checkSetupM4(TLV8.encode([(Tag.state, Data([4])), (Tag.proof, Self.notesM2)]), srp: srp)

        var tampered = Self.notesM2
        tampered[63] ^= 1
        #expect(throws: HAPPairing.Failure.notAuthentic) {
            try HAPPairing.checkSetupM4(TLV8.encode([(Tag.state, Data([4])), (Tag.proof, tampered)]), srp: srp)
        }
        #expect(throws: HAPPairing.Failure.wrongCode) {
            try HAPPairing.checkSetupM4(TLV8.encode([(Tag.error, Data([2])), (Tag.state, Data([4]))]), srp: srp)
        }
        // A real TV adds a back-off to a wrong code (#2837); it is still a wrong code.
        #expect(throws: HAPPairing.Failure.wrongCode) {
            try HAPPairing.checkSetupM4(TLV8.encode([(Tag.error, Data([2])), (Tag.backOff, Data([16])), (Tag.state, Data([4]))]), srp: srp)
        }
        #expect(throws: HAPPairing.Failure.self) { try HAPPairing.checkSetupM4(TLV8.encode([(Tag.state, Data([4]))]), srp: srp) }
        #expect(throws: HAPPairing.Failure.self) {
            try HAPPairing.checkSetupM4(TLV8.encode([(Tag.state, Data([2])), (Tag.proof, Self.notesM2)]), srp: srp)
        }
    }

    @Test
    func pairSetupM2Refusals() {
        let key = Data(repeating: 0x11, count: 32)
        #expect(throws: HAPPairing.Failure.backOff(seconds: 300)) {
            try HAPPairing.setupM3(answering: TLV8.encode([(Tag.error, Data([3])), (Tag.backOff, Data([0x2C, 0x01])), (Tag.state, Data([2]))]),
                                   code: "1111", srpKey: key)
        }
        #expect(throws: HAPPairing.Failure.refused(code: 6)) {
            try HAPPairing.setupM3(answering: TLV8.encode([(Tag.error, Data([6])), (Tag.state, Data([2]))]), code: "1111", srpKey: key)
        }
        #expect(throws: HAPPairing.Failure.self) {
            try HAPPairing.setupM3(answering: TLV8.encode([(Tag.state, Data([2])), (Tag.publicKey, Self.notesB)]), code: "1111", srpKey: key)
        }
        #expect(throws: HAPPairing.Failure.self) { try HAPPairing.setupM3(answering: Data([0x06, 0x05]), code: "1111", srpKey: key) }
    }

    @Test("A message of many tiny values is refused before it fills memory")
    func opackIsBounded() throws {
        #expect(try OPACK.unpack(Data([0xDF] + [UInt8](repeating: 0x08, count: OPACK.valueLimit - 1) + [0x03])) != .null)
        #expect(throws: OPACK.Failure.tooMany) {
            try OPACK.unpack(Data([0xDF] + [UInt8](repeating: 0x08, count: 1 << 20) + [0x03]))
        }
    }

    @Test("3,000 references to one 200,000-byte object: refused before they are copied; a 16-byte integer is read")
    func plistReaderCountsSharedBytes() throws {
        func bigEndian(_ value: Int, _ width: Int) -> [UInt8] { (0..<width).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        func plist(_ objects: [[UInt8]]) -> Data {
            var out = [UInt8]("bplist00".utf8), offsets: [Int] = []
            for object in objects {
                offsets.append(out.count)
                out += object
            }
            let table = out.count
            for offset in offsets { out += bigEndian(offset, 4) }
            return Data(out + [UInt8](repeating: 0, count: 6) + [4, 1] + bigEndian(objects.count, 8) + bigEndian(0, 8) + bigEndian(table, 8))
        }
        let bomb = plist([[0xAF, 0x12] + bigEndian(3_000, 4) + [UInt8](repeating: 1, count: 3_000),
                          [0x4F, 0x12] + bigEndian(200_000, 4) + [UInt8](repeating: 7, count: 200_000)])
        let start = ContinuousClock.now
        #expect(throws: RTIPayload.Failure.malformed) { try RTIPayload.read(bomb) }
        #expect(start.duration(to: .now) < .seconds(2))

        #expect(try RTIPayload.read(plist([[0x14] + bigEndian(0, 8) + bigEndian(7, 8)])) == .int(7))
        let foundation = try PropertyListSerialization.data(fromPropertyList: ["n": UInt64.max, "s": "x"], format: .binary, options: 0)
        #expect(try RTIPayload.read(foundation)["s"] == .string("x"))
        #expect(try RTIPayload.read(foundation)["n"] == .real(Double(UInt64.max)))
    }

    @Test
    func srpRefusesAZeroServerKey() {
        var srp = SRPClient(username: "Pair-Setup", password: "1111", privateKey: Data(repeating: 0x11, count: 32))
        // The last two are longer than N: they would trap in `bytes(count: 384)` if they got that far.
        for b in [Data(), Data([0]), Data(count: 384), SRPClient.prime.bytes, (SRPClient.prime + BigUInt(1)).bytes,
                  Data(repeating: 0xFF, count: 385), Data(repeating: 0xFF, count: 60_000)] {
            #expect(throws: (any Error).self) { try srp.process(salt: Self.salt, serverPublicKey: b) }
        }
        #expect(!srp.verify(serverProof: Self.notesM2))
    }

    @Test
    func srpWrongCodeDoesNotVerify() throws {
        var srp = SRPClient(username: "Pair-Setup", password: "1112", privateKey: Data(repeating: 0x11, count: 32))
        try srp.process(salt: Self.salt, serverPublicKey: Self.notesB)
        #expect(srp.publicKey == Self.notesA)
        #expect(srp.proof != Self.notesM1)
        #expect(!srp.verify(serverProof: Self.notesM2))
    }

    /// pyatv: srptools `SRPClientSession` / `SRPServerSession` with a = c800 11…, b = 303e00 aa…, where A, B and S each
    /// start with a zero byte: srptools hashes A and B (in M1, M2) and S (for K) without it, and pads only inside k and u.
    @Test
    func srpHashesLeadingZerosAsSrptoolsDoes() throws {
        let A = Data(testHex: """
            84d14efd84411d6c38ff7f51bc11b07c2a36c570eb8755de21db217e1ed1e50b76e33315c6af7ad158100c236a7f539208637779c853fee094024bd9796bc9
            c0b21f90fa633876b4db3cde7f47781e639f7c2e1b9237455c2b188864b9bf52b041aaba3ae0c0e8e612601a4c0b08f338523d889ca60c170d61a5d7284b33
            878050ccb590aaf9ae79a19521cc20872189877383919f0f0cf962cc098ec3b49f1d44f1db1cd471d671535e619387e86ae53095f72c793d20d864a80ec936
            b3bb1822ceebc3b545c77b5f522fb8739e708946f46e7cfc872b15eb057dfc93902bfbc40d5ec07be5d34e3c4b47669892fe3edbdb2183543fb4cabf1a7f35
            3befcd7dfd57683a3e2e4fc6ba68345167671fcbfde961812853f10ed3c1279390630a70a8c08b3bc44e37f051a197ee2274f0620ca0cdd3e9c3ccf9b407c3
            a1048d476524e96e0ab4b6500092f8221b164ac59ac526b6d508bd1e312de6a44172682ab28090c99d2057a5c219bc7b992dc77e33ebe1a3dc530b7a7ab8b5
            d2b14a25a5
            """)
        let B = Data(testHex: """
            d83247c33e629fd6aa107e4c379db2bf11e6e1e97d580b6fae8180cfa97a190dbb3a3e0f12c712ce2a9017f595353639c393746f6be17af89d7d89aef7bbdb
            dc7708449a8cb802b0b1fa2dc7c3a03a91abf5217a9d858dd3f64666a62f3967d8aa87607709734c4ad58856e96bc1c5a9874230a59b95e0d85dbf8c09128f
            10e332ee7d9a8d4d351f87633265b0dca4ebeaa4cce79dfc7cef922c76b84d859024d53c82bd5e86427848249bd0b2bc9a900f32ed86263ed49f9be449bae3
            eae6d7073721027dbb8017a2f8eb9f0afcefd74cd7e6f82a3e1f7c63f7531d8a3e88521de8e50c965460d0f379402c083aaef4b93528175454ee79062551c0
            b9ddec396fecb318bc9b491a0bd6f5ca4262b32973301a7abc688b92e8a4efeaecc1f343f0dfa135534ba6f87d3302440c1426b067dc0303c643827f4e5cab
            f9ed620ed3b80f58a9ce7a956df86bc50693bd5c26336fa3573ea0c35b990ddc54f931cc902cf96c670f13f50900a428b8d24278c59b5c659f65973c755234
            d6db2eff52
            """)
        #expect(A.count == 383 && B.count == 383)
        var srp = SRPClient(username: "Pair-Setup", password: "1111", privateKey: Data(testHex: "c800" + String(repeating: "11", count: 30)))
        // The TV may well send B padded to 384 bytes: it must hash the same.
        try srp.process(salt: Self.salt, serverPublicKey: Data([0]) + B)
        #expect(srp.publicKey == A)
        #expect(srp.sessionKey == Data(testHex: "28e90568308b3cc0387d6f3243daa6edb02bf57d180b526b8c2cba627ab3c5a7e0478d5ae1d35202f02c45d36a774ea9a013448a31ddcb5651a32c74a6038ceb"))
        #expect(srp.proof == Data(testHex: "e606748512493eced4b89b03f57b72fac7594ef9afa30d1336698f0f9fdd14849c40ab04a8dfc22f1dfa769bfeba2e2aee4d1fe573ae10b5a08b2641ba18eb04"))
        #expect(srp.verify(serverProof: Data(testHex: "009c031f242807fe7879ba9a8c7f2dec81f984de556816def4bd45a8e0f0a782095dce23b1071da2df1757bfe7528b93ac342e1ff7b8a44031f686c22e7d2145")))
    }

    /// The TV's side against the same notes vector.
    @Test
    func srpServerAgainstTheNotesVector() {
        var server = SRPServer(code: "1111", salt: Self.salt, privateKey: Data(repeating: 0xAA, count: 32))
        #expect(server.publicKey == Self.notesB)
        server.process(clientPublicKey: Self.notesA)
        #expect(server.verify(clientProof: Self.notesM1))
        #expect(!server.verify(clientProof: Self.notesM2))
        #expect(server.proof == Self.notesM2 && server.sessionKey == Self.notesK)
    }

    // MARK: Pair-setup M5 / M6

    private static let clientSeed = Data(repeating: 0x22, count: 32)
    private static let pairingID = "6f1c3a52-8d47-4e0b-9b1e-2a3c4d5e6f70"
    private static let tvID = "5D797FD3-3538-427E-A47B-A32FC6CF3A6A"
    private static let tvLTPK = Data(testHex: "e734ea6c2b6257de72355e472aa05a4c487e6b463c029ed306df2f01b5636b58")
    private static func me() throws -> HAPPairing.Identity { try HAPPairing.Identity(seed: clientSeed, pairingID: pairingID) }
    private static func tv() throws -> HAPPairing.Identity { try HAPPairing.Identity(seed: Data(repeating: 0xAA, count: 32), pairingID: tvID) }

    /// pyatv: `SRPAuthHandler.step3(name="Beaver")` with the seed 32×22, the pairing id above and the notes' K.
    private static let pyatvM5 = Data(testHex: """
        06010505a9340834222e0be4f27060763ec6a484159c26f8f03cf6972290754ae2a84f1055dd4585ffdd1928aee6aa64cfdd0973ab4e83bf249a0035f2fab450c5913376a0a6229d72
        68f71e850ab115523fc520a3707c1193902bde74fa653df4566481dc68fea6ac9e57e63ea479f79a32e0ae7d02355f700df5ee18fcf087819267f6f785a466d73d473baeddf2273d5c
        972eb9aeee965b8db5dd600754e3047d555e4b6c11ce3add6647d06d
        """)

    @Test
    func pairSetupM5MatchesPyatv() throws {
        let me = try Self.me()
        #expect(me.publicKey == Data(testHex: "a09aa5f47a6759802ff955f8dc2d2a14a5c99d23be97f864127ff9383455a4f0"))
        // pyatv: hkdf_expand of the notes' K.
        let sessionKey = HAPPairing.hkdf(Self.notesK, salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info")
        #expect(sessionKey == Data(testHex: "f66dd9bec7740b64e4743601697b21ee6ef526a2ca6e8209846b51ca52974783"))
        let deviceX = HAPPairing.hkdf(Self.notesK, salt: "Pair-Setup-Controller-Sign-Salt", info: "Pair-Setup-Controller-Sign-Info")
        #expect(deviceX == Data(testHex: "9bab8cf9f47ecd7a6b61f0a2c3b7916ff7765509e96ed1e7b096d6e9936e7150"))

        let m5 = try HAPPairing.setupM5(sessionKey: Self.notesK, identity: me, name: "Beaver")
        let items = try TLV8.decode(m5), theirs = try TLV8.decode(Self.pyatvM5)
        #expect(items[Tag.state] == Data([5]))
        let sealed = try #require(items[Tag.encryptedData]), pyatvSealed = try #require(theirs[Tag.encryptedData])
        // Plaintext: 01 id(36) | 03 key(32) | 0A sig(64) at 74..<138 | 11 name(13) | then the tag.
        #expect(sealed.count == pyatvSealed.count)
        #expect(sealed.prefix(74) == pyatvSealed.prefix(74))
        #expect(sealed[138..<153] == pyatvSealed[138..<153])

        let inner = try TLV8.decode(try HAPPairing.open(sealed, key: sessionKey, label: "PS-Msg05"))
        #expect(inner[Tag.identifier] == Data(Self.pairingID.utf8))
        #expect(inner[Tag.publicKey] == me.publicKey)
        #expect(inner[Tag.name] == Data(testHex: "e1 446e616d65 46426561766572"))
        #expect(HAPPairing.isValid(try #require(inner[Tag.signature]), for: deviceX + Data(Self.pairingID.utf8) + me.publicKey, publicKey: me.publicKey))

        // The TV's side reads pyatv's M5 and checks pyatv's signature.
        #expect(try TVSetup.client(in: Self.pyatvM5, sessionKey: Self.notesK) == HAPPairing.Peer(identifier: Data(Self.pairingID.utf8), publicKey: me.publicKey))
    }

    /// pyatv: `CompanionServerAuth._m5_setup` (the TV seed 32×aa, its identifier) answering the M5 above.
    private static let pyatvM6 = Data(testHex: """
        06010605ff0c3642ac647baa0cf4fac8a59b0494a6516df70e49f64acfe8dfd9601349d874d2e977a96bd7fb5255633d1a4ab6270a795a6241ee173b5d09a52f45ce5d4c34319d96a4
        6d95aed9a7a6d24874ce51a3fbe8e6d952f0fdd1512b60430aa294fce4c4a2fc2018b06fd4c6ddb27dc6521746dd573f8662541315c988c41a3f7a805f036f65cc90585a62f29c34c4
        2b1fdabd1efedac811cc1883b419fc3a989d246601974f521663ab93c9b439d6cf9d1b1cb3bb67a96a73939bd05234b78eef70f4de00ba21d760addf9336d74f49b5b76af01a8a5fc0
        607ead83793a8d85a0fc0c0053cbdb74d33c1e8ff8f63eb3adf2480e085f9e596cc948d0808ebfc5740522ceb237f16a28b57b78c3148947ed0a02684c70bdd03de09435291b11e4dd
        309cb59f
        """)

    @Test
    func pairSetupM6IsChecked() throws {
        let peer = try HAPPairing.setupPeer(answering: Self.pyatvM6, sessionKey: Self.notesK)
        #expect(peer == HAPPairing.Peer(identifier: Data(Self.tvID.utf8), publicKey: Self.tvLTPK))

        var tampered = Self.pyatvM6
        tampered[tampered.count - 1] ^= 1
        #expect(throws: HAPPairing.Failure.notAuthentic) { try HAPPairing.setupPeer(answering: tampered, sessionKey: Self.notesK) }
        #expect(throws: HAPPairing.Failure.notAuthentic) {
            try HAPPairing.setupPeer(answering: Self.pyatvM6, sessionKey: Data(repeating: 0, count: 64))
        }
        // Sealed with the right key but signed by another key.
        let forged = try TVSetup.m6(sessionKey: Self.notesK, tv: Self.tv(), signingSeed: Data(repeating: 0xBB, count: 32))
        #expect(throws: HAPPairing.Failure.notAuthentic) { try HAPPairing.setupPeer(answering: forged, sessionKey: Self.notesK) }
        #expect(try HAPPairing.setupPeer(answering: TVSetup.m6(sessionKey: Self.notesK, tv: Self.tv()), sessionKey: Self.notesK) == peer)
        #expect(throws: HAPPairing.Failure.self) {
            try HAPPairing.setupPeer(answering: TLV8.encode([(Tag.state, Data([6]))]), sessionKey: Self.notesK)
        }
    }

    // MARK: Pair-verify

    private static let clientEphemeral = Data(repeating: 0x33, count: 32)
    /// pyatv: `CompanionServerAuth._m1_verify` (its X25519 key is the seed 32×aa) answering the client key 32×33.
    private static let pyatvVerifyM2 = Data(testHex: """
        060102032014ca9e4d387bccf35746e0407daaacc6b28a4f8445ef5a5158894db983e240700578d27b2c811790f968d7d1e7a1bbe168ac9b216fb270ab3c9815522c88930d80f4ca4b
        59aef28a4f0f80ad8e61962a828a77f77fee3e5ebac406e49bbe1268b6892697f115e48048ed9a99cdf834b6fce7c7e28274a5db204fd407c6695dbbae6550e974523879785442abe4
        a2f56614981af3670cd958cc91
        """)
    /// pyatv: `SRPAuthHandler.verify1` answering that M2 (the sealed part of its M3).
    private static let pyatvVerifyM3Sealed = Data(testHex: """
        0bf4c9c11c8303e4c8ad9296b5e6b1c2730fd2f076e1cd583a5893a2949990e2b3e26476644e9deec8bad298f709acb476ca6d0427b7cf5dc4d1a0f657ca3242b112aeaa50b52ab1ae
        575deab98e54f1127487292ad669eb0cbaf9e8e7a93fe53b9fbc0e38d67dfdb263224050a5ec03a2b35f406574a06d
        """)

    @Test
    func pairVerifyMatchesPyatv() throws {
        let ephemeral = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.clientEphemeral)
        let m1 = HAPPairing.verifyM1(ephemeral: ephemeral)
        #expect(m1 == Data(testHex: "060101 0320 7b0d47d93427f8311160781c7c733fd89f88970aef490d8aa0ee19a4cb8a1b14"))

        let peer = HAPPairing.Peer(identifier: Data(Self.tvID.utf8), publicKey: Self.tvLTPK)
        let (m3, cipher) = try HAPPairing.verifyM3(answering: Self.pyatvVerifyM2, ephemeral: ephemeral, identity: Self.me(), peer: peer)
        let items = try TLV8.decode(m3)
        #expect(items[Tag.state] == Data([3]))
        let sealed = try #require(items[Tag.encryptedData])
        // Plaintext: 01 id(36) | 0A sig(64) at 40..<104 | then the tag.
        #expect(sealed.count == Self.pyatvVerifyM3Sealed.count && sealed.prefix(40) == Self.pyatvVerifyM3Sealed.prefix(40))
        let pvKey = Data(testHex: "1a50cd26e9d14172515b5701e804ad1562412232d75850b80237e870bb708fab")   // pyatv: hkdf_expand
        let inner = try TLV8.decode(try HAPPairing.open(sealed, key: pvKey, label: "PV-Msg03"))
        #expect(inner[Tag.identifier] == Data(Self.pairingID.utf8))
        let tvEphemeral = Data(testHex: "14ca9e4d387bccf35746e0407daaacc6b28a4f8445ef5a5158894db983e24070")
        let signed = ephemeral.publicKey.rawRepresentation + Data(Self.pairingID.utf8) + tvEphemeral
        #expect(HAPPairing.isValid(try #require(inner[Tag.signature]), for: signed, publicKey: try Self.me().publicKey))
        // pyatv: `verify2("", "ClientEncrypt-main", "ServerEncrypt-main")`.
        #expect(cipher.encryptKey.withUnsafeBytes { Data($0) } == Data(testHex: "011994b62f2977f36a95311c989dc005bad81db79e1a53787cd7992db16bc39c"))
        #expect(cipher.decryptKey.withUnsafeBytes { Data($0) } == Data(testHex: "be00cc7d6b0a71f4c81a9e1bcbe67323cfdcb3ddd57056d18f3d99be64528732"))

        // The TV's side writes the same M2 but for the signature (plaintext 01 id(36) | 0A sig at 40, after a 39-byte head).
        let tvSide = try TVVerify(answering: m1, ephemeral: Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 0xAA, count: 32)), tv: Self.tv())
        #expect(tvSide.m2.count == Self.pyatvVerifyM2.count && tvSide.m2.prefix(79) == Self.pyatvVerifyM2.prefix(79))
        let tvSealed = try #require(try TLV8.decode(tvSide.m2)[Tag.encryptedData])
        #expect(try TLV8.decode(HAPPairing.open(tvSealed, key: pvKey, label: "PV-Msg02"))[Tag.identifier] == Data(Self.tvID.utf8))
    }

    @Test
    func pairVerifyRefusesAnotherTV() throws {
        let ephemeral = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.clientEphemeral)
        let me = try Self.me()
        #expect(throws: HAPPairing.Failure.otherTV) {
            try HAPPairing.verifyM3(answering: Self.pyatvVerifyM2, ephemeral: ephemeral, identity: me,
                                    peer: .init(identifier: Data("another".utf8), publicKey: Self.tvLTPK))
        }
        #expect(throws: HAPPairing.Failure.notAuthentic) {
            try HAPPairing.verifyM3(answering: Self.pyatvVerifyM2, ephemeral: ephemeral, identity: me,
                                    peer: .init(identifier: Data(Self.tvID.utf8), publicKey: me.publicKey))
        }
        var tampered = Self.pyatvVerifyM2
        tampered[tampered.count - 1] ^= 1
        #expect(throws: HAPPairing.Failure.notAuthentic) {
            try HAPPairing.verifyM3(answering: tampered, ephemeral: ephemeral, identity: me,
                                    peer: .init(identifier: Data(Self.tvID.utf8), publicKey: Self.tvLTPK))
        }
        #expect(throws: HAPPairing.Failure.refused(code: 2)) {
            try HAPPairing.verifyM3(answering: TLV8.encode([(Tag.error, Data([2])), (Tag.state, Data([2]))]), ephemeral: ephemeral, identity: me,
                                    peer: .init(identifier: Data(Self.tvID.utf8), publicKey: Self.tvLTPK))
        }
        try HAPPairing.checkVerifyM4(Data(testHex: "060104"))
        #expect(throws: HAPPairing.Failure.refused(code: 2)) { try HAPPairing.checkVerifyM4(Data(testHex: "070102 060104")) }
        #expect(throws: HAPPairing.Failure.self) { try HAPPairing.checkVerifyM4(Data(testHex: "060102")) }
    }

    // MARK: Frames

    @Test
    func framesMatchPyatv() throws {
        // Notes §2 and pyatv `Chacha20Cipher(nonce_length=12)`: the notes' `_hidC` with the counter at 0, then 1.
        let key = Data(repeating: 2, count: 32)
        let plaintext = Data(testHex: "e4425f69455f68696443425f740a425f63e2455f6842745309a10e425f7831d204")
        let frames = [
            Data(testHex: "08000031 ae886c1808cb23880ac924bd21e214f194b44e1bc83fe698ce0f1c23d42ce4388c647a99ad7562cf9113ff0e8ad2cfee0f"),
            Data(testHex: "08000031 bb94049edbb0e7c32809362b7e0526d6d883c3290464544db4f6f5b5e666a7117dcab7f6e0272fafa1d5cb1181fe89eb0d"),
        ]
        var sender = HAPPairing.FrameCipher(encryptKey: key, decryptKey: Data(repeating: 9, count: 32))
        var receiver = HAPPairing.FrameCipher(encryptKey: Data(repeating: 9, count: 32), decryptKey: key)
        // An empty payload goes in the clear and takes no nonce.
        #expect(try sender.seal(type: 8, payload: Data()) == Data([8, 0, 0, 0]))
        #expect(try receiver.open(header: Data([8, 0, 0, 0]), body: Data()) == Data())
        for frame in frames {
            #expect(try sender.seal(type: 8, payload: plaintext) == frame)
            #expect(try receiver.open(header: frame.prefix(4), body: frame.dropFirst(4)) == plaintext)
        }
        // The header is authenticated; a failed frame doesn't move the counter.
        var third = try sender.seal(type: 8, payload: plaintext)
        #expect(throws: HAPPairing.Failure.notAuthentic) { try receiver.open(header: Data([7, 0, 0, 0x31]), body: third.dropFirst(4)) }
        #expect(throws: HAPPairing.Failure.notAuthentic) { try receiver.open(header: third.prefix(4), body: Data(count: 15)) }
        #expect(try receiver.open(header: third.prefix(4), body: third.dropFirst(4)) == plaintext)
        third[third.count - 1] ^= 1
        #expect(throws: HAPPairing.Failure.notAuthentic) { try receiver.open(header: third.prefix(4), body: third.dropFirst(4)) }
    }

    // MARK: Both sides end to end

    @Test
    func pairSetupAndVerifyEndToEnd() throws {
        let tv = try Self.tv(), me = try Self.me()
        var tvSetup = TVSetup(code: "0427", salt: Data(repeating: 7, count: 16), srpKey: Data(repeating: 0x55, count: 32), tv: tv)
        let (m3, srp) = try HAPPairing.setupM3(answering: tvSetup.m2, code: "0427", srpKey: Data(repeating: 0x66, count: 32))
        try HAPPairing.checkSetupM4(try tvSetup.m4(answering: m3), srp: srp)
        #expect(srp.sessionKey == tvSetup.sessionKey)
        let (m6, client) = try tvSetup.m6(answering: try HAPPairing.setupM5(sessionKey: srp.sessionKey, identity: me, name: "Beaver"))
        #expect(client == HAPPairing.Peer(identifier: Data(Self.pairingID.utf8), publicKey: me.publicKey))
        let peer = try HAPPairing.setupPeer(answering: m6, sessionKey: srp.sessionKey)
        #expect(peer == HAPPairing.Peer(identifier: Data(Self.tvID.utf8), publicKey: tv.publicKey))

        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let tvVerify = try TVVerify(answering: HAPPairing.verifyM1(ephemeral: ephemeral), ephemeral: .init(), tv: tv)
        var (m3v, cipher) = try HAPPairing.verifyM3(answering: tvVerify.m2, ephemeral: ephemeral, identity: me, peer: peer)
        let (m4v, tvCipherOrNil) = try tvVerify.m4(answering: m3v, clients: [client])
        try HAPPairing.checkVerifyM4(m4v)
        var tvCipher = try #require(tvCipherOrNil)
        let request = OPACK.pack(["_i": "_systemInfo", "_t": 2, "_x": 1])
        let up = try cipher.seal(type: 8, payload: request)
        #expect(try tvCipher.open(header: up.prefix(4), body: up.dropFirst(4)) == request)
        let down = try tvCipher.seal(type: 8, payload: OPACK.pack(["_t": 3, "_x": 1, "_c": [:]]))
        #expect(try OPACK.unpack(cipher.open(header: down.prefix(4), body: down.dropFirst(4)))["_x"] == 1)

        // A TV that forgot Beaver answers M4 with an error.
        (m3v, _) = try HAPPairing.verifyM3(answering: tvVerify.m2, ephemeral: ephemeral, identity: me, peer: peer)
        let (refusal, none) = try tvVerify.m4(answering: m3v, clients: [])
        #expect(none == nil)
        #expect(throws: HAPPairing.Failure.refused(code: 2)) { try HAPPairing.checkVerifyM4(refusal) }
    }

    @Test
    func wrongCodeEndToEnd() throws {
        var tvSetup = TVSetup(code: "0427", salt: Data(repeating: 7, count: 16), srpKey: Data(repeating: 0x55, count: 32), tv: try Self.tv())
        let (m3, srp) = try HAPPairing.setupM3(answering: tvSetup.m2, code: "0428", srpKey: Data(repeating: 0x66, count: 32))
        let m4 = try tvSetup.m4(answering: m3)
        #expect(throws: HAPPairing.Failure.wrongCode) { try HAPPairing.checkSetupM4(m4, srp: srp) }
        // The code is in neither the error nor the SRP state the driver keeps.
        #expect(!String(describing: HAPPairing.Failure.wrongCode).contains("0428"))
        #expect(!Mirror(reflecting: srp).children.contains { ($0.value as? String)?.contains("0428") == true })
    }

    // MARK: RTI text payloads

    private static let session = Data("0123456789abcdef".utf8)

    @Test
    func rtiPayloadsMatchPyatv() throws {
        // Notes §7: `get_rti_input_text_payload(uuid, "hi")` and `get_rti_clear_text_payload(uuid)`.
        let insertHi = Data(testHex: """
            62706c6973743030d4010203040506070a582476657273696f6e592461726368697665725424746f7058246f626a6563747312000186a05f10105254494b657965644172636869766572d1
            08095e746578744f7065726174696f6e738001a80b0c1317181e222555246e756c6cd30d0e0f1011125e6b6579626f6172644f75747075745624636c6173735f10117461726765745365
            7373696f6e55554944800280078005d2140e15165d696e73657274696f6e5465787480038004526869d2191a1b1c5a24636c6173736e616d655824636c61737365735f101054494b6579
            626f6172644f7574707574a21b1d584e534f626a656374d21f0e20215c4e532e7575696462797465734f1010303132333435363738396162636465668006d2191a2324564e5355554944
            a2231dd2191a26275f1011525449546578744f7065726174696f6e73a2261d00080011001a0024002900320037004a004d005c005e0067006d00740083008a009e00a000a200a400a900
            b700b900bb00be00c300ce00d700ea00ed00f600fb0108011b011d01220129012c013101450000000000000201000000000000002800000000000000000000000000000148
            """)
        let clear = Data(testHex: """
            62706c6973743030d4010203040506070a582476657273696f6e592461726368697665725424746f7058246f626a6563747312000186a05f10105254494b657965644172636869766572d1
            08095e746578744f7065726174696f6e738001a80b0c15171d1e222555246e756c6cd40d0e0f10111213145624636c6173735f101174617267657453657373696f6e555549445e6b6579
            626f6172644f75747075745c74657874546f4173736572748007800580028004d10d168003d218191a1b5a24636c6173736e616d655824636c61737365735f101054494b6579626f6172
            644f7574707574a21a1c584e534f626a65637450d21f0d20215c4e532e7575696462797465734f1010303132333435363738396162636465668006d218192324564e5355554944a2231c
            d2181926275f1011525449546578744f7065726174696f6e73a2261c00080011001a0024002900320037004a004d005c005e0067006d0076007d009100a000ad00af00b100b300b500b8
            00ba00bf00ca00d300e600e900f200f300f801050118011a011f01260129012e01420000000000000201000000000000002800000000000000000000000000000145
            """)
        // pyatv: `get_rti_input_text_payload` with non-ASCII text (UTF-16, a surrogate pair, over 14 units) and a long ASCII one.
        let insertNonASCII = Data(testHex: """
            62706c6973743030d4010203040506070a582476657273696f6e592461726368697665725424746f7058246f626a6563747312000186a05f10105254494b657965644172636869766572d1
            08095e746578744f7065726174696f6e738001a80b0c1317181e222555246e756c6cd30d0e0f1011125e6b6579626f6172644f75747075745624636c6173735f10117461726765745365
            7373696f6e55554944800280078005d2140e15165d696e73657274696f6e54657874800380046f1016006800e9006c006c006f0020007700f60072006c0064002c002000e70061002000
            760061003f0020d83cdf89d2191a1b1c5a24636c6173736e616d655824636c61737365735f101054494b6579626f6172644f7574707574a21b1d584e534f626a656374d21f0e20215c4e
            532e7575696462797465734f1010303132333435363738396162636465668006d2191a2324564e5355554944a2231dd2191a26275f1011525449546578744f7065726174696f6e73a226
            1d00080011001a0024002900320037004a004d005c005e0067006d00740083008a009e00a000a200a400a900b700b900bb00ea00ef00fa01030116011901220127013401470149014e01
            550158015d01710000000000000201000000000000002800000000000000000000000000000174
            """)
        let insertLong = Data(testHex: """
            62706c6973743030d4010203040506070a582476657273696f6e592461726368697665725424746f7058246f626a6563747312000186a05f10105254494b657965644172636869766572d1
            08095e746578744f7065726174696f6e738001a80b0c1317181e222555246e756c6cd30d0e0f1011125e6b6579626f6172644f75747075745624636c6173735f10117461726765745365
            7373696f6e55554944800280078005d2140e15165d696e73657274696f6e54657874800380045f101374686520717569636b2062726f776e20666f78d2191a1b1c5a24636c6173736e61
            6d655824636c61737365735f101054494b6579626f6172644f7574707574a21b1d584e534f626a656374d21f0e20215c4e532e7575696462797465734f101030313233343536373839616
            2636465668006d2191a2324564e5355554944a2231dd2191a26275f1011525449546578744f7065726174696f6e73a2261d00080011001a0024002900320037004a004d005c005e0067
            006d00740083008a009e00a000a200a400a900b700b900bb00d100d600e100ea00fd01000109010e011b012e01300135013c013f01440158000000000000020100000000000000280000
            000000000000000000000000015b
            """)
        let text = "héllo wörld, ça va? 🎉"
        #expect(RTIPayload.insert("hi", session: Self.session) == insertHi)
        #expect(RTIPayload.clear(session: Self.session) == clear)
        #expect(RTIPayload.insert(text, session: Self.session) == insertNonASCII)
        #expect(RTIPayload.insert("the quick brown fox", session: Self.session) == insertLong)

        // What the fake Apple TV reads from `_tiC`, and the reader writes back the same bytes.
        #expect(try RTIPayload.value(inArchive: insertNonASCII, at: ["textOperations", "keyboardOutput", "insertionText"]) == .string(text))
        #expect(try RTIPayload.value(inArchive: clear, at: ["textOperations", "targetSessionUUID", "NS.uuidbytes"]) == .data(Self.session))
        #expect(try RTIPayload.value(inArchive: clear, at: ["textOperations", "textToAssert"]) == .string(""))
        #expect(try RTIPayload.value(inArchive: clear, at: ["textOperations", "nope"]) == nil)
        for payload in [insertHi, clear, insertNonASCII, insertLong] {
            #expect(RTIPayload.binary(try RTIPayload.read(payload)) == payload)
        }
    }

    @Test
    func rtiStartReply() throws {
        // Notes §7: the fake's `_tiD` with "abc" before the cursor.
        let fake = Data(testHex: """
            62706c6973743030d2010203085424746f7058246f626a65637473d2040506075b73657373696f6e555549445d646f63756d656e74537461746580018002a5090a0b0e1155246e756c6c
            4f101030313233343536373839616263646566d10c0d55646f6353748003d10f105f1012636f6e746578744265666f7265496e707574800453616263080d121b202c3a3c3e444a5d6066
            686b80820000000000000101000000000000001200000000000000000000000000000086
            """)
        let built = RTIPayload.binary(.dictionary([
            ("$top", .dictionary([("sessionUUID", .uid(1)), ("documentState", .uid(2))])),
            ("$objects", .array(["$null", .data(Self.session), .dictionary([("docSt", .uid(3))]),
                                 .dictionary([("contextBeforeInput", .uid(4))]), "abc"])),
        ]))
        #expect(built == fake)
        #expect(try RTIPayload.sessionUUID(inStart: fake) == Self.session)
        #expect(try RTIPayload.value(inArchive: fake, at: ["documentState", "docSt", "contextBeforeInput"]) == "abc")

        // An NSUUID object instead of raw bytes.
        let asObject = RTIPayload.binary(.dictionary([
            ("$top", .dictionary([("sessionUUID", .uid(1))])),
            ("$objects", .array(["$null", .dictionary([("NS.uuidbytes", .data(Self.session)), ("$class", .uid(2))])])),
        ]))
        #expect(try RTIPayload.sessionUUID(inStart: asObject) == Self.session)

        let noSession = RTIPayload.binary(.dictionary([("$top", .dictionary([("documentState", .uid(1))])), ("$objects", .array(["$null", "x"]))]))
        let shortSession = RTIPayload.binary(.dictionary([("$top", .dictionary([("sessionUUID", .uid(1))])), ("$objects", .array(["$null", .data(Data([1]))]))]))
        let outOfRange = RTIPayload.binary(.dictionary([("$top", .dictionary([("sessionUUID", .uid(9))])), ("$objects", .array(["$null"]))]))
        for reply in [noSession, shortSession, outOfRange, Data(), Data("bplist00".utf8), fake.prefix(fake.count - 1), Data(repeating: 0, count: 64)] {
            #expect(throws: (any Error).self) { try RTIPayload.sessionUUID(inStart: reply) }
        }
    }

    @Test
    func plistReaderIsBounded() throws {
        // An array that holds itself: refused, not followed forever.
        var looped = Data("bplist00".utf8) + Data([0xA1, 0x00])
        let tableOffset = looped.count
        looped += Data([8]) + Data(count: 6) + Data([1, 1]) + bigEndian(1) + bigEndian(0) + bigEndian(UInt64(tableOffset))
        #expect(throws: (any Error).self) { try RTIPayload.read(looped) }

        // 2^20 paths through 21 objects, shallower than the depth limit: refused at the node budget.
        var dag = Data("bplist00".utf8)
        var offsets: [UInt8] = []
        for index in 0..<20 {
            offsets.append(UInt8(dag.count))
            dag += Data([0xA2, UInt8(index + 1), UInt8(index + 1)])
        }
        offsets.append(UInt8(dag.count))
        dag += Data([0x10, 0x07])
        let dagTable = dag.count
        dag += Data(offsets) + Data(count: 6) + Data([1, 1]) + bigEndian(21) + bigEndian(0) + bigEndian(UInt64(dagTable))
        #expect(throws: (any Error).self) { try RTIPayload.read(dag) }

        // Sizes and offsets past the end.
        var hugeString = Data("bplist00".utf8) + Data([0x5F, 0x13]) + bigEndian(UInt64.max)
        let hugeTable = hugeString.count
        hugeString += Data([8]) + Data(count: 6) + Data([1, 1]) + bigEndian(1) + bigEndian(0) + bigEndian(UInt64(hugeTable))
        #expect(throws: (any Error).self) { try RTIPayload.read(hugeString) }
        var badOffset = Data("bplist00".utf8) + Data([0x09])
        badOffset += Data([200]) + Data(count: 6) + Data([1, 1]) + bigEndian(1) + bigEndian(0) + bigEndian(9)
        #expect(throws: (any Error).self) { try RTIPayload.read(badOffset) }
    }

    private func bigEndian(_ value: UInt64) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
}
