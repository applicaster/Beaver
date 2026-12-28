import Testing
import Foundation
import Network
import Synchronization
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
    /// throws with what it reports instead (a taken port, say, at once), so
    /// the test stops there and not at whatever fails later without a server.
    func startListening() async throws {
        try await start()
        let problem = await race(timeout: signalTimeout) { () -> String? in
            for await state in self.state {
                if case .listening = state { return nil }
                if case .failed(let reason) = state { return reason }
            }
            return "its states ended"
        } ?? "nothing after \(signalTimeout): \(currentState)"
        if let problem { throw NeverCame(description: "The WebSocket server isn't listening: \(problem)") }
    }
}

/// Ports for the tests' own servers. Every test process takes them from a
/// range of its own, so two runs on one Mac (two checkouts, two sessions)
/// don't listen on the same number.
///
/// They stay below 49152, where the ports the system hands out begin. A
/// `WSServer` on a port the system picked (`port: 0`) was tried and failed
/// both ways: macOS gives a listener on 127.0.0.1 (the MCP listener, a fake
/// TV, in this run or another) the very port a `WSServer` holds on every
/// address, and a client to 127.0.0.1 then reaches the wrong one; and once
/// the server stops, its port goes to some client, after which nothing can
/// listen on it for 30 s (`TIME_WAIT`), which the rebind tests need to.
///
/// A run must not take more than `perProcess`: past it the numbers start over,
/// and a fake on 127.0.0.1 gets the clients of a `WSServer` still on that
/// port. A whole run takes about 110.
enum TestPort {
    private static let first = 20_000, perProcess = 200
    private static let taken = Mutex(0)

    /// The next port of this process's range.
    static func next() -> UInt16 {
        let range = Int(getpid()) % ((49_152 - first) / perProcess)
        let offset = taken.withLock { n in defer { n += 1 }; return n % perProcess }
        return UInt16(first + range * perProcess + offset)
    }
}

/// A WebSocket server that listens, and its port: one of `TestPort`'s.
/// `make` builds the server for the port to try. If another run has that
/// port (its process id fell in the same range), the next one is tried.
func listeningServer(_ make: @Sendable (UInt16) -> WSServer = { WSServer(port: $0) }) async throws -> (WSServer, port: UInt16) {
    var problem = ""
    for _ in 0..<10 {
        let port = TestPort.next()
        let server = make(port)
        do {
            try await server.startListening()
            return (server, port)
        } catch {
            problem = "\(error)"
            await server.stop()
        }
    }
    throw NeverCame(description: "No port for a test server. The last one: \(problem)")
}

/// A TCP connection to a port on this Mac, connected.
///
/// It asks for a local port of its own. Left to itself, Network.framework
/// remembers the connections a process accepted: when a listener here served
/// a client from port Q and hung up first, and a later listener is given
/// port Q, a plain `NWConnection` from this process to Q is sent out from
/// the first listener's port. That pair of ports is still closing (30 s), so
/// macOS answers "Address already in use" and the connection waits for a
/// network change that loopback never has. It happens once in some twenty
/// runs, when the ports the system gives listeners catch up with the ports
/// it gave clients, and it used to hang the run. `URLSession`, a BSD socket
/// and other processes are not affected.
func connect(toLocalPort port: UInt16) async throws -> NWConnection {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: parameters)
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
    if let problem {
        connection.cancel()
        throw NeverCame(description: "No connection to 127.0.0.1:\(port): \(problem)")
    }
    return connection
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

@Suite("Test clients", .timeLimit(.minutes(1)))
struct TestClientTests {
    private func listener(on port: NWEndpoint.Port = .any) throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        return try NWListener(using: parameters)
    }

    @Test("A test client reaches a listener on a port that was a client's a moment ago")
    func portThatWasAClients() async throws {
        // A listener that hangs up first, as the MCP listener does after its reply.
        let first = try listener()
        first.newConnectionHandler = { connection in
            connection.stateUpdateHandler = { if case .ready = $0 { connection.cancel() } }
            connection.start(queue: .global())
        }
        try await first.startListening(as: "The first listener", on: .global())
        defer { first.cancel() }

        let client = try await connect(toLocalPort: first.port!.rawValue)
        guard case .hostPort(_, let port)? = client.currentPath?.localEndpoint, port != .any else {
            throw NeverCame(description: "The client has no local port")
        }
        _ = try? await client.read("The first listener didn't hang up")
        client.cancel()

        // A second listener gets the port the client had, once the client's socket is closed.
        var second: NWListener?
        var problem = ""
        for _ in 0..<50 where second == nil {
            let candidate = try listener(on: port)
            candidate.newConnectionHandler = { $0.start(queue: .global()) }
            do {
                try await candidate.startListening(as: "The second listener", on: .global())
                second = candidate
            } catch {
                problem = "\(error)"
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        guard let second else { throw NeverCame(description: "Port \(port) didn't come free: \(problem)") }
        defer { second.cancel() }

        try await connect(toLocalPort: port.rawValue).cancel()
    }

    @Test("A test server whose port is taken gets the next one")
    func takenPortIsSkipped() async throws {
        let (holder, taken) = try await listeningServer()
        // The first try is made on the holder's port, as when another run's process id falls in this run's range.
        let tries = Mutex(0)
        let (server, port) = try await listeningServer { port in
            WSServer(port: tries.withLock { n in defer { n += 1 }; return n == 0 } ? taken : port)
        }
        #expect(port != taken)
        #expect(tries.withLock { $0 } == 2)
        try await connect(toLocalPort: port).cancel()
        await server.stop()
        await holder.stop()
    }
}
