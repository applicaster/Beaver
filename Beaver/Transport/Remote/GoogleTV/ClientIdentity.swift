//
//  ClientIdentity.swift
//  Beaver
//
//  D107: the TLS client certificate an Android TV's remote service knows a
//  paired remote by. Beaver makes it itself: a self-signed X.509 certificate
//  over its own RSA key, and the `sec_identity_t` Network.framework wants.
//  macOS joins a key and a certificate into an identity only through a
//  keychain or a PKCS#12 import, so the import gets a PKCS#12 built here in
//  memory. The DER below is only what these two structures need.
//

import CommonCrypto
import CryptoKit
import Foundation
import Security

/// Beaver's RSA-2048 key and self-signed certificate for one TV (D107): what an Android TV's remote service knows a
/// paired remote by. In memory and in the TV's credential only: never in a keychain.
struct ClientIdentity: Sendable, Equatable {
    /// PKCS#1 `RSAPrivateKey`.
    let keyDER: Data
    /// X.509.
    let certificateDER: Data

    typealias Failure = ADBKey.Failure

    static func generate(name: String = "Beaver") throws -> ClientIdentity {
        let key = try ADBKey.generate().der
        return try ClientIdentity(keyDER: key, certificateDER: certificate(for: key, name: name))
    }

    /// Throws unless the key is RSA-2048 and the certificate holds its public half: a TV would refuse the pair, and
    /// not say why.
    init(keyDER: Data, certificateDER: Data) throws {
        let ours = try Self.publicKeyDER(ofPrivate: keyDER)
        guard let certificate = SecCertificateCreateWithData(nil, certificateDER as CFData),
              let theirs = SecCertificateCopyKey(certificate).flatMap({ SecKeyCopyExternalRepresentation($0, nil) as Data? }),
              ours == theirs else {
            throw Failure(errorDescription: "The stored certificate for the TV doesn't belong to its key: pair the TV again.")
        }
        self.keyDER = keyDER
        self.certificateDER = certificateDER
    }

    /// Big-endian, without leading zeros: what the pairing code is hashed with.
    func publicKey() throws -> (modulus: Data, exponent: Data) {
        // `init` checked that the certificate's key is this one.
        guard let numbers = Self.rsaPublicKey(ofCertificate: certificateDER) else {
            throw Failure(errorDescription: "Beaver couldn't read the public key of its certificate for the TV.")
        }
        return numbers
    }

    /// The same of any certificate, the TV's too, whatever its RSA size. Nil: not a certificate, or its key isn't RSA.
    static func rsaPublicKey(ofCertificate der: Data) -> (modulus: Data, exponent: Data)? {
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let key = SecCertificateCopyKey(certificate),
              let publicKey = SecKeyCopyExternalRepresentation(key, nil) as Data? else { return nil }
        return ADBKey.rsaPublicKey(publicKey)
    }

    // MARK: X.509

    /// The certificate for a key and a name, the same bytes each time (PKCS#1 v1.5 signatures are deterministic). Its
    /// shape is that of the certificates real TVs take from androidtvremote2: v3, serial 1000, CA:TRUE pathLen 0, the
    /// name as a SAN. Validity is fixed (2020 to 2049), not from now: a TV whose clock is off takes it too.
    static func certificate(for keyDER: Data, name: String) throws -> Data {
        // The SAN is an IA5String (ASCII only), and X.520 ends a common name at 64 characters.
        guard (1...64).contains(name.utf8.count), name.utf8.allSatisfy({ (0x20..<0x7f).contains($0) }) else {
            throw Failure(errorDescription: "A certificate's name is 1 to 64 plain Latin characters, not \"\(name)\".")
        }
        let algorithm = DER.sequence(DER.sha256WithRSA, DER.null)
        let subject = DER.sequence(DER.element(0x31, DER.sequence(DER.commonName, DER.element(0x0c, Data(name.utf8)))))
        let basicConstraints = DER.sequence(DER.element(0x01, Data([0xff])), DER.integer(0))
        let subjectAltName = DER.sequence(DER.element(0x82, Data(name.utf8)))
        let toSign = DER.sequence(
            DER.element(0xa0, DER.integer(2)),   // v3
            DER.integer(1000),
            algorithm,
            subject,                             // the issuer
            DER.sequence(DER.element(0x17, Data("200101000000Z".utf8)), DER.element(0x17, Data("491231235959Z".utf8))),
            subject,
            DER.sequence(DER.sequence(DER.rsaEncryption, DER.null), DER.bitString(try publicKeyDER(ofPrivate: keyDER))),
            DER.element(0xa3, DER.sequence(DER.sequence(DER.basicConstraints, DER.octetString(basicConstraints)),
                                           DER.sequence(DER.subjectAltName, DER.octetString(subjectAltName)))))
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(try ADBKey.privateKey(keyDER), .rsaSignatureMessagePKCS1v15SHA256,
                                                    toSign as CFData, &error) as Data? else {
            throw Failure(errorDescription: "Beaver couldn't sign its certificate for the TV: \(ADBKey.describe(error))")
        }
        return DER.sequence(toSign, algorithm, DER.bitString(signature))
    }

    /// PKCS#1 `RSAPublicKey` of a PKCS#1 `RSAPrivateKey`.
    private static func publicKeyDER(ofPrivate der: Data) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let publicKey = SecKeyCopyPublicKey(try ADBKey.privateKey(der)),
              let der = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            throw Failure(errorDescription: "Beaver couldn't read its key's public half: \(ADBKey.describe(error))")
        }
        return der
    }

    // MARK: PKCS#12

    /// For `sec_protocol_options_set_local_identity`. Touches no keychain.
    func secIdentity() throws -> sec_identity_t {
        let options: [String: Any] = [kSecImportExportPassphrase as String: PKCS12.passphrase,
                                      kSecImportToMemoryOnly as String: true]
        var items: CFArray?
        let status = SecPKCS12Import(try PKCS12.container(key: keyDER, certificate: certificateDER) as CFData,
                                     options as CFDictionary, &items)
        // A key the import doesn't take is left out without an error: the item then has no identity.
        guard status == errSecSuccess, let item = (items as? [[String: Any]])?.first?[kSecImportItemIdentity as String],
              CFGetTypeID(item as CFTypeRef) == SecIdentityGetTypeID(),
              let identity = sec_identity_create(item as! SecIdentity) else {
            let reason = status == errSecSuccess ? "it made no identity of it"
                : SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
            throw Failure(errorDescription: "macOS didn't take Beaver's certificate for the TV: \(reason)")
        }
        return identity
    }
}

/// The one PKCS#12 shape `SecPKCS12Import` turns into an identity in memory: the key 3DES-encrypted (it ignores a
/// plain one), a SHA-1 MAC and a passphrase (it refuses to go without). The container never leaves this process, so the
/// passphrase, the salt, the single iteration and the old ciphers protect nothing and needn't: they are the format's price.
private enum PKCS12 {
    static let passphrase = "beaver"
    private static let salt = Data("Beaver12".utf8)
    private static let iterations = DER.integer(1)

    static func container(key: Data, certificate: Data) throws -> Data {
        let pkcs8 = DER.sequence(DER.integer(0), DER.sequence(DER.rsaEncryption, DER.null), DER.octetString(key))
        let encryption = DER.sequence(DER.pbeWithSHA1And3DES, DER.sequence(DER.octetString(salt), iterations))
        // The import pairs the two bags by this attribute alone, not by the public key: without it, no identity.
        let pair = DER.element(0x31, DER.sequence(DER.localKeyID, DER.element(0x31, DER.octetString(Data([1])))))
        let keyBag = DER.sequence(DER.shroudedKeyBag, DER.element(0xa0, DER.sequence(
            encryption, DER.octetString(try encrypt(pkcs8)))), pair)
        let certificateBag = DER.sequence(DER.certificateBag, DER.element(0xa0, DER.sequence(
            DER.x509Certificate, DER.element(0xa0, DER.octetString(certificate)))), pair)
        let safe = DER.sequence(data(DER.sequence(certificateBag, keyBag)))
        let mac = Data(HMAC<Insecure.SHA1>.authenticationCode(for: safe, using: SymmetricKey(data: derive(3, count: 20))))
        return DER.sequence(DER.integer(3), data(safe), DER.sequence(
            DER.sequence(DER.sequence(DER.sha1, DER.null), DER.octetString(mac)), DER.octetString(salt), iterations))
    }

    /// PKCS#7 `ContentInfo` of plain data.
    private static func data(_ content: Data) -> Data {
        DER.sequence(DER.pkcs7Data, DER.element(0xa0, DER.octetString(content)))
    }

    private static func encrypt(_ plain: Data) throws -> Data {
        let key = [UInt8](derive(1, count: kCCKeySize3DES)), iv = [UInt8](derive(2, count: kCCBlockSize3DES))
        var output = [UInt8](repeating: 0, count: plain.count + kCCBlockSize3DES), written = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithm3DES), CCOptions(kCCOptionPKCS7Padding),
                             key, key.count, iv, [UInt8](plain), plain.count, &output, output.count, &written)
        guard status == kCCSuccess else {
            throw ClientIdentity.Failure(errorDescription: "Beaver couldn't wrap its key for the TV: CommonCrypto error \(status)")
        }
        return Data(output.prefix(written))
    }

    /// RFC 7292 appendix B with SHA-1, for one iteration. `id`: 1 a key, 2 an IV, 3 a MAC key.
    private static func derive(_ id: UInt8, count: Int) -> Data {
        // The passphrase as a BMPString: UTF-16BE and two zero bytes.
        let password = Data(passphrase.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xff)] }) + [0, 0]
        // ponytail: one 64-byte block each, so the salt and the BMPString must stay within 64 bytes.
        var input: [UInt8] = [salt, password].flatMap { bytes in (0..<64).map { bytes[$0 % bytes.count] } }
        var output = Data()
        while output.count < count {
            let hash = Array(Insecure.SHA1.hash(data: [UInt8](repeating: id, count: 64) + input))
            output += hash
            // Each block, a big-endian number, grows by the hash repeated to 64 bytes, plus 1.
            for block in stride(from: 0, to: input.count, by: 64) {
                var carry = 1
                for i in (0..<64).reversed() {
                    carry += Int(input[block + i]) + Int(hash[i % hash.count])
                    input[block + i] = UInt8(carry & 0xff)
                    carry >>= 8
                }
            }
        }
        return output.prefix(count)
    }
}

/// Writes DER: tag, length, content.
private enum DER {
    static func element(_ tag: UInt8, _ content: Data) -> Data {
        var data = Data([tag])
        if content.count < 0x80 {
            data.append(UInt8(content.count))
        } else {
            let length = withUnsafeBytes(of: UInt32(content.count).bigEndian) { bytes in Data(bytes.drop { $0 == 0 }) }
            data.append(0x80 | UInt8(length.count))
            data.append(length)
        }
        return data + content
    }

    static func sequence(_ parts: Data...) -> Data { element(0x30, Data(parts.joined())) }
    static func octetString(_ content: Data) -> Data { element(0x04, content) }
    static func bitString(_ content: Data) -> Data { element(0x03, [0] + content) }

    /// Not negative, and below 2¹⁵: all that is written here.
    static func integer(_ value: Int) -> Data {
        element(0x02, value < 0x80 ? Data([UInt8(value)]) : Data([UInt8(value >> 8), UInt8(value & 0xff)]))
    }

    static let null = element(0x05, Data())

    private static func oid(_ bytes: UInt8...) -> Data { element(0x06, Data(bytes)) }
    /// 1.2.840.113549.1, RSA's own.
    private static func pkcs(_ bytes: UInt8...) -> Data { element(0x06, [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01] + Data(bytes)) }

    static let rsaEncryption = pkcs(1, 1), sha256WithRSA = pkcs(1, 11), pkcs7Data = pkcs(7, 1), x509Certificate = pkcs(9, 22, 1)
    static let localKeyID = pkcs(9, 21)
    static let pbeWithSHA1And3DES = pkcs(12, 1, 3), shroudedKeyBag = pkcs(12, 10, 1, 2), certificateBag = pkcs(12, 10, 1, 3)
    static let sha1 = oid(0x2b, 0x0e, 0x03, 0x02, 0x1a)
    static let commonName = oid(0x55, 0x04, 0x03), subjectAltName = oid(0x55, 0x1d, 0x11), basicConstraints = oid(0x55, 0x1d, 0x13)
}
