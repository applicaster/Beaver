//
//  GoogleTVWire.swift
//  Beaver
//
//  D107: the messages of the Android TV Remote service, protocol v2, ported
//  from tronikos/androidtvremote2 0.3.3 (Apache-2.0): `polo.proto` for the
//  pairing on port 6467, `remotemessage.proto` for the commands on port
//  6466. Pure: what Beaver sends as bytes, what the TV says as values.
//

import CryptoKit
import Foundation

enum GoogleTVWire {
    // MARK: - Pairing (polo.proto, OuterMessage)

    enum Pairing {
        /// What the TV says next; `refused`: a status that isn't OK, and nothing in the message counts.
        enum Reply: Equatable {
            case requestAck, options, configurationAck, secretAck, other
            case refused(status: Int)
        }

        private static let ok = 200

        static func request(clientName: String) -> Data {
            outer { $0.message(10) { $0.string(1, "atvremote"); $0.string(2, clientName) } }
        }

        /// Beaver takes a code (the input role) of 6 hexadecimal characters.
        static let options = outer { $0.message(20) { $0.message(1, encoding); $0.number(3, 1) } }
        /// After it the TV shows the code.
        static let configuration = outer { $0.message(30) { $0.message(1, encoding); $0.number(2, 1) } }

        static func secret(_ hash: Data) -> Data { outer { $0.message(40) { $0.bytes(1, hash) } } }

        static func reply(_ data: Data) throws -> Reply {
            let message = try Protobuf.Message(data), status = message.number(2)
            guard status == ok else { return .refused(status: status) }
            if message.has(11) { return .requestAck }
            if message.has(20) { return .options }
            if message.has(31) { return .configurationAck }
            return message.has(41) ? .secretAck : .other
        }

        /// What proves the code to the TV: SHA-256 over both public keys and the code's last four characters. Its first
        /// byte is the code's first two, so nil says the code was mistyped, before the TV hears of it. `code`: 6
        /// hexadecimal characters; anything else is nil too.
        static func hash(code: String, client: (modulus: Data, exponent: Data), server: (modulus: Data, exponent: Data)) -> Data? {
            let digits = code.compactMap { $0.isASCII ? $0.hexDigitValue : nil }
            guard code.count == 6, digits.count == 6 else { return nil }
            let bytes = stride(from: 0, to: 6, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) }
            let hash = Data(SHA256.hash(data: client.modulus + client.exponent + server.modulus + server.exponent + bytes[1...]))
            return hash.first == bytes[0] ? hash : nil
        }

        private static func encoding(_ writer: inout Protobuf.Writer) { writer.number(1, 3); writer.number(2, 6) }

        private static func outer(_ write: (inout Protobuf.Writer) -> Void) -> Data {
            Protobuf.message { $0.number(1, 2); $0.number(2, ok); write(&$0) }
        }
    }

    // MARK: - Commands (remotemessage.proto, RemoteMessage)

    /// What the TV's service offers and the remote asks for (`code1`).
    struct Features: OptionSet, Sendable {
        let rawValue: Int
        static let ping = Features(rawValue: 1), key = Features(rawValue: 2), ime = Features(rawValue: 4),
                   power = Features(rawValue: 32), volume = Features(rawValue: 64), appLink = Features(rawValue: 512)
        /// Not voice (8): Beaver sends no sound.
        static let asked: Features = [.ping, .key, .ime, .power, .volume, .appLink]
    }

    /// The text field the TV has focus on, as the TV tells of it.
    struct Field: Equatable, Sendable { var counter: Int; var text: String }

    enum Message: Equatable, Sendable {
        case configure(features: Features, model: String)
        case setActive
        /// The TV takes commands; `on`: its screen is on. It comes again when that changes.
        case start(on: Bool)
        case ping(Int)
        /// The app in front, and the text field when one has focus. `counter`: the keyboard's.
        case app(package: String, counter: Int, field: Field?)
        /// A text field got focus; nil when the message doesn't describe it.
        case keyboard(Field?)
        /// `text`: what the edit puts into the field, or all it holds then; "" when it doesn't say.
        case edit(counter: Int, fieldCounter: Int, text: String = "")
        /// Read and left alone: the volume (50), an error (3), and whatever Beaver doesn't know.
        // ponytail: the volume's level is here for the taking once Beaver has an API for it (D107, Later).
        case other
    }

    static func message(_ data: Data) throws -> Message {
        func field(_ status: Protobuf.Message) -> Field { Field(counter: status.number(1), text: status.string(2)) }
        let message = try Protobuf.Message(data)
        if let configure = try message.message(1) {
            return .configure(features: Features(rawValue: configure.number(1)), model: try configure.message(2)?.string(1) ?? "")
        }
        if message.has(2) { return .setActive }
        if let inject = try message.message(20) {
            let app = try inject.message(1)
            return .app(package: app?.string(12) ?? "", counter: app?.number(1) ?? 0, field: try inject.message(2).map(field))
        }
        if let show = try message.message(22) { return .keyboard(try show.message(2).map(field)) }
        if let edit = try message.message(21) {
            return .edit(counter: edit.number(1), fieldCounter: edit.number(2), text: (try? edit.message(3)?.message(2)?.string(3)) ?? "")
        }
        if let start = try message.message(40) { return .start(on: start.number(1) != 0) }
        if let ping = try message.message(8) { return .ping(ping.number(1)) }
        return .other
    }

    /// The reference's own answer: who the remote says it is, in the values TVs are known to take.
    static func configure(_ features: Features) -> Data {
        Protobuf.message {
            $0.message(1) {
                $0.number(1, features.rawValue)
                $0.message(2) { $0.number(3, 1); $0.string(4, "1"); $0.string(5, "atvremote"); $0.string(6, "1.0.0") }
            }
        }
    }

    static func setActive(_ features: Features) -> Data { Protobuf.message { $0.message(2) { $0.number(1, features.rawValue) } } }

    static func pong(_ value: Int) -> Data { Protobuf.message { $0.message(9) { $0.number(1, value) } } }

    /// The proto's RemoteDirection: a whole press, or a long one's two halves (D109).
    enum Direction: Int { case startLong = 1, endLong = 2, short = 3 }

    /// Android's keycode.
    static func key(_ code: Int, _ direction: Direction = .short) -> Data {
        Protobuf.message { $0.message(10) { $0.number(1, code); $0.number(2, direction.rawValue) } }
    }

    static func launch(_ link: String) -> Data { Protobuf.message { $0.message(90) { $0.string(1, link) } } }

    /// Inserts `text` at the cursor and leaves the cursor after it.
    static func insert(_ text: String, counter: Int, fieldCounter: Int) -> Data {
        // In UTF-16 units: the TV counts Java's chars. The reference has Python's `len` here, which counts an emoji as one.
        let end = text.utf16.count
        return Protobuf.message {
            $0.message(21) {
                $0.number(1, counter)
                $0.number(2, fieldCounter)
                $0.message(3) {
                    $0.number(1, 1)
                    $0.message(2) { $0.number(1, end); $0.number(2, end); $0.string(3, text) }
                }
            }
        }
    }
}
