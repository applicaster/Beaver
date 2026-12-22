import Testing
@testable import BeaverCore

@Suite("TV remote strip: when it shows, which keys it takes (D101)")
struct RemoteStripTests {

    @Test func shown() {
        #expect(RemoteStrip.isShown(enabled: true, isLive: true, platform: "lg_tv", host: "192.168.1.68"))
        #expect(!RemoteStrip.isShown(enabled: false, isLive: true, platform: "lg_tv", host: "192.168.1.68"))
        #expect(!RemoteStrip.isShown(enabled: true, isLive: false, platform: "lg_tv", host: "192.168.1.68"))
        #expect(!RemoteStrip.isShown(enabled: true, isLive: true, platform: "vidaa", host: "192.168.1.68"))
        #expect(!RemoteStrip.isShown(enabled: true, isLive: true, platform: nil, host: "192.168.1.68"))
        #expect(!RemoteStrip.isShown(enabled: true, isLive: true, platform: "lg_tv", host: nil))
        #expect(!RemoteStrip.isShown(enabled: true, isLive: true, platform: "lg_tv", host: "127.0.0.1"))
    }

    @Test("A changed certificate offers Pair… (Retry would fail again); other errors offer Retry")
    func errorAction() {
        #expect(RemoteStrip.errorAction(for: TVRemoteError.certificateChanged(host: "192.168.1.68")) == .pair)
        #expect(RemoteStrip.errorAction(for: TVRemoteError.unreachable(host: "192.168.1.68", reason: "x")) == .retry)
        #expect(RemoteStrip.errorAction(for: TVRemoteError.busy(host: "192.168.1.68")) == .retry)
    }

    @Test func keyboard() {
        #expect(RemoteStrip.key(for: .left) == .left)
        #expect(RemoteStrip.key(for: .right) == .right)
        #expect(RemoteStrip.key(for: .up) == .up)
        #expect(RemoteStrip.key(for: .down) == .down)
        #expect(RemoteStrip.key(for: .returnKey) == .ok)
        #expect(RemoteStrip.key(for: .escape) == .back)
        #expect(RemoteStrip.key(for: .delete) == .back)
    }

    @Test("The TV's field follows the Mac's (D105): only what changed is erased and added, whatever the edit")
    func typing() {
        #expect(RemoteStrip.typing(from: "", to: "") == nil)
        #expect(RemoteStrip.typing(from: "news", to: "news") == nil)
        #expect(RemoteStrip.typing(from: "", to: "n") == .add("n", giving: "n"))
        #expect(RemoteStrip.typing(from: "news", to: "new") == .erase(1, leaving: "new"))
        // Whatever the person did in between (typed on, pasted, changed the middle), the steps end at the newest text.
        for (from, to) in [("", "привет"), ("helo", "hello"), ("hello", ""), ("ab👍🏽", "ab"), ("e", "e\u{301}t"), ("news", "sport")] {
            var field = "before " + from, onTV = from, steps = 0
            while let step = RemoteStrip.typing(from: onTV, to: to), steps < 5 {
                switch step {
                case .erase(let count, _): field = String(field.dropLast(count))
                case .add(let added, _): field += added
                }
                onTV = step.result
                steps += 1
            }
            #expect(field == "before " + to)
            #expect(steps <= 2)
        }
    }

    @Test("Letters start text on the TV; arrows, Return, Esc, Backspace and a lone space don't")
    func typedKeys() {
        #expect(RemoteStrip.typed("a", after: "") == "a")
        #expect(RemoteStrip.typed("ж", after: "") == "ж")
        #expect(RemoteStrip.typed("7", after: "") == "7")
        #expect(RemoteStrip.typed(" ", after: "a") == " ")
        for none in ["", " ", "\r", "\u{1B}", "\u{7F}", "\t", "\u{F700}", "\u{F704}"] {
            #expect(RemoteStrip.typed(none, after: "") == nil, "\(none.debugDescription)")
        }
    }
}
