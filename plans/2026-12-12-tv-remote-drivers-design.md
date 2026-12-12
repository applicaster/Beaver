# TV remote: Samsung, Android TV and Apple TV drivers — design

**Date:** 2026-12-12 · **Decision:** D104 · **Release:** `feat:` · **Repos:** Beaver only
**Builds on:** `plans/2026-12-11-tv-remote-design.md` (D101). Read that first; this
document only says what changes.

## 1. Goal

The six `remote_*` tools and the Log feed's remote strip drive a Samsung
Tizen TV, an Android TV / Fire TV and an Apple TV the way they drive an LG
TV since Beaver 4.26.0. Asked by the user on 2026-12-12; all platforms are
checked together on devices before anything merges.

Unchanged from D101: native Swift, nothing installed on the TV, no change to
the app or to quick-brick-xray, everything through the existing MCP server,
one `TVRemotes` instance shared by tools and strip, one sequence at a time
per TV, the 60 s ceiling, typed text never recorded, "sent, not delivered".

Non-goals: new tools; finding TVs on the network (the user or a connected
app gives the address; Bonjour is used only to find an Apple TV's port);
Android's TLS "Wireless debugging" (`adb pair`); the Android TV Remote
Service; Roku, Vizio, Vidaa; driving a phone; Wake-on-LAN; a "forget this
TV" action; sessions, export/import, `SESSION_FILE_FORMAT.md`,
`PROTOCOL.md`, zapp-support.

Anti-goals, on top of D101's:

- an LG TV behaves differently than in 4.26.0, or an LG test changes for a
  reason other than wording the seam makes per-driver (§3.6);
- a per-platform tool or argument (`samsung_press`, `adbShell`): the six
  tools keep their names and meaning; a driver that can't do something says
  `unsupported` and what to use instead;
- a credential of one driver is shown to a TV of another (an LG key sent to
  whatever answers at an address that is now a Samsung TV);
- a read makes a TV show a prompt, a dialog or a PIN. Only `remote_pair`
  and the strip's **Pair…** may;
- a caller-supplied string reaches a shell on the TV unquoted (§5);
- a half-working driver ships. A driver that can't be finished to LG's
  standard is left out of the PR and described in D104 instead (§6).

## 2. Approaches

1. **One driver protocol, a registry that picks a driver per TV — picked.**
   D101 built `TVRemote` for this. The tools and the strip talk to
   `TVRemotes`; it picks the driver. One place knows the drivers.
2. **Per-platform tools** (`samsung_*`, `adb_*`): triples the tool surface
   and makes agents learn four vocabularies. Rejected by D101 already.
3. **Shell out to `adb`, `pyatv`, `samsungtvws`.** Fast to build; testers
   run a built bundle with no Android SDK, Python or Node (D94, D101).
   Rejected.

Within approach 1, the Android TV transport had two candidates (§5.1) and
Apple TV one (§6).

## 3. The seam (slice 1)

### 3.1 A driver

`Beaver/Transport/Remote/RemoteDriver.swift` (BeaverCore):

```swift
/// One kind of TV remote. The registry, the tools and the strip know a driver only through this.
public struct RemoteDriver: Sendable {
    public enum Pairing: Sendable { case prompt, code }
    public let id: String                 // "lg" | "samsung" | "androidtv" | "appletv"
    public let name: String               // "LG TV": how results name a TV whose model isn't known
    public let platforms: Set<String>     // session platforms, lowercased: ["lg_tv"]
    public let pairing: Pairing
    public let capabilities: Set<RemoteCapability>
    public let keys: [RemoteKey]          // the keys this kind of remote has, in RemoteKey's order
    public let texts: Texts               // the phrases that differ per kind (§3.6)
    let make: @Sendable (_ host: String, _ keys: any RemoteKeyStore, _ timing: Timing) -> any RemoteConnection
}
```

| id | name | platforms | pairing |
|---|---|---|---|
| `lg` | LG TV | `lg_tv` | prompt |
| `samsung` | Samsung TV | `samsung_tv` | prompt |
| `androidtv` | Android TV | `android_tv`, `amazon_fire_tv` | prompt |
| `appletv` | Apple TV | `tvos` | code |

Platforms are compared lowercased (a tvOS app's session says `tvOS`). The
values are what the SDKs write: `SDKInitializer.kt` (`android_tv`,
`amazon_fire_tv`; a phone is `android`), the web sink (`samsung_tv`,
`lg_tv`), the Apple sink (`tvOS`). `RemoteDriver.all` lists the drivers;
`RemoteDriver.named(_:)` and `RemoteDriver.forPlatform(_:)` look one up.

`RemoteConnection` is the internal protocol a driver's remote implements —
`TVRemote` (public, what tool bodies and the strip get) plus what only the
registry calls:

```swift
protocol RemoteConnection: TVRemote {
    /// The registry got the TV for a sequence: getting ready shares one budget from now (D101).
    func beginHold() async
    /// Nil when this kind of remote answers at the host. Never pairs, prompts or shows a code.
    func probe() async -> TVRemoteError?
    /// The only call that may make the TV prompt or show a code.
    func pair(code: String?, until deadline: ContinuousClock.Instant) async throws -> PairStep
}
enum PairStep: Sendable, Equatable { case paired(already: Bool), codeShown }
```

`TVRemote` gains `var keys: [RemoteKey] { get }`. `LGRemote` conforms to
`RemoteConnection`; its `pair(until:)` and everything its tests call stay.

### 3.2 Which driver drives a TV

One pure rule in `TVRemotes`, tested on its own:

1. the caller's `driver` argument (`remote_pair`, `remote_status`);
2. else the driver of the connected session's platform;
3. else the stored credential's `driver`;
4. else unknown: probe every driver's port in parallel (3 s). Exactly one
   answers → that one. None → "nothing at <host> answers like a TV remote
   Beaver drives", naming each kind's port. Several → the error lists them
   and says to pass `driver`.

The task's brief listed the argument third. It is first here: it is the
only one of the four a caller states on purpose, and the only way out when
a platform hint is wrong (a Vidaa build says `lg_tv` at first, D101 §2).
**Cost if wrong:** a caller who passes the wrong `driver` is told nothing
answers like that kind of TV; dropping the argument fixes it.

A TV is **paired** when a credential is stored for its address *and* that
credential's `driver` is the driver picked. A credential of another driver
is never loaded into a remote: the call is `notPaired`, and `remote_pair`
replaces it on success. One credential per address (`RemoteKeyStore` is
unchanged; `clientKey` is each driver's own secret, §4–§6).
**Cost if wrong:** two kinds of remote on one address (a TV and an ADB
bridge on the same IP) can't both stay paired. Not a real setup.

`press`, `type`, `app`, `screenshot` take no `driver`: they need a stored
credential, which names its driver. A session whose platform maps to
another driver than the credential's is `notPaired`.

`TVRemotes` keeps `[host: (driver id, any RemoteConnection)]`; a host asked
for under another driver disconnects the old remote first. Its API:

```swift
public func driver(for host: String, platform: String?, explicit: String?) throws -> RemoteDriver?   // rules 1–3
public func detect(_ host: String) async -> [RemoteDriver]                                             // rule 4
public func isPaired(_ host: String, driver: String? = nil) -> Bool
public func unreachableReason(_ host: String, driver: String? = nil) async -> String?
public func pair(_ host: String, driver: String? = nil, code: String? = nil, timeout: Duration) async throws -> PairOutcome
public func withRemote<T>(_ host: String, driver: String? = nil, wait: Bool = true, _ body: …) async throws -> T
```

`driver: nil` means rules 3–4 (and, with one driver registered, that one:
the LG tests' registry). `PairOutcome` gains `.codeNeeded(RemoteInfo)`.
The existing test initialiser (`urls:`) stays and registers LG alone; a new
one takes `drivers: [RemoteDriver]`.

### 3.3 Pairing with a code

For a driver whose `pairing` is `.code`:

1. `remote_pair(host)` — connects and asks the TV to pair. A stored
   credential the TV accepts → "already paired", nothing shown. Otherwise
   the TV shows a code and the call returns at once: outcome `codeNeeded`,
   summary "The Apple TV at <host> shows a code", `Next:
   remote_pair(host: "<host>", code: "<the code on the TV>")`.
2. `remote_pair(host, code: "1234")` — finishes on the connection step 1
   left open, stores the credential, outcome `paired`.

The half-done pairing lives in the driver's remote, which `TVRemotes`
keeps like any connected remote (5 idle minutes). Between the two calls
the TV isn't held: a `remote_press` then is `notPaired`, as before step 1.

- A code with nothing waiting (step 1 never ran, timed out, the TV took
  the code off the screen): error "no pairing is waiting for a code …
  start again", example `remote_pair(host: …)`.
- A wrong code: `TVRemoteError.wrongCode`; the pairing is over, start again
  (the TV shows a new code).
- `code` for a `.prompt` driver: refused before anything is sent ("an LG TV
  pairs with a prompt on the TV, not a code").
- `remote_pair(host)` again while a code shows: starts over (a new code).
- The code is a one-time secret: not echoed in summaries or structured
  content.

`.prompt` drivers keep D101's flow: one call that waits up to `timeoutMs`
for a person at the TV.

### 3.4 Capabilities and `unsupported`

`RemoteCapability` keeps its four values (`keys`, `text`, `apps`,
`screenshot`); `remote_status` reports the driver's set and the driver's
`keys`. LG's output is unchanged.

A remote that can't do something throws
`TVRemoteError.unsupported(what:instead:)` from that method — a whole
capability (`screenshot` on Samsung) or a part of one (`close` on Apple
TV). `what` says it ("A Samsung TV's network remote has no screenshot"),
`instead` what to use. The tools turn it into a `ToolError` that ends with
an example call and never suggests retrying. No tool checks a platform.

`remote_press` checks every key against the driver's `keys` before the
first one is sent: a key the remote doesn't have refuses the whole
sequence ("An Apple TV's remote has no RED key. Its keys: …"), nothing
sent. It also stops a sequence that has run 45 s since its first key
(a driver whose key takes a second, §5), naming the keys sent, like any
mid-sequence failure.

`foregroundApp()` returns nil where the remote can't tell; `remote_status`
already says "foreground app unknown".

### 3.5 The strip

- Shown for a live session whose platform maps to any driver and whose
  address isn't this Mac's (`RemoteStrip.isShown`, same signature).
- "<driver name> at <host> isn't paired" · **Pair…**.
- `.prompt`: the waiting line is the driver's (`texts.pairingLine`: "Accept
  the prompt on the TV…" for LG, unchanged).
- `.code`: **Pair…** makes the TV show its code; the strip then shows
  "Type the code the TV shows", a short field, **Pair** and **Cancel**.
  New model state `.codeEntry`. A wrong code is the error line with
  **Pair…**.
- The camera is hidden without `screenshot`, the text row without `text`,
  a key button without that key in the driver's `keys`.
- Everything else (keyboard focus, dropped clicks, no journal, no network
  on appearing) is D101's.

### 3.6 Words

Every place that says "LG" outside `LGRemote.swift` becomes the driver's:
`RemoteInfo.label` (`model ?? driver.name`), the unpaired line, tool
descriptions ("LG webOS, Samsung Tizen, Android TV / Fire TV, Apple TV"),
`beaver_status`'s hint, the Agent Access card, `MCPServer.instructions`.

`TVRemoteError` cases whose text names LG's ports, prompt or settings get a
`driver: String = "lg"` associated value and read their phrases from that
driver's `Texts`; with the default, LG call sites, LG tests and LG's texts
are byte-identical. `Texts` holds: what "no remote" means there (ports),
what to check on the TV, how it pairs (for `notPaired`, `pairingTimedOut`,
`pairingDeclined`), the strip's waiting line.

The one wording that changes for LG users: a device that has no TV remote
("is iOS 18; Beaver drives LG TVs only so far") becomes "is iOS 18, which
has no TV remote in Beaver (it drives LG, Samsung, Android TV / Fire TV
and Apple TV)". The test that pins the old sentence is updated; no other
LG test changes.

`remote_status` and `remote_pair` results gain `driver` in
`structuredContent` (additive).

### 3.7 Shared TLS rule

LG's `SessionDelegate` and `checkCertificate` (accept the TV's own
certificate for that host only, pin its SHA-256 on first use, refuse a
different one before anything is sent) move to
`Beaver/Transport/Remote/RemoteTLS.swift` so Samsung uses the same rule.
`LGRemote.checkCertificate` stays as the name the LG tests call.

### 3.8 Tests for the seam

`BeaverTests/RemoteDriverTests.swift`, with a scripted in-process
`FakeRemoteDriver` (no network): the selection rule (each of the four
steps, the explicit argument beating the platform, an unknown `driver`
id); a credential of another driver is `notPaired` and never reaches
`make`; probing with none, one and several answering; the code flow (shown
→ finished, wrong code, a code with nothing waiting, a code for a prompt
driver, the code absent from results); `unsupported` from each tool, with
its example and no retry; a key outside the driver's set refuses the whole
sequence; the 45 s stop names the keys sent; per-driver labels and texts;
`isShown` for each driver's platform, and for `android`, `ios`, `vidaa`.
Every existing LG test passes unmodified except the sentence in §3.6.
