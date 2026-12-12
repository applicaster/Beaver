//
//  RemoteStrip.swift
//  Beaver
//
//  D101: the rules of the Log feed's TV remote strip that a test can reach.
//  The strip itself is `Features/Remote/`.
//

import Foundation

public enum RemoteStrip {
    /// View → TV Remote; on by default.
    public static let visibleKey = "tvRemoteVisible"

    /// The platform an LG webOS app reports (handshake and `applicaster.v2`).
    static let lgPlatform = "lg_tv"

    /// The viewed session is a live LG TV app on another machine. `host` is
    /// its peer address; none, or this Mac's own, means no TV to drive.
    public static func isShown(enabled: Bool, isLive: Bool, platform: String?, host: String?) -> Bool {
        guard enabled, isLive, platform == lgPlatform, let host else { return false }
        return !RemoteHost.isThisMac(host)
    }

    /// What the strip's error line offers.
    public enum ErrorAction: Sendable { case retry, pair }

    /// A changed certificate fails again on Retry: only pairing again (from scratch) gets past it.
    public static func errorAction(for error: any Error) -> ErrorAction {
        if case .certificateChanged? = error as? TVRemoteError { return .pair }
        return .retry
    }

    /// The Mac keys the strip takes while it has keyboard focus. Nothing else.
    public enum Keyboard: Sendable { case left, right, up, down, returnKey, escape, delete }

    public static func key(for keyboard: Keyboard) -> RemoteKey {
        switch keyboard {
        case .left: .left
        case .right: .right
        case .up: .up
        case .down: .down
        case .returnKey: .ok
        case .escape, .delete: .back
        }
    }
}
