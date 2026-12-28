import Foundation
import Testing
@testable import BeaverCore

/// D107: the bytes of the Android TV Remote service, without a socket. The hex comes from `polo.proto` and
/// `remotemessage.proto` by a separate encoder (a few lines of Python), not from Beaver's.
@Suite("Google TV wire")
struct GoogleTVWireTests {

    // MARK: Sent

    @Test("Pairing messages, byte for byte")
    func pairingBytes() {
        let secret = Data(0..<32)
        for (sent, expected) in [
            (GoogleTVWire.Pairing.request(clientName: "Beaver"), "080210c80152130a0961747672656d6f74651206426561766572"),
            (GoogleTVWire.Pairing.options, "080210c801a201080a04080310061801"),
            (GoogleTVWire.Pairing.configuration, "080210c801f201080a04080310061001"),
            (GoogleTVWire.Pairing.secret(secret), "080210c801c202220a20" + hex(secret)),
        ] { #expect(hex(sent) == expected) }
    }

    @Test("Command messages, byte for byte; a number of 0 is left out, as proto3 does")
    func commandBytes() {
        for (sent, expected) in [
            (GoogleTVWire.configure(.asked), "0a1c08e704121718012201312a0961747672656d6f74653205312e302e30"),
            (GoogleTVWire.setActive(.asked), "120308e704"),
            (GoogleTVWire.pong(300), "4a0308ac02"),
            (GoogleTVWire.pong(0), "4a00"),
            (GoogleTVWire.key(23), "520408171003"),
            (GoogleTVWire.key(268), "5205088c021003"),
            (GoogleTVWire.launch("market://launch?id=com.x.y"), "d2051c0a1a6d61726b65743a2f2f6c61756e63683f69643d636f6d2e782e79"),
            // "a" and an emoji: 3 UTF-16 units, where Python's `len` says 2.
            (GoogleTVWire.insert("a\u{1F600}", counter: 5, fieldCounter: 7), "aa0115080510071a0f0801120b080310031a0561f09f9880"),
            (GoogleTVWire.insert("a", counter: 0, fieldCounter: 0), "aa010d1a0b08011207080110011a0161"),
        ] { #expect(hex(sent) == expected) }
        #expect(GoogleTVWire.Features.asked.rawValue == 615)
    }

    // MARK: Read

    @Test("What the TV says, with the fields Beaver doesn't know skipped")
    func messagesRead() throws {
        let configure = "0a4508ff0412400a0746616b65205456120446616b651801220231342a24636f6d2e676f6f676c652e616e64726f69642e74762e"
            + "72656d6f74652e736572766963653203352e32"
        // One unknown field of each kind: a varint, 64 bits, a length and 32 bits.
        let unknown = "8006" + "01" + "8106" + "0102030405060708" + "8206" + "02ffff" + "8506" + "01020304"
        for (sent, expected) in [
            (configure, GoogleTVWire.Message.configure(features: GoogleTVWire.Features(rawValue: 639), model: "Fake TV")),
            ("0a00", .configure(features: [], model: "")),
            ("1200", .setActive), ("120308ff04", .setActive),
            ("c202020801", .start(on: true)), ("c202020800", .start(on: false)), ("c20200", .start(on: false)),
            ("420308ac02", .ping(300)), ("4200", .ping(0)),
            ("a2011e0a0f080510016207636f6d2e782e796801120b0807120361626318032003",
             .app(package: "com.x.y", counter: 5, field: .init(counter: 7, text: "abc"))),
            ("a201020a00", .app(package: "", counter: 0, field: nil)),
            ("b201081206080912026869", .keyboard(.init(counter: 9, text: "hi"))),
            ("b20100", .keyboard(nil)),
            ("aa010408051007", .edit(counter: 5, fieldCounter: 7)),
            ("aa010c080510071a0612041a026869", .edit(counter: 5, fieldCounter: 7, text: "hi")),
            ("92030408641032", .other), ("1a020801", .other), ("", .other),
        ] {
            #expect(try GoogleTVWire.message(Data(testHex: sent)) == expected, "\(sent)")
            #expect(try GoogleTVWire.message(Data(testHex: unknown + sent + unknown)) == expected, "\(sent)")
        }
    }

    @Test("What the TV answers while pairing; a status that isn't 200 is a refusal whatever comes with it")
    func pairingReplies() throws {
        for (sent, expected) in [
            ("080210c8015a00", GoogleTVWire.Pairing.Reply.requestAck),
            ("080210c801a201080a04080310061801", .options),
            ("080210c801fa0100", .configurationAck),
            ("080210c801ca02020a00", .secretAck),
            ("080210c801", .other),
            ("0802109203", .refused(status: 402)), ("0802109003ca0200", .refused(status: 400)), ("", .refused(status: 0)),
        ] { #expect(try GoogleTVWire.Pairing.reply(Data(testHex: sent)) == expected, "\(sent)") }
    }

    @Test("Cut short or garbage, a message throws and never traps")
    func malformedMessages() throws {
        for bytes in ["08", "0a05", "0a0501", "0d0102", "0901", "80", "ffffffffffffffffffffff", "0b", "0c", "0e", "0f", "00", "0a01ff",
                      // A length of 2^64 - 1.
                      "0affffffffffffffffff01"] {
            #expect(throws: Protobuf.Malformed.self, "\(bytes)") { try GoogleTVWire.message(Data(testHex: bytes)) }
        }
        let whole = Data(testHex: "a2011e0a0f080510016207636f6d2e782e796801120b0807120361626318032003")
        for length in 1..<whole.count {
            #expect(throws: Protobuf.Malformed.self, "\(length) bytes") { try GoogleTVWire.message(whole.prefix(length)) }
        }
        // Any bytes at all: read or refused.
        var random = SystemRandomNumberGenerator()
        for _ in 0..<2_000 { _ = try? GoogleTVWire.message(Data((0..<40).map { _ in UInt8.random(in: 0...255, using: &random) })) }
    }

    @Test("Numbers of every size, a negative one too")
    func numbers() throws {
        for (value, bytes) in [(0, "00"), (127, "7f"), (128, "8001"), (300, "ac02"), (Int(UInt32.max), "ffffffff0f")] {
            #expect(hex(Protobuf.varint(UInt64(value))) == bytes)
            var data = Data(testHex: bytes + "55")
            #expect(try Protobuf.takeVarint(&data) == UInt64(value))
            #expect(data == Data([0x55]))
        }
        let negative = Protobuf.message { $0.number(1, -1) }
        #expect(hex(negative) == "08ffffffffffffffffff01")
        #expect(try Protobuf.Message(negative).number(1) == -1)
    }

    // MARK: Frames

    @Test("Frames come out whole however the socket cuts them, two at once too")
    func frames() throws {
        // The second has a length of two bytes, the third none.
        let messages = [Data("one".utf8), Data(repeating: 7, count: 300), Data(), Data("four".utf8)]
        let stream = Data(messages.map(Protobuf.framed).joined())
        func read(_ chunks: [Data]) throws -> [Data] {
            var reader = Protobuf.FrameReader(), read: [Data] = []
            for chunk in chunks {
                reader.append(chunk)
                while let message = try reader.next() { read.append(message) }
            }
            return read
        }
        #expect(try read([stream]) == messages)
        #expect(try read(stream.map { Data([$0]) }) == messages)
        for cut in 0...stream.count { #expect(try read([stream.prefix(cut), stream.dropFirst(cut)]) == messages, "cut at \(cut)") }
    }

    @Test("A frame over 1 MiB is refused by its length alone, and a length that never ends too")
    func oversizeFrame() throws {
        var reader = Protobuf.FrameReader()
        reader.append(Protobuf.varint(1 << 20))
        #expect(try reader.next() == nil)
        for length in [Protobuf.varint(1 << 20 + 1), Protobuf.varint(.max), Data(repeating: 0xff, count: 10)] {
            var reader = Protobuf.FrameReader()
            reader.append(length)
            #expect(throws: Protobuf.Malformed.self) { try reader.next() }
        }
    }

    // MARK: The code

    /// python3 -c 'import hashlib; c=int("c0"+"11"*255,16); s=int("d0"+"22"*255,16); e=65537; h=hashlib.sha256();
    /// [h.update(bytes.fromhex(x)) for x in (f"{c:X}", f"0{e:X}", f"{s:X}", f"0{e:X}", "0A1F")]; print(h.hexdigest())'
    @Test("The secret is the reference's, and a code whose first two characters don't fit it has none")
    func secret() {
        let exponent = Data([1, 0, 1])
        let client = (modulus: Data([0xc0]) + Data(repeating: 0x11, count: 255), exponent: exponent)
        let server = (modulus: Data([0xd0]) + Data(repeating: 0x22, count: 255), exponent: exponent)
        func secret(_ code: String) -> Data? { GoogleTVWire.Pairing.hash(code: code, client: client, server: server) }
        #expect(secret("BF0A1F").map(hex) == "bfa3c2dafdbc542a1c1305a78a5b2836aaaa3d8eb8e177299f3f7a4fa5912d2b")
        #expect(secret("bf0a1f") == secret("BF0A1F"))
        // Another first byte, another nonce, too short, too long, not hexadecimal, digits of another script.
        for code in ["BE0A1F", "BF0A1E", "BF0A1", "BF0A1F0", "BG0A1F", "", "BF0A1\u{0661}", "ＢＦ０Ａ１Ｆ"] { #expect(secret(code) == nil, "\(code)") }
        #expect(GoogleTVWire.Pairing.hash(code: "BF0A1F", client: server, server: client) == nil)
    }

    @Test("A code is taken as people write it, and as a JSON number that lost its zeros")
    func normalizedCode() {
        for (given, code) in [("a1b2c3", "A1B2C3"), (" A1B2C3\n", "A1B2C3"), ("a1 b2-c3", "A1B2C3"), ("1234", "001234"), ("0", "000000"),
                              ("A1", "A1"), ("1234567", "1234567"), ("", ""), (" - ", "")] {
            #expect(GoogleTVRemote.normalized(given) == code)
        }
    }

    @Test("What launch sends: a package's store link, any other link as it is, nothing else")
    func launchLinks() {
        #expect(GoogleTVRemote.link(for: "com.x.y") == "market://launch?id=com.x.y")
        let longest = "https://" + String(repeating: "a", count: GoogleTVRemote.linkLimit - 8)
        for link in ["https://example.com/show/1?a=b&c", "my-app://open", "intent:#Intent;package=com.x.y;end", longest] {
            #expect(GoogleTVRemote.link(for: link) == link)
        }
        for garbage in ["", "netflix", "com x y", "https:", "://x", "https://a\nb", "https://a\u{0}b", "1a://b", longest + "a"] {
            #expect(GoogleTVRemote.link(for: garbage) == nil, "\(garbage.prefix(30))")
        }
    }
}
