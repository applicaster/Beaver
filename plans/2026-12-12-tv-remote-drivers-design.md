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

## 4. Samsung (slice 2): the Tizen remote channel

What Samsung's SmartThings app and every third-party remote speak.
Samsung publishes no reference: the facts come from client code
(samsung-tv-ws-api, Home Assistant, openHAB, our own
`tester-army/runner/drivers/samsung-remote.js`) and recorded messages,
collected with their sources in
[`2026-12-12-tv-remote-wire-samsung.md`](2026-12-12-tv-remote-wire-samsung.md).
⚠ marks what no TV has confirmed to us (§8).

### 4.1 What it can do

| | |
|---|---|
| keys | all 34 (`KEY_*` clicks) |
| text | yes, while the TV's keyboard is open; it **replaces** the field |
| apps | launch, close; list on 2019 and older TVs only; **no foreground app** |
| screenshot | **no** |
| pairing | a prompt on the TV: Allow (`.prompt`) |

- `screenshot` → `unsupported`: "A Samsung TV's network remote has no
  screenshot. Instead: X-Ray's `ui` toolbox reads the screen in the app
  (`toolboxes_list`)." The decompiled server's method list has no capture
  call, and CDP's `Page.captureScreenshot` never answers on Tizen 4.0 and
  6.5 (KB `samsung-tizen-device-control`), so there is nothing to fall
  back to.
- `foregroundApp()` → nil: the API only answers "is app X visible", not
  "which app is in front".
- `apps()`: `ed.installedApp.get` on the channel, 3 s. 2020 and newer
  firmware never answers it → `unsupported`: "This Samsung TV doesn't list
  its apps (2020 and newer models). Instead: launch by id — the store's
  numeric id, or the Tizen id `<package>.<name>` that `sdb shell 0 applist`
  prints."

**Cost if wrong (no screenshot, no foreground app):** an agent on a
Samsung TV sees the screen only through the app's own toolboxes and can't
confirm a launch through the remote; it confirms by the app's session
appearing in Beaver. Adding "is my app in front" later is one REST call
(`GET /api/v2/applications/<id>` → `visible`).

### 4.2 One port

Everything goes to `https://<host>:8002`: the info document
(`GET /api/v2/`), the channel
(`wss://…/api/v2/channels/samsung.remote.control?name=<base64 "Beaver">&token=<token>`)
and the app calls (`/api/v2/applications/<id>`). The brief's port 8001
serves the same paths in plain HTTP; using 8002 for all of it puts the app
calls under the same pinned certificate and keeps the fake TV to one
listener. A TV whose info says `TokenAuthSupport` isn't `"true"` (2016–2017
models: plain 8001, no pairing at all) is `unsupported`.

**Cost if wrong:** a firmware that serves the app calls only on 8001 ⚠
can press keys but not launch; the fix is a second base URL. 2016–2017 TVs
aren't driven; adding them is a `ws://…:8001` candidate with no token,
which also means anyone on the network drives that TV.

TLS is §3.7's rule. Samsung's certificate has no SAN, doesn't chain to a
public CA and is probably the same on every TV of a firmware generation ⚠:
the pin still detects a different device or an interception at that
address, and a firmware update that changes it reads as
`certificateChanged` ("pair it again").

### 4.3 The probe and the model

`GET /api/v2/` within the probe budget, 256 KB at most, no redirect: JSON
whose `type` (or `device.type`) is `Samsung SmartTV`, else `noRemote`.
`device.PowerState == "standby"` is `unreachable` ("the TV is in
standby"): its port answers but the channel never does. The model is
`device.modelName`; the OS version stays nil (the document has no Tizen
version; the app's session carries it). Nothing the document names (its
`uri`, `ip`) is ever used as an address.

### 4.4 Pairing and connecting

The client name is always `Beaver`: the TV binds its token to the name.

After the upgrade the TV may send other events first
(`ms.remote.touchEnable`, `ed.edenTV.update`, `ms.voiceApp.hide`, …);
they are skipped. Then one verdict:

| the TV sends | pairing | connecting with a stored token |
|---|---|---|
| `ms.channel.connect` | paired; store `data.token` (a string **or a number**) and the certificate hash | ready; a different token is stored over the old one (TVs renew them) |
| `ms.channel.unauthorized` | `pairingDeclined` | the credential is dropped: `notPaired` |
| `ms.channel.timeOut` | `pairingTimedOut` | `refused`: "the TV closed the connection without asking: it is asleep, or this Mac is on another subnet than the TV" |
| nothing | `pairingTimedOut` at the deadline | `noAnswer` at the ready budget: "if the TV shows an Allow prompt, call remote_pair" |

A connect with a stored token never sends anything that asks the TV to
prompt on its own account; whether the TV prompts for a stale token is
unknown ⚠, which is why silence there names `remote_pair`. `pairingDeclined`
and `pairingTimedOut` add where a remembered Deny lives: Settings →
General → External Device Manager → Device Connection Manager → Device
List.

`ms.error` with "unrecognized method value : ms.remote.control" (a
2014–2015 TV behind the port) is `unsupported`.

### 4.5 Keys, text, apps

- **Keys:** `{"method":"ms.remote.control","params":{"Cmd":"Click","DataOfCmd":"KEY_…","Option":"false","TypeOfRemote":"SendRemoteKey"}}`.
  BACK is `KEY_RETURN`, OK `KEY_ENTER`, REWIND `KEY_REWIND` (not `KEY_REW`,
  which our JS driver and the KB use and no other client does ⚠),
  FASTFORWARD `KEY_FF`, BLUE `KEY_BLUE` ⚠ (one client sends `KEY_CYAN`).
  The TV answers nothing per key and ignores a name it doesn't know. Keys
  sent back to back get lost: the driver keeps 120 ms between two keys.
- **Text:** `SendInputString` carries the field's **whole new text** (base64
  in `Cmd`, `DataOfCmd: "base64"`), so the driver follows the keyboard
  through the TV's events on the open channel: `ms.remote.imeStart`
  (opened; `data` is the field's kind), `ms.remote.imeUpdate` (the field's
  whole text, base64; empty for a password field), `ms.remote.imeEnd`
  (closed).
  - `replace: true` sends the text.
  - `replace: false` sends what the field holds plus the text — only when
    the driver has seen the field's text on this connection and the field
    isn't a password; otherwise `unsupported`: "Beaver can't see what this
    field holds, so it can't add to it. Instead: `remote_type(text: <the
    whole text>, replace: true)`."
  - After an `imeEnd` with no later `imeStart`: `refused`, "no keyboard is
    open on the TV: focus a text field and press OK first".
  - With no event seen at all (the keyboard was open before Beaver
    connected, or an older firmware that sends none ⚠) the text is sent,
    not confirmed, as on LG.
  - Before the first text on a connection the driver sends the
    `custom.remote.textReceived` broadcast some TVs want.
  - `enter()` is `SendInputEnd` (the keyboard's Done).
  The driver keeps the field's text in memory only, to build the next
  message; it never reaches a result, an error or a log.
- **Apps:** `POST` launches, `DELETE` closes; 200 is done, 404 is
  `refused` ("no app <id> on this TV"), 401/403 `refused` ("the TV allows
  this only from the address in its Developer Mode's Host PC IP" ⚠). The
  id must match `^[A-Za-z0-9._-]{1,128}$` before it goes into a path.
  Bodies are read up to 64 KB and not used beyond the status.

**Cost if wrong (text replaces):** on a firmware where `SendInputString`
inserts instead ⚠ (confirmed as replace on a 2021 TV only),
`replace: false` doubles the field's text. The device check types twice
into one field to see.

### 4.6 The credential

`clientKey` is the token; `certSHA256` the pin. Both are sent only to the
address they were saved for, only over `wss`, and the token never appears
in an error (a failed connection's URL is not quoted).

## 5. Android TV and Fire TV (slice 3): ADB over TCP

The wire, from AOSP's sources, with what an NVIDIA SHIELD answered:
[`2026-12-12-tv-remote-wire-adb.md`](2026-12-12-tv-remote-wire-adb.md).

### 5.1 Which protocol

| | (a) ADB on TCP 5555 | (b) Android TV Remote Service |
|---|---|---|
| keys | every keycode | yes |
| text | any focused field (ASCII) | only while the on-screen keyboard is open |
| apps | launch, close, list, foreground | launch by link only |
| screenshot | yes (`screencap`) | no |
| Fire TV | yes | no (Fire OS has no such service) |
| the person does | turns on network debugging once; accepts one dialog | reads a 6-digit code |
| Beaver needs | an RSA key, a 24-byte framing | a self-signed X.509 client certificate (no macOS API makes one; hand-written DER), protobuf |

**Chosen: (a).** It serves all six tools on both platforms, with one
dialog, and the TVs this is for are test devices that already have
developer options on. Beaver speaks the protocol itself over
`NWConnection`: no `adb` binary, no adb server to collide with the one a
developer has running.

**Cost if wrong:** a TV with debugging off, or one that only offers
Android 11's "Wireless debugging" (TLS on a random port, paired with
`adb pair`) ⚠, isn't driven: the error says what to turn on. (b) can be
added later as a second driver for the same platforms without touching
this one.

Platforms: `android_tv`, `amazon_fire_tv`. `android` (a phone or tablet)
and a pre-harvest `Android` stay "no TV remote in Beaver": the tools are
named for TVs, and a phone's ADB would work by accident, untested.

### 5.2 What it can do

| | |
|---|---|
| keys | all but EXIT (Android has no such key; BACK or HOME) |
| text | printable ASCII; `replace` yes; Enter yes |
| apps | launch, close, list (ids, no titles), foreground |
| screenshot | yes |
| pairing | "Allow USB debugging?" on the TV (`.prompt`) |

### 5.3 The wire

- **Frames:** a 24-byte little-endian header (`command`, `arg0`, `arg1`,
  `length`, `checksum`, `magic = command ^ 0xffffffff`) and the payload.
  Beaver announces `CNXN(0x01000001, 1 MiB, "host::\0")` with no features,
  always sends the byte-sum checksum (Android 8 and older check it),
  refuses a header whose magic is wrong or whose length is over 1 MiB, and
  closes on either.
- **Auth:** the TV sends `AUTH(TOKEN)` (20 bytes); Beaver signs it as a
  SHA-1 digest (`.rsaSignatureDigestPKCS1v15SHA1`) and sends
  `AUTH(SIGNATURE)`. A TV that knows the key answers `CNXN`. One that
  doesn't sends a new token: when pairing, Beaver then sends
  `AUTH(RSAPUBLICKEY)` — Android's 524-byte key struct (`n0inv`, `n`,
  `R² mod n`, `e`), base64, ` beaver@<Mac name>`, a NUL — and the TV shows
  its dialog; when not pairing, the credential is dropped: `notPaired`,
  nothing shown on the TV. A token that isn't 20 bytes closes the
  connection.
- **The dialog:** the TV says nothing while it is up, and nothing when
  the person chooses Deny, so a Deny reads as `pairingTimedOut`. Accepted
  without "Always allow from this computer", only that connection is
  trusted: the next one is `notPaired` again. The pairing texts say to
  tick it.
- **`STLS`** as the first answer means this port is Wireless debugging:
  `unsupported`, "…Instead: turn on Developer options → Network debugging
  (Fire TV: ADB debugging), or run `adb tcpip 5555` once from a computer
  that is already paired."
- **Commands** are streams: `OPEN(id, 0, "exec:<command>\0")`, the TV's
  `OKAY`, `WRTE`s (each answered with `OKAY`), then `CLSE` — the command
  has finished and its output is complete. `exec:` is raw on every Android
  from 5 on (`shell:` runs a terminal on 5–6 and breaks a PNG). One
  command at a time (`TVRemotes` already runs one sequence per TV); a
  packet for another stream is ignored. Output is capped per command
  (1 MB of text, 32 MB for a screenshot) and timed by the request budget;
  past either, Beaver sends `CLSE` and fails the call.
- **The probe** is the first exchange only (`CNXN` → `AUTH`, `CNXN` or
  `STLS` with a valid magic): it shows nothing on the TV.

### 5.4 The commands

| | command | reads |
|---|---|---|
| key | `input keyevent <code>` | finished at `CLSE`: here a key is confirmed sent |
| text | `input text '<text>'`, each space written `%s` | — |
| clear (`replace`) | `input keyevent 123` + 200 × ` 67` (end of field, then backspaces) ⚠ | — |
| Enter | `input keyevent 66` ⚠ (whether it submits depends on the app) | — |
| foreground | `dumpsys activity activities \| grep -E 'mResumedActivity\|topResumedActivity\|ResumedActivity'` | first `ActivityRecord{… u0 <package>/` |
| apps | `cmd package query-activities --brief -c android.intent.category.LEANBACK_LAUNCHER -a android.intent.action.MAIN`; no match (Fire OS 6 ⚠) → `pm list packages -3` | `<package>/<activity>` lines; `package:<id>` lines |
| launch | `monkey -p <id> -c android.intent.category.LEANBACK_LAUNCHER --pct-syskeys 0 1` ⚠; "No activities found" → the same with `…LAUNCHER` | "Events injected: 1", else `refused` with what it printed |
| close | `am force-stop <id>` | — |
| screenshot | `screencap -p 2>/dev/null` | PNG bytes, up to `IEND` |
| check of a connection idle over 1 s | `true` | a failure reconnects, before the real command goes out |
| model, OS | the `CNXN` banner's `ro.product.model`; `getprop ro.build.version.release` | — |

- **What goes into a shell.** An app id must match
  `^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$` (≤ 223 characters),
  a subset of Android's own rule with no shell syntax in it; anything else
  is refused before a byte is sent. Text is wrapped in single quotes with
  each `'` written `'\''`: nothing else is special inside them.
- **Text is ASCII.** `input text` types nothing at all if one character
  has no key (é, Cyrillic, emoji), so text with any character outside
  0x20–0x7E is `unsupported` before sending: "ADB types ASCII only; this
  text has N other character(s). Instead: type it with the TV's on-screen
  keyboard through `remote_press`." (The count, never the characters.)
  `input` reads `%s` as a space: a literal `%s` is split across two
  `input text` commands in one `exec`, and every space is written `%s`
  (Android 5–6's `input` script splits its arguments again).
- **What it prints.** `input` and `am` print nothing, or a harmless
  warning, when they work: only output with `Error`, `Exception`, `sage:`,
  `not found`, `denied` or `Killed` is a failure.
- **A command goes out once.** After its `OPEN`, a timeout, a drop or a
  malformed packet is `unconfirmed` for a command that acts; a read fails
  as `noAnswer` or `refused`.
- **Keys are slow on old Android.** Up to Android 11 each `input` starts
  a Java process: 0.74 s per key on a SHIELD (Android 11). Android 12 and
  later are fast. §3.4's 45 s stop covers a long sequence.
- **App titles.** Android prints no labels cheaply: `apps()` gives the
  package id as the title.
- **Screenshot.** The PNG's header is read first: a side over 8192 px is
  `refused`. A picture up to 1920 px wide and 2 MB is returned as it is
  (a SHIELD's 1920×1080 is 0.7 MB, 1.5 s); a bigger one (a 4K UI ⚠) is
  scaled to 1920 px wide and re-encoded as JPEG, so a result never
  carries tens of megabytes. Protected video comes out black ⚠.

### 5.5 The credential

`clientKey` is Beaver's RSA-2048 private key for this TV (PKCS#1 DER,
base64), made at the first pairing and kept only in the Keychain; no
`certSHA256` (the link isn't TLS). A no-auth TV (an old Fire OS build ⚠)
pairs without a dialog and stores a key it never uses.

**Not `~/.android/adbkey`:** using it would skip the dialog on a TV that
already trusts this Mac's adb, but it reads a private key from outside
the Keychain and ties Beaver to another tool's file. **Cost:** one extra
dialog per TV.

**What ADB is:** a shell on the TV for whoever holds the key, on a link
with no encryption. Beaver sends only the commands in §5.4, with the two
rules above for what a caller supplies; what the TV prints is bounded and
cleaned. Text typed through it crosses the LAN in the clear, as it does
on LG's plain `ws` — the tool description says so.

## 6. Apple TV (slice 4): the Companion protocol

What the iPhone's Remote app speaks. Ported from pyatv 0.18.0
(`protocols/companion`, `auth/hap_*`, `support/opack.py`; MIT), which is
installed on the team's Macs and already used by tester-army
(`pyatv-remote.py`, KB `apple-tv-device-control`). The wire, byte by byte,
with test vectors:
[`2026-12-12-tv-remote-wire-companion.md`](2026-12-12-tv-remote-wire-companion.md). Facts marked ⚠ are not
confirmed on a TV by us (§8).

**Go / no-go.** pyatv issue #2837 (open) reports that on tvOS 26.3–27.2
Companion pairing fails for some people: no PIN appears, or the right PIN
is refused. Both Apple TVs on the test network run those versions (26.6.1,
27.2.1). The driver is built only if pairing works there: with pyatv first
(a two-minute check by a person at the TV), then with Beaver. If neither
pairs, the PR ships without this driver and D104 records why.

### 6.1 What it can do

| | |
|---|---|
| keys | UP DOWN LEFT RIGHT OK BACK HOME PLAY PAUSE REWIND FASTFORWARD VOLUMEUP VOLUMEDOWN CHANNELUP CHANNELDOWN |
| text | yes, while a text field has focus on the TV; `replace` yes; no Enter |
| apps | list (id, title) and launch; **no close, no foreground app** |
| screenshot | **no** |
| pairing | a code the TV shows (`.code`, §3.3) |

- `close` → `unsupported`: "An Apple TV's network remote can't close an
  app. Instead: `remote_press(keys: ["HOME"])` leaves it; with Xcode,
  `xcrun devicectl device process terminate`."
- `screenshot` → `unsupported`: "…has no screenshot. Instead: with Xcode,
  `xcrun devicectl device capture screenshot --device <udid>`; in the app,
  X-Ray's `ui` toolbox reads the screen (`toolboxes_list`)."
- `enter()` → `unsupported`: the remote keyboard has no Enter; move to the
  keyboard's Done key with `remote_press`.
- `foregroundApp()` → nil.
- Keys with no button on this remote (MENU, INFO, EXIT, STOP, MUTE, the
  colours, the digits) aren't in the driver's `keys` (§3.4). BACK is the
  remote's Menu/Back button.

**Cost if wrong (no close, no screenshot):** an agent restarting the app
under test on an Apple TV can't do it through `remote_app`; it uses the
app's own `app.restart` toolbox or Xcode. Faking close through the app
switcher (Home twice, swipe up) was rejected: it closes whatever is
focused there, which may not be the app asked for.

### 6.2 Finding the TV

The Companion port is different on every TV and changes (49153 and 49158
on the two test TVs), so the driver looks the TV up over Bonjour on every
connect: browse `_companion-link._tcp` (2 s), keep the services whose TXT
`rpMd` starts with `AppleTV`, resolve each to its IPv4 address and take
the one that is the host asked for. No match is `noRemote` ("no Apple TV
advertises its remote at <host>"). The same lookup is the probe.
`Info.plist` gains `NSBonjourServices` = `_companion-link._tcp` ⚠ (whether
macOS needs it for a non-sandboxed app). Tests inject the lookup (the fake
TV's port).

TXT `rpFl & 0x4` means the TV allows no new remote (its Settings →
AirPlay and HomeKit → Allow Access): pairing fails up front with what to
change on the TV ⚠.

A simulator's session comes from this Mac's address and is refused
("runs on this Mac"), so the tvOS simulator isn't supported; docs say so.
(Written before the driver: "the simulator has no Companion service".
Wrong: a booted one advertises it at this Mac's addresses.)

### 6.3 The wire

- **Frames:** 1-byte type + 3-byte big-endian length + payload. Pairing
  frames carry OPACK `{_pd: <TLV8>, …}`; everything after pair-verify is
  `E_OPACK` (type 8), ChaCha20-Poly1305 with the 4-byte header as AAD and
  a 12-byte little-endian counter nonce per direction. A frame larger than
  1 MB closes the connection (the length field allows 16 MB).
- **OPACK** (Apple's binary object format): the decoder handles every tag
  pyatv's does, back-references included, with depth and size limits; the
  encoder never emits back-references and encodes integers by signed
  range (pyatv #2957).
- **Pair-setup** (once, with the code): SRP-6a, the 3072-bit group, SHA-512,
  user `Pair-Setup`, exactly as srptools computes it — which values are
  padded to 384 bytes and which are hashed at minimal length is where a
  port breaks, so the tests carry vectors made with pyatv's own code. Then
  the Ed25519 long-term keys are exchanged under
  HKDF/ChaCha20-Poly1305 (`PS-Msg05` / `PS-Msg06`). Unlike pyatv, the
  driver checks the TV's SRP proof (M4) and its M6 signature.
  A wrong code is `wrongCode`; a TV that answers with a back-off says for
  how many seconds.
- **Pair-verify** (every connection): X25519 + the stored Ed25519 keys;
  session keys from HKDF (`ClientEncrypt-main` / `ServerEncrypt-main`).
  A TV that doesn't know the client any more — an error in M2 or M4, a
  different TV identifier, or the socket closing right after verify twice
  in a row ⚠ — drops the credential: `notPaired`. Nothing is shown on the
  TV by a verify.
- **Session:** `_systemInfo` (with `_i`, a stable 12-hex id derived from
  the pairing identity; the TV hangs up on pyatv's old constant),
  `_touchStart`, `_sessionStart`, `TVRCSessionStart {ProtocolVersionKey:
  "1.2"}` (without it tvOS 26 doesn't answer the app list), then
  `_interest`. A reply is an error when it has any of `_em`, `_ec`, `_ed`.
- **Keys:** `_hidC` down then up for the buttons; PLAY and PAUSE are media
  commands `_mcc` 1 and 2 (the remote's own button is a toggle, which the
  neutral keys aren't); REWIND and FASTFORWARD are `_mcc` 7 (skip −10 s /
  +10 s, what the Siri Remote's left and right clicks do) ⚠.
- **Apps:** `FetchLaunchableApplicationsEvent` → `{bundleId: name}`;
  `_launchApp {_bundleID}`. A refused launch comes back with `_ec: 4` and
  no message: it is `refused`, not success.
- **Text** (Apple's remote text input): `_tiStop`, `_tiStart`; a reply
  without `_tiD` means no text field has focus → `refused`: "no text field
  has focus on the TV" (LG and Samsung take text silently; here Beaver can
  tell). Otherwise `_tiC` events carrying a keyed-archive binary plist:
  clear (for `replace`), then insert. The plists hold `CF$UID` objects,
  which `PropertyListSerialization` can't write, so the driver has a
  small binary-plist writer and reader for these fixed shapes, tested
  against byte-exact references from pyatv. `_tiC` gets no reply: sent,
  not typed, as on LG.
- **Lifetime:** the TV closes idle connections on its own, sometimes
  within seconds. Connect on demand, reconnect once inside the ready
  budget (TCP + verify, no code), re-run the session bring-up each time.

### 6.4 Pairing in two calls

`remote_pair(host)` sends pair-setup M1; the TV shows a 4-digit code and
the call returns `codeNeeded`. `remote_pair(host, code:)` must reach the
TV on the same socket. How long the TV keeps a code up is unknown ⚠ (a TV
that showed no code hung up after about 30 s): if the socket is gone when
the code arrives, the answer is `noPairingWaiting` with "the TV waits only
a short time: have the code ready and call again". The strip does both
steps in one place, with the person at the TV.

### 6.5 The credential

`clientKey` is JSON: Beaver's Ed25519 seed and pairing id for this TV, the
TV's Ed25519 public key and identifier. A new identity per TV, so
forgetting Beaver on one TV (Settings → Remotes and Devices) doesn't touch
another. The channel is authenticated both ways and encrypted after
pairing; the pairing itself is protected by the code.

## 7. Tests

Each driver has a fake TV in its test file, an `NWListener` on 127.0.0.1
with a port the OS picks, scripted per test and recording what it was
sent, as `FakeLGTV` is. Each driver also runs through `TVRemotes` and the
MCP tools once (pair, a key, text, an app, a screenshot or its
`unsupported`), so the seam is exercised with a real driver.

- **`FakeSamsungTV`** (TLS with a test identity, one port): the info
  document and its variants (standby, not a Samsung TV, HTML, no
  `TokenAuthSupport`); the channel with a scripted verdict (connect with a
  string token, a number token, no token; unauthorized; timeOut; silence;
  close), events before the verdict, a token renewed on reconnect; the
  keyboard (`imeStart` / `imeUpdate` / `imeEnd`, replace semantics, a
  password field); `ed.installedApp.get` answered or ignored; the app
  calls with 200 / 404 / 401; a second certificate for the pin.
- **`FakeADB`**: profiles `modern` (version 0x01000001, 1 MiB, no
  checksums), `old` (0x01000000, 4096-byte packets, checksums enforced,
  the last `OPEN` byte overwritten), `tls` (answers `STLS`), `noAuth`;
  signatures verified with Security against the key Beaver sent, and that
  key's `n0inv` and `R² mod n` checked; the dialog scripted (accept,
  accept always, never answer, close); a table of commands → output, sent
  in packets that wait for each `OKAY`; faults (bad magic, a length over
  the limit, output that never ends, a drop mid-screenshot).
- **`FakeAppleTV`**: pair-setup and pair-verify computed with the same
  primitives from the server's side (and checked once against vectors
  from pyatv), the encrypted session, scripted replies to each request,
  errors by `_em` / `_ec`, a back-off, a close after verify. Byte-exact
  vectors from pyatv for OPACK, TLV8, the SRP steps and the text plists.

The size and time limits each have a test that feeds more than the limit
and asserts the call fails at it. What a caller supplies has tests with
shell syntax in an app id and in text (Android) and a path in an app id
(Samsung). No test opens a socket beyond 127.0.0.1 or touches the
Keychain.

## 8. What no TV has confirmed

Built from sources, marked `// ponytail:` at the one place each lives,
and checked on a device before the PR merges where a device exists. The
PR description says, per platform, which of these a device confirmed.

**Samsung** (the test TV: QN65S95B, Tizen 6.5)
1. The app calls answer on 8002, without a token, from this Mac; for a
   sideloaded debug build too (`<package>.<name>` id).
2. A stored token that the TV forgot: prompt, `unauthorized` or silence.
3. `SendInputString` replaces; the keyboard events arrive; what happens
   with no keyboard open.
4. `KEY_REWIND`, `KEY_BLUE`, `KEY_EXIT`, `KEY_MENU` do what their names say.
5. The certificate: the same after a restart; compared across two TVs if
   a second one is at hand.
6. With Access Notification set to "Every Time", a stored token still
   skips the prompt.

**Android TV / Fire TV** (the test TV: NVIDIA SHIELD, Android 11; no
Fire TV on the test network)
1. The dialog appears for Beaver's key; "Always allow" survives a
   reconnect; a Deny is silence.
2. The clear (`replace`) empties a Leanback search field; Enter submits it.
3. `dumpsys` names the foreground app on Android 12+ (`topResumedActivity`).
4. `cmd package query-activities --brief` on Fire OS 6; the classic port
   on Fire OS and on Chromecast with Google TV.
5. A 4K UI's screenshot size and time; protected video.
6. Non-ASCII text really types nothing (the reason it is refused).

**Apple TV** (the test TVs: an Apple TV HD on tvOS 26.6.1 and an Apple TV
4K on tvOS 27.2.1)
1. Pairing works at all on these versions (pyatv #2837) — the go/no-go.
2. How long the TV keeps a code up; what a wrong code returns.
3. `_mcc` 7 with a skip amount; `rpFl & 0x4`; whether `NSBonjourServices`
   is needed.
4. A removed pairing reads as an error in verify, not as a silent close.
5. The text session on tvOS 26/27.

## 9. Documents

In the PR: `DECISIONS.md` **D104** (each decision above with its cost,
and §8's results), `Beaver/Resources/MCP.md` (the Tools table, the
`remote` recipe per kind of TV, "Testing without Xcode"),
`MCPServer.instructions`, the tool descriptions, `CHANGELOG.md`
`[Unreleased]`, `ARCHITECTURE.md`. kb-applicaster is not edited before
the device check: the PR description carries the exact changes for
`beaver-tv-remote`, `beaver-mcp-agent-access`, `beaver-overview` and the
`beaver` category, plus the two corrections the research found for
`samsung-tizen-device-control` (`KEY_REWIND`, text replaces).
