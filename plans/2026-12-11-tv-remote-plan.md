# TV Remote (LG first) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Beaver drives an LG webOS TV like its remote — keys, text, launch/close, screenshot — from six MCP tools and a strip in the Log feed's detail pane.

**Architecture:** A `TVRemote` protocol in BeaverCore (`Beaver/Transport/Remote/`) with one driver, `LGRemote`, a Swift port of tester-army's `lg-ssap.js` (SSAP over `URLSessionWebSocketTask`). A `TVRemotes` actor owned by `AppEnvironment` holds one remote per TV address, the pairing keys (Keychain) and a per-TV lock; the MCP tools (`Beaver/MCP/Tools/RemoteTools.swift`) and the SwiftUI strip (`Beaver/Features/Remote/`) share that one instance.

**Tech Stack:** Swift 6, Foundation `URLSession` WebSockets, Network.framework (`NWListener`) for the fake TV in tests, Security (Keychain), ImageIO, SwiftUI, Swift Testing.

**Spec:** `plans/2026-12-11-tv-remote-design.md` — read it first; this plan argues from it and does not repeat it. Reference client to port: `/Users/antonkononenko/Work/Applicaster/tester-army/runner/drivers/lg-ssap.js` (read-only, another repo).

## Global Constraints

- Follow the repo's `CLAUDE.md` (MCP rules 1–8, changelog, docs). `swift test` must pass after every task; `make build` after Tasks 1 and 3 (they touch the app target).
- **No commits, no pushes, no branch changes.** The user commits. Leave the work in the tree.
- New files under `Beaver/` and `BeaverTests/` join the Xcode project on their own (file-system-synchronized groups); don't edit `project.pbxproj`.
- BeaverCore (SPM) excludes `Beaver/Features`, `BeaverApp.swift`, `AppEnvironment.swift`: anything a test needs lives outside those.
- No new dependencies.
- Tests never touch the Keychain, a real TV or the network beyond 127.0.0.1.
- Don't launch the Beaver app or any GUI. Stop every background process you start and check it is gone.
- No tool takes focus or activates Beaver. Every tool result has a one-line `summary` and `Next:` calls; every `ToolError` says what to do and ends with `Example: …`.
- Text typed through `remote_type` appears in no summary, body, `structuredContent`, journal entry or log line.
- No tool call may run longer than 60 s (limits in spec §4.5).
- Values fixed by the spec: ports `wss://<host>:3001/ssap` then `ws://<host>:3000`; connect timeout 10 s, probe 3 s, request timeout 10 s, register-with-key 5 s; `remote_press` max 30 keys, `delayMs` default 500 (100…3000), `(keys − 1) × delayMs + collectLogsMs ≤ 45000`; `remote_pair` `timeoutMs` default and max 50000; screenshot cache keeps the newest 20.
- Wire facts marked ⚠ in the spec are unverified on a TV: build them as written, keep each in one place, and mark the spot with a `// ponytail:` comment naming the spec's §8 item.

## Review Focus

Inputs the spec implies but doesn't spell out; each has a test in the task named.

1. A key fails mid-sequence (the TV sleeps): the error names the keys already sent, and nothing is re-sent. → Task 2, `pressFailsMidway`.
2. `host` typed with a scheme or port (`http://192.168.1.68`, `192.168.1.68:3000`): the scheme and port are stripped; text that isn't a host is refused with an example. → Task 1, `hostNormalising`; Task 2, `hostArgument`.
3. The device's peer address is this Mac's own LAN address (an app in a browser on the same Mac): treated like loopback, "runs on this Mac". → Task 2, `ownAddressIsNotATV`.
4. The screenshot URL answers something that isn't an image, or more than 10 MB: `refused`, nothing saved, nothing returned as an image. → Task 1, `screenshotRejectsNonImages`.
5. Text with newlines, emoji, or over 1000 characters: sent unchanged up to 1000; longer is refused before anything is sent. → Task 2, `typeLimits`.

---

### Task 1: The remote core and the LG driver

**Files:**
- Create: `Beaver/Transport/Remote/TVRemote.swift` — neutral vocabulary, protocol, errors, host normalising.
- Create: `Beaver/Transport/Remote/RemoteKeyStore.swift` — credential, store protocol, memory and Keychain stores.
- Create: `Beaver/Transport/Remote/LGRemote.swift` — the SSAP driver.
- Create: `Beaver/Transport/Remote/TVRemotes.swift` — the registry actor.
- Modify: `Beaver/Transport/WSServer.swift` — `peerHost`.
- Modify: `Beaver/MCP/ToolContext.swift` — `DeviceLink.host(of:)`.
- Modify: `Beaver/AppEnvironment.swift` — implements `host(of:)`, owns `remotes`.
- Modify: `BeaverTests/MCPTestSupport.swift` — `FakeDevice.hosts`.
- Test: `BeaverTests/TVRemoteTests.swift` (with `FakeLGTV`).

**Interfaces — Produces** (Tasks 2 and 3 rely on these names):

```swift
public enum RemoteKey: String, CaseIterable, Sendable {
    // rawValue is the neutral name: "UP" "DOWN" "LEFT" "RIGHT" "OK" "BACK" "HOME" "MENU" "INFO" "EXIT"
    // "PLAY" "PAUSE" "STOP" "REWIND" "FASTFORWARD" "RED" "GREEN" "YELLOW" "BLUE" "0"…"9"
    // "VOLUMEUP" "VOLUMEDOWN" "MUTE" "CHANNELUP" "CHANNELDOWN"
    public init?(parsing text: String)        // any case; aliases per spec §4.2; "_" and "-" ignored
    public static var names: [String] { get } // rawValues in declaration order
}
public enum RemoteCapability: String, Sendable, CaseIterable { case keys, text, apps, screenshot }
public struct RemoteApp: Sendable, Equatable { public var id: String; public var title: String }
public struct RemoteInfo: Sendable, Equatable {
    public var driver: String; public var host: String; public var model: String?; public var osVersion: String?
    public var label: String { get }          // "<model or "LG TV"> at <host>"
}
public struct RemoteImage: Sendable, Equatable {
    public var data: Data; public var mimeType: String; public var width: Int; public var height: Int
}
public enum TVRemoteError: Error, Equatable, LocalizedError {
    case badHost(String), unreachable(host: String, reason: String), noRemote(host: String)
    case notPaired(host: String), pairingTimedOut(host: String), pairingDeclined(host: String)
    case certificateChanged(host: String), refused(what: String, text: String), noAnswer(what: String)
    case unsupported(String), busy(host: String)
}
public protocol TVRemote: Sendable {
    var capabilities: Set<RemoteCapability> { get }
    func press(_ key: RemoteKey) async throws
    func type(_ text: String, replace: Bool) async throws
    func enter() async throws
    func foregroundApp() async throws -> String?
    func apps() async throws -> [RemoteApp]
    func launch(_ appId: String) async throws
    func close(_ appId: String) async throws
    func screenshot() async throws -> RemoteImage
    func info() async throws -> RemoteInfo
    func disconnect() async
}
public enum RemoteHost {
    public static func normalize(_ text: String) -> String?  // strips scheme, port, path, "::ffff:", "%iface"; lowercases; nil if not a host
    public static func isThisMac(_ host: String) -> Bool      // loopback or one of this Mac's addresses (Support/NetworkInterface.swift)
}
public struct RemoteCredential: Codable, Sendable, Equatable {
    public var driver: String; public var clientKey: String; public var certSHA256: String?
}
public protocol RemoteKeyStore: Sendable {
    func load(_ host: String) -> RemoteCredential?
    func save(_ credential: RemoteCredential, for host: String)
    func remove(_ host: String)
    func hosts() -> [String]
}
public final class MemoryRemoteKeyStore: RemoteKeyStore { public init() }
public struct KeychainRemoteKeyStore: RemoteKeyStore { public init() }   // generic password, service "<bundle id>.tv-remote", account = host
public actor TVRemotes {
    public enum PairOutcome: Sendable, Equatable { case alreadyPaired(RemoteInfo), paired(RemoteInfo) }
    public init(keys: any RemoteKeyStore, screenshots: URL? = nil)       // nil → <caches>/<bundle id>/tv-screenshots
    public func pairedHosts() -> [String]
    public func isPaired(_ host: String) -> Bool
    public func reachable(_ host: String) async -> Bool                  // a socket opens within 3 s; never registers
    public func pair(_ host: String, timeout: Duration) async throws -> PairOutcome
    /// Holds the TV for the whole body: one sequence at a time per TV. `wait: false` throws `.busy` instead of queueing.
    /// `wait: true` waits at most 5 s for a busy TV, then throws `.busy`; so does `pair`. A cancelled waiter never runs its body.
    public func withRemote<T: Sendable>(_ host: String, wait: Bool = true,
                                        _ body: @Sendable (any TVRemote) async throws -> T) async throws -> T
    public func saveScreenshot(_ image: RemoteImage, host: String, at date: Date) throws -> URL   // prunes to the newest 20
}
// WSServer
public func peerHost(_ connection: UUID) -> String?
// DeviceLink (protocol requirement)
func host(of sessionId: Int64) async -> String?
// AppEnvironment
public let remotes: TVRemotes            // TVRemotes(keys: KeychainRemoteKeyStore())
// FakeDevice (tests)
var hosts: [Int64: String]
```

`LGRemote` is internal to this task. Test seam, used by Task 2's tests too (`@testable import`): an internal `TVRemotes.init(keys:screenshots:urls:)` whose `urls: @Sendable (String) -> [URL]` maps a host to its SSAP URL candidates (default: the two real ones), passed on to `LGRemote(host:keys:urls:)`, so tests point host `127.0.0.1` at `FakeLGTV`'s port.

- [ ] **Step 1: Read** the spec (all of it), `lg-ssap.js`, `Beaver/Transport/TVBridge.swift` and `BeaverTests/TVConnectTests.swift` (`FakeTV`, `until`).

- [ ] **Step 2: Write `FakeLGTV` and the failing driver tests** in `BeaverTests/TVRemoteTests.swift` (`@Suite("TV remote (LG SSAP, D101)")`). `FakeLGTV` is an `NWListener` WebSocket server on a random local port that records every frame, answers `register` (configurable: `.acceptsKey(String)`, `.prompts(thenKey: String)`, `.promptsForever`, `.declines`), answers requests from a `[uri: payload]` table, serves the key socket on a second path, serves the screenshot bytes over plain HTTP from a second listener, and can drop its sockets. Tests, by name:
  - `keyNames` — `RemoteKey(parsing: "enter") == .ok`, `"Fast_Forward"` → `.fastForward`, `"return"` → `.back`, `"vol_up"`-style `"VOLUME_UP"` → `.volumeUp`, `"nope"` → nil; `RemoteKey.names.first == "UP"`.
  - `hostNormalising` — `"192.168.1.68:3000"`, `"http://192.168.1.68/x"`, `"::ffff:192.168.1.68"`, `"fe80::1%en0"`, `" TV.local "` normalise to `192.168.1.68`, `192.168.1.68`, `192.168.1.68`, `fe80::1`, `tv.local`; `""` and `"not a host!"` → nil; `RemoteHost.isThisMac("127.0.0.1")` and `("::1")` are true.
  - `pairsOnce` — no key: `pair` sends `register` without `client-key`, the fake prompts then registers → `.paired`, the store has the key; a second `pair` → `.alreadyPaired` and the fake saw the stored key.
  - `pairTimesOut` / `pairDeclined` — `.pairingTimedOut` within the given timeout (use 300 ms); `.pairingDeclined`.
  - `noKeyNeverRegisters` — `withRemote` on an unpaired host throws `.notPaired` and the fake saw no `register` frame; `reachable` is true and also sent none.
  - `staleKeyIsDropped` — stored key, fake set to `.promptsForever`: `withRemote` throws `.notPaired`, the store no longer has the host, a second call sends no `register`.
  - `pressFrames` — `press(.ok)` then `press(.down)`: the key socket was opened on the fake's own origin (the fake returns a `socketPath` naming `ws://10.0.0.99:1/…`; the driver must keep only its path and query) and received exactly `"type:button\nname:ENTER\n\n"` then `"type:button\nname:DOWN\n\n"`.
  - `textAndEnter` — `type("héllo", replace: true)` sends `ssap://com.webos.service.ime/insertText` with payload `{"text":"héllo","replace":true}`; `enter()` sends `…ime/sendEnterKey`.
  - `apps` — `foregroundApp()` reads `appId`; `apps()` maps `launchPoints`; `launch("com.x")` / `close("com.x")` send `{"id":"com.x"}` to `system.launcher/launch` / `/close`.
  - `screenshot` — `tv/executeOneShot` answers an `imageUri` on another host; the driver fetches it from the fake's origin and returns the bytes, `mimeType == "image/jpeg"`, the real width and height (serve a tiny real JPEG).
  - `screenshotRejectsNonImages` — the URL answers `text/html`, or 11 MB: `.refused`.
  - `tvErrors` — a `type:"error"` reply → `.refused(what:text:)` carrying the TV's text; a `response` with `returnValue: false` → `.refused` with `errorText`; no reply → `.noAnswer` (driver built with a 300 ms request timeout).
  - `reconnectsOnce` — the fake drops both sockets; the next `foregroundApp()` succeeds after one new `register` with the stored key.
  - `oneSequencePerTV` — two concurrent `withRemote` bodies that each press three keys with 50 ms sleeps: the fake's key frames are AAA BBB, never interleaved; a third call with `wait: false` during them throws `.busy`.
  - `certificateRule` — the pure function: no stored hash + TLS → store it; same hash → ok; different → `.certificateChanged`; a credential with a hash yields no `ws://` URL in the candidate list.
  - `screenshotCache` — `saveScreenshot` writes `<host>-<time>.jpg` into the given directory and keeps the newest 20 of 25.
  - `peerHost` — `FakeDevice(hosts: [7: "192.168.1.68"])` answers `host(of: 7)`; a pure `WSServer` helper turns `NWEndpoint.hostPort(host: "::ffff:192.168.1.68", port: 5000)` into `192.168.1.68`.

- [ ] **Step 3: Run** `swift test --filter TVRemoteTests` — expected: it doesn't compile (the types don't exist).

- [ ] **Step 4: Implement** `TVRemote.swift` and `RemoteKeyStore.swift` to the Interfaces block. Error texts follow `TVBridgeError`: what happened, then what to check. `KeychainRemoteKeyStore` uses `SecItemAdd` / `SecItemCopyMatching` / `SecItemUpdate` / `SecItemDelete` with `kSecClassGenericPassword`; a Keychain failure reads as "not paired", never a crash.

- [ ] **Step 5: Implement** `LGRemote.swift` per spec §4.3: URL candidates (TLS first; no `ws` when the credential has a hash), the session delegate that accepts the TV's certificate for this host only and applies the certificate rule before anything is sent, `register` with the manifest copied from `lg-ssap.js` (keep the bscpylgtv/MIT attribution comment), the id-matched request/reply table with timeouts, the key socket with the origin rewrite, text, apps, info, screenshot (10 MB cap, `image/*` only, size via ImageIO), one reconnect-and-retry for requests, never for a key frame already sent.

- [ ] **Step 6: Implement** `TVRemotes.swift`: remotes by normalised host, lazy connect, the per-host lock behind `withRemote`, `pair` (the only path that waits for a prompt; after `certificateChanged` it drops the key and registers without one), `reachable`, `saveScreenshot`, closing a remote idle for 5 minutes (`// ponytail:` the value).

- [ ] **Step 7: Plumb the peer address**: `WSServer.peerHost`, `DeviceLink.host(of:)`, `AppEnvironment.host(of:)` (through `live.connection(for:)`), `AppEnvironment.remotes`, `FakeDevice.hosts`.

- [ ] **Step 8: Run** `swift test` — expected: all tests pass, including every pre-existing one. Run `make build` — expected: the app target builds.

---

### Task 2: The six MCP tools

**Files:**
- Create: `Beaver/MCP/Tools/RemoteTools.swift`
- Modify: `Beaver/MCP/MCPTool.swift` (`ToolImage`, `ToolResult.images`), `Beaver/MCP/MCPServer.swift` (`content`, `instructions`), `Beaver/MCP/ToolContext.swift` (`remotes`), `Beaver/MCP/AgentAccess.swift` (`init` parameter, capability card), `Beaver/BeaverApp.swift` (passes `env.remotes`), `Beaver/MCP/BeaverTools.swift`, `Beaver/MCP/Tools/StatusTools.swift` (`host`, the `Next:` hint), `Beaver/Resources/MCP.md`
- Test: `BeaverTests/RemoteToolsTests.swift`; `BeaverTests/MCPTestSupport.swift` if the context helper needs `remotes`.

**Interfaces:**
- Consumes: everything in Task 1's Produces block.
- Produces:

```swift
public struct ToolImage: Sendable, Equatable { public var data: Data; public var mimeType: String }
// ToolResult: `public var images: [ToolImage]`, a new trailing init parameter `images: [ToolImage] = []`
// ToolContext: `public let remotes: TVRemotes`, init parameter `remotes: TVRemotes = TVRemotes(keys: MemoryRemoteKeyStore())`
// AgentAccess.init gains `remotes: TVRemotes`
enum RemoteTools { static let all: [MCPTool] }   // remote_status, remote_pair, remote_press, remote_type, remote_app, remote_screenshot
```

Tool kinds: `remote_status` and `remote_screenshot` are `.read`; `remote_pair` is `.change` with `idempotent: true`; `remote_press`, `remote_type`, `remote_app` are `.change`. Arguments, limits, summaries and errors: spec §4.5. Target resolution: spec §4.1 — `host` (through `RemoteHost.normalize`), else the device (`ctx.requireDevice(..., logsOnlyOK: true)`) and its `ctx.device.host(of:)`; `RemoteHost.isThisMac` on an address **taken from a device** → "runs on this Mac" (an explicit `host` is taken as given, loopback included: tunnels and these tests use it); no device and no `host` → the error lists `pairedHosts()`. Tests reach `FakeLGTV` with `host: "127.0.0.1"` and a `TVRemotes` built with Task 1's `urls` seam; a live session whose `FakeDevice.hosts` entry is `127.0.0.1` gives such a call its session.

- [ ] **Step 1: Read** the spec §4.1, §4.5, §4.7; `Beaver/MCP/Tools/CommandTools.swift` (`commands_send`: `collectLogsMs`, `waitForEvents`, `watchForDisconnect`), `ToolboxTools.swift`, `StatusTools.swift`; `BeaverTests/MCPTestSupport.swift` and one existing tool test for the harness; `BeaverTests/MCPDocTests.swift` and `AgentAccessTests.swift` for what they demand.

- [ ] **Step 2: Write the failing tests** in `BeaverTests/RemoteToolsTests.swift`, driving the tools through the same harness other tool tests use, with `FakeLGTV` (move it to a shared test file if needed) and a `MemoryRemoteKeyStore`:
  - `statusNeverPairs` — unpaired TV: `remote_status(host:)` says reachable and not paired, `Next:` has `remote_pair(host: "…")`, the fake saw no `register`.
  - `statusDetails` — paired: model, OS version, foreground app, `capabilities == ["keys","text","apps","screenshot"]`, `keys` equals `RemoteKey.names`; `apps: true` adds the list.
  - `statusLists` — no target: one row per live `lg_tv` device plus a paired host with no device; an iOS device isn't probed.
  - `pair` — `remote_pair` → "paired"; again → "already paired"; `timeoutMs: 99999` is clamped to 50000.
  - `press` — `keys: ["down", "DOWN", "ok"]` and `keys: "down down ok"` both send three frames in order; with a session and `collectLogsMs` the result has `sessionId`, `afterId` and the events logged meanwhile; summary starts `Sent DOWN, DOWN, OK to`.
  - `pressLimits` — 31 keys; `delayMs: 3000` with 20 keys; an unknown key (the error lists the names): each is refused and the fake saw no key frame.
  - `pressFailsMidway` — the fake drops the key socket after two frames and refuses to reopen: the error contains `Sent DOWN, DOWN` and `OK wasn't sent`, and exactly two frames arrived.
  - `typeHidesText` — `remote_type(text: "s3cret", submit: true)`: the fake got `insertText` then `sendEnterKey`; `"s3cret"` occurs nowhere in `result.text`, `result.structured` or the journal entry the dispatcher wrote; summary says `Typed 6 character(s)`.
  - `typeLimits` — text with a newline and an emoji arrives unchanged; 1001 characters is refused before anything is sent.
  - `appDefaults` — with a session whose `appPackage` is `com.apptheapp`, `remote_app(action: "close")` sends that id and the result says the app's session ends; with only `host` and no `appId` the error points at `remote_status(host: "…", apps: true)`; `action: "reboot"` is refused.
  - `screenshot` — the MCP result's `content` is a text block then `{"type":"image","mimeType":"image/jpeg","data":<base64>}`; `structuredContent` has `path`, `bytes`, `width`, `height`; the file exists.
  - `hostArgument` — `host: "http://192.168.1.68:3000"` reaches the TV at `192.168.1.68`; `host: "!!"` is refused with an example.
  - `ownAddressIsNotATV` — a device whose `host(of:)` is `127.0.0.1`: every remote tool answers "runs on this Mac" with an example using `host:`.
  - `noDeviceListsPaired` — no device, no `host`, one paired TV: the error names it in an example call.
  - `notPairedSaysPair` — `remote_press` on an unpaired TV: the error's example is `remote_pair(host: "…")`.
  - `busySaysRetry` — while another caller holds the TV past the wait limit (shortened through `TVRemotes`' internal test seam), `remote_press` fails with an error that says the TV is busy and to call again in a moment, and the fake saw none of its keys.
  - `statusRowHasHost` — `beaver_status` rows carry `host`; an `lg_tv` device adds a `remote_status(deviceId: "…")` suggestion.

- [ ] **Step 3: Run** `swift test --filter RemoteToolsTests` — expected: it doesn't compile.

- [ ] **Step 4: Implement** `ToolImage` / `ToolResult.images` and `MCPServer.content` (image blocks after the text block); `ToolContext.remotes`; thread `remotes` through `AgentAccess.init` from `BeaverApp.swift`.

- [ ] **Step 5: Implement** `RemoteTools.swift` with one private `target(_:_:)` helper for §4.1 shared by all six, and register `RemoteTools.all` in `BeaverTools.all`. Every description starts "Use when…"/"Use to…" like its neighbours. `remote_press` checks all limits and parses all keys before taking the TV, sends inside one `withRemote`, and on a failure reports what was sent.

- [ ] **Step 6: `StatusTools`** — `host` on each device row and the `lg_tv` hint.

- [ ] **Step 7: Docs the tests enforce** — `AgentAccess.capabilities`: a card "Drive a TV like its remote" (icon `av.remote`) holding the six tools. `Beaver/Resources/MCP.md`: six rows in the Tools table; a recipe `### remote — drive a TV like its remote` that uses all six (status → pair → press with `collectLogsMs` → type → screenshot → app close/launch) and says keys aren't acknowledged; under "Testing without Xcode", the steps for the strip (View → TV Remote, Pair…, keys, text, camera) and a `curl` call of `remote_status`. `MCPServer.instructions`: one sentence.

- [ ] **Step 8: Run** `swift test` — expected: everything passes, `MCPDocTests` and `AgentAccessTests` included. Run `make build`.

---

### Task 3: The strip, the menu and the record

**Files:**
- Create: `Beaver/Domain/RemoteStrip.swift` (BeaverCore: the rules a test can reach), `Beaver/Features/Remote/RemoteStripView.swift`, `Beaver/Features/Remote/RemoteStripModel.swift`
- Modify: `Beaver/Features/DetailPane/DetailPaneView.swift` (pin the strip above `PlayerControlsView`), `Beaver/BeaverApp.swift` (View → TV Remote), `Info.plist`, `DECISIONS.md` (D101), `ARCHITECTURE.md`, `CHANGELOG.md`
- Test: `BeaverTests/RemoteStripTests.swift`

**Interfaces:**
- Consumes: `TVRemotes`, `RemoteKey`, `TVRemoteError`, `RemoteHost`, `AppEnvironment.remotes`, `AppEnvironment.host(of:)`.
- Produces:

```swift
public enum RemoteStrip {
    public static let visibleKey = "tvRemoteVisible"            // UserDefaults, default true
    public static func isShown(enabled: Bool, isLive: Bool, platform: String?, host: String?) -> Bool
    public enum Keyboard: Sendable { case left, right, up, down, returnKey, escape, delete }
    public static func key(for keyboard: Keyboard) -> RemoteKey   // arrows → directions, returnKey → .ok, escape/delete → .back
}
```

- [ ] **Step 1: Read** the spec §4.6 and §4.7; `Beaver/Features/DetailPane/PlayerControlsView.swift` and whatever model drives it (how it reads the viewed session, drops clicks in flight, shows its error line); `BeaverTests/PlayerControlTests.swift`; D99 in `DECISIONS.md` for the house style of a decision.

- [ ] **Step 2: Write the failing tests** in `BeaverTests/RemoteStripTests.swift`:
  - `shown` — `isShown(enabled: true, isLive: true, platform: "lg_tv", host: "192.168.1.68")` is true; false for each of: `enabled: false`, `isLive: false`, `platform: "vidaa"`, `platform: nil`, `host: nil`, `host: "127.0.0.1"`.
  - `keyboard` — `.left/.right/.up/.down` → the four directions, `.returnKey` → `.ok`, `.escape` and `.delete` → `.back`.

- [ ] **Step 3: Run** `swift test --filter RemoteStripTests` — expected: it doesn't compile. Implement `RemoteStrip.swift`; run again — expected: pass.

- [ ] **Step 4: Build the strip** (`RemoteStripModel`, `@Observable`, main actor): state `unpaired / pairing / ready / error(String)` from `remotes.isPaired(host)` with no network until an action; `press(_:)`, `send(text:)`, `enter()`, `pair()`, `cancelPairing()`, `screenshot()` each through `remotes.withRemote(host, wait: false)`, ignoring `.busy`; errors become the strip's one line (`TVRemoteError.errorDescription`), never a toast or alert; `screenshot()` puts the image on `NSPasteboard` and shows "Screenshot copied" for 2 s. `RemoteStripView`: the two-row layout of spec §4.6 that becomes one row when it fits (`ViewThatFits`), SF Symbols, a tooltip and an accessibility label on every button, keyboard capture only while the "TV" label holds focus (`.focusable()` + `.onKeyPress` mapped through `RemoteStrip.key(for:)`), the text field sending on Return.

- [ ] **Step 5: Pin it** in `DetailPaneView` directly above `PlayerControlsView` with a divider, shown by `RemoteStrip.isShown`. Add View → **TV Remote** (a toggle bound to `RemoteStrip.visibleKey`).

- [ ] **Step 6: The record.** `Info.plist` `NSLocalNetworkUsageDescription`: "Beaver connects to smart TVs on your network to read their app's logs and to control them like a remote." `DECISIONS.md`: **D101. Beaver drives a TV like its remote (LG first)** in D99's shape — status and date 2026-12-11, decision, why, how (the seam, SSAP, pairing and Keychain, the certificate rule, the 60 s limit, typed text never recorded), "Not D91", alternatives (the Python server beside Beaver; keys through an X-Ray toolbox). `ARCHITECTURE.md`: `Transport/Remote/`. `CHANGELOG.md` `[Unreleased]` → Added: one entry naming the strip and the agents' six tools.

- [ ] **Step 7: Run** `swift test` and `make build` — expected: both pass.
