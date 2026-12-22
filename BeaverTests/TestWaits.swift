import Foundation
import Network
@testable import BeaverCore

// Waits with an end. A test that waits for something that never comes fails
// here and says what it waited for. With a bare continuation it keeps the
// whole run from finishing, and nothing says which test it was.

/// What a test waited for and didn't get.
struct NeverCame: Error, CustomStringConvertible {
    let description: String
}

/// How long a signal may take on a loaded machine before the test gives up.
let signalTimeout: Duration = .seconds(30)

/// The stream's next element: the signal a test waits for instead of
/// sleeping for as long as the other side usually takes.
func next<T: Sendable>(of stream: AsyncStream<T>, _ what: @autoclosure @Sendable () -> String,
                       within timeout: Duration = signalTimeout) async throws -> T {
    guard let value = await race(timeout: timeout, { await stream.first { _ in true } }) ?? nil else {
        throw NeverCame(description: "\(what()): nothing after \(timeout)")
    }
    return value
}

/// What `start` hands to its callback. For the Network and URLSession calls
/// that answer through one: a callback that is never called ends the wait
/// after `timeout` instead of never.
func callback<T: Sendable>(_ what: @autoclosure @Sendable () -> String, within timeout: Duration = signalTimeout,
                           _ start: (@escaping @Sendable (T) -> Void) -> Void) async throws -> T {
    let (results, result) = AsyncStream<T>.makeStream()
    start { result.yield($0) }
    return try await next(of: results, what(), within: timeout)
}

extension NWListener {
    /// Starts the listener and returns once it listens. One that fails, waits
    /// (its port is taken) or says nothing throws, naming `name`.
    func startListening(as name: String, on queue: DispatchQueue) async throws {
        let problem: String? = try await callback("\(name) didn't start listening") { done in
            stateUpdateHandler = { state in
                switch state {
                case .ready: done(nil)
                case .failed(let error), .waiting(let error): done("\(error)")
                case .cancelled: done("cancelled")
                default: break
                }
            }
            start(queue: queue)
        }
        stateUpdateHandler = nil
        if let problem {
            cancel()
            throw NeverCame(description: "\(name) can't listen: \(problem)")
        }
    }
}

extension WSServer {
    /// Starts the server and returns once it listens. One that doesn't
    /// throws with what it reports instead (a taken port, say), so the test
    /// stops there and not at whatever fails later without a server.
    func startListening() async throws {
        try await start()
        let listening: Void? = await race(timeout: signalTimeout) {
            for await state in self.state { if case .listening = state { return } }
        }
        if listening == nil {
            throw NeverCame(description: "The WebSocket server isn't listening after \(signalTimeout): \(currentState)")
        }
    }
}

/// A TCP connection to a port on this Mac, connected.
///
/// On a busy Mac a new connection now and then gets "Address already in
/// use": macOS hands out local ports in sequence from a range of 16 384 and
/// a closed connection keeps its port for 30 s, so several test runs at once
/// (one makes over a thousand connections) run the range short.
/// Network.framework then waits for the network to change, which loopback
/// never does, and whoever awaits that connection waits for good. A new
/// connection gets another port.
func connect(toLocalPort port: UInt16) async throws -> NWConnection {
    var problems: [String] = []
    for _ in 1...5 {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let problem: String? = try await callback("No connection to 127.0.0.1:\(port): \(connection.state)") { done in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: done(nil)
                case .waiting(let error), .failed(let error): done("\(error)")
                default: break
                }
            }
            connection.start(queue: .global())
        }
        connection.stateUpdateHandler = nil
        guard let problem else { return connection }
        connection.cancel()
        problems.append(problem)
    }
    throw NeverCame(description: "No connection to 127.0.0.1:\(port): \(problems.joined(separator: "; "))")
}

extension NWConnection {
    /// The next bytes from the peer (none when it closed), or the error.
    /// A connection that never connects answers nothing: the wait ends and
    /// says what state it is in.
    func read(_ what: String) async throws -> Data {
        let (data, error): (Data?, NWError?) = try await callback("\(what): the connection is \(state)") { done in
            receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, error in done((data, error)) }
        }
        if let error { throw error }
        return data ?? Data()
    }
}
