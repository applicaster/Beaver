# TV Remote Drivers (Samsung, Android TV, Apple TV) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The six `remote_*` tools and the remote strip drive a Samsung Tizen TV, an Android TV / Fire TV and an Apple TV the way they drive an LG TV today.

**Architecture:** `TVRemotes` stops being hard-wired to `LGRemote`: a `RemoteDriver` value describes each kind of remote (id, name, session platforms, pairing style, capabilities, keys, texts, a factory), and the registry picks one per TV address. Each new driver is a `RemoteConnection` in `Beaver/Transport/Remote/`, tested against a fake TV on 127.0.0.1. The tools and the strip never name a vendor.

**Tech Stack:** Swift 6, Foundation `URLSession` (WebSocket, HTTP), Network.framework (`NWConnection` for ADB and Companion, `NWListener` for fake TVs, `NWBrowser` for Bonjour), Security (Keychain, RSA), CryptoKit (Curve25519, HKDF, ChaCha20-Poly1305, SHA-512), ImageIO, SwiftUI, Swift Testing.

**Spec:** `plans/2026-12-12-tv-remote-drivers-design.md` — read it first, and `plans/2026-12-11-tv-remote-design.md` (D101) which it builds on. This plan argues from them and does not repeat them.

## Global Constraints

- Follow the repo's `CLAUDE.md` (MCP rules 1–8, changelog, docs). `swift test` passes after every task (894 tests pass on the base commit); `make build` after any task that touches `Beaver/Features/`, `BeaverApp.swift`, `AppEnvironment.swift` or `Info.plist`.
- Each task ends in one commit on the task's branch: message prefix `feat:`, no `Co-Authored-By` or any attribution line. No pushes.
- New files under `Beaver/` and `BeaverTests/` join the Xcode project on their own (file-system-synchronized groups); don't edit `project.pbxproj`.
- BeaverCore (SPM) excludes `Beaver/Features`, `BeaverApp.swift`, `AppEnvironment.swift`: anything a test needs lives outside those.
- No new dependencies (no SwiftPM packages, no bundled binaries, no shelling out to `adb`, `python` or `node`).
- Tests never touch the Keychain, a real TV or the network beyond 127.0.0.1. Fake TVs bind 127.0.0.1 on a port the OS picks.
- Don't launch the Beaver app or any GUI. Stop every background process you start (PIDs from `$!`, `kill` without `2>/dev/null`) and check it is gone (`pgrep`).
- **LG must not change:** `LGRemote`'s wire behaviour, timings and texts, and every test in `TVRemoteTests`, `RemoteToolsTests`, `RemoteStripTests` pass without edits, except the one sentence the spec §3.6 names.
- No tool takes focus or activates Beaver. Every tool result has a one-line `summary` and `Next:` calls; every `ToolError` says what to do and ends with `Example: …`.
- Text typed through `remote_type`, and a pairing code, appear in no summary, body, `structuredContent`, journal entry, log line or error. A driver never puts what it sent into an error.
- What a TV sends is untrusted: every read is bounded (bytes and time), every string shown passes `TVText.clean`, every address the TV names is checked before use.
- No tool call may run longer than 60 s: getting ready ≤ 10 s per hold, a request ≤ 10 s, a probe ≤ 3 s, the model/OS read ≤ 5 s (D101's budgets, unchanged).
- Wire facts the spec marks ⚠ are unverified on a device: build them as written, keep each in one place, mark the spot `// ponytail: <what to check on a device>`.
- Comments say why, not what; match the surrounding files' density and voice.

## Review Focus

Inputs the spec implies but doesn't spell out; each has a test in the task named.

1. The address a credential was saved for now belongs to another kind of TV (DHCP moved it): the old key is never sent to it; the call is `notPaired`. → Task 2, `credentialOfAnotherDriverIsNotPaired`.
2. A pairing code arrives with nothing waiting for it (the first call timed out, Beaver restarted, the user took too long): a clear "start again", not a hang or a crash. → Task 2, `codeWithNothingWaiting`.
3. A caller-supplied app id or typed text contains shell syntax (`'; reboot; '`, `$(…)`, a newline) on Android: the app id is refused before anything is sent; the text arrives as text. → Task 4, `appIdsAreValidated`, `textIsQuoted`.
4. A TV answers a gigantic or endless reply (a 2 GB "screenshot", a shell command that never ends, a frame claiming 4 GB): refused at the cap, the call ends within its deadline, nothing is buffered past the cap. → Tasks 3, 4, 5, `…IsBounded` tests.
5. A sequence contains a key this kind of remote doesn't have (RED on an Apple TV): the whole sequence is refused before the first key goes out. → Task 2, `unknownKeyForDriverRefusesTheSequence`.

---

### Task 1: `BigUInt`

Arithmetic for SRP-6a (Apple TV pairing, Task 5) and Android's RSA public-key format (Task 4). Independent of every other task.

**Files:**
- Create: `Beaver/Support/BigUInt.swift`
- Test: `BeaverTests/BigUIntTests.swift`

**Interfaces — Produces:**

```swift
/// An unsigned integer of any size: what SRP-6a and Android's RSA key format need, nothing more.
// ponytail: not constant-time. Fine for a pairing on the LAN; replace before using it for anything long-lived.
struct BigUInt: Equatable, Comparable, Sendable {
    static let zero: BigUInt
    init(_ value: UInt64)
    init(bytes: some Sequence<UInt8>)            // big-endian; leading zeros allowed; empty is zero
    init?(hex: String)                            // any case; whitespace and newlines ignored; "" is nil
    var isZero: Bool { get }
    var bitWidth: Int { get }                     // 0 for zero
    var bytes: Data { get }                       // big-endian, no leading zeros; zero is one 0x00 byte
    func bytes(count: Int) -> Data                // big-endian, left-padded with zeros; precondition: it fits
    func words32(count: Int) -> [UInt32]          // little-endian 32-bit words, zero-padded; precondition: it fits
    static func + (a: BigUInt, b: BigUInt) -> BigUInt
    static func - (a: BigUInt, b: BigUInt) -> BigUInt   // precondition: a >= b
    static func * (a: BigUInt, b: BigUInt) -> BigUInt
    static func % (a: BigUInt, m: BigUInt) -> BigUInt   // precondition: m != 0
    func power(_ exponent: BigUInt, modulus: BigUInt) -> BigUInt   // precondition: modulus != 0
}
```

- [ ] **Step 1: Write the failing tests** in `BeaverTests/BigUIntTests.swift` (`@Suite("BigUInt")`, `@testable import BeaverCore`). Make the expected values with `python3 -c` (`int.from_bytes`, `pow(b, e, m)`, `hex`), and paste them as hex literals:
  - `roundTrips`: bytes → value → bytes; leading zeros dropped; `bytes(count:)` pads; `words32(count:)` of `0x0102030405060708` with count 3 is `[0x05060708, 0x01020304, 0]`; `init?(hex:)` with spaces and newlines; zero.
  - `comparesAndAdds`: carries across word boundaries (`2^64 − 1` + 1, `2^128 − 1` + `2^128 − 1`), subtraction with borrow, `<` on different lengths.
  - `multipliesAndReduces`: two 1536-bit values multiplied, the 3072-bit product reduced by a 3072-bit modulus; a value smaller than the modulus is unchanged; `x % 1 == 0`.
  - `modPow`: `5^a mod N` for the 3072-bit SRP group prime (RFC 5054 appendix A, 3072-bit group: N as hex, g = 5) with a 256-bit `a`; an even modulus (`3^200 mod 2^64`); exponent 0 is 1; modulus 1 is 0.
  - `modPowIsFastEnough`: a 3072-bit base, 3072-bit exponent and the 3072-bit prime finish within 5 s in this (debug) build; assert on `ContinuousClock` elapsed time.
- [ ] **Step 2:** `swift test --filter BigUInt` → fails to compile (`BigUInt` not defined).
- [ ] **Step 3: Implement `BigUInt`** in `Beaver/Support/BigUInt.swift`. Limbs in a little-endian `[UInt64]` (or `[UInt32]`), normalised (no high zero limbs) so `==` is limb equality. `%` by schoolbook long division (Knuth D) or shift-subtract; `power` by square-and-multiply, with Montgomery multiplication when the modulus is odd if Step 4's time bound needs it. No `Foundation` number types, no dependency.
- [ ] **Step 4:** `swift test --filter BigUInt` → all pass, `modPowIsFastEnough` included; then `swift test` → 894 + the new tests pass.
- [ ] **Step 5: Commit** `feat: BigUInt for the TV remote's pairing math (D104)`.

---

### Task 2: The driver seam

`TVRemotes` holds `any RemoteConnection` and picks a driver per host; the tools and the strip stop naming LG. No new driver yet: after this task Beaver behaves exactly as 4.26.0 for an LG TV.

**Files:**
- Create: `Beaver/Transport/Remote/RemoteDriver.swift` — `RemoteDriver`, `RemoteConnection`, `PairStep`, `RemoteDriver.lg(urls:)`, `RemoteDriver.all`, lookups.
- Create: `Beaver/Transport/Remote/RemoteTLS.swift` — LG's `SessionDelegate` and the certificate rule, moved out of `LGRemote.swift` unchanged in behaviour (spec §3.7).
- Modify: `Beaver/Transport/Remote/TVRemote.swift` — `TVRemote.keys`; `TVRemoteError.unsupported(what:instead:)`, `.wrongCode(host:)`, `.noPairingWaiting(host:)`; `driver: String = "lg"` on the cases whose text is per-driver (spec §3.6); `RemoteInfo.label` uses the driver's name.
- Modify: `Beaver/Transport/Remote/LGRemote.swift` — conforms to `RemoteConnection` (`pair(code:until:)` wraps `pair(until:)`), `keys`, uses `RemoteTLS`.
- Modify: `Beaver/Transport/Remote/TVRemotes.swift` — the registry (spec §3.2, §3.3).
- Modify: `Beaver/Domain/RemoteStrip.swift` — `isShown` asks `RemoteDriver.forPlatform`; `errorAction` offers `.pair` for `.wrongCode` and `.noPairingWaiting` too.
- Modify: `Beaver/MCP/Tools/RemoteTools.swift`, `Beaver/MCP/Tools/StatusTools.swift` — per-driver target, texts, `driver` and `code` arguments, `unsupported`, the key check and the 45 s stop (spec §3.3, §3.4, §3.6).
- Modify: `Beaver/Features/Remote/RemoteStripModel.swift`, `RemoteStripView.swift` — the driver's name and lines, `.codeEntry`, hidden controls (spec §3.5).
- Modify: `Beaver/MCP/AgentAccess.swift` (the card's note and example), `Beaver/MCP/MCPServer.swift` (`instructions`: one sentence naming the four kinds and both pairing styles), `Beaver/Resources/MCP.md` (the `remote_status` / `remote_pair` rows gain `driver` and `code`; the recipe's "LG TVs only" sentence). The full documentation pass is Task 6.
- Modify: `BeaverTests/RemoteToolsTests.swift` — only the two assertions on "Beaver drives LG TVs only so far" in `otherPlatformsSaySo`.
- Test: `BeaverTests/RemoteDriverTests.swift` (with `FakeRemoteDriver`).

**Interfaces — Consumes:** everything D101 built (`TVRemote`, `LGRemote`, `TVRemotes`, `RemoteKeyStore`, `RemoteTools`, `RemoteStrip`).

**Interfaces — Produces** (Tasks 3–5 implement these; names are fixed):

```swift
// RemoteDriver.swift
public struct RemoteDriver: Sendable {
    public enum Pairing: Sendable { case prompt, code }
    public struct Texts: Sendable {
        /// "nothing answers like an LG TV's remote on ports 3001 and 3000" — after "… at <host>: "
        public var noRemote: String
        /// What to check on the TV when nothing answers; may be empty. LG: "on an older TV turn on Settings → Network → LG Connect Apps"
        public var check: String
        /// What a person does at the TV to pair. LG: "a person accepts the prompt on the TV"
        public var pairHow: String
        /// What to choose on the TV, for pairingTimedOut / pairingDeclined. LG: "choose Accept on the TV"
        public var accept: String
        /// The strip's line while a prompt pairing waits. LG: "Accept the prompt on the TV…"
        public var pairingLine: String
    }
    public struct Timing: Sendable { public var ready: Duration; public var info: Duration; public var probe: Duration }
    public let id: String
    public let name: String
    public let platforms: Set<String>
    public let pairing: Pairing
    public let capabilities: Set<RemoteCapability>
    public let keys: [RemoteKey]
    public let texts: Texts
    let make: @Sendable (_ host: String, _ keys: any RemoteKeyStore, _ timing: Timing) -> any RemoteConnection

    public static let all: [RemoteDriver]                     // [.lg()] after this task
    public static func named(_ id: String) -> RemoteDriver?   // among `all`
    public static func forPlatform(_ platform: String?) -> RemoteDriver?   // lowercased match, among `all`
    static func lg(urls: @escaping @Sendable (String) -> [URL] = { LGRemote.ssapURLs($0) }) -> RemoteDriver
}

protocol RemoteConnection: TVRemote {
    func beginHold() async
    func probe() async -> TVRemoteError?
    func pair(code: String?, until deadline: ContinuousClock.Instant) async throws -> PairStep
}
enum PairStep: Sendable, Equatable { case paired(already: Bool), codeShown }

// TVRemote.swift
public protocol TVRemote: Sendable { …; var keys: [RemoteKey] { get } }
// TVRemoteError: .unsupported(what: String, instead: String), .wrongCode(host: String), .noPairingWaiting(host: String)

// TVRemotes.swift
public init(keys: any RemoteKeyStore, screenshots: URL? = nil)                       // RemoteDriver.all
init(keys:screenshots:urls:busyWait:infoTimeout:readyTimeout:)                       // unchanged: registers .lg(urls:) alone
init(keys: any RemoteKeyStore, screenshots: URL? = nil, drivers: [RemoteDriver],
     busyWait: Duration = TVRemotes.busyWait, infoTimeout: Duration = LGRemote.infoTimeout,
     readyTimeout: Duration = LGRemote.readyTimeout)
public func driver(for host: String, platform: String?, explicit: String?) throws -> RemoteDriver?
public func detect(_ host: String) async -> [RemoteDriver]
public func isPaired(_ host: String, driver: String? = nil) -> Bool
public func unreachableReason(_ host: String, driver: String? = nil) async -> String?
public func pair(_ host: String, driver: String? = nil, code: String? = nil, timeout: Duration) async throws -> PairOutcome
public func withRemote<T: Sendable>(_ host: String, driver: String? = nil, wait: Bool = true,
                                    _ body: @Sendable (any TVRemote) async throws -> T) async throws -> T
// PairOutcome: .alreadyPaired(RemoteInfo), .paired(RemoteInfo), .codeNeeded(RemoteInfo)
```

`driver(for:platform:explicit:)` throws a `TVRemoteError` for an unknown `explicit` id whose text lists the ids. `driver: nil` in `isPaired` / `unreachableReason` / `pair` / `withRemote` means: the stored credential's driver, else the only registered driver, else `detect`.

Tool arguments added: `driver` on `remote_status` and `remote_pair` (`ToolSchema.string(…, oneOf: RemoteDriver.all.map(\.id))`), `code` on `remote_pair`. `remote_status` / `remote_pair` results gain `"driver"` in `structuredContent`; `remote_pair`'s `outcome` gains `"codeNeeded"`.

- [ ] **Step 1: Write `FakeRemoteDriver` and the failing tests** in `BeaverTests/RemoteDriverTests.swift`. `FakeRemoteDriver` is a `final class … : RemoteConnection` scripted through a `Mutex`'d state (answers to `probe`, `pair`, each `TVRemote` method; a log of calls) with `static func driver(id:name:platforms:pairing:capabilities:keys:log:) -> RemoteDriver`. Tests (spec §3.8), through `TVRemotes(keys:drivers:)` and, for tool behaviour, through `MCPServer` the way `RemoteToolsTests.Fixture` does:
  - `explicitBeatsPlatformBeatsCredential`, `unknownDriverIdListsTheIds`
  - `credentialOfAnotherDriverIsNotPaired` — a credential saved with `driver: "a"`, the session's platform maps to driver `b`: `withRemote` throws `.notPaired`, `b.make` got no call that reads the key (the fake's log shows no `press`), and `a` was never made.
  - `detectFindsTheOneThatAnswers`, `detectWithNoneAndWithSeveral` (through `remote_status` and `remote_pair`: the error names the kinds and says to pass `driver`, with an example)
  - `codePairing` — `remote_pair(host)` → `outcome == "codeNeeded"`, `Next` holds `remote_pair(host: "…", code:`; `remote_pair(host, code: "1234")` → `paired`; the fake received "1234"; "1234" is in neither result's text nor `structuredContent`, nor in the journal entry.
  - `wrongCode`, `codeWithNothingWaiting`, `codeForAPromptDriverIsRefused` (nothing reaches the fake)
  - `unsupportedSaysWhatInstead` — a fake without `screenshot`: `remote_screenshot` is an error holding the driver's `instead` text and `Example:`, and not the words "then remote_screenshot"; same for `remote_app(close)` thrown from `close`.
  - `unknownKeyForDriverRefusesTheSequence` — a fake whose `keys` lack `.red`: `remote_press(keys: ["DOWN", "RED"])` errors naming RED and the driver's keys; the fake saw no `press`.
  - `sequenceStopsAt45Seconds` — inject the limit (an internal `RemoteTools` static the test shortens, or a parameter) so a fake whose `press` sleeps makes the sequence stop: the error names the keys sent.
  - `labelsAndTextsArePerDriver` — `RemoteInfo(driver: "x", …).label` for a registered fake vs an unknown id ("TV at …"); `TVRemoteError.noRemote(host:driver:)` reads the fake's `texts.noRemote`.
  - `stripShowsForEveryDriverPlatform` — `RemoteStrip.isShown` true for `lg_tv`; false for `android`, `ios`, `vidaa`, nil. (Tasks 3–5 add their platforms to this test.)
  - `statusAndPairNameTheDriver` — `structuredContent.driver`, and the summary's "<driver name> at <host>".
- [ ] **Step 2:** `swift test --filter RemoteDriver` → fails to compile.
- [ ] **Step 3: Implement** in the order: `RemoteTLS.swift` (move, then `swift test --filter TVRemote` still green) → `RemoteDriver.swift` + `TVRemote.swift` + `LGRemote` conformance → `TVRemotes` → `RemoteStrip` → `RemoteTools` / `StatusTools` → the strip's model and view → the card, the instructions sentence, the two MCP.md rows. `RemoteTools.lgPlatform` and `RemoteStrip.lgPlatform` are deleted; nothing outside `LGRemote.swift` and `RemoteDriver.lg` says "lg" or "LG".
- [ ] **Step 4:** `swift test` → every earlier test passes (only `otherPlatformsSaySo`'s sentence edited) plus the new suite; `make build` succeeds.
- [ ] **Step 5: Commit** `feat: TV remote drivers — a registry picks the driver per TV (D104)`.
