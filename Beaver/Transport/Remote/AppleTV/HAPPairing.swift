//
//  HAPPairing.swift
//  Beaver
//
//  D104: Apple TV pair-setup (once, with the code the TV shows) and
//  pair-verify (every connection), as pyatv 0.18.0 does them
//  (`auth/hap_srp.py`, `protocols/companion/auth.py`), plus the two checks
//  pyatv skips: the TV's SRP proof in M4 and its signature in M6. Pure:
//  each step takes the TV's TLV8 (the `_pd` of its frame) and returns
//  Beaver's; every random input is a parameter. Wire notes §2, §4, §5.
//

import CryptoKit
import Foundation

enum HAPPairing {
    /// Why a step refused the TV's answer. Only `wrongCode` means the person typed the code wrong; nothing here
    /// carries the code.
    enum Failure: Error, Equatable {
        case wrongCode
        /// The TV takes no attempt for this long (HAP error 3).
        case backOff(seconds: Int)
        /// Any other HAP error the TV answered with; in pair-verify, 2 means it no longer knows Beaver.
        case refused(code: Int)
        /// The TV's proof, signature or sealed data doesn't check out.
        case notAuthentic
        /// Pair-verify reached a TV with another identifier than the one paired.
        case otherTV
        /// The message lacks or garbles an item; the text names which.
        case malformed(String)
    }

    enum Tag {
        static let method: UInt8 = 0x00, identifier: UInt8 = 0x01, salt: UInt8 = 0x02, publicKey: UInt8 = 0x03
        static let proof: UInt8 = 0x04, encryptedData: UInt8 = 0x05, state: UInt8 = 0x06, error: UInt8 = 0x07
        static let backOff: UInt8 = 0x08, signature: UInt8 = 0x0A, name: UInt8 = 0x11
    }

    /// Beaver's long-term identity towards one TV.
    struct Identity: Sendable, Equatable {
        /// Ed25519 private seed, 32 bytes.
        let seed: Data
        /// pyatv sends a lowercase UUID string; the TV stores it and names it back in nothing we read.
        let pairingID: String
        let publicKey: Data

        init(seed: Data, pairingID: String) throws(Failure) {
            guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { throw .malformed("an Ed25519 seed is 32 bytes") }
            self.seed = seed
            self.pairingID = pairingID
            publicKey = key.publicKey.rawRepresentation
        }
    }

    /// The TV as pair-setup M6 introduced it.
    struct Peer: Sendable, Equatable {
        var identifier: Data
        var publicKey: Data
    }

    // MARK: Pair-setup (client)

    /// Method 0 (pair-setup), state 1. The TV shows its code when this arrives.
    static let setupM1 = TLV8.encode([(Tag.method, Data([0])), (Tag.state, Data([1]))])

    /// The TV's answer to M1 before anyone reads the code: a TV still backing off answers with an error instead.
    static func checkSetupM2(_ m2: Data) throws(Failure) {
        _ = try items(of: m2, state: 2)
    }

    /// M3 from the TV's salt and SRP key and the code; keep `srp` for M4 and M5.
    static func setupM3(answering m2: Data, code: String, srpKey: Data) throws(Failure) -> (message: Data, srp: SRPClient) {
        let items = try items(of: m2, state: 2)
        guard let salt = items[Tag.salt], let serverKey = items[Tag.publicKey] else { throw .malformed("pair-setup M2 lacks the salt or the TV's key") }
        var srp = SRPClient(username: "Pair-Setup", password: code, privateKey: srpKey)
        do { try srp.process(salt: salt, serverPublicKey: serverKey) } catch { throw .malformed("the TV's SRP key is out of range") }
        return (TLV8.encode([(Tag.state, Data([3])), (Tag.publicKey, srp.publicKey), (Tag.proof, srp.proof)]), srp)
    }

    /// The TV's verdict on the code, and its own proof checked.
    static func checkSetupM4(_ m4: Data, srp: SRPClient) throws(Failure) {
        let items = try items(of: m4, state: 4, afterCode: true)
        guard let proof = items[Tag.proof] else { throw .malformed("pair-setup M4 lacks the TV's proof") }
        guard srp.verify(serverProof: proof) else { throw .notAuthentic }
    }

    /// M5: Beaver's identifier, key and signature, sealed with keys from the SRP session key K.
    static func setupM5(sessionKey: Data, identity: Identity, name: String) throws(Failure) -> Data {
        let deviceX = hkdf(sessionKey, salt: "Pair-Setup-Controller-Sign-Salt", info: "Pair-Setup-Controller-Sign-Info")
        let id = Data(identity.pairingID.utf8)
        let signature = try sign(deviceX + id + identity.publicKey, seed: identity.seed)
        let inner = TLV8.encode([(Tag.identifier, id), (Tag.publicKey, identity.publicKey), (Tag.signature, signature),
                                 (Tag.name, OPACK.pack(["name": .string(name)]))])
        let key = hkdf(sessionKey, salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info")
        return TLV8.encode([(Tag.state, Data([5])), (Tag.encryptedData, try seal(inner, key: key, label: "PS-Msg05"))])
    }

    /// The TV's identifier and key from M6, once its signature over them proves it holds K.
    static func setupPeer(answering m6: Data, sessionKey: Data) throws(Failure) -> Peer {
        let items = try items(of: m6, state: 6)
        guard let sealed = items[Tag.encryptedData] else { throw .malformed("pair-setup M6 lacks its sealed data") }
        let key = hkdf(sessionKey, salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info")
        let inner = try decoded(try open(sealed, key: key, label: "PS-Msg06"))
        guard let id = inner[Tag.identifier], !id.isEmpty, let publicKey = inner[Tag.publicKey], publicKey.count == 32,
              let signature = inner[Tag.signature] else { throw .malformed("pair-setup M6 lacks the TV's identifier, key or signature") }
        let accessoryX = hkdf(sessionKey, salt: "Pair-Setup-Accessory-Sign-Salt", info: "Pair-Setup-Accessory-Sign-Info")
        guard isValid(signature, for: accessoryX + id + publicKey, publicKey: publicKey) else { throw .notAuthentic }
        return Peer(identifier: id, publicKey: publicKey)
    }

    // MARK: Pair-verify (client)

    static func verifyM1(ephemeral: Curve25519.KeyAgreement.PrivateKey) -> Data {
        TLV8.encode([(Tag.state, Data([1])), (Tag.publicKey, ephemeral.publicKey.rawRepresentation)])
    }

    /// M3 once M2 proves it is the paired TV, and the frame cipher to switch on after M4.
    static func verifyM3(answering m2: Data, ephemeral: Curve25519.KeyAgreement.PrivateKey, identity: Identity,
                         peer: Peer) throws(Failure) -> (message: Data, cipher: FrameCipher) {
        let items = try items(of: m2, state: 2)
        guard let tvEphemeral = items[Tag.publicKey], let sealed = items[Tag.encryptedData] else {
            throw .malformed("pair-verify M2 lacks the TV's key or sealed data")
        }
        let shared = try sharedSecret(ephemeral, tvEphemeral)
        let key = hkdf(shared, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info")
        let inner = try decoded(try open(sealed, key: key, label: "PV-Msg02"))
        guard let id = inner[Tag.identifier], let signature = inner[Tag.signature] else {
            throw .malformed("pair-verify M2 lacks the TV's identifier or signature")
        }
        guard id == peer.identifier else { throw .otherTV }
        let mine = ephemeral.publicKey.rawRepresentation
        guard isValid(signature, for: tvEphemeral + id + mine, publicKey: peer.publicKey) else { throw .notAuthentic }

        let pairingID = Data(identity.pairingID.utf8)
        let mySignature = try sign(mine + pairingID + tvEphemeral, seed: identity.seed)
        let sealedM3 = try seal(TLV8.encode([(Tag.identifier, pairingID), (Tag.signature, mySignature)]), key: key, label: "PV-Msg03")
        let cipher = FrameCipher(encryptKey: hkdf(shared, salt: "", info: "ClientEncrypt-main"),
                                 decryptKey: hkdf(shared, salt: "", info: "ServerEncrypt-main"))
        return (TLV8.encode([(Tag.state, Data([3])), (Tag.encryptedData, sealedM3)]), cipher)
    }

    /// pyatv doesn't look at M4. A TV that no longer knows Beaver may answer it with an error, or hang up
    /// (`AppleTVRemote.ensureConnected` reads both).
    static func checkVerifyM4(_ m4: Data) throws(Failure) {
        _ = try items(of: m4, state: 4)
    }

    // MARK: Frames after pair-verify

    /// ChaCha20-Poly1305 per frame: the 4-byte header (its length counting the tag) as AAD, a 12-byte nonce that is
    /// the direction's frame counter, little-endian, counter first. An empty payload goes in the clear and takes no nonce.
    struct FrameCipher: Sendable {
        let encryptKey: SymmetricKey, decryptKey: SymmetricKey
        private var sent: UInt64 = 0, received: UInt64 = 0

        init(encryptKey: Data, decryptKey: Data) {
            self.encryptKey = SymmetricKey(data: encryptKey)
            self.decryptKey = SymmetricKey(data: decryptKey)
        }

        /// The whole frame, header included.
        mutating func seal(type: UInt8, payload: Data) throws(Failure) -> Data {
            guard !payload.isEmpty else { return Data([type, 0, 0, 0]) }
            let length = payload.count + 16
            guard length <= 0xFF_FFFF else { throw .malformed("a frame holds at most 16 MB") }
            let header = Data([type, UInt8(length >> 16), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
            guard let box = try? ChaChaPoly.seal(payload, using: encryptKey, nonce: Self.nonce(sent), authenticating: header) else {
                throw .malformed("ChaCha20-Poly1305 refused to seal")
            }
            sent += 1
            return header + box.ciphertext + box.tag
        }

        /// `header` as it arrived, `body` the bytes its length announced.
        mutating func open(header: Data, body: Data) throws(Failure) -> Data {
            guard !body.isEmpty else { return Data() }
            guard body.count >= 16,
                  let box = try? ChaChaPoly.SealedBox(nonce: Self.nonce(received), ciphertext: body.dropLast(16), tag: body.suffix(16)),
                  let plaintext = try? ChaChaPoly.open(box, using: decryptKey, authenticating: header) else { throw .notAuthentic }
            received += 1
            return plaintext
        }

        private static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
            // 12 bytes always make a nonce.
            try! ChaChaPoly.Nonce(data: withUnsafeBytes(of: counter.littleEndian) { Data($0) } + Data(count: 4))
        }
    }

    // MARK: Shared with the TV's side (the fake Apple TV in tests)

    /// HKDF-SHA512 to 32 bytes; an empty salt is RFC 5869's default, as pyatv's `cryptography` treats it.
    static func hkdf(_ secret: Data, salt: String, info: String) -> Data {
        HKDF<SHA512>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: Data(salt.utf8), info: Data(info.utf8),
                               outputByteCount: 32).withUnsafeBytes { Data($0) }
    }

    /// Pairing messages' nonce: four zero bytes and an 8-byte label such as "PS-Msg05" (not the frames' counter).
    static func seal(_ plaintext: Data, key: Data, label: String) throws(Failure) -> Data {
        guard let nonce = try? ChaChaPoly.Nonce(data: Data(count: 4) + Data(label.utf8)),
              let box = try? ChaChaPoly.seal(plaintext, using: SymmetricKey(data: key), nonce: nonce) else {
            throw .malformed("ChaCha20-Poly1305 refused to seal")
        }
        return box.ciphertext + box.tag
    }

    static func open(_ sealed: Data, key: Data, label: String) throws(Failure) -> Data {
        guard sealed.count >= 16, let nonce = try? ChaChaPoly.Nonce(data: Data(count: 4) + Data(label.utf8)),
              let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: sealed.dropLast(16), tag: sealed.suffix(16)),
              let plaintext = try? ChaChaPoly.open(box, using: SymmetricKey(data: key)) else { throw .notAuthentic }
        return plaintext
    }

    /// CryptoKit's Ed25519 signatures are randomized (pyatv's aren't); both verify the same.
    static func sign(_ message: Data, seed: Data) throws(Failure) -> Data {
        guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed),
              let signature = try? key.signature(for: message) else { throw .malformed("Ed25519 refused to sign") }
        return signature
    }

    static func isValid(_ signature: Data, for message: Data, publicKey: Data) -> Bool {
        (try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey))?.isValidSignature(signature, for: message) ?? false
    }

    static func sharedSecret(_ mine: Curve25519.KeyAgreement.PrivateKey, _ theirs: Data) throws(Failure) -> Data {
        guard let theirs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirs),
              let shared = try? mine.sharedSecretFromKeyAgreement(with: theirs) else { throw .malformed("the TV's X25519 key is unusable") }
        return shared.withUnsafeBytes { Data($0) }
    }

    // MARK: Reading the TV's answers

    /// The TV's items once its error (if any) is a `Failure` and its state is the one expected.
    private static func items(of reply: Data, state: UInt8, afterCode: Bool = false) throws(Failure) -> [UInt8: Data] {
        let items = try decoded(reply)
        if let error = items[Tag.error] {
            switch littleEndian(error) {
            case 2 where afterCode: throw .wrongCode
            case 3: throw .backOff(seconds: littleEndian(items[Tag.backOff] ?? Data()))
            case let code: throw .refused(code: code)
            }
        }
        guard items[Tag.state] == Data([state]) else { throw .malformed("expected pairing state \(state)") }
        return items
    }

    private static func decoded(_ tlv: Data) throws(Failure) -> [UInt8: Data] {
        do { return try TLV8.decode(tlv) } catch { throw .malformed("TLV8 runs past its end") }
    }

    /// HAP's integers: little-endian, as few bytes as needed.
    private static func littleEndian(_ bytes: Data) -> Int {
        bytes.prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
    }
}
