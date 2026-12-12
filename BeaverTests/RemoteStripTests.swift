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
}
