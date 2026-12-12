# TV remote (LG first) — design

**Date:** 2026-12-11 · **Decision:** D101 · **Release:** `feat:` · **Repos:** Beaver only

## 1. Goal

A tester or an agent reading an LG TV app's logs in Beaver also drives the TV
from Beaver: remote keys, text into the TV's keyboard, launching and closing
the app, a screenshot of the screen. Today that takes a separate Python
server (`LGTVMCP`, a prototype a teammate built) or the physical remote.

Agreed with the user (2026-12-11):

- **Native.** The remote is Swift code inside Beaver. No Python, no Node,
  nothing installed on the TV, no change to the app or to quick-brick-xray.
- **Everything through MCP.** Every remote capability is a tool on Beaver's
  existing server (`http://127.0.0.1:9081/mcp`).
- **Usable as a remote by a person**, with text input.
- **Screenshot** is in this iteration.
- **LG only now.** Samsung and other web TVs come next and must fit under the
  same tools without renaming anything.

Non-goals (this iteration): Samsung, Vizio/Vidaa and X-Ray drivers (§7 says
how they fit); dedicated tools for volume, channels, inputs, sound output,
power, toasts, the Magic Remote pointer; finding TVs on the network
(SSDP/mDNS); Wake-on-LAN; a "forget this TV" action; launch parameters and
deep links through the remote; sessions, export/import and
`SESSION_FILE_FORMAT.md` (untouched); `PROTOCOL.md` (the SDK wire protocol,
untouched); zapp-support (no PR).

Anti-goals — it fails even if it works when:

- it becomes a generic "run anything" UI (D91 stays rejected; this is a fixed
  set of keys, like D99's player block);
- any call takes focus or brings Beaver forward without `reveal: true`
  (no tool here has `reveal`);
- a read asks the TV to pair. `remote_status` and the strip never register
  without a stored key, and the strip appearing touches no network at all.
  (A stored key the TV no longer accepts can flash the prompt once; the key
  is then dropped, §4.4.);
- text typed through it (often a test account's password) shows up in a
  summary, the Agent journal, a log line or `structuredContent`;
- a key press is reported as delivered. The TV acknowledges nothing per
  key; results say "sent" and point at logs or a screenshot to check;
- the MCP server or the remote becomes reachable from the network.

## 2. What exists

- **`LGTVMCP`** (prototype, not in this repo): Python 3.14 + uv, the
  `bscpylgtv` library, 38 `tv_*` tools, a Tkinter remote, its own HTTP MCP on
  port 8066 bound to `0.0.0.0`, the pairing key in a plain JSON file. It
  proves the protocol covers what we need. Nothing is copied from it.
- **`tester-army/runner/drivers/lg-ssap.js`** (our own, in use): a working
  JavaScript client for the same protocol — connect, pair, press. **Port
  this**, the way D94 ported `tv-bridge.mjs`. Its comments carry field
  knowledge used in §4.3. Its manifest constant comes from bscpylgtv's
  `manifest.py` (MIT).
- **KB `lg-webos-device-control`**: the protocol in prose, and a warning
  that keys sent back to back get lost on webOS 4.4.
- **Beaver:**
  - An LG app connects through X-Ray's web socket sink
    (quick-brick-xray `src/toolbox/web/app.web.ts`, `webHandshake`). Its
    handshake's `platform` is QuickBrick's platform id plus the OS version,
    so `session.platform` becomes `lg_tv`; the `applicaster.v2` storage
    harvest (`LogStore.harvestDeviceInfo`) then overwrites it with the
    app's own `platform` value. On an LG TV both say `lg_tv`. A Vidaa
    build's handshake says `lg_tv` but its storage says `vidaa`, so it stops
    counting as LG at the first storage snapshot. The string `lg_tv` is not
    in this repo yet. The session's `appPackage` is the app's bundle
    identifier, which is also its webOS app id.
  - `WSServer` knows each connection's peer address
    (`connection.endpoint`, `Beaver/Transport/WSServer.swift:340`) but only
    logs it.
  - `TVBridge` (`Beaver/Transport/TVBridge.swift`, D94) is the model for a
    WebSocket client to a TV in BeaverCore: `URLSessionWebSocketTask`,
    errors as a `LocalizedError` enum whose texts say what to check, and
    `TVConnectTests`' `FakeTV` (an `NWListener` WebSocket server) for tests.
  - `PlayerControlsView` (D99) is pinned at the bottom of `DetailPaneView`;
    the remote strip sits with it.
  - `Info.plist` already has `NSLocalNetworkUsageDescription` and ATS
    `NSAllowsLocalNetworking`. Beaver runs outside the App Sandbox.
  - `ToolResult` carries text only; `MCPServer.content` emits one text
    block.

## 3. Approaches

1. **Run the Python server beside Beaver.** Fastest to "works on my Mac".
   Testers have no Python 3.14 or uv (D94 refused bundling Node for the same
   reason); a second MCP endpoint; no link to sessions, the journal or
   `deviceId`; 38 tools doubling Beaver's surface.
2. **A native remote inside Beaver — picked.** Ships in the built bundle;
   a key press and the app's logs come back in one call; the key lives in
   the Keychain; the same `deviceId` and journal as every other tool.
3. **Keys through an X-Ray toolbox inside the app.** Every platform at once,
   no pairing. But the events are synthetic, it works only inside the app
   while its JS runs (no Home, no TV keyboard, no launching the app), and it
   needs an SDK release and app rebuilds. Kept as a possible later driver
   for TVs with no network remote.

The user picked 2 on 2026-12-11.

## 4. Design

### 4.1 Which TV a call means

A remote belongs to a **TV address**, not to a session: the TV can be driven
while the app isn't running (to launch it).

- `host` given → that address (an IP or a hostname; no port).
- else `deviceId` / the default device / the only connected device, resolved
  with `ctx.requireDevice(..., logsOnlyOK: true)` → that connection's peer
  address.
- The peer address is new plumbing: `WSServer.peerHost(_ connection: UUID)
  -> String?` (from `NWConnection.endpoint`, `.hostPort`; strip an
  IPv4-mapped prefix and a `%interface` suffix), and
  `DeviceLink.host(of sessionId: Int64) async -> String?` implemented in
  `AppEnvironment` through `live.connection(for:)`.
- A device whose address is loopback or one of this Mac's own is not a TV:
  error "… runs on this Mac, so it has no TV remote." A device whose address
  Beaver doesn't know gets its own error: pass `host:`. An explicit `host`
  is taken as given (a TV reached through a tunnel is `localhost`).
- No device and no `host`: the error lists the paired TVs with an example
  call.
- When the target came from `host` and a live session has that peer
  address, the call still knows its session (for `afterId`,
  `collectLogsMs`, the default `appId`).
- `beaver_status` gains `host` on each device row (useful on its own), and a
  `Next:` hint `remote_status(deviceId: …)` when a device's platform is
  `lg_tv`.

### 4.2 The seam: `TVRemote`

`Beaver/Transport/Remote/` (BeaverCore, outside `Beaver/MCP/` so the UI
uses it with Agent Access off):

- `TVRemote.swift` — the protocol every driver implements, and the neutral
  vocabulary:
  - `RemoteKey`: `UP DOWN LEFT RIGHT OK BACK HOME MENU INFO EXIT PLAY PAUSE
    STOP REWIND FASTFORWARD RED GREEN YELLOW BLUE 0…9 VOLUMEUP VOLUMEDOWN
    MUTE CHANNELUP CHANNELDOWN`. Parsing is case-insensitive with aliases
    `ENTER`/`SELECT` → `OK`, `RETURN` → `BACK`, `FF`/`FAST_FORWARD` →
    `FASTFORWARD`, `REW` → `REWIND`, `VOLUME_UP`… → `VOLUMEUP`…. There is no
    play/pause toggle (LG has none).
  - operations: `press(key)`, `type(text, replace:)`, `enter()`,
    `foregroundApp()`, `apps()`, `launch(appId)`, `close(appId)`,
    `screenshot()`, `info()` (model, OS version), `capabilities`,
    `disconnect()`.
  - `TVRemoteError: LocalizedError` — `unreachable(host, reason)`,
    `noRemote(host)` (nothing speaks the protocol there), `notPaired(host)`,
    `pairingTimedOut`, `pairingDeclined`, `certificateChanged(host)`,
    `refused(what, text)` (the TV answered an error), `noAnswer(what)`,
    `unsupported(capability)`. Texts follow `TVBridgeError`'s style: what
    happened and what to check.
- `LGRemote.swift` — the LG driver (§4.3).
- `TVRemotes.swift` — an actor owned by `AppEnvironment`; the UI and the
  tools share the one instance. `ToolContext` gets a `remotes` property,
  and since `ToolContext` is built in `AgentAccess.init` (called from
  `BeaverApp.swift`), the instance is passed in through that initialiser.
  It keeps one connected remote per host, the key store, and
  **one sequence at a time per TV**: a whole `remote_press` sequence holds
  the TV, so a click in the UI can't land between an agent's keys. A UI
  click made while something is in flight is dropped (D99's rule), not
  queued. A tool call waits at most 5 s for a TV that is busy, then fails
  with "busy — try again in a moment" (so no call outlives 60 s: 5 s wait,
  10 s getting ready, 45 s sequence); a caller that gave up or was cancelled
  never sends anything later. An idle remote is closed after a few minutes
  and reconnects on the next use.
- Driver choice: LG is the only driver, so `TVRemotes` always tries it.
  The session's platform is used for error text ("its platform is
  samsung_tv; Beaver drives LG TVs only so far") and for when the UI strip
  shows. It is a hint, not proof: a Vidaa build reports `lg_tv` until its
  first storage snapshot (§2), and in that moment the driver simply finds
  no remote.
- **Connections are lazy.** Nothing connects to a TV until a tool call or
  a click needs it; the strip draws its paired / not paired state from the
  key store alone.

A protocol with one implementation is deliberate here: the user asked for
Samsung and others next under the same tools (§7).

### 4.3 The LG driver (SSAP)

Port of `lg-ssap.js`, plus text, apps and screenshot. Facts marked ⚠ are
not yet seen on a TV by us (§8).

- **Sockets.** Try `wss://<host>:3001/ssap`, then `ws://<host>:3000`; 2023+
  webOS answers only on 3001, older TVs on 3000. Remember which worked.
  Getting ready takes at most 10 s **in total per tool call** — opening
  the socket, registering with the stored key and, for keys, asking for and
  opening the key socket share that one budget, and so does a reconnect
  after a drop (a TV that is off answers nothing and the OS would wait
  ~75 s). Once the 10 s have passed, a connection that drops is not
  re-established in that call: the call fails, the next one reconnects.
  3 s for `remote_status`' reachability probes.
  The model and OS version read after a pairing are best-effort within 5 s:
  what didn't arrive is left out, the pairing still counts.
- **TLS.** The TV's certificate is LGE's own chain (CN "LGE TV SSG"): it
  matches no host and no trust store. The remote's own `URLSession`
  delegate accepts it for that host only — never a process-wide override —
  and the leaf's SHA-256 is stored with the key the first time that key
  travels over TLS (trust on first use). After that:
  - a different certificate is `certificateChanged`, raised before
    anything is sent, so the key isn't shown to whoever answers there;
  - `remote_pair` is the way out, and it pairs from scratch: it drops the
    stored key, registers without one (a person accepts on the TV) and
    stores the new key with the new certificate's hash. It never presents
    the old key to the new certificate;
  - a host with a stored hash is never tried over plain `ws://:3000`.
  The rule lives in one function, so it can be dropped if §8 item 8 shows
  LG's certificates aren't stable per TV.
- **Register.** Send `{"type":"register","id":"register_0","payload":
  {"client-key":<stored key or absent>,"forcePairing":false,
  "manifest":<REGISTER_MANIFEST>,"pairingType":"PROMPT"}}`. Copy
  `REGISTER_MANIFEST` and its signature from `lg-ssap.js` with the
  attribution comment (bscpylgtv, MIT). Replies on id `register_0`:
  `registered` with `payload["client-key"]` (store it when it differs);
  first a `response` with `payload.pairingType == "PROMPT"` when the TV is
  showing its prompt; `error` when refused ⚠ (exact text).
- **Only `remote_pair` (and the UI's Pair button) may wait for a prompt.**
  With no stored key, every other path doesn't register at all. With one,
  it registers and expects `registered` within 5 s. If the TV instead
  answers that it is prompting, the key is stale (the TV was reset): close
  the socket at once, **delete the stored key** and fail with `notPaired`,
  so the prompt flashes once and never again. No answer in 5 s is
  `noAnswer` and keeps the key.
- **Requests.** `{"type":"request","id":"request_<n>","uri":"ssap://…",
  "payload":{…}}` → the reply with that id: `response` whose
  `payload.returnValue` is true, or `error` (its `error` text, e.g. "404 no
  such service or method"), or a `response` with `returnValue` false
  (`errorText`). Timeout 10 s.

| Need | `ssap://` URI | Payload → reply |
|---|---|---|
| Key socket | `com.webos.service.networkinput/getPointerInputSocket` | → `socketPath` |
| Text | `com.webos.service.ime/insertText` | `{text, replace: Bool}` |
| Enter on the keyboard | `com.webos.service.ime/sendEnterKey` | |
| Foreground app | `com.webos.applicationManager/getForegroundAppInfo` | → `appId` |
| Installed apps | `com.webos.applicationManager/listLaunchPoints` | → `launchPoints[] {id, title}` |
| Launch / close | `system.launcher/launch`, `system.launcher/close` | `{id}` |
| TV model, OS | `system/getSystemInfo`, `com.webos.service.update/getCurrentSWInformation` | read what is there ⚠ |
| Screenshot | `tv/executeOneShot` | → `imageUri` ⚠ |

- **Keys.** Open `socketPath` as a second WebSocket, but with the main
  socket's scheme, host and port (the TV names its own interface, which may
  not be the address we reached it on); keep the path and query. Each key is
  one text frame `type:button\nname:<NAME>\n\n`. Neutral → LG names are the
  same except `OK` → `ENTER`. No reply comes back.
- **Text** reaches the field only while the TV's own on-screen keyboard is
  open (an input has focus) ⚠. `replace: true` replaces the field's content.
- **Screenshot.** Request `tv/executeOneShot`, then GET `imageUri` with the
  same session (same TLS rule; rewrite its host like the key socket's if it
  names another interface). bscpylgtv documents the default as a 960×540
  JPEG; the KB measured about 3 s. Protected video is expected to come out
  black ⚠.
- **Drops.** The TV may close either socket at any time. Reconnect once
  with the stored key and retry the request; a key frame that was already
  sent is never sent again.

### 4.4 Pairing and the key

- The first registration makes the TV show "allow this device?"; accepting
  returns a client key that controls the TV from then on.
- `RemoteKeyStore` protocol (load, save, remove, list hosts) with a
  Keychain implementation (generic password, service derived from the
  bundle id + `.tv-remote`, account = host, value = JSON `{driver,
  clientKey, certSHA256?}`) and an in-memory one for tests. Tests never
  touch the Keychain. The list of paired TVs is the list of accounts for
  that service.
- A key is removed in exactly two places: the TV answered a registration
  with a prompt (stale key, §4.3), and `remote_pair` after
  `certificateChanged`. There is no "forget" action for people or agents.
- `// ponytail:` keyed by address: a TV whose IP changes is paired again.

### 4.5 MCP tools

`Beaver/MCP/Tools/RemoteTools.swift`, added to `BeaverTools.all`. Six tools.
All take `deviceId` (as `ToolSchema.deviceId`) or `host`. All follow the
house rules: a one-line `summary`, `Next:` calls with arguments filled in,
errors that say what to do with an example call, no focus taken. Results
name the TV: `<model or "LG TV"> at <host>`, plus the app when a session is
known.

**No call runs longer than 60 s** (the ceiling `logs_wait` set in D53, so
clients' own tool timeouts stay above it). It matters more here: a client
that gives up while Beaver keeps pressing would retry, and keys aren't
idempotent. The limits below keep every call under it; a request that
can't fit is refused before anything is sent.

**`remote_status`** — read. "Use to see whether a TV can be driven like its
remote…"
- With a target: reachable? paired? If paired, connect and report model,
  OS version, foreground app id (and whether that is the session's app),
  `capabilities` (`keys`, `text`, `apps`, `screenshot`), `keys` (the valid
  names). `apps: true` adds the installed apps (id, title).
- Without one: a row per candidate — live devices whose platform is
  `lg_tv`, plus paired TVs with no live device — probed in parallel.
- Never registers without a stored key. Not paired → `Next:
  remote_pair(...)`.

**`remote_pair`** — change, idempotent. "Use once per TV… the TV shows a
prompt a person must accept."
- `timeoutMs` — how long the call may take, connecting included: default
  and max 50000.
- A stored key the TV accepts → "already paired". Otherwise waits for the
  prompt to be accepted, stores key and certificate hash.
- A second `remote_pair` for the same TV while one waits gets "busy" after
  5 s (one sequence at a time per TV, §4.2): its error says a pairing is
  already waiting on the TV and to call `remote_status` in a moment.
- Errors: nobody accepted in time (call again, then choose Accept on the
  TV); declined; unreachable; no remote at that address.

**`remote_press`** — change. "Use to press remote keys on a TV… Beaver
can't see whether the app got a key: check with the logs it returns, or
`remote_screenshot`. HOME and EXIT leave the app."
- `keys` (required): a list of names; one string with spaces is accepted
  too. At most 30. An unknown name is an error listing the valid ones.
- `delayMs` between keys: default 500, 100…3000 (back-to-back keys get lost
  on older TVs).
- `collectLogsMs` (0…30000, default 0), `filter`, `limit`: like
  `commands_send`, counted from the last key, only when a session is known
  (reuse `ctx.waitForEvents`).
- `(keys − 1) × delayMs + collectLogsMs` must be at most 45000; otherwise
  the error says to split the sequence into two calls, with an example.
- If a key fails mid-sequence, the error names the keys that were already
  sent ("Sent DOWN, DOWN; OK wasn't sent: …"), so the agent doesn't repeat
  them.
- Result: `sent` (the names), and with a session `sessionId`, `afterId`
  (the latest event id before the first key) and the events. Summary:
  "Sent DOWN, DOWN, OK to …; 4 event(s) logged in 3000 ms." `Next:`
  `logs_wait(sessionId, afterId)` and `remote_screenshot(...)`.

**`remote_type`** — change. "Use to type into the field the TV's on-screen
keyboard is open for…"
- `text` (required; `""` with `replace: true` clears the field), `replace`
  (default false), `submit` (default false: then the keyboard's Enter).
- The text never appears in the summary, body, `structuredContent` or the
  journal: "Typed 12 character(s) on …". Structured: `length`, `replace`,
  `submit`, and `sessionId` / `afterId` with a session.

**`remote_app`** — change. "Use to launch or close an app on the TV…"
- `action`: `launch` | `close` (required). `appId`: default the target
  session's `appPackage`; required when only `host` is known (the error
  points at `remote_status(host: …, apps: true)`).
- `close` ends that app's session; the result says so, and it is not an
  error. Follow `commands_send`'s handling of an app that drops after a
  call (`ctx.watchForDisconnect`). `launch` → `Next: beaver_status()` for
  the new session.

**`remote_screenshot`** — read. "Use to see what the TV shows…"
- Returns the picture as an MCP image content block and saves it under
  Beaver's caches folder (`…/tv-screenshots/<host>-<time>.jpg`, the newest
  20 kept). Structured: `path`, `mimeType`, `bytes`, `width`, `height`.
  No `file` argument: with none, the tool writes nowhere the caller chose
  and stays a read.
- `ToolResult` gains `images: [ToolImage]` (`data`, `mimeType`);
  `MCPServer.content` appends `{"type":"image","data":<base64>,
  "mimeType":…}` after the text block. `tools_call(deviceId: "beaver")`
  returns the inner `ToolResult` itself, so the image comes through there
  too; leave it.
- The description says protected video may be black.

### 4.6 UI: the remote strip

Pinned in `DetailPaneView`, directly above `PlayerControlsView`, with a
divider. `Beaver/Features/Remote/`. The pane is narrow (`minWidth: 280`,
`idealWidth: 360`, about 400 pt in the default window), so the strip is
**two rows** of icon-only buttons; in a pane wide enough for one row it
becomes one (`ViewThatFits`).

```
 TV   ◀ ▲ ▼ ▶   OK   ↩  ⌂    ⏪ ▶ ⏸ ⏩
 [ type text…                 ]  ⏎   📷
```

```
 LG TV at 192.168.1.68 isn't paired       [ Pair… ]
 Accept the prompt on the TV…             [ Cancel ]
 Can't reach the TV (it doesn't answer).  [ Retry ]
```

- **Shown** when View → **TV Remote** is on (a checkmark item, on by
  default, persisted), the viewed session is live, its platform is `lg_tv`
  and its peer address isn't loopback. Otherwise it takes no space.
- **Buttons** send one key each. Every icon has a tooltip and an
  accessibility label.
- **Keyboard.** Clicking the strip's "TV" label gives the strip keyboard
  focus (a visible focus ring). While it has it: arrows → the four
  directions, Return → OK, Esc or ⌫ → BACK. Nothing else is captured, and
  nothing is captured while the strip isn't focused: the Log feed keeps its
  own keys.
- **Text field.** Return sends the field's text to the TV (`replace:
  false`) and clears the field; ⏎ sends the keyboard's Enter.
- **📷** copies a screenshot to the clipboard and says "Screenshot copied"
  in the strip for 2 s.
- **Errors** are a line in the strip. No toasts, no alerts, nothing
  activates Beaver.
- A person's presses aren't journaled (the journal is agents' calls).
- **Not D91:** a fixed set of keys for one job; no schema-built forms, no
  arbitrary calls.

The layout above is the designer's call, not something the user chose; the
user reviews it in this document.

### 4.7 Other files

- `Info.plist`: `NSLocalNetworkUsageDescription` → "…to read their app's
  logs and to control them like a remote."
- `DECISIONS.md`: **D101** — decision, why, the three approaches, "not
  D91", the neutral tools, pairing and the Keychain, the TLS rule.
- `ARCHITECTURE.md`: `Transport/Remote/`.
- `Beaver/Resources/MCP.md`: six rows in the Tools table; a recipe
  `### remote — drive a TV like its remote` that uses all six (the drift
  test needs each tool in a recipe; the heading makes
  `beaver_guide(topic: "remote")` work); "Testing without Xcode": pair, press, type, screenshot from the strip and from a `curl` call.
- `MCPServer.instructions`: one sentence (an LG TV can be driven with
  `remote_*`; pair once with `remote_pair`).
- `AgentAccess.capabilities` (`Beaver/MCP/AgentAccess.swift`): a card for
  the six tools ("Drive a TV like its remote"). `AgentAccessTests` fails
  unless every registered tool is on exactly one card.
- `CHANGELOG.md` `[Unreleased]` → Added, with the agents' side named.
- **kb-applicaster**, in the same piece of work (read kb-self's
  `ai-interaction-guide` and `markup-conventions` first): a new leaf
  `beaver-tv-remote` in category `beaver`; `beaver-mcp-agent-access` (a
  "TV remote" tool group row and a recipe row); `beaver-overview` (the
  strip); the `beaver` category's `<!-- ai:start -->` block;
  `lg-webos-device-control` (a pointer: Beaver presses keys, types and
  takes screenshots). Name the version CI assigns (expected 4.26.0). If the
  session has no `kb-applicaster` tools, write what the KB needs in the PR.

## 5. Tests

Swift Testing, `BeaverTests/TVRemoteTests.swift`, with a `FakeLGTV` built
like `TVConnectTests`' `FakeTV` (plain `ws`, a local port the driver is
pointed at through an internal initialiser).

- Pairing: no key → prompt → `registered` → key stored; a stored key → no
  prompt; a stale key → every tool but `remote_pair` fails with
  `notPaired`, the key is gone from the store and the next call sends no
  `register`; `remote_pair` then pairs again.
- Limits: a `remote_press` that can't finish in 45 s is refused before any
  key is sent; `remote_pair` gives up within its `timeoutMs`.
- `remote_status` sends no `register` frame when no key is stored.
- Keys: the key socket URL takes the main socket's origin; frames are
  exactly `type:button\nname:ENTER\n\n`; order and delay; aliases; an
  unknown name's error lists the names; the 30-key limit.
- Two concurrent sequences to one TV don't interleave.
- Text: the `insertText` payload, `replace`, `submit`; the text is absent
  from summary, body, structured and the journal entry.
- Apps: payloads; the default `appId` from the session; `close` isn't an
  error when the session ends.
- Screenshot: the image block in the MCP result; the file in the caches
  folder; pruning to 20.
- Target resolution: `host`; `deviceId` → peer address; loopback → error;
  no device → the error lists paired TVs.
- One reconnect after the TV drops a socket; error texts for refused,
  timed out, declined, unreachable.
- The certificate rule as a pure function: same hash passes, another
  fails, a host with a hash isn't tried over `ws`; `remote_pair` after
  `certificateChanged` registers without the old key.
- `MCPDocTests` (drift) and `AgentAccessTests` (capability cards) pass.
  The strip's keyboard mapping and visibility rule, like
  `PlayerControlTests`.

## 6. Left to the builder

Names of internal types and files beyond those given; the lock's
implementation; the idle timeout's value; how the fake TV serves the
screenshot image; exact error wording within the house style; the strip's
spacing, icons (SF Symbols) and focus mechanics; whether `info()` uses one
or both of the system-info requests.

## 7. Later drivers (not built now)

| TV | Driver | Keys | Text | Pairing |
|---|---|---|---|---|
| LG webOS | SSAP (this design) | key socket | TV keyboard | prompt, client key |
| Samsung Tizen | the TV's WebSocket remote, `wss://<tv>:8002` | `ms.remote.control` | to be checked | prompt, token; pin the certificate |
| Vizio, Vidaa (`tv-cdp`) | DevTools, through the socket `TVBridge` already holds | `Input.dispatchKeyEvent` | `Input.insertText` | none |
| any app with X-Ray | a toolbox in the app | synthetic events | in-app only | none |

Each is a new `TVRemote` implementation chosen by the session's platform;
the six tools, the strip and the docs keep their names. `tv-cdp` devices
connect from 127.0.0.1, so their TV address comes from their `device_uid`
(`cdp-<host:port>`), not the peer address.

## 8. To check on a real LG TV

None of these blocks the build; each may adjust a detail. They need the
PR's tester bundle and an LG TV on the same network. The remote doesn't
need the TV's Developer Mode.

Checked on LG 43UK6300PUE, webOS TV 4.0 (05.50.70), 2026-12-11: pairing,
keys, text, apps and the screenshot work over plain `ws` on 3000.

1. `insertText` into a Zapp app's search field: is the TV's own keyboard
   what opens there? What does the TV answer when no field has focus?
   **Checked:** a focused `<input>` in a Zapp app's page opens the TV's
   keyboard and the text lands there; `replace: true` replaces. With no
   field focused the TV accepts the text silently, so `remote_type`'s
   success means sent, not typed (its description, `Next:`, D101 and the
   recipe say so).
2. `tv/executeOneShot`: the reply's shape, `http` or `https`, how long it
   takes, what protected video looks like, whether a payload is needed.
   **Checked:** no payload; a JPEG 1920×1080 over `http`, 3–4 s,
   33–270 KB; unprotected playing video is captured. DRM not tried.
3. The register replies when the prompt is declined and when the key is
   stale.
4. The key socket on a 2023+ TV (`wss`, 3001) and on webOS 4.4 (`ws`,
   3000). **Checked, the `ws` half:** keys over plain `ws` on 3000 on webOS
   4.0. The `wss` path past the handshake is open: a 2023+ TV answered a
   TLS 1.3 handshake and its unanswered prompt timed out as designed.
5. Whether 500 ms between keys is enough on webOS 4.4. **Partly:** keys
   1000–1200 ms apart all arrived (three sequences, webOS 4.0); 500 ms not
   tried. Keys sent while the app shows its splash are lost: the recipe
   says to wait for the app first.
6. Whether the TV shows a toast every time Beaver connects.
7. A Vidaa build: the strip is gone after its first storage snapshot, and
   a call made before that says no remote answers.
8. Whether the TV's TLS certificate is its own (not shared by every LG TV)
   and stays the same across reboots and firmware updates. If it isn't,
   drop the certificate rule (§4.3) and say so in D101.
9. Whether closing the socket takes a pairing prompt off the screen.
