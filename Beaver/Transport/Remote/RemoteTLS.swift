//
//  RemoteTLS.swift
//  Beaver
//
//  D101, D104: how a TV remote trusts a TV's TLS certificate. A TV's own
//  certificate (LG's is LGE's own chain, CN "LGE TV SSG") matches no host
//  and no trust store, so each remote accepts it for its host only — never
//  process-wide — and pins it on first use. Shared by every driver that
//  speaks TLS to the TV.
//

import CryptoKit
import Foundation
import Synchronization

enum RemoteTLS {
    /// The SHA-256 of a certificate in DER, as credentials keep it.
    static func fingerprint(_ certificate: Data) -> String {
        SHA256.hash(data: certificate).map { String(format: "%02x", $0) }.joined()
    }

    /// The TLS rule (trust on first use): the hash to store with the key,
    /// nil when there's nothing new to store (plain `ws`, or the same
    /// certificate); a different certificate throws before anything is sent.
    // ponytail: D101 §8 item 8 — if a TV's certificates aren't stable per TV, drop this rule (and the stored hash).
    static func checkCertificate(stored: String?, presented: String?, host: String) throws -> String? {
        guard let presented else { return nil }
        guard let stored else { return presented }
        guard stored == presented else { throw TVRemoteError.certificateChanged(host: host) }
        return nil
    }
}

/// A remote's own URLSession delegate. It accepts the TV's certificate for
/// this host only — never process-wide — once the certificate rule passes,
/// and tells `open` when a WebSocket opened.
final class SessionDelegate: NSObject, URLSessionWebSocketDelegate, Sendable {
    private struct State {
        var opening: [Int: CheckedContinuation<Void, any Error>] = [:]
        /// The SHA-256 of the last certificate this host presented.
        var presented: String?
        /// The last handshake was refused by the certificate rule.
        var rejected = false
    }
    private let state = Mutex(State())
    private let host: String
    private let keys: any RemoteKeyStore

    init(host: String, keys: any RemoteKeyStore) {
        self.host = host
        self.keys = keys
    }

    var presented: String? { state.withLock { $0.presented } }

    func takeRejected() -> Bool { state.withLock { s in defer { s.rejected = false }; return s.rejected } }

    /// Starts `task` and returns once its WebSocket is open; throws its error, or `URLError(.timedOut)`.
    func open(_ task: URLSessionWebSocketTask, timeout: Duration) async throws {
        let id = task.taskIdentifier
        let timer = Task { [weak self] in
            try await Task.sleep(for: timeout)
            self?.finish(id, URLError(.timedOut))
            task.cancel()
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                state.withLock { $0.opening[id] = continuation }
                task.resume()
            }
        } onCancel: {
            finish(id, CancellationError())
            task.cancel()
        }
    }

    private func finish(_ id: Int, _ error: (any Error)?) {
        guard let continuation = state.withLock({ $0.opening.removeValue(forKey: id) }) else { return }
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        finish(webSocketTask.taskIdentifier, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        finish(task.taskIdentifier, error ?? URLError(.networkConnectionLost))
    }

    /// Never followed: the TV names its picture's address, and a redirect would take Beaver elsewhere.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust,
              RemoteHost.normalize(space.host) == host,
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first
        else { return completionHandler(.performDefaultHandling, nil) }
        let hash = RemoteTLS.fingerprint(SecCertificateCopyData(leaf) as Data)
        do {
            _ = try RemoteTLS.checkCertificate(stored: keys.load(host)?.certSHA256, presented: hash, host: host)
            state.withLock { $0.presented = hash }
            completionHandler(.useCredential, URLCredential(trust: trust))
        } catch {
            state.withLock { $0.rejected = true }
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    /// `bytes(for:)` asks the task, never the session, about the TV's certificate: the same rule (an https download
    /// otherwise fails as an untrusted certificate).
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }
}
