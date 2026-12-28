# Beaver — Changelog

All notable user-facing changes to Beaver go here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) loosely, and
versions track [Semantic Versioning](https://semver.org/) (`MAJOR.MINOR.PATCH`).

Add your change under `[Unreleased]`. Releasing is automatic: every merge
to `main` releases (D23), and CI's `version X.Y.Z [skip ci]` commit moves
the `[Unreleased]` items into `## [X.Y.Z] - YYYY-MM-DD`, which becomes the
GitHub Release notes (`scripts/changelog-release.sh`, D90). `make bump`
does the same for a manual release.

## [Unreleased]

## [4.28.0] - 2026-12-28

### Added
- **TV Remote window: drive a TV with no app connected.** Window → **TV
  Remote** (⌥⌘R) is a remote of its own: arrows, OK, Back, Home, play
  keys, volume, digits, text and a screenshot, as far as the TV's remote
  has them.
  - It keeps a list of TVs with names. **Add TV…** needs the TV's IP
    address; TVs you paired before are on the list already. Only the TV
    you choose gets the keys. A TV without a name is called by its model,
    so two LGs can be told apart.
  - When a TV's IP address changes, ⋯ → **Change Address…** keeps it
    paired. **Forget…** deletes Beaver's key for it.
  - The Mac's keyboard works in the whole window as soon as it opens:
    arrows (hold one to repeat), Return, Esc, and letters to type. The pin
    keeps the window above others.
  - Drag the window's edge to make it wider, up to twice its width, when
    a TV's name or a message doesn't fit. Beaver remembers the width.
  - The strip in the Log feed has a button that opens its TV there.
- **The TV Remote window switches the TV's input and turns the TV off.**
  **Input** goes to the TV's next source (an Apple TV has none). **Power
  Off** asks first, says whether Beaver could turn the TV back on, then
  turns it off. Agents get `INPUT` among `remote_press`'s keys
  and a tool of its own for power, `remote_power(action: "off")`, marked
  destructive, so their app can ask you first.
- **The TV remote turns a TV on.** The window's one power button follows the
  TV: **Power Off** while it is on, **Power On** while it is off or doesn't
  answer, which wakes the TV and says when it is on. ⋯ → **Power On** does
  it too for a TV that isn't paired or can't be reached. It works from the
  TV's own network, once Beaver has reached the TV while it was on, and if
  the TV's settings allow it: "Power On with Mobile" on a Samsung, "Turn on via Wi-Fi" on an LG, "Remote
  start" or a network standby on an Android TV. Agents use
  `remote_power(action: "on")`; `remote_status` says `canTurnOn`, and
  for one TV `power`: `on`, `off` or `unknown`.
- **The TV Remote window says whether the TV is on:** a dot and **On**,
  **Off** or **No answer** beside its address, kept up to date while the
  window can be seen. Asking doesn't wake the TV and never makes it prompt;
  a Google TV keeps Beaver's connection while the window shows it.
- **The list of TVs says which ones are on.** In the TV Remote window each
  name is followed by **On**, **Off**, **No answer**, **Not paired** or
  **Other network**, or by nothing when Beaver can't tell. It is asked
  every 30 s while the window can be seen, and shows nothing on the TVs.
  An LG TV Beaver isn't connected to reads On as soon as it answers; a
  Google TV and an Android TV over ADB say nothing until Beaver is
  connected to them.
  Agents get `power` for each TV from `remote_status` without a host.
- **A line around the TV Remote window** shows when the Mac's keys go to
  the TV.
- **Hold a key of the TV remote.** Keep the mouse button down on a key for
  half a second, in the TV Remote window or the strip, and the TV gets a
  long press until you let go (5 seconds at most): the context menu on OK,
  seeking on an arrow. A click is a short press, as before. It works on
  Samsung, Android TV, Google TV and Apple TV (not its play keys); an LG
  TV's remote can't hold a key. With Network debugging the TV gets one
  second, or on Android 14 and older a length it picks itself, often none:
  an app that times the press may not see a long one. The remote that needs
  no debugging holds the key for real.
  - Agents use `remote_press(keys: ["OK"], holdMs: 1000)`, 500 to 5000 ms
    with one key, where `remote_status` lists `hold`.
- **More keys of the TV Remote window from the Mac's keyboard.** With the
  window in front: Home ⇧⌘H, Menu ⇧⌘M, Info ⌘I, Input ⇧⌘I, volume ⌘↑ and
  ⌘↓, Mute ⌥⌘↓, Rewind ⌘← and Fast forward ⌘→. Space is Play and ⇧Space
  is Pause until you start typing. The ⓘ button at the top lists the keys
  your TV's remote has, and each button's tooltip names its own. While the
  cursor is in the window's text field, ⌘ with an arrow moves it as usual.
  - Hold Return for half a second for a long press of OK, in the window or
    the strip, where the TV's remote can hold a key. A short Return goes
    out there when you let go.
- **Agents call a TV by its name:** `host: "Living room"` works in every
  `remote_*` tool, `remote_pair` takes a `name`, and the new `remote_tv`
  saves, moves and forgets TVs.
- **The TV remote drives a tvOS simulator on this Mac.** A tvOS app running
  in a simulator gets the remote strip and the agents' `remote_*` tools,
  like an app on an Apple TV: arrows, OK, Back, Home, play keys, text while
  a text field has focus, launching an app. Pair it once from the strip's
  **Pair…**: the 4-digit code appears in the Simulator window. With several
  simulators booted, Beaver drives the one the app runs in. Nothing goes
  over the network. In the TV Remote window a paired simulator is on the
  list too, and can be given a name.
- **Agents:** a simulator's `host` is its UDID, which also works before the
  app connects (`remote_app(host: "<UDID>", action: "launch", appId: …)`);
  `beaver_status` shows it as the `host` of an app running in one.
  `remote_pair` says how to read the code: `xcrun simctl io <UDID>
  screenshot <file>`. A screenshot, closing an app and the app list answer
  "unsupported" with the `simctl` command to use. An Apple TV remote asked
  for at this Mac's own address is refused, with the UDID way.
- **The TV remote drives Samsung, Android TV / Fire TV and Apple TV.** The
  strip above the Player block and the agents' `remote_*` tools, until now
  for LG only, work for a live app on these TVs too. Nothing is installed
  on the TV; each is paired once from the strip's **Pair…**:
  - **Samsung** (Tizen, 2018 or newer): choose Allow on the TV. Keys, text
    into the TV's open keyboard (it replaces what the field holds),
    launching and closing apps. No screenshot.
  - **Android TV and Fire TV:** turn on Developer options → Network
    debugging on the TV (Fire TV: ADB debugging), then accept "Allow USB
    debugging?" with "Always allow from this computer" ticked. Keys, text
    (plain Latin letters, digits and punctuation), apps and a screenshot.
    No `adb` on the Mac is needed. A TV that accepts the connection and
    closes it at once is reported as that, with what to do on the TV.
  - **Apple TV:** the TV shows a 4-digit code for about 30 seconds; type
    it into the strip.
    Arrows, OK, Back, Home, play keys and volume, text while a text field
    has focus, launching apps. No screenshot, and it can't close an app.
    It is called by its product name, e.g. "Apple TV 4K (3rd generation)".
    A tvOS simulator on this Mac is driven the same way (above).
- **Agents:** `remote_status` and `remote_pair` take and return `driver`
  (`lg`, `samsung`, `androidtv`, `googletv`, `appletv`) and list what each TV's remote
  can do (`capabilities`, `keys`). An Apple TV pairs in two calls:
  `remote_pair` answers `codeNeeded`, then `remote_pair(code:)`. What a
  remote can't do answers "unsupported" with what to use instead.
- **A second remote for Android TV and Google TV, with nothing to turn on
  at the TV.** Kind **Google TV** (`driver: "googletv"`) is the remote the
  Google TV phone app uses: no Developer options, no debugging. The TV
  shows a 6-character code (0-9 and A-F); type it into the strip or the TV
  Remote window. A mistyped code is caught on the Mac and can be typed
  again. Keys, text into the focused field, launching an app by a link it
  handles, and which app is in front. A launch by package name goes
  through the Play Store, which no longer opens many apps that way. No
  screenshot, no app list and it can't close an app: the ADB remote above
  has those, and its launch by package name works. When a TV
  answers both ways Beaver uses ADB; `driver: "googletv"`, or the kind in
  **Add TV…**, chooses this one. A TV holds one pairing: pairing it the
  other way replaces the first, and Beaver says what that loses: the
  window asks before it, `remote_pair` names it in its result.
  - Agents: `remote_app` watches this TV for a few seconds after a launch
    and says which app is in front (`confirmed`, `foreground`): "Launched"
    only when the TV showed it. `remote_type` says "Typed" only when the TV
    showed the text in its field (`confirmedByTV`), otherwise that the text
    was sent and not confirmed.
  - The window and the strip say so too: "The TV didn't confirm the
    text", until it confirms one. The usual cause is a remote app open on
    a phone (NVIDIA's SHIELD TV app, for one), which holds the TV's
    keyboard: keys still work, text goes nowhere. Close it on the phone.

### Changed
- **Quick clicks on the TV remote are no longer lost.** Up to five keys
  wait their turn while the TV takes the one before.
- **Typing on the TV works like typing on the Mac.** Letters go to the TV
  as you type them, ⌫ and edits in the middle of the text too, and Return
  is the TV keyboard's Enter. No click into the text field is needed: after
  the arrows, just type. If the TV refuses the text (no keyboard is open on
  it), the text stays and the remote's keys still work. Before, Return sent
  the text and an error replaced the keys.
- View → **TV Remote** is now called **TV Remote in Log Feed**.
- **`remote_press` checks the keys first and stops at 45 s.** A key the
  TV's remote doesn't have refuses the whole sequence before anything is
  sent, and a sequence whose keys run slower than planned stops at 45 s,
  naming the keys already sent.
- `remote_type` refuses text over 16 KB before anything is sent, and
  `submit` on a TV whose remote has no Enter (an Apple TV).
- Messages that said "LG" now name the TV's model or its kind.

### Fixed
- **LG TVs with new firmware pair again.** Such a TV turns away the pairing
  request every third-party remote signs the same way ("blacklisted
  certificate"), before it asks anyone; Beaver 4.26.0 and 4.27.0 reported
  that as a declined pairing. Beaver now asks again without the signature,
  and the TV shows its prompt. A TV that refuses both is quoted, not called
  "declined".
- **When a TV refuses to launch an app, Beaver says what to try:** open the
  app with the TV's own remote, and reinstall it if it doesn't open there
  either (an expired build, for example). It used to say to check that the
  TV is on.
- An LG TV screenshot whose picture is served over `https` no longer fails
  with a certificate error.
- **A key, text or app launch the TV didn't confirm is no longer reported
  as "nothing was sent".** When the request went out and the TV's answer
  never came (a timeout, a dropped connection), `remote_type`,
  `remote_press` and `remote_app` used to say nothing happened and suggest
  repeating the call, which could type the text or press the key twice.
  They now say it may have gone through and to check the TV first. This was
  true of LG TVs since 4.26.0.
- **A client that connects, sends and closes at once keeps its logs.** On a
  busy Mac, Beaver could handle such a connection's failure before the
  connection itself: the client showed up as "failed before the WebSocket
  handshake" and what it had sent was lost. Beaver now handles a
  connection's states in the order they arrive.
- **A TV app that reloads or crashes isn't reported as a TV that stopped
  answering.** When the app's page closed while Beaver was still reading
  its lines, or was torn down just as Beaver's keep-alive ping went out, the
  Log feed said "The TV stopped answering (asleep, or off the network?) —
  reconnecting". It now says the connection to the page was lost; only a
  ping with no answer in time means the TV went quiet.

## [4.27.0] - 2026-12-12

### Changed
- **Agents pick Beaver's tools over the app's own for the same job.** The
  app's X-Ray toolboxes also read logs, change storage and run commands.
  Beaver now tells agents which tool to use, right where they choose:
  - `toolboxes_list` marks each overlapping tool with Beaver's own and when
    the app's is the right one: `logs.tail` only for logs from before the
    app connected, `storage.set` for a value with spaces;
  - `tools_call` suggests Beaver's call next (`logs_query`, or
    `storage_snapshot` so the Storages tab sees a change);
  - `storage_set`, refusing a value with spaces, shows the exact
    `tools_call(storage.set …)` that sends it;
  - the MCP instructions state the rule.

## [4.26.1] - 2026-12-12

No user-facing changes.

## [4.26.0] - 2026-12-12

### Added
- **A TV remote for LG TVs.** While the Log feed shows a live LG webOS app, a
  strip above the Player block drives the TV like its remote: arrows, OK,
  Back, Home, rewind/play/pause/fast forward, a text field that types into
  the TV's on-screen keyboard (with its Enter), and a camera that copies a
  screenshot of the screen. Pair once with **Pair…** and accept the prompt
  on the TV; the key stays in the Keychain. Click the strip's "TV" label to
  use the Mac's arrows, Return (OK) and Esc (Back). View → **TV Remote**
  hides it. Agents get six tools: `remote_status`, `remote_pair`,
  `remote_press` (with the logs the keys caused), `remote_type` (the text
  never shows up in results or the Agent panel), `remote_app` (launch or
  close an app) and `remote_screenshot`, plus a `remote` recipe in
  `beaver_guide`. `remote_status` says why a TV doesn't answer (`problem`,
  e.g. macOS keeping Beaver off the local network), and `beaver_status`
  shows each device's `host`, the address it connects from.

## [4.25.1] - 2026-12-12

### Fixed
- **A stopped agent no longer leaves its call running.** When an agent's
  client disconnects mid-call (the agent was stopped, its request timed out),
  Beaver cancels that call within a second instead of running it to the end:
  `logs_wait` and `commands_send` stop waiting, `storage_snapshot` stops
  waiting for the app, and a toolbox call still waiting its turn is never sent
  to the app. The Agent panel lists the call as "Cancelled: the client
  disconnected before … finished." Watches keep running.

## [4.25.0] - 2026-12-12

### Added
- **Search finds values in an event's context.** With `{}` on, Filter and
  Exclude also search the context payload (where X-Ray puts ids such as
  `payment_session_id`). New in the query syntax: `ctx:payment_session_id=<id>`
  matches that key of the context, `ctx:text` anywhere in it — both with `{}`
  off too. Agents: the same in `filter.search` and `searchPayloads`, and
  `logs_query` with `includeData` now shows each row's context.

## [4.24.0] - 2026-10-30

### Added
- **Player controls in the Log feed.** While the viewed app plays a video, a
  Player block at the bottom of the right-hand pane pauses and plays it,
  jumps ±10 s (⌥⌘P, ⌥⌘←, ⌥⌘→) and seeks by dragging the bar (VOD), and plays
  the next item when there is one (⌥⌘N, as the Play Next overlay does). Under it: what plays and on which
  player (Brightcove, the default player and its web engine…), position, and
  badges for paused/buffering/ad, VOD/live/live with DVR, DRM and mute; ad
  breaks show as ticks on the bar, and the last playback error as a line.
  Needs QuickBrick v16.0.0-rc.108 or later (its `player` toolbox); the
  player name, Next and the fuller state need v16.0.0-rc.122 or later (v15:
  the first release after 15.1.21), on phones,
  Apple TV, Android TV and web TVs connected through X-Ray. Agents get a
  `player` recipe in `beaver_guide`.

## [4.23.0] - 2026-10-15

### Changed
- **The Subsystem and Category menus list values alphabetically.** They were
  ordered by event count, so a value moved around as logs came in. The
  `logs_facets` MCP tool still lists the busiest first.

## [4.22.6] - 2026-10-15

### Fixed
- **Scrolling up in a busy Log feed or Network tab stays put.** While logs
  streamed in, a slow scroll up jumped back to the newest row. Any scroll up
  now stops following the tail; scrolling back to the bottom resumes it.

## [4.22.5] - 2026-10-06

### Fixed
- **The Subsystem and Category menus show every value on the first open.**
  The first time you opened one in a session it was one row tall, and you had
  to close it and open it again to see the list.

## [4.22.4] - 2026-10-05

### Fixed
- **A quick reconnect no longer splits one app run into two sessions.** When
  an app reconnected while its old socket still looked open to Beaver (a
  Wi-Fi blip, background and foreground), the logs went to a second session,
  and with more reconnects they alternated between the two. Beaver now
  carries on in the session the app already has and closes the old
  connection. Apps that send no device id are matched too, by their launch
  id alone.
- **Reconnecting the device you're viewing keeps your view.** The Log feed no
  longer reloads twice, your filter is no longer replaced by the Default
  saved filter, and Clear, the selection, Network and Storage stay as they
  were.
- **Deleting sessions while devices stream no longer loses other devices'
  logs.** Delete all (or deleting a session just after it ended) could drop
  a batch of every connected device's events with "Couldn't save N events".
  A session's last events are also stored before it ends.
- A session left open by a quit or crash no longer ends before it started
  when the device's clock is behind the Mac's (which could have it deleted
  as old at once).
- A device that disconnected just as its session was deleted no longer
  leaves an empty "Ended" session behind.

## [4.22.3] - 2026-10-05

### Fixed
- **Several devices and reconnects: agents reach the right app.** Since a
  reconnect continues an app launch's session (4.21.0), the newest session is
  no longer the one with the highest number; Beaver now picks the most
  recently active one wherever it has to choose. Fixes for agents:
  - a wait without `sessionId` no longer jumps to the short-lived session a
    reconnect opens, and no longer reports a deleted session and a
    disconnect when the app came back into its own session;
  - a wait on a given `sessionId` gives the device 3 s to come back into it
    before it says `sessionEnded`;
  - a following watch counts only its own device's later sessions, so
    `watch_status` and the notification agree (also for apps that name
    themselves only after their first logs); another device connecting
    doesn't add to it;
  - without `sessionId`, reads and waits use the default device's session
    when one is set (where commands without `deviceId` go; while it restarts,
    its latest session, followed into the new one), and `logs_wait`'s
    and `commands_list`'s Next suggestions keep the `sessionId`;
  - `commands_send` to an app whose connection just went away says "Not sent"
    instead of "Sent"; `storage_set` / `storage_delete` report `notSent`;
  - device tools say "Beaver can't accept devices: …" instead of "No device
    is connected" when Beaver's WebSocket server is stopped or failed;
  - a default device set for an app without a device id ends when it
    disconnects, instead of failing every later call;
  - a command to one app no longer stops watching another app's command for
    a drop; a device back in the same session is journaled as back, not "not
    back after 30 s";
  - texts no longer promise that a restart gives a new session: an in-app
    reload (iOS `app.restart`, a React Native JS reload) stays in the same
    session, only a process restart doesn't.
- **Toolboxes load again after a reconnect.** The Sessions details showed a
  spinner forever when the session went live again; Reload and Retry now
  belong to the session they were pressed for.
- **Deleting a session that came back live is refused.** If the app
  reconnects into the session while the Delete dialog is open, Beaver says so
  instead of deleting the live session; `sessions_delete` checks the same.

## [4.22.2] - 2026-10-05

### Fixed
- **A device that can't connect says why.** One phone's half-open connection
  no longer turns the whole server red ("Server error") or makes Connect a TV
  refuse; a real listener failure (port 9080 taken by another Beaver, the old
  Logger app or zapp-support's local server) now shows in the toolbar pill as
  red **Not listening**, with the reason in its tooltip and menu, even while
  devices are connected. A device leaving no longer hides it.
- **Beaver no longer goes deaf when it can't open its port at launch.** It
  retries by itself, as it already did when the port was lost later.
- **The empty screen helps you connect.** It shows the `ws://` address(es),
  the last connection that went wrong (sent nothing for 15 s, never finished
  the WebSocket handshake, failed with an error) and what usually blocks a
  device: another Wi-Fi, the macOS firewall, a VPN, client isolation.
- **Copy IP picks the right address.** The network macOS routes through comes
  first; VPN tunnels, bridges, AirDrop links, interfaces that are down and
  self-assigned 169.254.x addresses are skipped, and a link-local IPv6 is never
  offered. With no usable address it says so instead of copying
  `ws://localhost:9080`.
- **Dead and stuck connections go away.** A device that stops acknowledging
  data is dropped after 20 s (TCP keepalive waits while data is unacknowledged),
  and a connection that never finishes the WebSocket upgrade is closed after
  10 s. Frames up to 64 MiB are accepted.
- **Stopping the server ends the connected devices' sessions.**
- **Agents:** `beaver_status` leads with "Beaver can't accept devices: …" and
  a step that fixes it when the listener is down, lists every address
  (`webSocket.deviceURLs`) and the recent connections that never became a
  device (`webSocket.connectionProblems`, also in its summary when nothing is
  connected). Connection errors go to the macOS log (subsystem
  `com.applicaster.LoggerNext`, category `WSServer`) instead of nowhere.

## [4.22.1] - 2026-10-05

### Fixed
- **Connect a TV is more reliable.** A TV that goes to sleep or drops off
  the network is now noticed within about 15 seconds and picked up again
  when it wakes, instead of looking connected while nothing arrives.
  Reconnecting to the same page no longer repeats lines Beaver already
  has. "Connected" appears only once Beaver actually reads the TV, and
  Cancel while connecting really stops (no TV shows up afterwards).
  Connecting the same TV twice at once makes one device. A TV that's off
  now says "Can't reach the TV … Is it on?" rather than "no DevTools on
  that port", which is kept for a closed port; when Beaver itself can't
  take the TV, the message says why. With several pages open, the app's
  page is preferred over the TV's own (about:blank, chrome://).

## [4.22.0] - 2026-10-05

### Changed
- **Disconnect keeps the app away.** Disconnect (the device menu, the device
  details, Sessions, `devices_disconnect`) now closes the connection with
  close code 4000. An app whose X-Ray SDK supports close code 4000 stays
  disconnected until it returns to the foreground or is relaunched; before,
  it reconnected within a second, so Disconnect looked like it did nothing.
  Older SDKs may reconnect on their own. Beaver's other
  closes (a silent socket, restarting the server) don't use the code, so
  apps come back after them as before. Agents: `devices_disconnect`'s
  description and Next say so.

## [4.21.1] - 2026-10-02

### Fixed
- **The Sessions list counts events as they arrive.** The "N events" line of
  a live session stayed where it was until something else reloaded the list;
  it now follows the log, redrawn at most twice a second, and drops to 0 when
  the log is cleared.

## [4.21.0] - 2026-10-02

### Added
- **A reconnect of the same app launch continues its session.** The SDK now
  sends a launch id in its handshake (one per app process). When an app's
  socket drops and comes back (background and foreground, a network blip) and
  the id is the same, Beaver carries on in the session it left instead of
  opening a second one; a restart is still a new session. Needs an SDK that
  sends the id; older ones keep one session per connection. Agent-visible:
  after a reconnect `sessionChanged` isn't reported, the same session goes
  live again.

## [4.20.5] - 2026-10-02

No user-facing changes.

## [4.20.4] - 2026-10-02

### Fixed
- **No empty sessions from a silent connection.** An app in the background
  keeps retrying its socket every ~30 s; each attempt that sent nothing
  before it closed left an empty "Ended" session in the list. Such a
  session is now dropped when its connection closes. A connection that sent
  at least one frame keeps its session, even with no events.
- **A silent connection no longer pulls the view away.** A new device took
  the window the moment it connected; now it does so on its first frame, so
  a backgrounded app retrying its socket doesn't switch you off the past
  session you are reading.

## [4.20.3] - 2026-10-01

### Fixed
- **No more piles of empty live sessions.** A device whose connection said
  nothing at all after the handshake (an iPhone sink losing its ping/pong
  opens a new socket every ~30 s and never closes the old one) stayed a live
  session for good. Beaver now closes a connection that sends no frame, not
  even a ping, within 15 s. Agent-visible: `beaver_status` and
  `sessions_list` stop listing those ghosts.

## [4.20.2] - 2026-10-01

### Fixed
- **Commands reach zapp-xray-companion.** The companion app on a TV
  registers like a DevTools bridge, so Beaver treated it as logs-only and
  refused every command. Only a DevTools bridge (`platform: "tv-cdp"`) is
  logs-only now; the companion gets commands, `cmdlist` and storage like any
  device. Agent-visible: `commands_send` works for it.

## [4.20.1] - 2026-09-30

No user-facing changes.

## [4.20.0] - 2026-09-30

### Added
- **What the app was built with.** When an app with X-Ray's native sink
  connects, Beaver asks it for its `app.info` and its build's plugins
  (`build.plugins`), and keeps the answer with the session.
  - Info shows **Built into the app**. For version, build, SDK, QuickBrick
    and layout id the app's own answer wins; a storage value that differs
    shows under it in orange, e.g. "Build number (storage)", with a ⚠ line
    naming what differs.
  - **Plugins** lists each plugin's build version next to Zapp's current
    one. Plugins that differ come first, under a ⚠ line saying
    how many; their versions and status are orange. A plugin whose version differs is marked "rebuild to pick it up":
    plugin versions change only with a rebuild, while their configuration
    comes from Zapp at launch.
  - When the build's list isn't known, Plugins shows Zapp's list marked
    **build not confirmed**, with the reason: an older X-Ray, an app built
    with an older QuickBrick CLI, or an app that wasn't connected with the
    native sink.
  - Agents get the same in `app_info`: `buildPlugins`, `pluginsConfirmed`
    and `build`.

## [4.19.0] - 2026-09-29

### Added
- **Info → Config files** lists every file the app loads at launch, not just
  three: remote configurations, plugin configurations, layout, cell styles,
  presets mapping and pipes endpoints (and the tablet variants when the Zapp
  CMS names them) — found without a Zapp token too, through the app's
  storage and `remote_configurations.json`. The URLs the app itself keeps
  in storage (`applicaster.v2` → `layout_url`, `cell_styles_url`,
  `endpoints_url`, `styles_url`…) come first, and each row says which key.
- **Config files are saved with the session**: when a device connects,
  Beaver downloads them and keeps them with its session, so the session
  shows Zapp as it was then, not after the next publish. **Open** shows a
  file in your JSON viewer; an older or imported session can **Save with
  Session** (Zapp's current files). A file shared by several sessions is
  stored once. Agents: `app_config` reads a saved file by path
  (`general_settings.layout_id`, `screens.0.name`).
- **Info → Type mapping**: which screen opens each entry type (layout.json's
  `content_types`: `audio` → Audio Player). Info is laid out anew: app
  identity, device, user agent and advertising on the left, so every id is
  together; screens, type mapping, plugins, cell styles and config files on
  the right. Ids in the tables have a copy button on hover. Agents get the
  type mapping in `app_info`.
- **Info shows more of the app**:
  - **Navigation**: each menu and tab item and the screen it opens.
  - **Data sources**: the feeds the app requests and the storage keys each
    one sends.
  - **Sign-in**: whether those keys, such as the login token, are stored.
    It shows only "stored" or "not in storage", never a value, and checks
    the keychain too.
  - **Languages**, and the app's strings file for the device's language,
    saved with the other config files.
  - The app's **icon** in the header.
  - More from the app's storage: its URL scheme, sessions of this version
    and in total, country code, region, currency and right-to-left.
  - Agents get all of this in `app_info`.

### Fixed
- **Info shows the versions the app runs, not Zapp's latest build.** With a
  Zapp token, Info showed the CMS's build parameters over the app's own:
  they describe the Zapp version's newest build (70), not the one on the
  device (66). Info now reads the app's storage only.

### Removed
- **The Zapp token** (Settings → Zapp): the app's storage already names its
  versions and config files. A token saved by an older Beaver is removed
  from the keychain at launch.

## [4.18.0] - 2026-09-29

### Added
- **Issues**: a new sidebar tab under Log feed lists the session's errors
  and warnings grouped by what they say — `Token refresh failed: <n>` ×41 —
  with the level, count, first and last time and a small timeline, like
  Sentry but local. Numbers, ids and times are ignored when grouping, the
  same way Compare does. Sort by newest, most frequent or errors first;
  switch to errors only. Click one to see exactly its events in the Log
  feed, the first one selected; right-click to copy it or **Ignore** it as
  known noise — it stays hidden in every session of that app (**Show
  ignored** brings it back). While a device is connected new issues appear
  at the top, briefly highlighted. The sidebar badge counts error issues,
  the Log feed's filter bar has a ⚠ chip that opens the tab, and Sessions
  shows each session's issue count and top three. Agents: `issues_list`
  and `issues_ignore`, and a `pattern` key in every log filter.

## [4.17.0] - 2026-09-29

### Added
- **Connect a TV…**: read a smart TV app's logs (Vizio, Vidaa, other TVs
  with remote debugging on) from Beaver itself — no Node, no zapp-support
  checkout. Open it from the Connected pill's menu, the "waiting for a
  device" screen, or the Beaver menu; type the TV's IP address and DevTools
  port (Vizio 9555, Vidaa 9226, others usually 9222) and an optional name.
  The TV shows up like a phone that only sends logs: console lines,
  exceptions and log entries, with the TV's own timestamps. Connection
  problems say what to check (wrong address, no DevTools on that port, a
  DevTools window already attached). The last five TVs are one click away.
  Disconnect stops reading it. Agents: `devices_connect_tv`.

### Fixed
- The command bar is off while a TV (through the TV bridge) is viewed and
  says why: the TV sends logs only, so a typed command used to be dropped
  without a word.

## [4.16.0] - 2026-09-29

### Changed
- The device badge's popover no longer lists the app's toolboxes: they're
  in Sessions → the session's details. **Toolboxes in Sessions** in the
  popover takes you there.

### Added
- **Settings window**: Beaver → **Settings…** (⌘,), or the **gear** at the
  bottom of the sidebar. **General**: how long sessions are kept and their
  size on disk. **Agents**: Agent Access (MCP) on or off, its **port** (type
  one and Apply — no more `defaults write`), Copy MCP Setup Command, and
  agent notifications. **Zapp**: whether a Zapp token is set, Save/Replace,
  Remove, and **Test**, which asks Zapp whether it accepts the token.
  **About**: version, What's New and Check for Updates. The Info tab's
  **Set Zapp Token…** opens the Zapp tab.
- Settings → General → **Delete All Sessions…** (asks first) removes every session, as Sessions → Delete all sessions… does. Text in Settings and What's New can be selected and copied.
- **What's New**: the first launch of a new version shows what changed
  since the version you ran before. Beaver → **What's New…** and Settings →
  About show every release back to 1.0, any time.

### Changed
- The settings left the Beaver menu for the Settings window: Delete
  Sessions Older Than, Agent Access (MCP), Zapp Access Token… and Agent
  Notifications. The menu keeps its actions: Check for Updates, What's
  New…, Copy WebSocket Address and Copy MCP Setup Command.

## [4.15.0] - 2026-09-29

### Added
- **Smart TVs (Vizio, Vidaa, …) show up in Beaver like a phone.** Run
  zapp-support's TV bridge against Beaver:
  `node scripts/tv-bridge.mjs <tv-ip>:<devtools-port> --server ws://127.0.0.1:9080 --name "Living room Vizio"`.
  The TV's console lines and exceptions arrive under subsystem `tv-cdp`; the
  device is named after `--name` (else the app's page title), shows as
  "TV (DevTools)", and is followed across bridge reconnects. It only sends
  logs: Beaver asks it for no commands or storage, the device popover says
  it has no toolboxes, and agents' commands, storage changes and toolboxes
  are refused for it (`beaver_status` shows `platform: "tv-cdp"`).
- Log lines with the browser console's levels `warn` and `log` are read as
  warning and info instead of being rejected.

## [4.14.2] - 2026-09-29

### Fixed
- Text in Beaver's panels can be selected and copied: Info, Storages,
  Network (and its expanded sheet), the event detail pane, Sessions
  details, the Scheme Generator, the compare sheet, the Agent panel, the
  device popover and the storage Changes and value popovers. Rows of the
  Log feed, Network and Sessions lists still select on click and copy with
  ⌘C; rows that expand on click (storage keys, JSON trees) keep doing so.
  Info values copy with a button that shows on hover.

## [4.14.1] - 2026-09-29

### Added
- Network: the request detail shows the SDK's **Request ID** (with a copy
  button), to find the request in the app's own logs. Agents:
  `network_get` returns it as `requestId`.

## [4.14.0] - 2026-09-29

### Added
- **The Log feed's Filter field understands the web logger's query
  syntax**, so one query works in Beaver and zapp-support:
  `level:error sub:*auth* -heartbeat`. Words must all match; `OR` joins
  alternatives, `-word` excludes, `"a phrase"`, `/regex/`, and `level:`
  (exactly that level), `sub:`, `cat:` (`*` globs), `msg:` search one
  field. The **?** in the field lists the syntax; an unclosed quote or a
  broken regex outlines the field in red. With `.*` on, the whole text is
  still one regular expression. Several words now match wherever they are
  in the row (before, only side by side): quote them for the old
  behaviour. Agents: `filter.search` in `logs_query`, `logs_facets`,
  `ui_show` and the other filter tools takes the same syntax
  (`beaver_guide(topic: "query")`).

## [4.13.0] - 2026-09-29

### Changed
- Compare also compares **storage** (each layer's latest snapshot, key by key, with the fields inside JSON values) and **App Info** (versions, Zapp ids, device, plugin versions), in the sheet and in `sessions_compare` (default: all four sections).
- Compare works only on sessions of the same app (same bundle id, else app name); the menus offer only those, and `sessions_compare` says why it refuses two different apps.

### Fixed
- The Agent button's count no longer hides under the window's rounded
  corner.
- The Info tab uses the window's width: app and device side by side when
  there's room.

## [4.12.0] - 2026-09-29

### Added
- **Sessions: click a session to see its details** on the right — times,
  status, the device and device id, **Disconnect** (red), **Default for
  agents** (ⓘ explains it) and the app's toolboxes, which open with a short
  animation. **Open**, a double-click or Return opens it in the Log feed;
  a click no longer does.

## [4.11.0] - 2026-09-28

### Added
- **Info tab**: App & Device Info for the viewed session, as in zapp-support — app, SDK and QuickBrick versions, Zapp ids, the layout's screens, cell styles and plugins (from the app's config files on Zapp's bucket), the device, language, country and advertising id. Every value says where it came from; click to copy. **Copy Fingerprint** now also gives the device id, bundle id, session and time. App menu → **Zapp Access Token…** adds the Zapp CMS's build parameters (your own token, kept in the keychain). Agents: `app_info`, `ui_show(tab: "info")`.

### Fixed
- Sessions left open by quitting Beaver (or a crash) while a device was
  connected no longer stay "Live" for ever: they end at their last event
  when Beaver starts.
- The row separator under a live session in Sessions runs the full width
  again.

## [4.10.1] - 2026-09-28

### Fixed
- **Events a device sends just before it disconnects are no longer lost.**
  When the connection closed, Beaver could stop reading while the last
  few frames were still waiting, or show them after the session ended.
  It now reads every frame that arrived, then ends the session.

## [4.10.0] - 2026-09-28

### Added
- **Compare two sessions** — "it works on 4.5, not on 4.6", "works on
  device A, not on B". Sessions → right-click a session → **Compare with**
  → pick the other. A sheet lists log lines only in one of them (numbers,
  ids, times and URL query values don't count, so `Loaded 42 items in
  118ms` matches `Loaded 7 items in 95ms`), warnings and errors per
  subsystem A vs B, requests only in one (ids in the path don't count),
  and requests whose status class or median duration changed. Click a
  line to open that event or request. Storage and App Info comparisons
  come later. Agents: new tool `sessions_compare(a, b, sections?)`.

## [4.9.0] - 2026-09-28

### Added
- **Storage changes.** Storages → **Changes** compares the layer on screen
  with an earlier snapshot of the session (pick its time): keys added,
  removed and changed with old → new, and for a JSON value the fields that
  changed inside it. Works on past and imported sessions; an imported one
  usually has a single snapshot, so there is nothing to compare. Agents:
  new tool `storage_diff` (earliest → latest by default; `since`,
  `beforeEventId`, or `fromId` / `toId`), and a `storage-changes` recipe —
  "what changed in storage after login".

## [4.8.0] - 2026-09-28

### Added
- **Old sessions are deleted automatically.** Beaver menu → **Delete
  Sessions Older Than** 7 / 30 / 90 Days / Never (default 30 days); the
  menu also shows how much disk the sessions use. Checked a few seconds
  after launch and then daily; a toast says how many went and the space
  freed. Never deleted: a connected device's session, imported sessions,
  and any session with a bookmarked event or request. The first launch
  with this only announces it (with **Keep All** to switch to Never);
  deleting starts a day later, or at once when you pick a period in the
  menu. `beaver_status` reports the setting
  (`retentionDays`) and the store's size (`storeBytes`).
- **Find in the event detail pane:** ⌥⌘F (or the magnifier next to the
  level) opens a find bar over the selected event. It matches the message
  and the keys and values of DATA and CONTEXT, highlights every hit, shows
  "n of N", and Return / ⇧Return step through them, opening collapsed rows
  and "Show more" pages to scroll each one into view. `.*` for regex, Esc
  closes. ⌘F still filters the feed.

## [4.7.0] - 2026-09-28

### Added
- **⌘1…⌘9 apply your saved filters** — the 1st…9th in the ★ popover,
  which shows each one's shortcut. From another tab, they switch to the
  Log feed.
- **A default saved filter.** Click the pin next to a saved filter in the
  ★ popover: Beaver starts from it at launch and whenever a device
  connects, instead of the last filter used. Agents: `filters_list` shows
  the default and the shortcuts; `filters_save(name:, default: true)`
  sets it.

## [4.6.0] - 2026-09-28

### Added
- Drop a session file (`.json`) or HAR anywhere on the window to import
  it, the same as Import. A file Beaver can't open now says so instead of
  doing nothing.
- The command bar remembers sent commands across launches (↑/↓, the
  newest 50).
- The Log feed shows a banner with Retry when it can't read the session,
  instead of silently showing stale rows.

### Changed
- The reply to the `cmdlist` Beaver sends on connect no longer shows up in
  the Log feed; a `cmdlist` you or an agent send still does.

## [4.5.2] - 2026-09-28

### Fixed
- A toolbox request stuck behind a slow one gives up after its own timeout
  and says the app is busy (nothing ran), instead of waiting indefinitely.
- Agents: `tools_call` on a restart, kill or launch tool watches for the app
  dropping only once the call is sent, and stops watching when the app
  answers with an error, so a later unrelated drop isn't pinned on it.

## [4.5.1] - 2026-09-28

### Changed
- Agents: `tools_call(deviceId: "beaver")` returns Beaver's result under
  `structuredContent`; on an app, `tools_call` returns `structuredContent`
  when the app sent one and `text` otherwise.

### Fixed
- Agents: `tools_call` is marked destructive, so clients that honor
  destructiveHint ask you to confirm, since an app tool can delete data or
  restart the app. Restart, kill, launch and
  execute tools are marked destructive in the Agent panel, also when the app
  drops before answering, and the panel notes the drop.
- Agents: device tools name the app a call went to (and "default" when the
  default device picked it), and their suggested `logs_wait` reads that
  app's session, not the newest one. `devices_disconnect` needs `deviceId`
  whenever several apps are connected, default or not.
- Agents: `tools_call` counts images and other non-text items instead of
  dropping them, and doesn't repeat the app's answer three times;
  `deviceId: "Beaver"` works in any case; `beaver_status` marks one default
  device; a toolbox without a read tool no longer suggests a mutating one.
- Toolbox loading retries after a native app that was merely slow to answer
  once — it no longer gets stuck saying the app doesn't support MCP until it
  reconnects.
- Requests to a connected app's toolboxes go one at a time, so a slow tool
  call no longer makes an unrelated request to the same app time out.
- Agents: a `tools_call` that never reached the app — it didn't answer
  `initialize`, or disconnected while the call waited its turn — says
  nothing ran and gives the same call to try again, instead of "it may
  still have run". The device popover says why too.
- The toolbar badge and device popover show the app's real device model,
  platform and OS once quick-brick-xray's own storage harvest arrives,
  instead of sticking with whatever the handshake alone reported.
- Device popover: a Retry button when an app doesn't answer MCP,
  accessibility labels on the icon-only buttons and the live/connected
  indicator, and long app- or device-supplied text now wraps within a limit
  instead of overflowing the popover.
- Only the one live session a shared device id resolves to is marked
  "default for agents" — not every session that happens to share it. On
  that device's other sessions the toggle is disabled and says why.
- PROTOCOL.md, the design plan and DECISIONS.md corrected against the real
  SDK behavior found in the bug hunt (frame encoding, Android's handshake
  order and lack of reconnect, and more).

## [4.5.0] - 2026-09-28

### Added
- **Updates install themselves.** Beaver checks for a new version on every
  launch and downloads it in the background. When it's ready, choose
  **Restart Now** or **Later**; Later installs it when you quit Beaver.
- Scheme Generator: under the template picker, a line says what a link of
  that template does in the app. Agents get the same text: `scheme_build`
  lists it for every template and returns it as `does`.

## [4.4.2] - 2026-09-28

### Fixed
- A device whose app closes its socket is disconnected at once. Before, if
  the socket closed cleanly (no reset), Beaver never noticed, and the
  device and its session stayed live until you disconnected it by hand.

## [4.4.1] - 2026-09-28

No user-facing changes.

## [4.4.0] - 2026-09-28

### Added
- Click the device badge on the left of the toolbar: the app's name, bundle id,
  device and device id, a Disconnect button, "Default for agents", and the
  app's toolboxes with each tool's arguments (apps built with quick-brick-xray's
  native WebSocket sink).
- Agents: `toolboxes_list` and `tools_call` reach a connected app's toolboxes
  (and Beaver's own tools as `deviceId: "beaver"`, its destructive tools left
  out — call those directly instead); `devices_set_default` picks the app
  device tools use when `deviceId` is omitted — it follows the app across
  restarts. `beaver_status.devices` gains `default`, `uid`, `appPackage`.
  An app tool that deletes, removes, clears, kills or resets shows the
  destructive toast in the Agent panel.
- The Agent panel's "What an agent can do" covers several connected apps,
  the default app and each app's toolboxes.

### Changed
- An app that restarts is recognised by its device id, so two identical builds
  on two simulators are no longer confused.

## [4.3.0] - 2026-09-28

### Added
- **Scheme Generator.** A new "Tools" section in the sidebar builds deep
  links into a Zapp app: open a screen or a feed entry, present a feed, a
  web page or another layout, X-Ray (open the logger, connect the device
  to this Beaver, a remote assistance PIN, share or export logs, logger
  settings), reset the device ID, external account, or any plugin host —
  with extra parameters, Copy and a QR code to scan with the device. The
  app's own scheme comes from the active session's storage.
- Agents: new tool `scheme_build` builds the same links — with the
  connected app's own scheme, read from its storage, unless given — fills the Scheme
  Generator form on screen (`show: true`, in the background), copies it to
  the clipboard (`copy: true`) and saves a QR code (`qrFile`).
  `ui_show(tab: "schemes")` opens the tab and `ui_state` returns the form
  and its URL.

## [4.2.0] - 2026-09-28

### Added
- Several devices can be connected at once. Click the Connected pill in
  the middle of the toolbar to switch between them or open a recent
  session. A device that connects doesn't take the window while you're
  looking at another live one.
- **Disconnect** a device: the red Disconnect button on a live session in
  Sessions, or Disconnect in the Connected pill's menu. An app that
  reconnects on its own comes back in a new session.
- Agents: `beaver_status` lists every connected device; with more than one,
  `commands_send`, `commands_list` and storage changes take `deviceId`.
  New tool `devices_disconnect`. A device's id is now its live session id
  (`"12"`); `deviceId: "current"` still works while one device is
  connected.

## [4.1.2] - 2026-09-25

### Fixed
- A device that connects is shown at once, even if a past or imported
  session was open — before, you had to pick it in Sessions by hand.

## [4.1.1] - 2026-09-25

### Fixed
- Double-clicking empty space in the toolbar zooms the window again —
  before, only the strip above the sidebar did.

## [4.1.0] - 2026-09-24

### Added

## [4.0.1] - 2026-09-24

### Changed
- **Release notes in order.** The changes of 2.0.2, 3.0.0 and 4.0.0 are
  now listed under their own versions. 3.0.0 and 4.0.0 continue Agent
  Access (2.0.0); nothing in them breaks what 2.0.0 does — the major
  versions came from how they were merged, not from the changes.

## [4.0.0] - 2026-09-24

### Added
- **Agent Access: the agent can point Beaver at something.** Asked to show
  the failed requests or the auth errors, it switches the tab, session,
  filters, storage layer and selected row while Beaver stays in the
  background. Beaver comes forward only when the agent passes
  `reveal: true`, which agents are told to do only when you ask to see it.
  In the **Agent** panel, a call that touched a session, event or request
  links to it — click to open it.

## [3.0.0] - 2026-09-24

### Added
- **Agent panel: what an agent can do.** The ⓘ button in the Agent
  panel's toolbar opens a tour of Beaver's MCP capabilities — logs,
  network, storage, commands, watches, sessions, bookmarks and filters —
  each with a prompt to copy. **Hide reads** moved to the end of the
  panel's toolbar and its tooltip explains what a read is.
- **Agent Access: agents can act, not just read.** Through Beaver's MCP
  server an agent can send commands to the app (and collect the logs they
  cause, following the app across a restart), set and delete storage keys
  with the same check the Storages tab does, import, export and delete
  session files, clear the Log feed, bookmark, save and delete filters,
  and watch for matching logs for minutes or hours. It tells you what it
  found with notes in the Agent panel whose links open the event, request
  or session. Deletions and notes that need you show a toast; those notes
  also raise a macOS notification when Beaver is in the background, and a
  Dock badge. The Agent panel and the app menu (**Agent Notifications**)
  say where to turn notifications on, and the panel can mute them.

## [2.0.2] - 2026-09-24

### Fixed
- **Events sent right after a device connects are no longer lost.** What
  the SDK sent the moment it connected (for example, events it buffered
  while disconnected) could arrive before Beaver had opened the live
  session and was silently dropped. The session now always exists
  before the first event is stored.

## [2.0.1] - 2026-09-24

### Fixed
- **No more "decode failed: notJSON" every 20 seconds.** The SDK's keepalive
  ping reached the decoder as if it were a log frame and showed up as a
  `loggernext.protocol` warning in the feed. Beaver now answers pings and
  ignores control frames.

## [2.0.0] - 2026-09-24

### Added
- **Agent Access (MCP).** An AI agent on this Mac (Claude Code, Cursor,
  Codex) can read what Beaver collected — sessions, logs, network requests,
  storage, the app's commands — through an MCP server on
  `127.0.0.1:9081`. App menu → **Copy MCP Setup Command** connects Claude
  Code in one line, installed for every project (`--scope user`); **Agent
  Access (MCP)** turns it off. The new **Agent** toolbar button lists
  everything an agent did, with a badge for what you haven't seen, and
  **Connect agent** shows how to hook up Claude Code, Cursor or any other
  MCP client — Claude Code, Cursor, Perplexity (also in the README).
- **Log feed: the filter survives reconnects and relaunches**, and
  changing it keeps the selected row when it still matches.
  Right-click → **Show in Context** clears the filter and lands on the
  row.
- **Log feed: multi-select and ⌘C.** Selected rows copy as
  `HH:mm:ss.SSS [LEVEL] subsystem/category: message` lines. The detail
  pane has **Copy data** / **Copy context**.
- **Log feed keyboard:** ⌘F focuses Search & highlight, ⌘G / ⇧⌘G step
  through matches, `e` / `⇧E` jump to the next / previous error.
- **Log feed: Time column shows its time zone**, plus an optional
  **Δ** column (right-click the header): the time since the previous
  row, or since the selected row when one is selected.
- **Log feed: "⏎ N lines" badge** on rows whose message is cut off.
- **Log feed: search event data.** The `{}` chip on Filter / Exclude
  also matches each event's JSON payload. It's off by default, since
  it's slower on big sessions, and saved filters keep it.
- **Import opens zapp-support files.** Its log export (any level
  spelling — `WARN`, `err`, `fatal`, `trace`, `"2"`…) and its storage
  export now open like Beaver's own. A line with an unknown level opens
  as info with the original kept in context as `originalLevel`, instead
  of being silently dropped. zapp-support HAR files already opened in
  Network. Every Beaver file opens exactly as before.
- **Import never drops a line for a missing field.** A line without a
  subsystem opens as "Unknown", without a message shows the whole line, and
  without a timestamp gets the import time — the same as zapp-support.
- **Storages: edit and copy-key on every key row.** Hover a key for
  **copy key / copy value / edit / delete**; edit reuses the Add-key
  sheet with the key locked. Namespace rows show **＋ / copy** right
  next to the name, and Add key is now a green **＋** tile beside the
  Session / Local / Keychain tabs.
- **Storages: changed values flash.** After a Reload or auto-refresh,
  keys that appeared or changed get a brief yellow highlight (a
  collapsed namespace flashes on their behalf).
- **Storages: spaces are caught before sending.** The device splits
  commands on spaces, so a space in the key, namespace or value blocks
  Save, and the warning says what the device would do instead ("it
  would store `a` in a namespace named `b`"). JSON values are sent
  compact; a JSON string containing a space still blocks, explained.
- **Storages: edits are checked.** After a save or delete Beaver reads
  the key back from the next snapshot and says **Applied** (with
  **Undo**) or **Device didn't apply this — see the log**. Keychain
  writes ask first. Edit / delete hide for a layer whose command the
  device doesn't list in `cmdlist`.
- **Storages: multi-line value editor.** Stored JSON opens
  pretty-printed and must parse before Save; smart quotes stay off.
- **Storages: search shows matches per layer.** Each tab shows its
  match count; clicking it jumps to that layer's first match.
- **Storages: ⌘F** focuses search, **⌘R** reloads, and a row's
  right-click menu has **Edit… / Delete…**.
- **Storages: "as of" time and a Disconnected — cached strip** show
  how old the storage on screen is.
- **Storages: Export storage only**, with **Redact Keychain values**
  on by default. The file uses zapp-support's
  `{storageType: {namespace: {key: value}}}` shape and opens in Beaver.
- **Storages: the full-value popover has the row's buttons** — copy key,
  copy value, edit, delete — plus **copy decoded value** (pretty-printed
  JSON / decoded text) for JSON-string, Base64 and JWT values.
- **Storages: edit and delete fields inside a JSON value.** Expand a
  value stored as JSON text (e.g. `player-storage` →
  `{"volume":0.8}`) and hover a field for **edit / delete**. The SDK
  can only replace a whole key, so Beaver rewrites the JSON with that
  one change and sends it back; the sheet previews the full command.
  Base64 and JWT values stay read-only (re-encoding / a broken
  signature). Row buttons on top-level keys now appear on hover, like
  inner rows.
- **Storages: layer tabs show an icon** (clock / database / lock), the
  name in sentence case and a namespace count with a tooltip; empty
  layers are dimmed.

### Fixed
- **Log feed: live streaming no longer refetches the session.** Each
  append fetches only the new rows and merges them in place, including
  events that arrive late with an earlier timestamp. On a 100k-event
  session an append drops from ~150 ms to under a millisecond. Past
  the 1M-row cap the feed now keeps the newest rows, not the oldest.
- **Log feed: `%` and `_` in Filter / Exclude are literal**, regex
  terms ignore case like plain ones, and an invalid regex outlines its
  pill in red instead of silently showing no rows.
- **A failed write shows an error toast** instead of dropping events
  silently.
- **Storages: unchanged snapshots no longer pile up.** Auto-refresh
  stored a full copy of every layer every 2 s; an unchanged report now
  only updates its time.
- **Storages: overlapping reloads could show stale values** and flash
  rows that hadn't changed. A reload that has been overtaken is dropped.
- **Storages: the delete dialog** no longer mentions other devices.
- **Storages: the list could stop updating.** After a new snapshot
  arrived the key list could keep showing old values until the tab was
  reopened. It now refreshes as soon as the device reports new storage.
- **JSON `0` and `1` showed as `false` / `true`** in every tree (storage,
  log detail). They are numbers again; only real booleans read as such.
- **Storages: keys stored without a namespace** (the SDK reports them
  as `{"player-storage": {"undefined": …}}`) now show as a plain key,
  and edit / delete target the key itself instead of `undefined`.

### Changed
- **Log feed follows the tail by being at the bottom (D3).** Scroll up
  and it stops; a floating **N new ↓** pill counts what arrived and
  takes you back. The Auto-scroll toggle is gone.
- **Log detail pane:** the message is a monospaced, scrollable block,
  and very large payloads show 200 entries per level with
  **Show more**.
- **Storages tab restructured (D30 + D31).** Session / Local /
  Keychain are back as **tabs at the top** (one layer visible at a
  time). Inside each tab, every **namespace** (`applicaster.v2`,
  `continue-watching`, etc.) is an **expandable row** — click the
  chevron (or anywhere on the row) to reveal its inner
  `key: value` pairs inline. Per-row icons:
  namespace rows have **copy-all-as-JSON / add-key-inside**
  (no delete — the SDK can't wipe a whole namespace in one call);
  scalar top-level and inner key rows have **copy-value / trash**.
  The right-side detail pane is gone — everything's visible inline,
  and deeply nested values can be inspected via copy-as-JSON.
- **Tab switches preserve per-screen state (D32).** Log feed and
  Storages no longer lose filter / sort / exclude / selected
  layer / expanded namespaces / search term when you jump
  between tabs. State only resets when the *session* changes,
  which is the expected reset point.
- **Storages tab redesigned with better information density
  (D37).** Inner rows use a larger monospaced font with more
  breathing room. Every other row picks up a zebra-stripe tint
  so long lists are easier to scan. A new hover-revealed
  expand button on long strings and container values opens a
  read-only popover with the full content monospaced and
  scrollable. Namespace tab chips are a little bigger so they
  read as proper navigation.
- **Add-key sheet now inherits the active layer.** The
  Session / Local / Keychain picker is gone — the sheet uses
  whichever tab you opened it from and shows the chosen layer
  as a small colour-coded chip in the title row. There's a new
  optional "Namespace" field if you want the new key to land
  inside a subscope (e.g., `applicaster.v2`); leave it empty to
  write at the layer's root.

### Removed
- The unused full-text index (`event_fts`) and its triggers — inserts
  and session deletes no longer pay for them (D40).
- **Inline edit on storage values.** Changing a value now means
  delete + add. The common case (flip a feature flag) is binary
  anyway; keeping edit would re-introduce a sheet for a flow that
  should be peek-and-poke.
- **Editing affordances on past sessions (D35).** Add / Reload /
  Auto-refresh / per-row add and delete now stay hidden when
  viewing any session other than the live one — those buttons
  would silently no-op because the device that recorded the past
  session is gone. Read-only (copy, expand, search, export) stay
  available so past sessions are still browsable.

### Added
- **Network tab.** A new tab lists every HTTP(S) request the SDK
  reports (`network` wire frames, PROTOCOL.md §4.3): method, host +
  path, status (colour-coded: green 2xx, orange 4xx, red 5xx/
  failed), and duration. Select a row to see request/response
  headers and the body rendered as a JSON tree. Filter by search
  text, method, status class, or host (include/exclude); the filter
  bar mirrors the Log feed's. Rows persist per session and reopen
  with it; clearing the log feed clears the Network tab too. Sent
  today by iOS (quick-brick-xray ≥ #2676); Android support is in
  review ([Zapp-Frameworks#2869](https://github.com/applicaster/Zapp-Frameworks/pull/2869)).
  Each request also still appears once in the Log feed under
  `native_application/network_requests` — that's the SDK's existing
  behaviour and is unchanged (D39).
- **Session export/import now include network requests.** An
  exported file carries a top-level `"network"` array alongside
  `"events"` and `"storage"` whenever the session has any; importing
  a file replays those entries back into the new session, same as
  events and storage.
- **Device context in the toolbar.** A small chip on the leading
  edge of the toolbar shows the app name, version, device model,
  platform, and OS that recorded the active session. Pulled from
  the SDK's well-known `applicaster.v2` storage namespace.
  Right-click the chip → "Copy device fingerprint" copies the
  joined string for pasting into bug reports.
- **Device fingerprint persisted per session (D34).** A schema
  migration adds `app_name`, `app_version`, `device_model`,
  `platform`, and `os_version` columns to the `session` table.
  Captured automatically the first time `applicaster.v2` arrives,
  then surfaced on Session list rows so past sessions show
  "Miami Heat 11.0.1 · iPhone 15 Pro Max · iOS 26.4.2" instead of
  just a timestamp. Sessions recorded before this build stay
  blank — only future ones backfill.
- **Toast notifications (D33).** A small chip slides down from
  the top of the window after every copy / save / delete /
  bookmark / filter action and self-dismisses after 2 seconds.
  Confirms actions that used to be silent (especially copies to
  the clipboard).
- **"Show level and above" right-click action.** New entry in the
  log row context menu sets the minimum level to the row you
  clicked — right-click a Warning to instantly hide verbose /
  debug / info noise. A sibling "Reset level to Verbose" appears
  when a level filter is active.
- **One-click install URL (D36).** New landing page at
  `https://applicaster.github.io/Beaver/` with a Download button
  that always serves the newest signed + notarized build.
  Backed by a stable-named `Beaver.zip` asset on every Release.
- **Auto-load storage on connect.** When a device connects while
  the user is on the Storages tab, the first `storage.list` now
  fires automatically — no need to click Reload to see anything.

### Internal
- **Source tree renamed `LoggerNext` → `Beaver` (D38).** Xcode
  project, source folder, app entry struct, entitlements, target,
  scheme, SPM library, and the `release.sh` build output all
  switch to `Beaver`. The bundle identifier
  (`com.applicaster.LoggerNext`) and the on-disk Application
  Support path (`~/Library/Application Support/LoggerNext/`) stay
  put so existing installs keep their data and Sparkle in-place
  upgrades remain valid. Pure refactor — no user-visible change.

### Fixed
- **Bookmark popover showed empty after the first bookmark.**
  Race between the fire-and-forget write Task and the popover's
  read against `LogStore`. `MainWindow` now subscribes to
  `.bookmarksChanged` and keeps the snapshot continuously
  fresh, so the popover reflects current state regardless of
  scheduling order.
- **"Nothing to show" empty state was left-pinned on Storages.**
  Parent `LazyVStack(alignment: .leading)` was inheriting; the
  empty state now restores its native centered layout via
  `.frame(maxWidth: .infinity)`. The accompanying message also
  branches on session state — past sessions no longer promise a
  Reload that can't work.
- **Toolbar buttons had inconsistent widths.** All six action
  buttons are now pinned to 76pt so labels like "Jump To Time"
  no longer stretch past their neighbours.
- **Top control-bar heights now match across tabs.** The Log
  feed filter row and the Storages tab row are both pinned to
  48pt so the strip below the toolbar reads as one consistent
  shape regardless of which tab is active.
- **Sessions footer hugged the sidebar seam.** The 'N sessions'
  footer now uses `.bar` material and a wider leading inset so
  the sidebar's rounded corner no longer bleeds through.
- **Add / delete keys inside a namespace.** The "+" button on a
  namespace row opens the Add-key sheet with the parent
  pre-filled; the trash button on an inner row deletes just that
  one key. Both use the SDK's existing 3rd-arg subscope on
  `storage.<wireKey>.set/delete`, no protocol changes.
- **Storage edit / delete / add (D6).** The Storages detail pane now
  has Edit and Delete buttons for top-level keys, plus an "Add key"
  button in the top bar. Hits the SDK's existing
  `storage.<namespace>.set` / `storage.<namespace>.delete` console
  commands (already shipped — no SDK change needed). Auto-refreshes
  after each change so the table reflects the new state.
- **Jump to Time** toolbar button. Click → pick a target time → table
  scrolls to the event with the closest timestamp. Respects the active
  filter, so "what happened at 14:13:42?" inside a `level≥warning` view
  snaps to the nearest warning around that time. Sets Pause so the
  jump doesn't get yanked away by streaming events.
- **Filter-aware Export.** The toolbar's Export action now respects
  the active Log-feed filter. Narrow the view with level/search/exclude
  pills, click Export, and the resulting JSON contains only the rows
  you're looking at. Button label changes to "Export (filtered)" when
  a filter is active so it's clear what's being shipped. Clear the
  filter to export the whole session as before.
- **Saved filter presets.** Click the ★ button at the leading edge of
  the filter bar to save the current level/include/exclude combination
  under a name. Apply with one click; delete on hover; the icon fills
  in when an active preset matches the current filter.

## [1.0.2] - 2026-05-19

First Sparkle-enabled release — installed copies of 1.0.2 and later
auto-update from the appcast. Users on 1.0.0 / 1.0.1 must download
1.0.2 manually once; subsequent versions arrive automatically.

### Added
- **Auto-update via Sparkle 2.** Beaver checks for updates on launch
  and once per day, plus an explicit "Check for Updates…" item in
  the Beaver menu. Updates are Ed25519-signed; only releases built
  by Applicaster's CI are accepted by installed copies.
  Appcast: https://applicaster.github.io/Beaver/appcast.xml
- Hover-revealed red trash button on each Sessions row.
- Footer "Delete all sessions…" (red) with confirmation dialog.
- Right-click context menu on Sessions rows: Open in Log feed / Delete session.
- Clicking a session row jumps to the Log feed showing that session.
- Syntax-highlighted JSON detail panes (Log feed + Storages) with
  per-depth indentation, expand/collapse chevrons, and Xcode-style
  colours (keys, strings, numbers, bools).
- App rebrand: "Beaver" display name on every user surface
  (internal codename remains `LoggerNext`).

### Fixed
- Storages tab no longer leaves the screen blank when opened — the
  change-stream subscription is now registered before the first
  `storage.list`, so the inbound snapshot is never dropped.
- Click-to-select on Log feed rows works reliably while events stream.
- Stale "Connected" status after the device closes its WebSocket —
  TCP keepalive now detects half-open connections within ~60s.
- Reconnect after disconnect now creates a new session and follows
  into it automatically.

### Internal
- New `JSONKind` enum + shared `JSONSyntax` SwiftUI Text builder.
- `LogStore.deleteSession(id:)` and `LogStore.deleteAllSessions()`
  with cascading FK deletes.
- `Change.sessionDeleted` and `Change.sessionsCleared` broadcast cases.
- CircleCI release pipeline that signs each .zip with Sparkle's
  Ed25519 key and appends a fresh `<item>` to `docs/appcast.xml`.

## [1.0.1] - 2026-05-19

Plumbing-only release used to verify the CI release pipeline
end-to-end. No code-visible changes versus 1.0.0.

## [1.0] - 2026-05-18

Initial Beaver release. See `DECISIONS.md` D1–D20 for the design history.

[Unreleased]: https://github.com/applicaster/Beaver/compare/4.28.0...HEAD
[2.0.1]: https://github.com/applicaster/Beaver/releases/tag/2.0.1
[2.0.0]: https://github.com/applicaster/Beaver/releases/tag/2.0.0
[1.0.2]: https://github.com/applicaster/Beaver/releases/tag/1.0.2
[1.0.1]: https://github.com/applicaster/Beaver/releases/tag/1.0.1
[1.0]: https://github.com/applicaster/Beaver/releases/tag/1.0.0
