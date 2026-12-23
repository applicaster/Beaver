import Testing
import Foundation
@testable import BeaverCore

/// D98: a person's or agent's Disconnect closes with code 4000, which tells
/// the SDK to stop reconnecting. Every other close must not, or the app
/// would stay away after a mere timeout.
@Suite("WSServer disconnect close code", .timeLimit(.minutes(1)))
struct WSServerDisconnectTests {

    private func listening(silenceTimeout: Duration = .seconds(15)) async throws -> (WSServer, port: UInt16) {
        try await listeningServer { WSServer(port: $0, silenceTimeout: silenceTimeout) }
    }

    /// Reads until the server closes; the close code is set by then.
    private func readUntilClosed(_ client: URLSessionWebSocketTask) async {
        while (try? await client.receive()) != nil {}
    }

    @Test("Disconnect sends close code 4000 and ends the session")
    func disconnectSends4000() async throws {
        let (server, port) = try await listening()
        let client = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)")!)
        client.resume()
        _ = try await client.receive() // handshake

        let id: UUID? = await race(timeout: .seconds(10)) {
            for await case .connected(let id) in server.inbound { return id }
            return nil
        } ?? nil
        let connection = try #require(id)
        await server.disconnect(connection)
        await readUntilClosed(client)

        #expect(client.closeCode.rawValue == 4000)
        #expect(client.closeReason.map { String(decoding: $0, as: UTF8.self) } == "disconnected by Beaver")
        let ended = await race(timeout: .seconds(10)) {
            for await case .disconnected(let gone) in server.inbound where gone == connection { return true }
            return false
        }
        #expect(ended == true)
        await server.stop()
    }

    @Test("The silence timeout does not close with 4000")
    func silenceCloseIsNot4000() async throws {
        let (server, port) = try await listening(silenceTimeout: .milliseconds(300))
        let client = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)")!)
        client.resume()
        _ = try await client.receive() // handshake
        await readUntilClosed(client)

        #expect(client.closeCode.rawValue != 4000)
        await server.stop()
    }
}
