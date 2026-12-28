# Beaver MCP

Beaver's MCP server lets an AI agent on this Mac read everything Beaver has
collected from the connected app — logs, network requests, storage, commands —
and act on it: send commands, change storage, import and export session
files, bookmark, save filters, watch for things over time, and leave notes for
you. It works in the background. Everything the agent calls is listed in
Beaver's **Agent** panel; deletions and notes that need you also show a toast,
and a macOS notification when Beaver is in the background. Design:
`plans/2026-09-23-mcp-design.md`.

## Setup

1. Open Beaver. Beaver → **Settings…** (⌘, or the gear at the bottom of the
   sidebar) → **Agents**: **Agent Access (MCP)** is on by default and the
   status shows `On · 127.0.0.1:9081`.
2. App menu (or Settings → Agents) → **Copy MCP Setup Command**, and run it:
   ```bash
   claude mcp add --scope user --transport http beaver http://127.0.0.1:9081/mcp
   ```
   `--scope user` installs it for every project, not just the one you're in.
   Cursor, Codex and other clients: add an HTTP MCP server with the URL
   `http://127.0.0.1:9081/mcp`.
3. Connect the device to Beaver as usual. The agent can also read past and
   imported sessions without one.

Port taken? Settings → Agents → **Port**: type another one (1024–65535) and
**Apply**; Beaver restarts the listener, and agents need the new setup
command. (An older Beaver has no Settings window: there,
`defaults write ~/Library/Preferences/com.applicaster.LoggerNext mcpPort -int 9082`
and toggle Agent Access off and on in the app menu.)

## Testing without Xcode

For testers with a built bundle (a PR's "Tester bundle" artifact on CircleCI,
or a release). Every setting is in Beaver → **Settings…** (⌘,, or the gear at
the bottom of the sidebar): General (session retention), Agents (Agent Access,
port, notifications), Zapp (token), About (version, What's New, updates).

1. Unzip `Beaver.zip`, move `Beaver.app` to Applications, open it.
2. Check Settings → Agents shows **Status: On · 127.0.0.1:9081**.
3. Smoke test in Terminal:
   ```bash
   curl -s -X POST http://127.0.0.1:9081/mcp -H 'Content-Type: application/json' -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
   ```
   Expect JSON listing the tools below.
4. Connect Claude Code (Setup, step 2) and ask in plain words: "use beaver:
   what is connected, and show me the last errors". The Agent panel lists
   the calls it made.
5. Open the **Agent** toolbar button: every call is listed; the badge counted
   them while the panel was closed.
6. Actions (with a device connected; ask the agent in plain words):
   - "send `cmdlist` to the app and show me what it logged" → `commands_send`
     with `collectLogsMs`; the command also appears in the command bar's
     history (↑).
   - "set local storage key `beaverTest` to `1`, then delete it" → the panel
     shows both calls; the delete is highlighted and a toast says
     "Agent: Delete …" with **Journal**.
   - "what changed in storage since I connected?" → `storage_diff`; the
     Storages tab's **Changes** button shows the same for the layer on screen.
   - "watch for errors and tell me at the first one" → `watch_start` with
     `notify`; trigger an error on the device: an attention note appears,
     with a toast (Beaver in front) or a macOS notification (Beaver in the
     background). **Show** / clicking it brings Beaver forward on the event.
   - Notifications off? The Agent panel's strip says where to turn them on;
     so does Settings → Agents → **Agent notifications**, with the same button.
   - "export this session to ~/Desktop/beaver-test.json, import it back, then
     delete the imported copy" → three calls; the imported session is not
     shown until you pick it; the delete toasts.
7. With another app in front, ask the agent: "in Beaver, show the failed
   requests — don't bring it forward". Beaver's Network tab changes while
   the other app stays in front. Then "show me": Beaver comes forward.
8. In the **Agent** panel, click a row's link (**session #…**,
   **request #…**): the popover closes and Beaver shows it.
9. Turn **Agent Access (MCP)** off in Settings → Agents: the `curl` above now
   fails to connect. Turn it back on, set **Port** to 9082 and **Apply**: the
   status shows `127.0.0.1:9082` and the `curl` answers on 9082. Set 9081 back.
10. Connect two apps (two simulators, or a simulator and a phone): both
   appear in the menu behind the toolbar's Connected pill, and `beaver_status` lists both.
11. Report problems with the Beaver version (Settings → About, or Beaver →
   About) and the Agent panel's **Copy** output.
12. Compare: Sessions tab → right-click a session → **Compare with** → pick
   another. A sheet lists what differs; click a line to open it. Ask the agent
   "compare session <a> with <b>" → `sessions_compare`.
13. Toolboxes: connect an app built with quick-brick-xray's **native** WebSocket
   sink, or a web app on quick-brick-xray 2.70.0 or later (an older JS-only
   sink has none), then Sessions → select its live session —
   the details list its toolboxes (the device badge's popover links there with
   **Toolboxes in Sessions**). Nothing to turn on in Beaver.
13. Player controls (D99): connect an app on QuickBrick v16.0.0-rc.108 or
   later the same way, open the Log feed and start a video. A **Player** block
   appears at the bottom of the right-hand pane within a second: play/pause,
   −10 s / +10 s (⌥⌘P, ⌥⌘←, ⌥⌘→), a bar to drag (VOD only), **Next** (⌥⌘N) when the app has a next item, and the state (VOD / LIVE / LIVE · DVR, DRM, ad breaks as orange
   ticks, the last playback error). It goes when the player closes. A TV added
   with Connect a TV… has no toolboxes, so no block. Agents do the same with
   `tools_call(name: "player.pause")`.
13. Session retention: Settings → General → **Delete sessions older than**
   shows 30 Days, and "Database on disk" fills in a few seconds after
   launch. `beaver_status` reports `retentionDays: 30` and `storeBytes`.
   With sessions older than 30 days, the first launch only shows a toast
   (**Keep All** sets Never); a launch a day later deletes them and toasts
   "Deleted N old sessions, freed …". Picking a period in Settings deletes
   right away, no waiting day (try 7 Days). Bookmarked and imported
   sessions stay, and so does a connected device's session.
14. Smart TVs (Beaver 4.17.0 or later; nothing to install): turn on the TV's
   developer mode, then **Connect a TV…** — in the menu behind the toolbar's
   Connected pill, on the empty "Waiting for a client" screen (**TV? Connect
   a TV…**), or Beaver → Connect a TV…. Type the TV's IP, its DevTools port
   (Vizio 9555, Vidaa 9226, else often 9222) and a name such as "Living room
   Vizio", then **Connect**. The TV appears like a phone, model
   "TV (DevTools)"; its console lines and exceptions stream in under subsystem
   `tv-cdp`. `beaver_status` lists it with `platform: "tv-cdp"`;
   `commands_send` to it fails with "only sends logs". Try the errors: a wrong
   IP or a TV that's off ("Can't reach … Is it on"), a wrong port ("no
   DevTools on that port"), Chrome's chrome://inspect attached to the TV
   ("page is busy"); Cancel while it connects leaves no TV behind. Reload
   the app on the TV: a `bridge` line says the page closed, then the logs
   carry on in the same session without repeating earlier lines. Put the TV
   to sleep or pull its network: within ~15 s a `bridge` line says it
   stopped answering; wake it and the logs carry on. The sheet lists the TV under Recent next time.
   Disconnect (pill menu) stops it. Agents: ask "connect the TV at
   192.168.1.40 port 9555" → `devices_connect_tv`. zapp-support's
   `node scripts/tv-bridge.mjs <tv-ip>:<port> --server ws://127.0.0.1:9080`
   (Beaver 4.15.0 or later) still works and makes the same device.
15. Config files: connect an app, open **Info** → Config files. The header
   says "saved <time>, as Zapp had them"; each row names the storage key it
   came from (`local/applicaster.v2/cell_styles_url`…) and **Open** opens the
   file. An imported or older session says "in Zapp now" with **Save with
   Session**. Agents: "what's the layout id in the remote configuration?" →
   `app_config`. No Zapp token is needed (Beaver 4.19 removed it).
16. Build info: connect an app with X-Ray's **native** sink and open **Info**.
   A few seconds later **Built into the app** lists its version, build, SDK,
   QuickBrick and layout id; a storage value that differs shows under it as
   "Build number (storage)". **Plugins** shows each plugin's build version
   beside Zapp's now; one that differs says "rebuild to pick it up". An app
   whose X-Ray or QuickBrick CLI is older, a JS-only sink, or an imported
   session shows Zapp's list with "build not confirmed" and why. Agents: "what
   plugins is this build on?" → `app_info`.
17. What's New: the first launch of a new version shows "What's New in
   Beaver X.Y.Z" with every version since the last one you ran (nothing on
   a fresh install). Beaver → **What's New…** and Settings → About show it
   again.
18. A device that can't connect (Beaver 4.22.2 or later): with nothing
   connected, the empty screen shows the `ws://` address(es) to connect to,
   the last connection that went wrong ("… sent nothing for 15s; closed",
   "didn't finish the WebSocket handshake", "failed before the WebSocket
   handshake: …") and what usually blocks a device: a different Wi-Fi, the
   macOS firewall (System Settings → Network → Firewall: allow Beaver), a
   VPN, or guest/office Wi-Fi that keeps devices apart (client isolation).
   Open a second copy of Beaver (or anything else on port 9080, such as the
   old Logger app or zapp-support's local server): the toolbar pill turns red,
   **Not listening**, even with devices connected; its tooltip, the pill's
   menu and the empty screen say why, and Beaver re-binds by itself once the
   port is free. `beaver_status` leads with "Beaver can't accept devices:
   …", lists every address (`webSocket.deviceURLs`) and the recent failed
   connections (`webSocket.connectionProblems`).
19. Stopping a call: with a session in the list, run in Terminal
   ```bash
   curl -s -X POST http://127.0.0.1:9081/mcp -H 'Content-Type: application/json' -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"logs_wait","arguments":{"timeoutMs":60000}}}'
   ```
   and press ⌃C after a few seconds. The Agent panel lists `logs_wait` right
   away as "Cancelled: the client disconnected before logs_wait finished.",
   not a minute later as "Nothing matched in 60 s".
20. TV remote (Beaver 4.26.0 or later; an LG webOS TV on the Mac's network,
   no Developer Mode needed): connect an LG TV app, open its session's Log
   feed and check View → **TV Remote in Log Feed** is on (**TV Remote** before
   4.28.0). A strip appears above the
   Player block: "LG TV at <IP> isn't paired" with **Pair…**. Click it and
   choose Accept on the TV; the strip shows the keys. Click the arrows, OK,
   Back, Home and the play keys: the TV reacts. Click the strip's "TV" label
   and use the arrow keys, Return (OK) and Esc (Back) on the Mac's keyboard.
   Type letters, there or in the text field: they appear one by one in a
   field whose on-screen keyboard is open on the TV, ⌫ erases them, and
   Return or ⏎ presses its Enter (before 4.28.0: type in the text field,
   Return sends it, ⏎ is Enter). The camera
   button copies a screenshot ("Screenshot copied"). Turn the TV off and
   click a key: the strip says it can't reach it (showing the strip never
   touches the network). Agents do the same with `remote_*`; check
   from Terminal:
   ```bash
   curl -s -X POST http://127.0.0.1:9081/mcp -H 'Content-Type: application/json' -H 'MCP-Protocol-Version: 2025-06-18' -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"remote_status","arguments":{}}}'
   ```
   It lists the TV with `paired` and `reachable`, and never makes the TV
   prompt.
   The other kinds of TV (Beaver 4.28.0 or later) use the same strip, with
   the buttons that TV's remote has:
   - **Samsung** (2018 or newer, on and not in standby): **Pair…**, then
     Allow on the TV. No camera button. Focus a text field in the app and
     press OK so the TV's keyboard opens, then type in the strip. In a
     password field the text replaces what it holds.
   - **Android TV / Fire TV:** first turn on Developer options → Network
     debugging on the TV (Fire TV: Settings → My Fire TV → Developer
     options → ADB debugging). **Pair…**, then on the TV tick "Always allow
     from this computer" and choose Allow. Keys, text (plain Latin letters,
     digits and punctuation) and the camera work; there is no Exit key.
     If Beaver says the TV accepts a connection and closes it at once, turn
     that debugging setting off and on again on the TV, and check that no
     other computer's `adb` is connected to it.
   - **Android TV / Google TV with nothing turned on** (Beaver 4.28.0 or
     later): the strip shows this kind for an app on a TV that has no
     Network debugging, or one paired this way. **Pair…** makes the TV
     show a code of 6 characters (0-9 and A-F); type it into the strip's
     field and click **Pair**. A mistyped code is caught on the Mac: read
     it again and type it. Keys, text into a focused field; no camera and
     no Exit key. While Beaver is connected (up to 5 minutes after the
     last key, and as long as the TV Remote window shows this TV), some TVs show "Use keyboard on mobile device screen" in
     place of their own keyboard. A TV holds one pairing: pairing it the
     other way (in the TV Remote window, **Add TV…** with the other kind)
     replaces the first.
   - **Apple TV:** **Pair…** makes the TV show a 4-digit code; type it
     into the strip's field and click **Pair** (**Cancel** takes the code
     off the TV). The code stays for about 30 seconds: one typed later
     gets "No pairing … is waiting", and **Pair…** shows a new one. Arrows, OK, Back, Home and the play keys; text while a
     text field has focus; no camera and no Enter.
   - **tvOS simulator** (it needs Xcode; Beaver 4.28.0 or later): run a
     tvOS app in a simulator on this Mac and view its session. The strip is
     the Apple TV's, and the code appears in the Simulator window. With two
     simulators booted, the strip drives the one the app runs in.
21. TV Remote window (Beaver 4.28.0 or later; no app connected): Window →
   **TV Remote** (⌥⌘R). **Add TV…** takes the TV's IP address (in its
   network settings) and a name; Beaver asks the TV what kind it is, and
   nothing shows on its screen. **Pair…**, then as in 20. A TV paired
   before is already on the list. Click ▼ quickly five times: the TV moves
   five steps, one after another. Hold ↓ on the Mac's keyboard: the focus
   moves until you let go. On any TV but an LG (Beaver 4.28.0 or later):
   keep the mouse button down on OK for a second, over something that has a
   long-press menu in the TV's app: the menu opens once, and letting go
   doesn't press OK again. Keep it down on ► in a player that seeks on a
   held arrow: it stops when you let go, after 5 seconds at most. A click
   is still one short press. On an LG TV,
   and on an Apple TV's play keys, a button held down is a click when you
   let go; over ADB a hold lasts a second or what the TV picks, whenever
   you let go. The Mac's keyboard has more (Beaver 4.28.0 or later): ⓘ
   at the top lists the keys this TV's remote has (Home ⇧⌘H, volume ⌘↑ and
   ⌘↓, Rewind and Fast forward ⌘← and ⌘→), and Esc closes the list without
   going Back on the TV. Space is Play and ⇧Space is Pause until a text
   begins, and Return held for a second is OK's long press. With the
   cursor in the window's text field ⌘← only moves it. Without touching
   the mouse, open the TV's
   search with the arrows and Return, type a word, erase a letter with ⌫,
   press ↓ to go to the results. With no keyboard open, an
   Apple TV refuses the text, and so does a Samsung TV once Beaver saw its
   keyboard close: a red line says why, and the keys still work. An LG or
   Android TV, and a Samsung TV before that, drops it without a word.
   Choose another TV in the menu at the top: only
   that one reacts. A TV without a name is called by its model ("LG
   32SQ780S-WY at <IP>") once it has paired in 4.28.0 or later. ⋯ → **Change Address…** keeps the pairing, **Forget…**
   deletes it. The pin keeps the window above others. A tvOS simulator
   paired in 20 is on the list too, as "<its name> (tvOS simulator) at
   <UDID>": **Rename…** and **Forget…** work for it, and there is no
   **Change Address…**. Agents: `remote_status`
   lists the same TVs by name, and `remote_press(host: "<name>", keys:
   ["OK"])` presses OK on that one. **Input** goes to the TV's next source
   and leaves the app (an Apple TV has no such button). **Power
   Off** asks first, naming the TV and saying whether Beaver could turn it
   back on; **Turn Off** then turns it off. The strip in the Log feed has
   neither.
   **Is it on** (Beaver 4.28.0 or later): beside the TV's address a green
   dot says **On**, a gray one **Off** or **No answer**. While the window
   can be seen it asks the selected TV every 10 s (every 30 s a Google TV
   or Apple TV that gives no answer), without waking it and without a
   prompt. A Google TV keeps Beaver's connection for as long as the window
   shows it, so one that puts "Use keyboard on mobile device screen" in
   place of its own keyboard does so all that time. It says nothing for a
   TV that can't be asked that way: one that isn't paired (a Samsung TV
   can be asked all the same), one over ADB before the first key, an Apple
   TV that doesn't tell, a TV being paired or driven as another kind.
   An LG TV turned off by its own remote may read On until you press a
   key; an LG or an Android TV over ADB that Beaver turned off and its own
   remote turned on again may read Off until you press one.
   **The list says it too** (Beaver 4.28.0 or later): in the menu of TVs a
   word follows each name: On, Off, No answer, **Not paired**, or **Other
   network** (its address is in none of this Mac's networks; neither is
   asked). Every 30 s while the window can be seen, all TVs at once,
   and a word older than a minute goes. An LG TV Beaver isn't connected to
   reads On when its port answers; an Android TV over ADB and a Google TV
   say nothing until Beaver is connected to them (a connection can show
   on a Google TV, so one nobody chose gets none).
   The power button follows the TV: **Power Off** while it is on or can't
   say, **Power On** while it says Off or No answer. It is gray, reading
   **Power**, until the TV's first answer; gray for 3 s after a power off;
   and a gray **Power Off** beside Off or No answer means that Beaver has
   no way to turn this TV on (its tooltip says to use the TV's own remote).
   ⋯ → **Power On** also works while the keys are gray: the TV isn't
   paired, or didn't answer a key. **Power On** needs no confirmation:
   the window says "Turning on…" for up to 30 s, then "On after 5 s" or
   what to check. Both must be on one network, the TV's settings must allow
   it, and Beaver must have reached the TV once while it was on, in 4.28.0
   or later. A thin line around the window, in the Mac's accent color,
   means that the Mac's keys go to the TV; it goes as soon as another
   window is in front.

## Tools

| Tool | What it does |
|---|---|
| `beaver_status` | Every connected device (its `id` is the `deviceId` other tools take; `host` is the address it connects from, a TV's for `remote_*`; for an app in a tvOS simulator on this Mac it is the simulator's UDID), live and viewed session, latest event id, where the device connects (every address), why Beaver can't accept devices if it can't, recent connections that failed before becoming a device, how long old sessions are kept (`retentionDays`) and the store's size (`storeBytes`) |
| `sessions_list` | Stored sessions, newest first, with app, device and counts |
| `sessions_import` | Open a Beaver / zapp-support JSON or a HAR file as a new session |
| `sessions_export` | Write a session (or a filtered part) as JSON, or its requests as HAR |
| `sessions_delete` | Delete one session, or all |
| `sessions_compare` | Two sessions side by side: log patterns only in one, warnings/errors per subsystem, requests only in one or whose status or median duration changed |
| `logs_facets` | Counts per level, subsystem, category under a filter and range |
| `logs_query` | Log lines by filter, id range or time; cursor paging |
| `logs_get` | Full events with data and context payloads (256 KB cap) |
| `logs_wait` | Wait up to 60 s for a matching event |
| `logs_clear` | Hide the viewed Log feed's events up to now, like Clear (⌘K); deletes nothing |
| `issues_list` | The Issues tab: warnings and errors grouped by signature (subsystem + normalised message, as `sessions_compare`), with level, count, first/last id and time, ignored flag, and the `logs_query` filter for each |
| `issues_ignore` | Mark a signature as known noise for the app (all its sessions), or unignore it — only when the user asks |
| `network_query` | Requests by status, method, host, text |
| `network_get` | One request with the SDK's `requestId`, headers and bodies |
| `network_copy` | A request as cURL, fetch() or JSON, with replay warnings |
| `storage_snapshot` | Session / local / keychain storage, fresh from the app when connected |
| `storage_diff` | What changed in storage between two snapshots of the session: keys added, removed, changed (old → new), fields inside JSON values; default earliest → latest |
| `storage_set` | Set a storage key; Beaver re-reads storage and says whether the app applied it |
| `storage_delete` | Delete a storage key, with the same check |
| `commands_list` | Commands a connected app accepts (`deviceId` when several are connected) |
| `devices_disconnect` | Close a connected app's connection (the Disconnect button); its session ends. An app whose X-Ray SDK supports close code 4000 stays away until foregrounded or relaunched; older SDKs may reconnect on their own. With several apps, `deviceId` is required: the default doesn't count |
| `devices_connect_tv` | Read a smart TV app (Vizio, Vidaa, …) over DevTools from its IP and port, like Connect a TV…; it becomes a device that only sends logs. `devices_disconnect` stops it |
| `devices_set_default` | Make one connected app the default for device tools, and for reads and waits without `sessionId` (follows it across restarts); `null` clears |
| `toolboxes_list` | An app's toolboxes, or one toolbox's tools with their arguments; `deviceId: "beaver"` for Beaver's own |
| `tools_call` | Run one tool from `toolboxes_list` on the app (or on Beaver) and get its answer; it is marked destructive, so clients that honor destructiveHint ask the user to confirm (app tools can delete data or restart the app) |
| `commands_send` | Send a command to the app; optionally collect the logs it causes, following a restart |
| `bookmarks_list` | Events and requests the user bookmarked |
| `bookmarks_set` | Bookmark an event or request, or remove the bookmark |
| `filters_list` | The user's saved filters, each one's ⌘1…⌘9 shortcut, and which is the default |
| `filters_save` | Save a named filter (replaces one with the same name); `default: true` makes new sessions start from it |
| `filters_delete` | Delete a saved filter |
| `watch_start` | Count matching events for minutes to hours; optionally notify the user at a count |
| `watch_status` | What a watch caught: counts, first/last, breakdown, whether it fired |
| `watch_stop` | Stop a watch and get its final status |
| `journal_note` | Tell the user something in the Agent panel, with clickable links; `attention` also notifies |
| `ui_state` | What Beaver's window shows: tab, session, filters, selection, whether it is in front |
| `ui_show` | Point the window at a tab, session, filter or row — in the background unless `reveal: true` |
| `scheme_build` | Build a deep link into a Zapp app (Scheme Generator): open, present, web page, layout, X-Ray, native and plugin hosts, with the app's scheme from its storage; fill the form on screen, copy it, save its QR code |
| `app_info` | What app and device a session is: app/SDK/QuickBrick versions, Zapp ids, screens, the build's plugins beside Zapp's (`buildPlugins`, rebuild needed or not; "build not confirmed" when unknown), type mapping (entry type → screen), navigation (menu item → screen), data sources (feeds and the storage keys they send) with sign-in (whether those keys are stored, never their values), languages, cell styles, plugins, device model/OS/language/country/advertising id — each value with its source (the app's storage — the build it runs —, config files, logs); `configs` has the URL of every file the app loads at launch (layout, plugin/remote configurations, cell styles, presets mapping, pipes endpoints) and whether it is saved with the session. |
| `app_config` | One of those config files as saved with the session when the device connected (Zapp as of then): the JSON at a dot path (`general_settings.layout_id`, `screens.0.name`), keys of objects, counts of arrays; without `kind` the saved files; `download: true` saves Zapp's current ones for a session that has none |
| `remote_status` | Whether a TV can be driven like its remote (LG webOS, Samsung Tizen, Android TV / Fire TV, Android TV / Google TV with no debugging on, Apple TV, a tvOS simulator on this Mac by its UDID): reachable, paired, its `driver` (the kind of remote; pass `driver` when Beaver can't tell or several kinds answer), and once paired its model, OS version, foreground app (where the remote can tell), `capabilities` and the key names, which differ per kind; `apps: true` adds the installed apps, or says why this TV can't list them. `power` is what the TV itself says: `on`, `off` or `unknown` (in the list, `unknown` also for a TV that isn't paired or doesn't answer, an LG TV Beaver isn't connected to and an Android TV over ADB: ask for that one by `host`; a Samsung TV in standby says `off` though its remote can't be reached; an Apple TV that is asleep answers everything else). `canTurnOn`: whether `remote_power` has a way to turn it on. A TV that doesn't answer has a `problem` (e.g. no Local Network access for Beaver). Without `host`/`deviceId`: every connected TV app of those kinds and every TV on Beaver's list (saved or paired), with its `name`, `model` and `power`. Never pairs |
| `remote_pair` | Pair once with a TV: it shows a prompt a person accepts, or a code (outcome `codeNeeded`: call again with `code` as a string, which is never echoed; an Apple TV's has 4 digits and stays about 30 seconds, a `googletv` TV's 6 characters 0-9 and A-F, and a mistyped one of those is refused before it is sent; a tvOS simulator shows it on its screen, and the result names the `simctl` command that reads it); the key goes to the Keychain. "Already paired" when it is; `driver` names the kind of remote, and another kind than the TV is paired as replaces that pairing (`replaced`, `willReplace`); `name` puts the TV on Beaver's list under that name; `timeoutMs` up to 50000 |
| `remote_press` | Press remote keys in order (at most 30, `delayMs` 100–3000), or hold one key with `holdMs` (500–5000: a long press; not on an LG TV); with an app session on the TV, `collectLogsMs` returns what it logged. Sent, not acknowledged; a failure names the keys that went, and one that "may not have arrived". A key this TV's remote doesn't have refuses the whole sequence before the first key. `INPUT` is the TV's next source (not on an Apple TV). `POWER` isn't a key: `remote_power` |
| `remote_type` | Type into the field the TV's on-screen keyboard is open for; `replace`, `submit` (Enter). Success means sent, not typed (an LG TV with no field focused takes it silently, and so did a 2018 Samsung TV with no keyboard open). Per kind: a Samsung TV replaces the field's text, Android types printable ASCII only, a `googletv` TV inserts at the cursor and can say what its field holds (`confirmedByTV`), an Apple TV has no Enter. The text never appears in results or the journal |
| `remote_app` | Launch or close an app on the TV (an Apple TV and a `googletv` TV only launch; `googletv` takes a link too); `appId` defaults to the TV session's app. Success is the TV's answer, not proof the app is on screen; a `googletv` TV answers nothing, so Beaver watches which app comes to the front (`confirmed`, `foreground`): a launch by package id often does nothing there, a link the app handles works. Closing it ends that session |
| `remote_screenshot` | What the TV shows, as an image content block; saved in Beaver's caches folder (`path`, `width`, `height`). LG and Android TV / Fire TV (`androidtv`); a Samsung TV, an Apple TV and a `googletv` TV answer what to use instead |
| `remote_power` | Turn the TV off (`action: "off"`), only when the user asks, or on (`action: "on"`). Off: sent, not confirmed; a TV that says it is off already gets nothing (outcome `alreadyOff`), and neither does one told less than 20 s ago (`toldJustNow`, with `secondsAgo`). The app's session on that TV ends; the result says whether Beaver can turn the TV back on (`canTurnOn`), or someone has to press its remote. On: only from the TV's own network and if its settings allow it. Waits up to 30 s for the TV: outcome `on` (`afterSeconds`), `alreadyOn` (nothing sent), `sent` (this TV can't be asked) or `noAnswerYet` (the summary names the setting to check); `sent` lists what went out, `magicPacket` and `command` |
| `remote_tv` | Change Beaver's list of TVs (the TV Remote window shows it): `save` adds or names one, `move` gives it a new address and keeps its pairing (not a simulator: its UDID never changes), `forget` removes it and deletes its key. `host` is required: never the connected app's TV by default. Nothing shows on the TV |
| `beaver_guide` | These recipes, by topic |

Conventions: omitting `sessionId` means the live session (with several
devices: the default device's if one is set — while it restarts, its latest
session, followed into the new one — else the viewed one if it is live, else
the most recently active), else the viewed one, else the most
recent — and during a wait it follows the device into its new session if the
app process restarts (`sessionChanged`); a given `sessionId` stays put
(`sessionEnded`). A session is one app process: with an SDK that sends a
launch id (Beaver 4.21.0 or later), an app that reconnected (background, a
network blip) or reloaded in-app (iOS `app.restart`, a React Native JS
reload) keeps its session. A wait on a given `sessionId` gives a dropped
device 3 s to come back into it before it says `sessionEnded`; only a process
restart is `sessionChanged`. From Beaver 4.22.4 that holds without a device id
too, and an app back before Beaver noticed the drop keeps its session without
it ending at all (Beaver closes the old connection). The results of `commands_send`, `storage_set`
and `tools_call` give the `sessionId` to wait on: pass it on, so the wait
reads the app the action went to. Subsystem and category values accept `*` globs, name
fragments and any case; results say what they matched. A filter's `search`
is a query in the Log feed's syntax, the same as zapp-support's web logger
(recipe `query`); `searchIsRegex: true` takes it as one regular expression
instead. `since: "5m"` works wherever ids do. File paths are absolute or start with `~`. Every result ends
with `Next:` suggestions.

A device with `platform: "tv-cdp"` is a smart TV, connected by Beaver
(`devices_connect_tv`, Connect a TV…, Beaver 4.17.0 or later) or by
zapp-support's TV bridge: it only sends logs (subsystem `tv-cdp`, categories
`console`, `exception`, `log:*`; Beaver's own bridge adds `bridge` lines when
the TV's page closes or it can't reach the TV). Commands, storage changes and
toolboxes are refused for it; read its logs instead.

UI tools work in the background: the window changes where it is and nothing
takes focus, unless you pass `reveal: true`.

A call ends when its client goes away: stop the agent or drop the connection
and the tool stops within a second. A wait stops waiting and nothing more goes
to the device; what was already sent stays sent, and a `tools_call` already
with the app is still answered by it. The Agent panel lists the call as
"Cancelled: the client disconnected before <tool> finished." A watch is not a
call: it keeps running until `watch_stop`.

## Recipes

### overview — first steps

1. `beaver_status()` — is a device connected, which app, which session is live.
2. No device? `sessions_list()` and pass a `sessionId`, or ask the user to
   connect the app to the address `beaver_status` shows.
3. `logs_facets(since: "10m")` — what the app has been logging.
4. Unsure how to do something: `beaver_guide(topic: "…")`.

### investigate — a reported problem ("login fails")

1. `logs_facets(filter: {search: "login"})` — which subsystems talk about it.
2. `logs_query(filter: {minLevel: "warning", subsystems: ["*auth*"]}, since: "15m")`.
3. `logs_get(ids: [<id>])` — the payload of the line that matters.
4. `network_query(status: "errors", search: "token")`, then `network_get(id: <id>)`.
5. Tell the user what you found, with event and request ids.

### query — the search syntax, one line for many conditions

`filter.search` takes the syntax people type in the Log feed's Filter field
and in zapp-support's web logger (Beaver 4.14.0 or later). Case never matters.

- `timeout player` — both words; a word is found in message, subsystem or
  category (and the data and context payloads with `searchPayloads: true`;
  context since Beaver 4.25.0).
- `timeout OR stall` — either; OR binds tighter than the space:
  `a OR b c` is (a or b) and c.
- `-heartbeat` excludes; `+word` is the same as `word`.
- `"token refresh"` — the exact phrase; `/^err\d+/` — a regular expression
  (ends at a space, so `/var/log` is a path).
- `level:error` — exactly that level (`warn` = `warning`); `minLevel` is
  "this and above".
- `sub:auth`, `cat:net`, `msg:401` — in that field only; `*` globs in `sub:`
  and `cat:`. Other `word:` prefixes are plain text.
- `ctx:payment_session_id=<id>` — the value at that key of the event's
  context contains `<id>` (a dotted path for nested keys); `ctx:text` — the
  context contains text; `ctx:/re/` — a regex over it. Searched with or
  without `searchPayloads` (Beaver 4.25.0 or later).

1. `logs_query(filter: {search: "level:error sub:*auth* -heartbeat"}, since: "15m")`
   — auth errors without the heartbeat noise.
2. `logs_facets(filter: {search: "timeout OR stall"})` — who logs either.
3. `logs_query(filter: {search: "ctx:payment_session_id=<id>"}, includeData: true)`
   — one purchase flow: every event whose context carries that id, with the
   data and context of each row.
4. `ui_show(filter: {search: "level:error sub:*auth* -heartbeat"})` — the
   user sees the same query in the Filter field.
5. An unclosed quote or a regex that doesn't compile is an error; fix the
   query, or pass `searchIsRegex: true` to take the text as one regular
   expression.

### wait — see what an action causes

1. `beaver_status()` — note the device's `id` and `latestEventId`.
2. Ask the user to do the action on the device, or do it yourself with
   `commands_send` / `storage_set` (their results give `sessionId` and `afterId`).
3. `logs_wait(sessionId: <id>, afterId: <latestEventId>, filter: {search: "…"}, timeoutMs: 30000)`.
4. Timed out? `logs_query(sessionId: <id>, afterId: <latestEventId>)` shows what did arrive.

### network — a failing request

1. `network_query(status: "errors")`.
2. `network_get(id: <id>)` — headers and bodies.
3. `network_copy(id: <id>, format: "curl")` — to replay it; the result says
   which headers were redacted and whether the body was cut.

### app-info — what app and device is this

1. `app_info(sessionId)` — versions, Zapp ids, the layout's screens and plugins, the device and its advertising id, each with where it came from.
   Config files: their URLs, and whether they're saved with the session.
2. Read one: `app_config(kind: "remoteConfigurations", path: "general_settings")`,
   then walk down (`app_config(kind: "layout", path: "screens.0")`). Saved when the
   device connected, so as Zapp had them then — a later publish doesn't change
   them. A debug build runs on the files bundled at build time instead. An older
   or imported session has none: `app_config(download: true)` saves Zapp's now.
3. What the app was built with (Beaver 4.20+): `app_info`'s `build` (the app's
   own `app.info`, asked when it connected) and `buildPlugins`: per plugin its
   build version, Zapp's now, and `status`. "Zapp has another version: rebuild
   to pick it up" means Zapp moved on and the app needs a rebuild; plugin
   *configuration* is not in the build, it comes from Zapp at launch (read it
   with `app_config(kind: "pluginConfigurations")`). `pluginsConfirmed: false`
   means the build's list isn't known (`pluginsNotConfirmed` says why): the
   versions are Zapp's. Don't call `tools_call(name: "build.plugins")` yourself.
4. `ui_show(tab: "info")` to show it to the user.

### storage — read and change what the app has stored

1. `storage_snapshot(layer: "local")` — or `"session"`, `"secure"`, `"all"`.
   With a device connected Beaver asks the app for fresh storage first;
   `refresh: false` reads the last stored snapshot (past and imported
   sessions always do).
2. `storage_set(layer: "local", key: "onboardingDone", value: "false")` —
   `applied` means Beaver re-read storage and saw it; `notApplied` means the
   app kept the old value; `noAnswer` means it didn't send storage back;
   `notSent` means the device disconnected and nothing went out (`beaver_status()`).
   Values can't contain spaces: pick another value.
3. `storage_delete(layer: "local", key: "onboardingDone")`.
4. `logs_wait(filter: {search: "onboardingDone"})` — what the app did with it.

### storage-changes — what changed in storage after login

1. `logs_query(filter: {search: "login"})` — note the id of the line where
   login starts.
2. `storage_diff(beforeEventId: <id>)` — every layer, from the last snapshot
   before that line to the latest (fresh from the app when connected):
   `+` added, `-` removed, `~` changed with old → new; a JSON value lists the
   fields that changed inside it. Or `since: "5m"`; with neither, the whole
   session (earliest → latest).
3. The result lists each layer's `snapshots` (id, time): `storage_diff(layer:
   "local", fromId: <id>, toId: <id>)` compares any two.
4. "Nothing to compare" means one snapshot per layer: Beaver keeps a new one
   only when storage changes, and an imported session has one.

### commands — what the app accepts, and sending one

1. `commands_list()` — names, syntax, descriptions from the app's `cmdlist`.
2. `commands_send(command: "<name> <args>")` — exactly as typed in Beaver's
   command bar; it joins the bar's history.

### act-and-observe — change something and see the effect

1. `commands_list()` — what the app accepts.
2. `commands_send(command: "debug.flag.on newPlayer", collectLogsMs: 5000)` —
   sends it and returns what the app logged in the next 5 s.
3. Or in two steps: `commands_send(command: …)` — its result gives `sessionId`
   and `afterId` — then
   `logs_wait(sessionId: <sessionId>, afterId: <afterId>, filter: {subsystems: ["player*"]})`.
   A command that never went out (the device disconnected) is an error that
   starts with "Not sent": `beaver_status()`, then send it again.

### restart — the app restarts and you carry on

1. `commands_send(command: "<restart command from commands_list>", collectLogsMs: 20000)`.
2. The result says `sessionChanged: {from, to}` when the app came back in a
   new session — its process restarted — and holds the logs from the new
   launch. An in-app reload (iOS `app.restart`, a React Native JS reload) or
   a reconnect stays in the same session: no `sessionChanged`. Without
   `sessionId`, `logs_wait` and `commands_send` follow the device; pass
   `sessionId` to stay on one session (you get `sessionEnded: true` when it
   ends: the device isn't back in it within 3 s).
3. `deviceDisconnected: true`: the app hasn't come back — ask the user to
   open it.

### devices — two apps connected at once

1. `beaver_status()` — `devices` lists both, e.g. `"12"` (Alpha on iPhone) and `"14"` (Beta on Pixel).
2. `commands_list(deviceId: "14")` — Beta's commands.
3. `commands_send(deviceId: "14", command: "<command>", collectLogsMs: 5000)`.
4. `logs_query(sessionId: 12, since: "5m")` — reads take a sessionId; a device's live session id is its deviceId.
5. `devices_disconnect(deviceId: "12")` — only when the user asks to drop Alpha. An app whose X-Ray SDK supports close code 4000 stays disconnected until it returns to the foreground or is relaunched; older SDKs may reconnect on their own. With several apps it always needs `deviceId`, even with a default set.

### tv — logs from a smart TV

A TV app (Vizio, Vidaa, other web TVs) has no Beaver SDK: Beaver reads it
over the Chrome DevTools Protocol. The TV's developer mode must be on.

1. Ask the user for the TV's IP address, and the DevTools port if it isn't
   the usual one: Vizio 9555, Vidaa 9226, others 9222.
2. `devices_connect_tv(host: "192.168.1.40", port: 9555, name: "Living room Vizio")`
   — returns its `deviceId` once Beaver reads the TV's page. An error says
   what to check: the address, "no DevTools on that port" (the TV refused
   the port), "Can't reach the TV" (off, asleep or on another network), an
   app open on the TV, or another DevTools window attached (close it). A TV
   already connected, or still connecting, returns its device.
3. `logs_query(sessionId: <deviceId>, since: "5m")` — console lines,
   exceptions (`exception`, with the stack) and log entries; `logs_wait`
   for what comes next. Lines in category `bridge` are Beaver's own: the
   page closed (the app reloaded), the TV stopped answering (asleep, off
   the network; noticed within ~15 s), the TV can't
   be reached. The device stays connected meanwhile and picks the page up
   again; reattaching to the same page skips the lines it already sent.
4. Commands, storage and toolboxes don't reach a TV.
   `devices_disconnect(deviceId: "<deviceId>")` stops reading it.

### remote — drive a TV like its remote

Five kinds of remote under the same tools: LG webOS (Beaver 4.26.0 or
later), Samsung Tizen, Android TV / Fire TV and Apple TV (Beaver 4.28.0
or later), and a second one for Android TV and Google TV that needs
nothing turned on at the TV (Beaver 4.28.0 or later). The TV is found by `host` (its IP address, or its name on Beaver's
list), or by `deviceId`: the address a TV app connects from. No app has to
be connected. Nothing is installed on the TV. A tvOS simulator on this Mac
is an Apple TV whose `host` is its UDID: step 10.

Beaver picks the kind of remote (`driver`) from the connected app's
platform, else from what that address was paired as, else by asking the
address. Pass `driver` to `remote_status` or `remote_pair` when it can't
tell, or says several kinds answer.

An Android TV has two kinds. `androidtv` (ADB) needs Network debugging and
does everything; `googletv` needs nothing turned on and has keys, text,
launch by link (by package id for few apps) and the foreground app. For
an Android TV app's session Beaver uses the kind the TV is paired as; with no pairing, the one that answers there,
and `androidtv` when both do. `driver: "googletv"` chooses the other. A TV
holds one pairing: pairing it as the other kind replaces the first, and
going back means pairing again. `remote_pair` says so and names what is
lost: `willReplace` with a code still to come (without the code the first
pairing stays), `replaced` once it is done. The TV Remote window asks
before it does it. A Fire TV has only `androidtv`.

| TV (`driver`) | before pairing | pairing | its remote can't |
|---|---|---|---|
| LG webOS (`lg`) | nothing | Accept on the TV's prompt | hold a key |
| Samsung Tizen, 2018 or newer (`samsung`) | the TV on (not in standby), on the Mac's subnet | Allow on the TV's prompt | take a screenshot; say which app is in front; list apps (2020 and newer); add to a field's text it hasn't seen |
| Android TV, Fire TV (`androidtv`) | Developer options → Network debugging (Fire TV: Settings → My Fire TV → Developer options → ADB debugging) | "Allow USB debugging?" with **Always allow from this computer** ticked | press EXIT; type anything but printable ASCII; give app titles (ids only); hold a key for a given time before Android 15, or end a hold early |
| Android TV, Google TV with no debugging on (`googletv`) | nothing: it is the remote the Google TV phone app uses (ports 6466 and 6467) | a 6-character code the TV shows (0-9 and A-F), in two calls | take a screenshot; list apps; close an app; press EXIT; launch many apps by package id (a link works) |
| Apple TV (`appletv`) | an Apple TV on the Mac's network, or a booted tvOS simulator on this Mac | a 4-digit code the TV shows, in two calls | close an app; take a screenshot; say which app is in front; press Enter; hold PLAY, PAUSE, REWIND or FAST_FORWARD; keys a Siri Remote lacks; a simulator doesn't list its apps either |

What a TV's remote can't do answers "unsupported" with what to use instead:
don't retry it. `remote_status` lists each TV's `capabilities` and `keys`.

1. `remote_status()` — connected TV apps of these kinds and the TVs on
   Beaver's list, with their names and models (a TV says its model when it
   pairs or answers `remote_status(host: …)`),
   whether each answers, is paired and says it is on (`power`); one that
   doesn't answer has a `problem` (if it names Local Network, macOS keeps Beaver off the network:
   the user turns Beaver on in System Settings → Privacy & Security → Local
   Network; if it says an Android TV or Fire TV accepts a connection and
   closes it at once, the user turns the TV's network debugging off and on
   again, or disconnects another computer's `adb`).
   `remote_status(deviceId: "<id>")` for one: once paired, its
   `driver`, model, `capabilities` and key names, and its foreground app on
   LG and Android TV.
2. Not paired? Ask the user to be at the TV, then `remote_pair(host:
   "192.168.1.68")`. An LG, Samsung or Android TV shows a prompt and the
   call waits up to 50 s for the person to accept. An Apple TV shows a code
   instead and the call returns `codeNeeded` at once: ask the user for the
   code and call `remote_pair(host: "192.168.1.68", code: "1234", driver:
   "appletv")` right away (the TV keeps a code up only briefly; a wrong code
   or a late one means starting again). A TV paired as `googletv` shows a
   6-character code (0-9 and A-F) the same way: `remote_pair(host:
   "192.168.1.68", driver: "googletv")`, then `remote_pair(host:
   "192.168.1.68", driver: "googletv", code: "4A7F0C")`, the code as a
   string. A mistyped code is refused on the Mac and nothing is sent: the
   TV still shows its code, so ask for it again and send it. A code the TV
   refuses means starting again. Between the two calls send that TV nothing
   else: a call through another kind of remote it is paired with (an
   Android TV over ADB) takes the code off its screen and ends the
   pairing. Once per TV; later calls say
   "already paired". The code never appears in results or the Agent panel.
3. `remote_press(host: "192.168.1.68", keys: ["DOWN", "DOWN", "OK"],
   collectLogsMs: 3000)` — the keys in order, 500 ms apart (`delayMs`; 1000–1200
   ms all arrived on a webOS 4.0 TV, so raise it if keys go missing), and what
   the app logged meanwhile. Keys aren't acknowledged: the result says "Sent",
   not that the app reacted, so check the events or take a screenshot. At most
   30 keys and 45 s per call; split longer sequences. On Android 11 and
   older each key takes most of a second, so a long sequence can stop at
   45 s. A failure names the keys that went: don't repeat them. HOME and
   EXIT leave the app. So does INPUT, the TV's next source: on an LG the
   next connected input, elsewhere whatever the TV's own button does (a
   list of sources, the next one, or nothing on a box with no inputs), and
   the keys after it go to what is on screen then. An Apple TV has none.
   Keys sent while
   the app shows its splash are lost: wait for the app first (its session
   connecting, or a screenshot). A call whose client dropped stops between
   keys: the keys already sent stay sent, so after a dropped call check the
   screen before repeating anything.
   **A long press** (Beaver 4.28.0 or later): `remote_press(host:
   "192.168.1.68", keys: ["OK"], holdMs: 1000)` holds the key for that long,
   500 to 5000 ms, with exactly one key per call. Use it for what an app
   does on a long OK or a held arrow (a context menu, seeking); short
   presses in a row are not the same to an app. It works where
   `remote_status` lists `hold` among the `capabilities`: not on an LG TV,
   and not with an Apple TV's play keys. Over ADB the time counts on
   Android 15 and newer; an older one picks the length itself, and Android
   12 and older let go of the key at once, so an app that times the press
   itself (a launcher) may not see a long press at all. The result
   (`timedByTV`) says so. The same TV paired as `googletv` holds the key
   for real. Beaver always lets go of the key,
   also when the call is cancelled. "May still be down" means the TV went
   away in the middle: look at the TV, a short press of the same key may
   release it.
4. `remote_type(host: "192.168.1.68", text: "news", submit: true)` — into the
   field the TV's on-screen keyboard is open for (focus it first with
   `remote_press`; a focused field in a Zapp app opens the TV's keyboard).
   Success means sent, not typed. The text never shows up in results or the
   Agent panel; it crosses the local network unencrypted on an Android TV /
   Fire TV, and on an LG TV that only offers plain `ws`. Per kind:
   - LG: with no field focused the TV takes the text silently, so check
     with `remote_screenshot`.
   - Samsung: the TV's keyboard must be open (focus the field and press
     OK), and text **replaces** what the field holds: send the whole text
     with `replace: true`. Without it Beaver adds to the field only when it
     has seen the field's text since connecting, and never to a password.
     With no keyboard open Beaver refuses the text only if it saw the
     keyboard close; otherwise the TV takes it silently (a 2018 TV did), so
     check on the TV or in the app's logs.
   - Android TV / Fire TV: printable ASCII only (other text is refused
     before anything is sent: use the TV's on-screen keyboard through
     `remote_press`). `replace: true` clears up to 200 characters.
   - Google TV (`googletv`): the text goes in at the cursor of the focused
     field, any characters; `replace: true` clears the field with
     Backspace keys first: as many as the TV says the field holds, none
     for a field it says is empty, 200 when it doesn't say, and then the
     call takes about 4 s (the TV works through the keys before the text
     goes in). `confirmedByTV: true`: the TV showed the text in
     its field. `false`: the text was sent and the TV said nothing of it;
     another remote connected to the same TV (a phone) can hold its
     keyboard, so ask the user what the field shows. Seen on a SHIELD:
     while NVIDIA's SHIELD TV app is open on a phone, Beaver's keys and
     launches work, its text goes nowhere, and `foreground` (also a
     launch's `confirmed`) is stale. Calling again or pairing again doesn't
     help: ask the user to close the app on the phone, then type again.
     The TV Remote window says in its message line when the TV didn't
     confirm a text. `replace`
     clears from the end of the field: where the app keeps the cursor
     elsewhere (the Play Store's search after LEFT), what is right of it
     stays. If the TV hasn't named
     a text field since Beaver connected, or says the field holds something
     else, the call says the text may not have landed: check in the app's
     logs. Some TVs show "Use keyboard on mobile device screen" while
     Beaver is connected.
   - Apple TV: only while a text field has focus (otherwise the call says
     so). No Enter: `submit: true` is refused before anything is typed, so
     leave it out and move to the keyboard's Done key with `remote_press`.
5. `remote_screenshot(host: "192.168.1.68")` — the screen as an image (a
   1920×1080 JPEG in 3–4 s on a webOS 4.0 TV; a PNG from Android), also
   saved under Beaver's caches folder (`path`). Unprotected video is
   captured; protected video may be black. LG and Android TV / Fire TV
   only: on a Samsung TV, an Apple TV or a `googletv` TV read the screen
   through the app instead (its X-Ray `ui` toolbox, `toolboxes_list()`).
6. `remote_app(host: "192.168.1.68", action: "close")` then
   `remote_app(host: "192.168.1.68", action: "launch")` — restart the app
   under test (`appId` defaults to the app of the session from that TV; with
   only `host`, take it from `remote_status(host: …, apps: true)`). Closing
   ends its session; `beaver_status()` shows the new one once it connects.
   Success is what the TV answered, not that the app is on screen (an id
   that never came to the front still succeeded): check `remote_status`'s
   `foregroundApp` (LG, Android TV) or wait for the app's session. An app
   id is the package id on Android, the store's numeric id or the Tizen
   `<package>.<name>` id on Samsung, the bundle id on Apple TV. An Apple TV
   can't close an app: `remote_press(keys: ["HOME"])` leaves it, and the
   app's own `app` toolbox restarts it. A `googletv` TV only launches: a
   package id, or a link (`https://…`); a package that isn't installed
   opens its store page. This TV answers no launch, so Beaver watches
   which app comes to the front for 4 s: `confirmed` says whether the one
   you asked for is in front (for a link: whether another app came),
   `foreground` which app is in front. An app that was in front already
   is `confirmed: true` at once, and the summary says Beaver saw no
   change. A launch by package id goes through the Play
   Store, which no longer opens many apps that way: with `confirmed: false`
   launch a link the app handles instead (a Zapp app's own scheme, from
   `scheme_build`), or pair the TV as `androidtv`, whose launch by package
   id works. If the TV ends the connection during a launch, Beaver
   connects again and goes on watching there; an answer that still isn't
   confirmed then starts with that, since the launch may not have reached
   the TV: send it once more. Closing and the app list answer "unsupported"
   and name `driver: "androidtv"`. "Refused the launch": ask the user to
   open the app with the TV's own remote; one that doesn't open there
   either (an expired build, say) has to be reinstalled.
7. "It may have gone through": the request went out and the TV's answer
   never came. Look first (`remote_screenshot`, `remote_status`'s
   `foregroundApp`, or `beaver_status()` for the app's session; on a
   Samsung TV or an Apple TV, what the app logged: `logs_query(since:
   "1m")`); repeating the call could press the key or type the text twice.
8. Name the TVs (Beaver 4.28.0 or later): `remote_pair(host: "192.168.1.68",
   name: "Living room")`, or `remote_tv(action: "save", host:
   "192.168.1.68", name: "Living room")` for one already paired. Then
   `remote_press(host: "Living room", keys: ["OK"])`, whatever its address.
   A name means one TV. When the TV got another IP address:
   `remote_tv(action: "move", host: "Living room", newHost:
   "192.168.1.70")`; it stays paired. `remote_tv(action: "forget", host:
   "Living room")` deletes its key: only when the user asked. The user sees
   the same list in Window → **TV Remote**.
9. "Busy": another call or a click in Beaver holds the TV — call again in a
   moment. "Runs on this Mac": that device is an iPhone simulator, a browser
   or a local build, not a TV; pass the TV's `host`. "Is iOS 18, which has
   no TV remote in Beaver": the device is no kind of TV Beaver drives; pass
   a TV's `host`.
10. A tvOS app in a simulator on this Mac (Beaver 4.28.0 or later) is driven
    like an app on an Apple TV, and nothing goes over the network.
    `remote_status(deviceId: "<id>")` finds the simulator the app runs in,
    whichever others are booted; its `host` is the simulator's UDID, which
    also works with no app connected: `remote_app(host: "<UDID>", action:
    "launch", appId: "com.example.app")` (`xcrun simctl list devices booted`
    lists the UDIDs). Pair once per simulator: `remote_pair(deviceId:
    "<id>")` puts a 4-digit code on the simulator's screen a second or two
    later; read it with `xcrun simctl io <UDID> screenshot /tmp/code.png`
    (or ask the user, who sees it in the Simulator window), then
    `remote_pair(deviceId: "<id>", code: "1234")`. `xcrun simctl erase` makes the simulator forget Beaver:
    pair again. Keys, text and a launch work as on an Apple TV. A
    screenshot, closing an app and the app list answer "unsupported" with
    the `simctl` command that does it. "Can't tell in which simulator": the
    app reaches Beaver through another process (a proxy), so pass the UDID
    as `host`. "Can't reach the tvOS simulator": it isn't booted, or the
    UDID is wrong. A paired simulator is on Beaver's list of TVs: name it
    with `remote_tv(action: "save", host: "<UDID>", name: "Sim")`, and
    `remote_tv(action: "forget", host: "<UDID>")` removes one that was
    deleted. Its address can't be moved.
11. `remote_power(host: "192.168.1.68", action: "off")` turns the TV off.
    Only when the user asked for it: nobody may be near it, and Beaver
    can't always turn it back on. The result says which (`canTurnOn`).
    The app's session on that TV ends. The TV confirms nothing: the result
    says "sent", or that the TV is off already and nothing was sent. For
    20 s after a power off another one isn't sent (`toldJustNow`): it could
    turn a TV that is still turning off back on. An LG that doesn't say
    whether it is on is sent nothing either; call again.
    `POWER` in `remote_press` is refused, so it can't end a sequence by
    accident. An Apple TV may turn off the TV it is plugged into along
    with it, and turn it on again, if that TV's settings let it (HDMI-CEC).
12. `remote_power(host: "192.168.1.68", action: "on")` turns a TV on
    (Beaver 4.28.0 or later), and waits up to 30 s for it to say so. A TV
    that is on already gets nothing. Works when `remote_status` says
    `canTurnOn: true`: this Mac is on the TV's network, and Beaver has
    reached the TV once while it was on, which is how it learns the TV's
    hardware address (for a TV it hasn't, the Mac's own network table is
    read, which has the address if the Mac talked to the TV lately); or the TV still answers and has a command of its own
    (Apple TV, Android TV, Google TV). `noAnswerYet`: call `remote_status`
    in a few seconds; if the TV stays off, ask the user to check its
    setting: Samsung "Power On with Mobile", LG "Turn on via Wi-Fi" (Mobile
    TV On), Android TV "Remote start" or a network standby. "Doesn't know
    its MAC address yet" (and this Mac's network table has lost it too):
    the user turns the TV on by its remote once, and any `remote_status`
    that reaches it is enough for the next time. "Isn't
    on this Mac's network": the TV must be saved by its IPv4 address on the
    Mac's own network (not a host name, not across a router or a VPN);
    nothing is learned or sent otherwise. An LG or older Samsung TV that
    doesn't say whether it is on reads `power: "unknown"`, and "on" sends
    it the packets all the same (outcome `sent`). The
    app under test doesn't come back by itself: `remote_app(action:
    "launch", appId: …)`.

### toolboxes — use what the app offers beyond commands

1. `beaver_status()` — pick the app; with several, `devices_set_default(deviceId: "14")` so you can omit `deviceId`.
2. `toolboxes_list()` — its toolboxes, e.g. `storage (7)`, `app (3)`, `debugfeatures (2)`.
   Some do what Beaver's own tools do. Use Beaver's first:
   - **Logs:** `logs_query` / `logs_facets` read the whole session, with ids, filters and links. The app's `logs.tail` / `logs.facets` read only its in-memory buffer; use them for what it logged before it connected.
   - **Storage:** `storage_snapshot` / `storage_set` / `storage_delete` check the app applied a change and show it to the user. The app's `storage.set` is the one for a value with spaces or line breaks, which `storage_set` can't send; then call `storage_snapshot()` so Beaver sees it.
   - **Commands:** `commands_send` collects the logs a command causes (`collectLogsMs`); the app's `console.*` doesn't.
   - `app.info` / `build.plugins`: Beaver asked when the app connected, see `app_info`.

   `toolboxes_list(toolbox: …)` marks each such tool with "↳ Beaver: …", and `tools_call`'s `Next:` names Beaver's call.
3. `toolboxes_list(toolbox: "storage")` — each tool's arguments.
4. `tools_call(name: "storage.get", arguments: {key: "volume"})` — the app's answer. The summary names the app (`(default)` when the default picked it); Next's `logs_wait(sessionId: …)` reads that app's logs. `tools_call` is marked destructive, so clients that honor destructiveHint ask the user to confirm: app tools can delete data or restart the app.
5. `tools_call(name: "app.restart")` may time out or report a disconnect: the app drops the connection first, so it may still have run. `beaver_status()` shows it back in a new session; the default follows it. The Agent panel notes the drop. An error that says the call didn't reach the app is different: nothing ran, so the same call can be sent again.
6. `toolboxes_list(deviceId: "beaver")` and `tools_call(deviceId: "beaver", name: "logs.query", arguments: {since: "5m"})` — Beaver's own tools the same way (`"beaver"` in any case). Beaver's destructive tools aren't listed there: call them directly. A Beaver tool reached through `tools_call` is marked destructive too (the hint is `tools_call`'s), so call Beaver's tools directly to avoid a confirmation.

### player — drive the app's player

The same tools the Log feed's Player block uses (D99); apps on QuickBrick v16.0.0-rc.108 or later.

1. `toolboxes_list(toolbox: "player")` — `state`, `play`, `pause`, `seek`, `offset`, and from QuickBrick v16.0.0-rc.122 (v15: after 15.1.21) `next`. No `player` toolbox: the app's QuickBrick is older.
2. `tools_call(name: "player.state")` — `active`, entry, `position`/`duration` in seconds, `playing`, `ad`, `live`; QuickBrick v16.0.0-rc.122 or later (v15: after 15.1.21) adds `seekableDuration`, `contentPosition`/`contentDuration`, `drm`, `lastError`, `plugin` (the player plugin's id, e.g. `QuickBrickPlayerPlugin`, `quick-brick-player-brightcove`) and `engine` (the default player's web engine: hls.js, dash.js, shaka, video.js), `next` (what Play Next would play, or null when the item has no play-next feed; it is there from the start of the item). Live with `seekableDuration` > 0 is DVR. Don't seek a live stream with `seek`: engines count live positions differently (native players back from the live edge); use `offset`, as the app's own controls do.
3. `tools_call(name: "player.pause")`, then `tools_call(name: "player.seek", arguments: {position: 600})` (negative counts from the end) or `tools_call(name: "player.offset", arguments: {seconds: -10})`. Read `player.state` again: SSAI may snap a seek back to the break before it. `tools_call(name: "player.next")` plays `next` the way the Play Next overlay does.
4. `logs_wait(sessionId: <from the result>, afterId: <its latestEventId>, filter: {subsystems: ["*player*"]})` — what the player logged about it.
5. "No JS handler is registered for 'player.state'" while `toolboxes_list` lists it: the app bundles two copies of quick-brick-xray (often one under quick-brick-iterable) and the wrong one answers. Every React toolbox is affected; tell the user it's the app's build: quick-brick-iterable 0.5.1 or later stops pulling the second copy, and quick-brick-xray 2.76.5 or later shares one handler registry between copies (all copies must be that new).

### organise — bookmarks, saved filters, a clean screen

1. `bookmarks_list()` — events and requests the user bookmarked.
2. `bookmarks_set(eventId: <id>)` or `bookmarks_set(networkId: <id>)` — mark
   what you found; `on: false` removes the mark.
3. `filters_list()` — their saved filters; reuse one's conditions in
   `logs_query`. The user applies the first nine with ⌘1…⌘9 (alphabetical).
4. `filters_save(name: "Auth problems", filter: {minLevel: "warning", subsystems: ["*auth*"]})`
   — the user can pick it in the Log feed; `filters_delete(name: "Auth problems")`.
   `filters_save(name: "Auth problems", default: true)` makes Beaver start
   from it at launch and when a device connects; `default: false` undoes it.
5. `logs_clear()` — before the user reproduces something: the viewed Log feed
   hides what's there now. Nothing is deleted; note the `watermark` and use
   `logs_wait(afterId: <watermark>)`.

### files — a customer sent a log file

1. `sessions_import(path: "~/Downloads/customer.json")` — a Beaver or
   zapp-support export, or a HAR. The result has the new `sessionId`; the
   user's window doesn't move.
2. `logs_facets(sessionId: <id>)`, then investigate as in `investigate`.
3. `sessions_export(sessionId: <id>, path: "~/Desktop/errors-only.json", filter: {minLevel: "error"})`
   — the same file format, both ways. `format: "har"` writes the requests.
   An existing file is never replaced unless you pass `overwrite: true`.
4. `sessions_delete(sessionId: <id>)` when the user asks to remove it
   (not the live session while the device is connected);
   `sessions_delete(all: true)` removes every session.
5. Imported sessions stay until deleted. Other sessions older than
   `retentionDays` in `beaver_status()` go on their own unless they have a
   bookmark: to keep one, `bookmarks_set(eventId: <id>)` in it, or tell the user
   the setting is in Beaver → Settings… → General.

### issues — what's broken in this session

Beaver 4.18.0 or later.

1. `issues_list()` — the session's warnings and errors grouped by signature:
   `ERROR ×41 com.app/auth: Token refresh failed: <n> (first #812 …, last #9120 …)`.
   Numbers, UUIDs, hex ids, times and URL query values are normalised, as in
   `sessions_compare`. `minLevel: "error"` for errors only. Signatures the
   user ignored as known noise are left out and counted;
   `includeIgnored: true` lists them.
2. `logs_get(ids: [<firstId>])` — the first occurrence in full.
3. `logs_query(filter: <the issue's filter>)` — every event of that issue:
   each row carries `filter: {minLevel, subsystems: [<subsystem>], pattern}`,
   which shows exactly its events (`pattern` works in any filter).
4. `ui_show(tab: "issues")` points the user at the Issues tab;
   `ui_show(filter: <the issue's filter>, select: "first")` at one issue's events.
5. The user says one is expected noise: `issues_ignore(signature: "<signature>")`
   hides it in every session of that app (bundle id, else app name);
   `ignored: false` brings it back. It's their setting — don't ignore on your own.

### compare — "why does it fail on 4.6 but not on 4.5?"

1. `sessions_list()` — find a session that works (4.5, or device A) and one
   that fails (4.6, or device B), **of the same app**: two different apps
   (another bundle id) don't compare. No session that works? Ask the user to
   record one, or import one: `sessions_import(path: …)`.
2. `sessions_compare(a: <works>, b: <fails>)` — log lines only in one side,
   compared by pattern (`Loaded <n> items in <n>ms`: numbers, UUIDs, hex
   ids, times and URL query values don't count), warnings and errors per
   subsystem (▲ = more in b), requests only in one side (`GET host/users/:id`),
   requests whose status class or median duration changed (×2 and
   100 ms or more), storage keys that differ between the two sessions'
   latest snapshots (per layer, with the fields inside JSON values), and App
   Info that differs (versions, Zapp ids, device, plugin versions).
   `sections: ["storage"]` for one part; `limit` for longer lists.
3. Each line has an id: `logs_get(ids: [<firstId>])`, `network_get(id: <firstId>)`,
   or `logs_query(sessionId: <b>, filter: {subsystems: ["<subsystem>"]})`
   for the context around it.
4. Storage within one session (what login wrote): `storage_diff(sessionId: <b>)`;
   everything about one side: `app_info(sessionId: <b>)`.
5. Tell the user what changed first, with ids; the user sees the same in
   Sessions → right-click a session → **Compare with**.

### review-errors — go through the errors with the user

1. `issues_list(minLevel: "error")` — the errors already grouped by cause
   (recipe `issues`). For a time window instead:
   `logs_facets(filter: {minLevel: "error"}, since: "1h")`.
2. `logs_query(filter: {minLevel: "error"}, since: "1h", limit: 500)` — the
   lines themselves.
3. `journal_note(text: "3 causes: token expired ×41, feed 500 ×12, player timeout ×3", links: [{eventId: <first of each cause>}, …])`
   — the user clicks a link to open that event.
4. Found the cause and the user must look now?
   `journal_note(level: "attention", text: "Login fails: the refresh token expired", links: [{eventId: <id>}, {networkId: <id>}])`
   — a toast with **Show**, and a macOS notification when Beaver is in the
   background. Use `attention` only for that.

### notifications — the user doesn't get notified

1. `beaver_status()` — `notifications` is `allowed`, `denied`,
   `notDetermined` or `muted`.
2. `journal_note(level: "attention", …)` returns `notified: false`, a
   `reason` and `howToEnable`. Tell the user in chat, word for word:
   System Settings → Notifications → Beaver → Allow Notifications (style:
   Banners). The Agent panel shows the same path with a button.
3. `muted`: the user turned agent notifications off in Beaver's Agent panel
   on purpose; don't ask them to change it.

### watch — while someone tests, for minutes to hours

1. `watch_start(name: "player errors", filter: {minLevel: "error", subsystems: ["player*"]}, notify: {atCount: 10})`
   — counting starts now. `notify` tells the **user** (an attention note and
   a notification); you are not woken. Without `sessionId` the watch follows
   the device into its new sessions (a process restart); other devices'
   sessions never count.
2. Your turn may end; later, `watch_status(name: "player errors")` — matches,
   first and last ids, counts per level, subsystem, category, whether it fired.
3. `logs_query(afterId: <startId>, filter: {…same…}, order: "oldest")` for the
   lines themselves.
4. `watch_stop(name: "player errors")` — final status. Watches live until
   Beaver quits.

### ui — point the user at something

Everything here happens in the background: Beaver's window changes where it
is, and nothing takes focus. Pass `reveal: true` only when the user asks to
see it.

1. `ui_state()` — what the user is looking at now.
2. `ui_show(filter: {minLevel: "error", subsystems: ["*auth*"]}, select: "first")`
   — the Log feed, filtered, first match selected. `filter` takes the same
   keys as `logs_query`.
3. `ui_show(networkFilter: {status: "errors"}, select: "first")` — the first
   failing request. One method, one status and one host at a time.
4. `ui_show(storage: {layer: "secure", search: "token"})` — the keychain,
   searched.
5. The user says "show me": `ui_show(reveal: true)`. "Next one":
   `ui_show(select: {eventId: <next id>})` — it opens the event's session if
   needed.
6. An event or request hidden by the user's filter fails with the call that
   shows it. `filter: {}` shows every event, including ones the user cleared
   from view.

### schemes — a deep link into the app

The Scheme Generator tab builds every link the apps handle: QuickBrick's
`open` and `present`, the native `xray`, `generateNewUUID` and
`externalLinkAccount`, and any plugin host. Nothing here needs a device,
but a session tells you the app's scheme.

1. `scheme_build(screenType: "movie", id: "42")` — `aio://open?type=movie&id=42`
   for a connected app whose scheme is `aio`: without `scheme`, Beaver reads
   the app's own from the session's storage (`applicaster.v2.urlScheme`;
   `sessionId` picks another session). The summary says where it came from,
   or that `myapp` is a placeholder — then ask the user, or pass
   `scheme: "…"`.
2. Pick what the link does (the result's `does` says it in a sentence, as
   the form does under its template picker):
   - a screen: `screenType` (content type), `screenId`, or `template:
     "feed-content"` with `feedUrl` and `id` or `position` (from 1).
     Optional `state` (inline; fullscreen is the default), `title`, and
     `params` — `open` passes unknown ones to the screen.
   - `template: "present"` — `feedUrl` (sent base64), `screenId`, `id`,
     `resumeTime`; `pushScreen: true` pushes instead of replacing.
   - `linkUrl: "https://…"` — a web page in the app (`contentType`,
     `showNavBar`).
   - `layoutId: "…"` — reload the app with another layout (rivers
     configuration). The one web link that works on every web platform;
     other `mode: "web"` links open a screen on Vizio only.
   - `xrayAction: "connect"` — the device connects to this Beaver
     (remote assistance; debug and TestFlight builds), `pinCode: 1234` for
     release builds; also `logger`, `share-log`, `export-logs`,
     `export-storages`, `enable-websocket`, and settings `fileLogLevel`,
     `showXrayFloatingButton`, `shortcutEnabled`, `mcpServerEnabled`.
   - `template: "reset-uuid"` (new device id, the app asks first),
     `template: "external-account"`.
   - `host: "plugin", params: {pluginIdentifier: "…"}` — a plugin's host.
3. The user wants to see it or scan it: `scheme_build(show: true, …)` fills
   the form on screen and switches to the tab, in the background; the keys
   you pass change the form, the rest stays (`reset: true` starts empty).
   `reveal: true` also brings Beaver forward. `ui_show(tab: "schemes")` just
   opens the tab; `ui_state()` returns the form and its URL.
4. The user asks to copy it: `scheme_build(copy: true, …)` puts the URL on
   their clipboard, like the Copy button. Only when asked — it replaces
   what they copied.
5. `scheme_build(xrayAction: "connect", qrFile: "~/Downloads/connect.png")`
   — a QR code to scan with the device.
