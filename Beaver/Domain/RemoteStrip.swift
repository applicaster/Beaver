//
//  RemoteStrip.swift
//  Beaver
//
//  D101: the rules of the Log feed's TV remote strip that a test can reach.
//  The strip itself is `Features/Remote/`.
//

import Foundation

public enum RemoteStrip {
    /// View → TV Remote in Log Feed; on by default.
    public static let visibleKey = "tvRemoteVisible"

    /// The viewed session is a live app on a kind of TV Beaver drives (its platform, from the handshake and
    /// `applicaster.v2`, is a driver's) on another machine. `host` is its peer address; none, or this Mac's own,
    /// means no TV to drive.
    public static func isShown(enabled: Bool, isLive: Bool, platform: String?, host: String?) -> Bool {
        guard enabled, isLive, RemoteDriver.forPlatform(platform) != nil, let host else { return false }
        return !RemoteHost.isThisMac(host)
    }

    /// What the strip's error line offers.
    public enum ErrorAction: Sendable { case retry, pair }

    /// A changed certificate fails again on Retry, and a code the TV didn't take ended its pairing: only pairing
    /// again (from scratch) gets past them.
    public static func errorAction(for error: any Error) -> ErrorAction {
        switch error as? TVRemoteError {
        case .certificateChanged?, .wrongCode?, .noPairingWaiting?: .pair
        default: .retry
        }
    }

    /// One step towards the TV's field holding what the Mac's does (D105).
    public enum Typing: Equatable, Sendable {
        case erase(Int, leaving: String)
        case add(String, giving: String)

        /// What the field holds of the person's text after it.
        public var result: String {
            switch self { case .erase(_, let text), .add(_, let text): text }
        }
    }

    /// `onTV`: what the TV took so far. Nil when that is `wanted`. Text the field held before is never touched.
    public static func typing(from onTV: String, to wanted: String) -> Typing? {
        let same = zip(onTV, wanted).prefix { $0 == $1 }.count
        if same < onTV.count { return .erase(onTV.count - same, leaving: String(onTV.prefix(same))) }
        if same < wanted.count { return .add(String(wanted.dropFirst(same)), giving: wanted) }
        return nil
    }

    /// Whether a key may take the TV's focus off the field being typed into. The volume doesn't: the text goes on after it.
    public static func endsText(_ key: RemoteKey) -> Bool { ![.volumeUp, .volumeDown, .mute].contains(key) }

    /// What a key pressed while the remote's keys have the keyboard types on the TV; nil for a key that types nothing
    /// (an arrow, Return, Esc). A space alone starts no text.
    public static func typed(_ characters: String, after text: String) -> String? {
        let types = !characters.isEmpty && characters.unicodeScalars.allSatisfy {
            // F700–F8FF: AppKit's function keys (arrows, F1, Page Up).
            !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value)
        }
        return types && !(text.isEmpty && characters == " ") ? characters : nil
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
