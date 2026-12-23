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
  - `stripShowsForEveryDriverPlatform` — `RemoteStrip.isShown` true for `lg_tv`; false for `android`, `ios`, `vidaa`, nil. (Tasks 3–5 assert their own platforms in their own test files.)
  - `statusAndPairNameTheDriver` — `structuredContent.driver`, and the summary's "<driver name> at <host>".
- [ ] **Step 2:** `swift test --filter RemoteDriver` → fails to compile.
- [ ] **Step 3: Implement** in the order: `RemoteTLS.swift` (move, then `swift test --filter TVRemote` still green) → `RemoteDriver.swift` + `TVRemote.swift` + `LGRemote` conformance → `TVRemotes` → `RemoteStrip` → `RemoteTools` / `StatusTools` → the strip's model and view → the card, the instructions sentence, the two MCP.md rows. `RemoteTools.lgPlatform` and `RemoteStrip.lgPlatform` are deleted; nothing outside `LGRemote.swift` and `RemoteDriver.lg` says "lg" or "LG".
- [ ] **Step 4:** `swift test` → every earlier test passes (only `otherPlatformsSaySo`'s sentence edited) plus the new suite; `make build` succeeds.
- [ ] **Step 5: Commit** `feat: TV remote drivers — a registry picks the driver per TV (D104)`.

---

## Tasks 3–5: the drivers

Common to the three driver tasks:

- Read `Beaver/Transport/Remote/RemoteDriver.swift`, `RemoteTLS.swift`, `TVRemote.swift`, `TVRemotes.swift` and `LGRemote.swift` (the model for a driver: an actor, the hold deadline from `beginHold`, `ensureConnected(by:)`, how a credential is stored and dropped, `connectError`) and `FakeLGTV` in `BeaverTests/TVRemoteTests.swift` (the model for a fake TV) before writing.
- A driver's factory is an extension in its own file (`extension RemoteDriver { static func samsung(…) -> RemoteDriver }`); the only edit to `RemoteDriver.swift` is one more element in `all`, in the order `lg`, `samsung`, `androidtv`, `appletv`. `RemoteDriverTests.swift` is not edited: each driver's own test file asserts `RemoteStrip.isShown` for its platforms.
- Errors are `TVRemoteError`'s existing cases, with `driver:` set to the driver's id where the case has it. No new case. A driver's `Texts` are read inside fixed sentences (`TVRemoteError.errorDescription`): `noRemote` after "Beaver found no TV remote at <host>: ", `check` after "Check the address, and ", `pairHow` inside "Pair it once (…)", `accept` after "Pair again, then ".
- A driver's test seams are initializer parameters with production defaults (addresses, timings), as `LGRemote.init(host:keys:urls:…)` has.
- The wire is in the task's notes file under `plans/`; where the notes and the spec disagree, the spec wins; where both are silent, do what the named reference client does and say so in the report.
- The last test of each task drives the driver through `MCPServer` the way `RemoteToolsTests.Fixture` does (`TVRemotes(keys: MemoryRemoteKeyStore(), drivers: [<the driver with its test seam>])`): `remote_pair`, `remote_status`, `remote_press`, `remote_type` (the typed text is in no result, `structuredContent` or journal entry), `remote_app`, `remote_screenshot`.

### Task 3: Samsung

**Spec:** design §4, §7, §8. **Wire:** `plans/2026-12-12-tv-remote-wire-samsung.md`. Reference client: samsung-tv-ws-api.

**Files:**
- Create: `Beaver/Transport/Remote/SamsungRemote.swift`
- Modify: `Beaver/Transport/Remote/RemoteDriver.swift` (`all`)
- Test: `BeaverTests/SamsungRemoteTests.swift` (with `FakeSamsungTV`)

**Interfaces — Produces:**

```swift
actor SamsungRemote: RemoteConnection {
    struct Endpoints: Sendable { var rest: URL; var channel: URL }
    /// `https://<host>:8002` and `wss://<host>:8002` (IPv6 hosts bracketed).
    static func endpoints(_ host: String) -> Endpoints
    static let clientName = "Beaver"
    static let infoLimit = 256 << 10, replyLimit = 64 << 10, messageLimit = 1 << 20
    init(host: String, keys: any RemoteKeyStore,
         endpoints: @escaping @Sendable (String) -> Endpoints = SamsungRemote.endpoints,
         timing: RemoteDriver.Timing, requestTimeout: Duration = .seconds(10),
         appsTimeout: Duration = .seconds(3), keyGap: Duration = .milliseconds(120))
    // The pure parts, tested directly:
    static func channelURL(_ base: URL, token: String?) -> URL      // …/api/v2/channels/samsung.remote.control?name=QmVhdmVy[&token=…]
    static func keyName(_ key: RemoteKey) -> String                  // "KEY_ENTER"
    static func keyMessage(_ key: RemoteKey) -> JSON
    static func textMessage(_ text: String) -> JSON                  // SendInputString, base64 in Cmd
    static func token(in connect: JSON) -> String?                   // data.token as a string or a number
    static func isAppId(_ id: String) -> Bool                        // ^[A-Za-z0-9._-]{1,128}$
}
extension RemoteDriver {
    static func samsung(endpoints: @escaping @Sendable (String) -> SamsungRemote.Endpoints = SamsungRemote.endpoints) -> RemoteDriver
}
```

`RemoteDriver.samsung`: id `samsung`, name `Samsung TV`, platforms `["samsung_tv"]`, pairing `.prompt`, capabilities `[.keys, .text, .apps]`, keys `RemoteKey.allCases`, texts:

| | |
|---|---|
| `noRemote` | `nothing answers like a Samsung TV's remote on port 8002` |
| `check` | `that the TV is on (not in standby), a 2018 or newer model, and on this Mac's subnet` |
| `pairHow` | `a person chooses Allow on the TV` |
| `accept` | `choose Allow on the TV (a remembered Deny is under Settings → General → External Device Manager → Device Connection Manager → Device List)` |
| `pairingLine` | `Choose Allow on the TV…` |

Credential: `RemoteCredential(driver: "samsung", clientKey: <token, "" when the TV gave none>, certSHA256: <the pin>)`.

- [ ] **Step 1: `FakeSamsungTV`** in the test file: TLS listeners on 127.0.0.1 (one speaking WebSocket for the channel, one answering HTTP for `/api/v2/` and `/api/v2/applications/<id>`), with an identity made in memory from a PKCS#12 embedded in the test as base64 (`SecPKCS12Import` with `kSecImportToMemoryOnly`; a second identity for the pin test). Scripted as design §7 lists; records every upgrade (path, `name`, `token`), frame and HTTP request. If an in-memory identity can't be made without the Keychain, stop and report: don't touch the Keychain.
- [ ] **Step 2: Failing tests** (`@Suite("Samsung remote")`):
  - `keyTable` — every `RemoteKey` has a name; BACK `KEY_RETURN`, OK `KEY_ENTER`, REWIND `KEY_REWIND`, FASTFORWARD `KEY_FF`, BLUE `KEY_BLUE`, VOLUMEUP `KEY_VOLUP`, CHANNELDOWN `KEY_CHDOWN`, digit 7 `KEY_7`; `keyMessage(.ok)` is exactly `{"method":"ms.remote.control","params":{"Cmd":"Click","DataOfCmd":"KEY_ENTER","Option":"false","TypeOfRemote":"SendRemoteKey"}}`.
  - `channelAddress` — the name is base64 of `Beaver`; the token is percent-encoded; no token, no parameter.
  - `probe` — a Samsung document → nil; `PowerState: "standby"` → `.unreachable` whose reason says standby; another JSON, HTML → `.noRemote(driver: "samsung")`; `TokenAuthSupport` absent or `"false"` → `.unsupported`; a document over `infoLimit` is refused without reading past it; nothing listening → `.noRemote` or `.unreachable` as `LGRemote.connectError` decides.
  - `pairStoresTheTokenAndThePin` — the fake "accepts" after 200 ms: `.paired(already: false)`; the credential holds the token and the fake's certificate hash. A number token (`123456789`) is stored as `"123456789"`.
  - `pairAgainIsAlready`, `pairDeclined` (`ms.channel.unauthorized`), `pairTimesOut` (silence to the deadline, and `ms.channel.timeOut`), `eventsBeforeTheVerdictAreSkipped`.
  - `forgottenTokenIsNotPaired` — `unauthorized` to a stored token: `.notPaired`, the credential is gone, no frame was sent.
  - `renewedTokenIsStored`; `timeOutWithATokenNamesTheSubnet`; `silenceWithATokenNamesRemotePair` (ready budget shortened).
  - `keysKeepTheirGap` — two presses with `keyGap: .milliseconds(80)` arrive ≥ 80 ms apart, in order.
  - `textReplaces`; `textAddsToWhatTheFieldHolds` (the fake opened its keyboard with "ab": `type("c", replace: false)` sends "abc"); `addingBlindIsUnsupported` (no `imeUpdate` seen on this connection) and `addingToAPasswordIsUnsupported`, each naming `replace: true`; `noKeyboardIsRefused` (after `imeEnd`); `textWithNoEventsIsSent`; `textReceivedGoesOnceBeforeTheFirstText`; `enterIsInputEnd`.
  - `textStaysOutOfErrors` — every error a failing `type` can throw (closed socket, refused, unsupported) doesn't contain the text or its base64.
  - `appsLaunchAndClose` — `POST` / `DELETE /api/v2/applications/3201907018807` and `…/AbCdEfGhIj.theApp`; 404 → `.refused` naming the id; 401 → `.refused` naming Developer Mode's Host PC IP; a redirect isn't followed.
  - `appIdsAreChecked` — `../x`, `a/b`, `a?b=c`, `a b`, `""`, 129 characters: refused, the fake saw no request.
  - `appsListOrUnsupported` — the fixture reply → `[RemoteApp(id: "111299001912", title: "YouTube")]`, titles cleaned, at most 500; silence → `.unsupported` after `appsTimeout`.
  - `screenshotIsUnsupported`, `foregroundIsUnknown` (nil).
  - `repliesAreBounded` — a channel message over `messageLimit` and an app reply over `replyLimit` fail the call at the limit.
  - `anotherCertificateSendsNothing` — the second identity: `.certificateChanged`; the fake recorded no upgrade (so no token left the Mac).
  - `stripShowsForSamsung` — `RemoteStrip.isShown(platform: "samsung_tv", …)`.
  - `throughTheTools` (see above; `remote_screenshot` is an error holding "X-Ray's `ui` toolbox" and `Example:`).
- [ ] **Step 3:** `swift test --filter Samsung` → fails to compile.
- [ ] **Step 4: Implement `SamsungRemote`** with `URLSession` (one ephemeral session with `RemoteTLS`'s delegate, as `LGRemote` has): `URLSessionWebSocketTask` for the channel (`maximumMessageSize = messageLimit`; it answers the TV's pings itself), data tasks for the document and the app calls, read through `bytes(for:)` with the limit counted as it arrives, as `LGRemote.download` does. One receive loop keeps the keyboard state (`unknown` / `open(text: String?, secret: Bool)` / `closed`) and feeds the verdict and the app list to whoever waits. Never build an address from what the TV sent.
- [ ] **Step 5:** `swift test --filter Samsung` passes; `swift test` passes; `make build` succeeds.
- [ ] **Step 6: Commit** `feat: Samsung TV remote — keys, text and apps over the Tizen channel (D104)`.

### Task 4: Android TV and Fire TV

**Spec:** design §5, §7, §8. **Wire:** `plans/2026-12-12-tv-remote-wire-adb.md`. Reference client: AOSP `adb` (the notes cite it).

**Files:**
- Create: `Beaver/Transport/Remote/ADB.swift` — `ADBPacket`, `ADBKey`, `ADBConnection` (the link: framing, sign-in, one command at a time).
- Create: `Beaver/Transport/Remote/AndroidRemote.swift` — the driver: commands, what goes into a shell, parsing, the screenshot.
- Modify: `Beaver/Transport/Remote/RemoteDriver.swift` (`all`)
- Test: `BeaverTests/ADBTests.swift`, `BeaverTests/AndroidRemoteTests.swift` (with `FakeADB`)

**Interfaces — Consumes:** `BigUInt` (Task 1): `BigUInt(2).power(BigUInt(4096), modulus: n)` for `R² mod n`; `n0inv` is five Newton steps on a `UInt32` (notes §c).

**Interfaces — Produces:**

```swift
struct ADBPacket: Equatable, Sendable {
    static let cnxn: UInt32 = 0x4e584e43, auth: UInt32 = 0x48545541, open: UInt32 = 0x4e45504f,
               okay: UInt32 = 0x59414b4f, wrte: UInt32 = 0x45545257, clse: UInt32 = 0x45534c43, stls: UInt32 = 0x534c5453
    static let headerSize = 24, maxPayload = 1 << 20
    var command: UInt32, arg0: UInt32, arg1: UInt32, payload: Data
    var encoded: Data                                           // header (byte-sum checksum, magic) + payload
    /// Throws for a short header, a wrong magic or a length over `maxPayload`.
    static func header(_ bytes: Data) throws -> (command: UInt32, arg0: UInt32, arg1: UInt32, length: Int)
}

struct ADBKey: Sendable {
    static func generate() throws -> ADBKey                     // RSA-2048, e = 65537, in memory only
    init(der: Data) throws                                      // PKCS#1 private key
    var der: Data { get }
    func sign(token: Data) throws -> Data                       // .rsaSignatureDigestPKCS1v15SHA1; throws unless 20 bytes
    func publicKeyPayload(label: String) throws -> Data         // base64(struct) + " " + label + "\0"
    static func androidStruct(modulus: Data, exponent: UInt32) -> Data   // 524 bytes; modulus big-endian, 256 bytes
}

actor AndroidRemote: RemoteConnection {
    static let textLimit = 1 << 20, screenshotLimit = 32 << 20, clearCount = 200
    init(host: String, keys: any RemoteKeyStore, port: UInt16 = 5555, timing: RemoteDriver.Timing,
         requestTimeout: Duration = .seconds(10), label: String = AndroidRemote.keyLabel)
    static var keyLabel: String { get }                         // "beaver@<this Mac's name, [A-Za-z0-9-] only>"
    // The pure parts, tested directly:
    static func keyCode(_ key: RemoteKey) -> Int?               // nil for .exit
    static func isAppId(_ id: String) -> Bool
    static func textCommand(_ text: String) throws -> String?   // nil for ""; throws .unsupported for a character outside 0x20–0x7E
    static func foreground(in output: String) -> String?
    static func launchable(in output: String) -> [RemoteApp]
    static func model(inBanner banner: String) -> String?
    static func image(png: Data) throws -> RemoteImage
}
extension RemoteDriver { static func androidTV(port: UInt16 = 5555) -> RemoteDriver }
```

`RemoteDriver.androidTV`: id `androidtv`, name `Android TV`, platforms `["android_tv", "amazon_fire_tv"]`, pairing `.prompt`, all four capabilities, keys every `RemoteKey` but `.exit`, texts:

| | |
|---|---|
| `noRemote` | `nothing answers like Android's debug bridge on port 5555` |
| `check` | `on the TV turn on Developer options → Network debugging (Fire TV: Settings → My Fire TV → Developer options → ADB debugging)` |
| `pairHow` | `a person accepts “Allow USB debugging?” on the TV and ticks “Always allow from this computer”` |
| `accept` | `choose Allow on the TV, with “Always allow from this computer” ticked (choosing Deny looks the same as not answering)` |
| `pairingLine` | `Accept “Allow USB debugging?” on the TV, with “Always allow” ticked…` |

Credential: `RemoteCredential(driver: "androidtv", clientKey: <base64 of ADBKey.der>, certSHA256: nil)`.

- [ ] **Step 1: Failing tests** in `BeaverTests/ADBTests.swift` (`@Suite("ADB wire")`):
  - `packetBytes` — `ADBPacket(command: cnxn, arg0: 0x01000001, arg1: 0x100000, payload: "host::\0")` encodes to `43 4e 58 4e 01 00 00 01 00 00 10 00 07 00 00 00 32 02 00 00 bc b1 a7 b1 68 6f 73 74 3a 3a 00`; `header` reads it back.
  - `headersAreChecked` — 23 bytes, a wrong magic and a length of `maxPayload + 1` each throw.
  - `androidKeyFormat` — for one fixed 2048-bit modulus (hex in the test), `androidStruct` equals the bytes `python3` gives (`n0inv = (-pow(n, -1, 2**32)) % 2**32`, `rr = pow(2, 4096, n)`, all little-endian: `<LL256s256sL`); the payload is base64 of 524 bytes, a space, the label, one NUL, under 4096 bytes.
  - `signatureVerifies` — a generated key signs a 20-byte token; `SecKeyVerifySignature(…, .rsaSignatureDigestPKCS1v15SHA1, …)` accepts it against the public key rebuilt from the struct; 19 and 21 bytes throw; `init(der:)` of `der` signs the same.
- [ ] **Step 2: `FakeADB`** in `BeaverTests/AndroidRemoteTests.swift` as design §7 and notes §g describe: profiles `modern`, `old`, `tls`, `noAuth`; a set of trusted keys; the dialog script (`accept`, `acceptAlways`, `never`, `close`); a command table (exact string or a closure) → output bytes; waits for the client's `OKAY` after every `WRTE`; records each packet and each command string. It verifies signatures and the key struct's `n0inv` and `rr` itself.
- [ ] **Step 3: Failing tests** (`@Suite("Android TV remote")`):
  - `pairShowsTheDialogOnce` — `acceptAlways` after 200 ms: `.paired(already: false)`; the credential's key is the one the fake was sent, labelled `beaver@…`; `pair` again → `.paired(already: true)`; after `disconnect()` a key press signs in with no `RSAPUBLICKEY`.
  - `denyIsSilence` — `never`: `.pairingTimedOut(driver: "androidtv")` at the deadline; nothing stored.
  - `acceptedOnceIsForgotten` — `accept` (the key isn't trusted on the next connection): after `disconnect()`, a call is `.notPaired`, the credential is gone, and that connection carried no `RSAPUBLICKEY`.
  - `pairingKeepsItsKey` — pairing again after that sends the public key of a stored key when one exists, a new one otherwise.
  - `noAuthTVPairsWithoutADialog`; `wirelessDebuggingIsUnsupported` (`tls`, from `probe`, `pair` and a call; the text names Network debugging and `adb tcpip 5555`).
  - `probeShowsNothing` — the fake received one `CNXN` and nothing else; a closed port is `.noRemote(driver: "androidtv")`.
  - `oldAndroid` — profile `old`: every packet Beaver sends has a correct checksum, `OPEN` ends in NUL with `arg1 == 0`, a 300 KB screenshot arrives through 4096-byte packets.
  - `keysAreKeyEvents` — `press(.ok)` runs exactly `exec:input keyevent 23`; the table: UP 19, DOWN 20, LEFT 21, RIGHT 22, BACK 4, HOME 3, MENU 82, INFO 165, PLAY 126, PAUSE 127, STOP 86, REWIND 89, FASTFORWARD 90, RED 183, GREEN 184, YELLOW 185, BLUE 186, digits 7–16, VOLUMEUP 24, VOLUMEDOWN 25, MUTE 164, CHANNELUP 166, CHANNELDOWN 167; EXIT nil; `press` returns only after the stream's `CLSE`.
  - `appIdsAreValidated` — `com.x; reboot`, `com.x$(id)`, "com.x\nreboot", `a b`, `-p`, `com..x`, `com`, `9com.x`, 224 characters: `.refused`, the fake saw no `OPEN`. `com.applicaster.companion` runs exactly `exec:monkey -p com.applicaster.companion -c android.intent.category.LEANBACK_LAUNCHER 1`; "No activities found" retries with `android.intent.category.LAUNCHER`; neither injects → `.refused`. `close` runs `exec:am force-stop <id>`.
  - `textIsQuoted` — `textCommand("it's $(reboot) `id` \"x\" \\ ;")` is `input text 'it'\''s $(reboot) `id` "x" \ ;'`; `"100%sure"` becomes two `input text` commands (`'100%'` and `'sure'`) joined by `; `; `"é"`, a tab and a newline throw `.unsupported` whose text holds the count and not the character; `""` is nil.
  - `replaceClearsFirst` — one `exec`: `input keyevent 123` followed by 200 × ` 67`, then `; ` and the text command; `type("", replace: true)` is the clear alone. `enterIsKey66`.
  - `foregroundApp` — the SHIELD's lines (notes §h) → the package; an Android 12 line `    topResumedActivity=ActivityRecord{1a2b3c u0 com.x.y/.Main t12}` → `com.x.y`; no match → nil.
  - `appsAreListed` — the `query-activities` output in notes §h → ids in order, title = id, no duplicates; an output with no component lines falls back to `pm list packages -3`.
  - `modelAndVersion` — the banner `device::ro.product.name=darcy;ro.product.model=SHIELD Android TV;ro.product.device=darcy;features=…` → `SHIELD Android TV`; `osVersion` from `getprop ro.build.version.release`.
  - `screenshots` — a 1280×720 PNG (drawn with CoreGraphics in the test) comes back as it is, `image/png`; a 3840×2160 one comes back `image/jpeg`, 1920 wide; bytes that aren't a PNG and a PNG header claiming 20000 px are `.refused`.
  - `outputIsBounded` — a screenshot that never ends is `.refused` at `screenshotLimit` (shortened through a test seam) and Beaver sent `CLSE`; text output over `textLimit` likewise; a header claiming more than `maxPayload` closes the connection; a command that never finishes is `.noAnswer` at `requestTimeout`.
  - `aDropMidCommandReconnects` — the fake closes mid-output: that call fails, the next one signs in again and works.
  - `stripShowsForAndroidTV` — `android_tv` and `amazon_fire_tv` yes; `android` no.
  - `throughTheTools` (see above; `remote_status` lists the keys without EXIT and the foreground app; `remote_screenshot` returns the picture).
- [ ] **Step 4:** `swift test --filter "ADB|Android"` → fails to compile.
- [ ] **Step 5: Implement** `ADB.swift` (an `NWConnection` with `TCP_NODELAY`; reads exactly a header, then exactly its payload; local stream ids count up from 1) and `AndroidRemote.swift`. `SecKeyCreateRandomKey` without `kSecAttrIsPermanent`; the modulus from `SecKeyCopyExternalRepresentation` of the public key (PKCS#1 `SEQUENCE { n, e }`: a minimal DER read). The screenshot through ImageIO: read the pixel size from the source's properties before any decode; scale with `CGImageSourceCreateThumbnailAtIndex` (`kCGImageSourceThumbnailMaxPixelSize`).
- [ ] **Step 6:** `swift test --filter "ADB|Android"` passes; `swift test` passes; `make build` succeeds.
- [ ] **Step 7: Commit** `feat: Android TV and Fire TV remote — keys, text, apps and a screenshot over ADB (D104)`.

### Task 5: Apple TV

Built only if the lead says so (design §6 "Go / no-go"). Two commits: the codecs and the pairing math first, then the driver.

**Spec:** design §6, §7, §8. **Wire:** `plans/2026-12-12-tv-remote-wire-companion.md`. Reference client: pyatv 0.18.0 (installed at `~/.local/share/uv/tools/pyatv`; run its own code with that environment's `python` to make any vector the notes lack, and paste the result as hex with a comment naming the pyatv function).

**Files:**
- Create: `Beaver/Transport/Remote/AppleTV/OPACK.swift`, `TLV8.swift`, `SRPClient.swift`, `HAPPairing.swift` (the pair-setup and pair-verify messages and checks), `RTIPayload.swift` (the text plists)
- Create: `Beaver/Transport/Remote/AppleTV/CompanionConnection.swift`, `AppleTVRemote.swift`
- Modify: `Beaver/Transport/Remote/RemoteDriver.swift` (`all`), `Info.plist` (`NSBonjourServices`: `_companion-link._tcp`)
- Test: `BeaverTests/CompanionCodecTests.swift`, `BeaverTests/AppleTVRemoteTests.swift` (with `FakeAppleTV`)

**Interfaces — Consumes:** `BigUInt` (Task 1). `(B − k·v) mod N` is written `(B + N − (k * v) % N) % N`.

**Interfaces — Produces:**

```swift
enum OPACK {
    indirect enum Value: Equatable, Sendable {
        case null, bool(Bool), int(Int64), double(Double), string(String), data(Data), uuid(UUID), date(Date)
        case array([Value]), dictionary([Pair])
        struct Pair: Equatable, Sendable { var key: Value; var value: Value }
        subscript(key: String) -> Value? { get }
    }
    static let depthLimit = 32
    static func pack(_ value: Value) -> Data             // never a back-reference; ints by signed range
    static func unpack(_ data: Data) throws -> Value     // back-references resolved; throws past depthLimit or the data's end
}
enum TLV8 {
    static func encode(_ items: [(tag: UInt8, value: Data)]) -> Data   // values over 255 bytes split
    static func decode(_ data: Data) throws -> [UInt8: Data]            // split values joined
}
struct SRPClient {                                        // SRP-6a, RFC 5054 3072-bit group, SHA-512, as srptools computes it
    init(username: String, password: String, privateKey: Data)        // a: 32 random bytes in production
    var publicKey: Data { get }                                        // A, 384 bytes
    mutating func process(salt: Data, serverPublicKey: Data) throws    // throws when B mod N == 0
    var proof: Data { get }                                            // M1
    func verify(serverProof: Data) -> Bool                             // M2
    var sessionKey: Data { get }                                       // K
}
enum RTIPayload {
    static func sessionUUID(inStart reply: Data) throws -> Data        // from _tiD's keyed archive
    static func clear(session: Data) -> Data
    static func insert(_ text: String, session: Data) -> Data
}
actor AppleTVRemote: RemoteConnection {
    struct Service: Sendable, Equatable { var port: UInt16; var model: String?; var name: String?; var flags: UInt64? }
    typealias Resolve = @Sendable (_ host: String, _ within: Duration) async -> Service?
    static let frameLimit = 1 << 20
    static func bonjour(_ host: String, _ within: Duration) async -> Service?   // NWBrowser + resolve, AppleTV* models only
    init(host: String, keys: any RemoteKeyStore, resolve: @escaping Resolve = AppleTVRemote.bonjour,
         timing: RemoteDriver.Timing, requestTimeout: Duration = .seconds(10))
}
extension RemoteDriver { static func appleTV(resolve: @escaping AppleTVRemote.Resolve = AppleTVRemote.bonjour) -> RemoteDriver }
```

`RemoteDriver.appleTV`: id `appletv`, name `Apple TV`, platforms `["tvos"]`, pairing `.code`, capabilities `[.keys, .text, .apps]`, keys UP DOWN LEFT RIGHT OK BACK HOME PLAY PAUSE REWIND FASTFORWARD VOLUMEUP VOLUMEDOWN CHANNELUP CHANNELDOWN, texts:

| | |
|---|---|
| `noRemote` | `no Apple TV advertises its remote there (Bonjour _companion-link._tcp)` |
| `check` | `that the Apple TV is awake and on this Mac's network, and that Beaver may use the local network (System Settings → Privacy & Security → Local Network)` |
| `pairHow` | `the Apple TV shows a 4-digit code that a person reads` |
| `accept` | `type the code the Apple TV shows` |
| `pairingLine` | `Type the code the Apple TV shows` |

Credential: `RemoteCredential(driver: "appletv", clientKey: <JSON: {"seed": b64, "id": "<pairing id>", "tvKey": b64, "tvId": "<TV's identifier>"}>, certSHA256: nil)`.

- [ ] **Step 1 (5a): Failing codec tests** in `CompanionCodecTests.swift`, every expected value from the notes or from pyatv's code: OPACK (each tag both ways, the notes' vectors; a back-reference decodes; nesting past 32 and a truncated buffer throw; ints at the signed boundaries 127/128, −1, 2³¹, 2³²), TLV8 (a 600-byte value splits and joins), `SRPClient` (the notes' fixed `a`, salt, `B` and PIN → `A`, `M1`, `K`, and the server's `M2` verifies; a wrong PIN's `M2` doesn't; `B = 0` and `B = N` throw), `HAPPairing` (the M5 encrypted TLV and the verify M3 for fixed keys equal pyatv's bytes; a tampered M4 proof and a bad M6 signature are refused), `RTIPayload` (clear and insert equal pyatv's bytes for a fixed session UUID and text, non-ASCII text included; a start reply without a session throws).
- [ ] **Step 2:** `swift test --filter Companion` → fails to compile. **Step 3:** implement the five files (CryptoKit for Curve25519, HKDF, ChaCha20-Poly1305 and SHA-512; the binary plist written and read by hand for these shapes only). **Step 4:** the suite and `swift test` pass. **Commit** `feat: Apple TV remote — the Companion codecs and pairing math (D104)`.
- [ ] **Step 5 (5b): `FakeAppleTV`** (notes §9, design §7) and failing tests (`@Suite("Apple TV remote")`):
  - `pairInTwoCalls` — `pair(code: nil)` → `.codeShown`, the fake got M1 on a socket that stays open; `pair(code: "1234")` on the same socket → `.paired(already: false)`; the credential holds what the fake exchanged; the code is in no error.
  - `wrongCode` → `.wrongCode`; a back-off TLV → `.refused` naming the seconds; `codeAfterTheSocketClosed` → `.noPairingWaiting`; `pairingDisabledOnTheTV` (flags `& 0x4`) fails before M1.
  - `verifyEveryConnection` — a call after `disconnect()` runs pair-verify, sends `_systemInfo` (with a 12-hex `_i` that isn't `cafecafecafe`), `_touchStart`, `_sessionStart`, `TVRCSessionStart`, then the command.
  - `forgottenPairingIsNotPaired` — an error in verify M2 or M4, or another TV identifier: `.notPaired`, the credential is gone.
  - `closeAfterVerifyReconnectsOnce`; `repliesWithEmEcEdAreErrors`.
  - `keys` — each key's `_hidC` down and up codes (UP 1, DOWN 2, LEFT 3, RIGHT 4, BACK 5, OK 6, HOME 7, VOLUMEUP 8, VOLUMEDOWN 9, CHANNELUP 15, CHANNELDOWN 16) and PLAY / PAUSE / REWIND / FASTFORWARD as `_mcc`; `keys` lacks RED, MENU, EXIT, digits.
  - `apps` — the list sorted by title; `launch` sends `_launchApp`; `_ec: 4` is `.refused`; `close` is `.unsupported` naming HOME and `devicectl`; `foregroundApp` is nil; `screenshot` is `.unsupported`.
  - `text` — no `_tiD` → `.refused` ("no text field has focus"); `replace: true` sends clear then insert; `enter` is `.unsupported`; the text is in no error.
  - `framesAreBounded` — a header claiming more than `frameLimit` closes the connection; a reply that never comes is `.noAnswer` at `requestTimeout`.
  - `noAppleTVThere` — `resolve` returns nil: `probe` is `.noRemote(driver: "appletv")`.
  - `stripShowsForAppleTV` — platform `tvOS` (any case).
  - `throughTheTools` (see above; pairing through `remote_pair` twice; `remote_app(close)` is the `unsupported` text).
- [ ] **Step 6:** fails to compile. **Step 7:** implement `CompanionConnection` and `AppleTVRemote`. **Step 8:** the suites, `swift test` and `make build` pass. **Commit** `feat: Apple TV remote — keys, text and apps over the Companion link (D104)`.

### Task 6: Documents

After the drivers that ship are merged into the branch.

**Files:** `DECISIONS.md` (D104, in the style of D101: the decision, then each choice with its cost if wrong, then what a device confirmed and what none did, from design §8), `Beaver/Resources/MCP.md` (the Tools table rows, the `remote` recipe with one short block per kind of TV — how it pairs, what it can't do and what to use instead — and "Testing without Xcode": what to turn on at each TV), `Beaver/MCP/MCPServer.swift` (`instructions`), the six tools' descriptions in `RemoteTools.swift` (no sentence may be true of LG only: "check with remote_screenshot" becomes conditional on the TV having one), `Beaver/MCP/AgentAccess.swift` (the card), `CHANGELOG.md` `[Unreleased]`, `ARCHITECTURE.md` (the remote paragraph and the file list).

- [ ] **Step 1:** Write them. `swift test` (the MCP.md drift tests) and `make build` pass.
- [ ] **Step 2: Commit** `feat: TV remote drivers — decision D104 and the docs`.
