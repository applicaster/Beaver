# Samsung Tizen network remote: wire spec for a native client and a fake TV

Researched 2026-12-12 from source and captures only. No TV was contacted. Samsung publishes no reference
for `samsung.remote.control` or `/api/v2/applications`; its Smart View SDK docs cover only the SDK APIs
(searched developer.samsung.com). Everything below therefore comes from client code, captures and one
firmware decompile. "Tested" means the source says it ran the call against a real TV.

## Sources (short tags used below)

| Tag | Source | Kind |
|---|---|---|
| JS | `tester-army/runner/drivers/samsung-remote.js`, `samsung.js` (ours) | our client |
| STV | xchwarze/samsung-tv-ws-api `master`: `samsungtvws/{remote,connection,rest,event,helper}.py`, `COMMANDS.md`, `README.md` | Python lib (HA dependency) |
| STV-fx | same repo, `tests/fixtures/*.json` | recorded TV messages |
| STV#n | same repo, GitHub issue n | field reports |
| HA | home-assistant/core `dev`, `homeassistant/components/samsungtv/{bridge,const,media_player}.py` | integration |
| OH | openhab-addons `main`, `bundles/org.openhab.binding.samsungtv/.../protocol/{WebSocketRemote,WebSocketV2,WebSocketBase,RemoteControllerWebSocket,KeyCode}.java` | mature binding |
| SMART | ollo69/ha-samsungtv-smart `custom_components/samsungtv_smart/api/samsungws.py` | HA custom integration |
| DEC | TheFab21/ha-samsungtv-smart `notes/QN55LS03FAFXZA/{WEBSOCKET_DECOMPILED,RPC_INTERNALS}.md` | decompile of `msf-server`, 2025 Frame, Tizen 9.0 |
| COUCH | HelgeSverre/couch-remote `docs/PROTOCOL.md`, `Sources/TVKit/{TVRest,RemoteChannel}.swift` | tested on QE55Q65AAUXXC (2021, Tizen 6.0) |
| DOB | dobrou/dobrou.github.io `tv/remote.html` | raw captures in comments |
| HB | tavicu/homebridge-samsung-tizen `src/protocols/websocket.ts`, `src/lib/remote.ts`, issue #771, docs "common issues" | plugin |
| A2S | Apps2Samsung/Apps2Samsung `Apps2Samsung.Core/Remote/{SamsungRemoteClient,SamsungRemoteKeys}.cs` | field notes in comments |
| GC | guilhermechapiewski/samsung-simple-remote-ios-app `docs/protocol-notes.md` | tested on a 2022 model |
| TT | PolCarva/tele-teclado `src/brands/samsung.ts` | client with IME echo handling |
| SAM | developer.samsung.com/smarttv/develop/specifications/tv-model-groups.html | Samsung, official |
| OHF | community.openhab.org/t/samsung-tv-binding-beta/130551, page 15 and post 286 | certificate dumps |
| KB | kb-applicaster `samsung-tizen-device-control` | our KB |

---

## (a) Connection and pairing, wire steps

1. **Probe.** `GET http://<tv>:8001/api/v2/`, no auth (STV rest.py:53-55; KB). The same document is served at
   `https://<tv>:8002/api/v2/` (STV#24 log: `GET /api/v2/` on 8002 → 200, `"uri":"https://10.1.1.200:8002/api/v2/"`;
   STV connection.py:75-85 builds REST URLs as https on 8002). Treat the host as a Samsung TV only if the body is JSON
   with `type` (or `device.type`) `"Samsung SmartTV"` (TT samsung.ts deviceInfo; A2S SamsungRemoteClient.cs:80 notes
   router admin UIs also answer on 8001, with HTML).
2. **Pick the transport.** If `device.TokenAuthSupport == "true"`, use `wss://<tv>:8002`, otherwise `ws://<tv>:8001`
   (JS:189-190; STV connection.py:58-73 sends the token only when the port is 8002). 2016-2017 sets without token auth
   use 8001 and never prompt (COUCH PROTOCOL.md:95; TT samsung.ts:39). 2014-2015 H/J sets need the encrypted PIN
   protocol on port 8000 (HA bridge.py:100-160): out of scope.
3. **Open the channel.**
   `GET /api/v2/channels/samsung.remote.control?name=<base64(UTF-8 name)>[&token=<token>]` with a normal RFC 6455
   upgrade (STV connection.py:61-73, helper.py:52-56). Clients send `Connection: Upgrade` (STV connection.py:155-157).
   HB disables SNI (`servername: ''`, websocket.ts:109-113). A2S says a TV *in standby* rejects keys unless the
   header is `Connection: Upgrade,Keep-Alive` (SamsungRemoteClient.cs:236-237).
4. **TLS.** The 8002 certificate does not chain to a public CA and has no SAN, so validate it yourself (see section 8 below).
5. **Events before the answer.** Before its verdict the TV can send `ed.edenTV.update`, `ms.voiceApp.hide`,
   `ms.remote.touchEnable` or `ms.remote.touchDisable`. Skip them and keep waiting (STV event.py:29-34; STV#193 saw
   touchEnable/touchDisable before connect five times in a row while the TV browser was in front).
6. **Verdict.** It is one of these:
   - **Allowed or already paired:**
     `{"data":{"clients":[{"attributes":{"name":"V2ViUmVtb3Rl"},"connectTime":1678283059081,"deviceName":"V2ViUmVtb3Rl","id":"1651562-…","isHost":false}],"id":"1231232-…","token":"56468986"},"event":"ms.channel.connect"}`
     (DOB remote.html:104). `data.id` is this connection's id, and `clients[]` lists the clients on the channel.
     `data.token` is present on token-auth sets. It can be a JSON **number** (STV-fx `event_ms_channel_connect.json`:
     `"token": 123456789`), so parse it as string-or-number. A first pairing returns a token. A reconnect may return a
     different one: HA saves it when it changes (bridge.py:708-716), and A2S says tokens are "renewed from time to
     time" (SamsungRemoteClient.cs:486). Store whatever arrives.
     SMART also checks that `clients[]` contains an entry with `deviceName == base64(name)` and `id == data.id`, and
     reads up to 3 `ms.channel.connect` frames before giving up (samsungws.py:463-480, 1035-1051).
   - **Denied (Deny pressed, or the name is on the TV's deny list):** `{"event":"ms.channel.unauthorized","from":"host"}`
     (STV-fx; COUCH PROTOCOL.md:103 says "Deny sends `ms.channel.unauthorized`", tested). STV and JS close the socket
     and fail (STV connection.py:168-170).
   - **Timed out:** `{"event":"ms.channel.timeOut"}` (STV#184). It is seen in three cases:
     - nobody answered the prompt (A2S SamsungRemoteClient.cs:501-502);
     - the TV is asleep (HA bridge.py:684-685, "the TV is probably asleep");
     - the client is on another subnet or VLAN. Here it comes about 10 s after connecting, or after 0.1 s on a raw
       client, even with a valid token, and no prompt is shown (HB #771; STV README "Subnet / VLAN"). The same was
       reported for an Odyssey G8 after a firmware update (STV#184).

     After a channel timeout OH sees close code 1002 ("invalid close code", WebSocketBase.java:87-89).
   - **Nothing:** a TV in standby keeps 8002 open but never sends `ms.channel.connect` (A2S SamsungRemoteClient.cs:221-225).
     A pending prompt also means silence. Clients wait about 30 s: OH logs "accept the connection on the TV within 30
     seconds" (RemoteControllerWebSocket.java:246-249), HA uses 31 s "because waiting for auth popup is just an open
     socket" (bridge.py:568-571, const.py:31), and samsungctl waits 30 s.
7. **After the connect.** Send commands as text frames (catalogue below). Answer TV pings with pongs. The TV pings the
   client and does not answer client pings (SMART samsungws.py:506-507). HB drops the socket after 8 s without a ping
   or message ("6 ping + 2 for safety", websocket.ts:7-8). SMART uses 10 s (samsungws.py:50, 889-891).
8. **TV settings that change step 6.** Settings → General (newer: General & Privacy) → External Device Manager →
   Device Connection Manager → Access Notification: First Time Only, Every Time, or Off. The Device List there holds
   allowed and denied clients. STV README ("Samsung TV keeps asking for permission") says the default on newer
   TVs is to ask on every connection attempt, and HB docs say a stored Deny persists.

## (b) Message catalogue

### Client → TV, on `samsung.remote.control`

| Purpose | Literal JSON | Source |
|---|---|---|
| Key tap | `{"method":"ms.remote.control","params":{"Cmd":"Click","DataOfCmd":"KEY_ENTER","Option":"false","TypeOfRemote":"SendRemoteKey"}}` | STV remote.py:80-88; JS:28-29 |
| Key down / up | the same with `"Cmd":"Press"` / `"Cmd":"Release"`. While a key is held the TV repeats it (about 10/s on 2022, GC:107-110). Every Press needs its Release. | STV remote.py:91-110; COUCH PROTOCOL.md:111 |
| Text | `{"method":"ms.remote.control","params":{"Cmd":"<base64 UTF-8 text>","DataOfCmd":"base64","TypeOfRemote":"SendInputString"}}`. The base64 goes in **`Cmd`**; `DataOfCmd` is the literal `"base64"`. | STV remote.py:236-246; OH WebSocketRemote.java "Text" case; COUCH PROTOCOL.md:133 |
| Text done | `{"method":"ms.remote.control","params":{"TypeOfRemote":"SendInputEnd"}}`. It presses the keyboard's Done. | STV remote.py:249-251; COUCH PROTOCOL.md:134-137 |
| "Typing starts" | `{"method":"ms.channel.emit","params":{"event":"custom.remote.textReceived","to":"broadcast"}}`, sent once before the first text of a keyboard session ("Some TVs require this broadcast before accepting text") | STV remote.py:68-75, 377-386; TT samsung.ts:100-101 |
| Pointer | `{"method":"ms.remote.control","params":{"Cmd":"Move","Position":{"x":120,"y":-40,"Time":"0"},"TypeOfRemote":"ProcessMouseDevice"}}`; also `LeftClick` / `RightClick`. Only works while the TV has sent `ms.remote.touchEnable`. | COUCH PROTOCOL.md:123-128; OH WebSocketRemote.java sendKeyData |
| Installed apps | `{"method":"ms.channel.emit","params":{"event":"ed.installedApp.get","to":"host"}}` | STV remote.py:41-48 |
| Eden app | `{"method":"ms.channel.emit","params":{"data":"","event":"ed.edenApp.get","to":"host"}}`. The reply shape is not documented anywhere I found. | samsungctl remote_websocket.py:289-295; OH ignores the reply |
| Launch | `{"method":"ms.channel.emit","params":{"event":"ed.apps.launch","to":"host","data":{"action_type":"DEEP_LINK","appId":"<id>","metaTag":""}}}`. `action_type` is `DEEP_LINK` for `app_type` 2 and `NATIVE_LAUNCH` otherwise. The browser takes `appId:"org.tizen.browser"`, `NATIVE_LAUNCH`, `metaTag:<url>`. | STV remote.py:50-66, 352-354; SMART samsungws.py:1130-1177 |

The TV rejects custom `ms.channel.emit` events whose name starts with `ms.`; `params.event` and `params.to` must be
strings (DEC WEBSOCKET_DECOMPILED.md:56; RPC_INTERNALS.md:72-77).

### TV → client

| Event | Literal JSON | Meaning |
|---|---|---|
| `ms.channel.connect` | see (a) 6 | accepted; carries the token |
| `ms.channel.unauthorized` | `{"event":"ms.channel.unauthorized","from":"host"}` (STV-fx) | denied |
| `ms.channel.timeOut` | `{"event":"ms.channel.timeOut"}` (STV#184) | prompt timeout, asleep, or foreign subnet (see (a) 6) |
| `ms.channel.ready` | `{"data":{},"event":"ms.channel.ready"}` (STV-fx) | host ready; can be ignored |
| `ms.channel.clientConnect` / `clientDisconnect` | no capture found | another client joined or left (OH WebSocketRemote.java:162-167) |
| `ms.channel.disconnect` | no capture found | listed in the binary (DEC WEBSOCKET_DECOMPILED.md:104) |
| `ms.error` | `{"data":{"message":"unrecognized method value : ms.remote.control"},"event":"ms.error"}` (STV-fx) | this TV needs the encrypted v1 protocol (HA bridge.py:733-750) |
| `ms.error` | `{"data":{"message":"unrecognized method value : ms.application.stop"},"event":"ms.error"}` (STV-fx) | unknown method |
| `ms.error` | `data.message == "No Authorized"` (DOB remote.html:117; A2S SamsungRemoteClient.cs:236) | key sent without authorization (seen in standby) |
| `ms.remote.imeStart` | `{"data":"url","entrylimit":2048,"event":"ms.remote.imeStart"}` (DOB remote.html:123) | keyboard opened. `data` is the field kind (`url`, `password`, …); `entrylimit` is the maximum length. |
| `ms.remote.imeUpdate` | `{"data":"YWFh","entrylimit":2048,"event":"ms.remote.imeUpdate"}` (DOB remote.html:126) | **base64 of the field's whole current text** ("aaa"). Sent right after imeStart (initial text, `""` when empty) and after every change, including the echo of our own writes. Password fields send `""`. (TT samsung.ts:138-142; OH WebSocketRemote.java "imeUpdate" comment) |
| `ms.remote.imeDone` | `{"data":"enable","event":"ms.remote.imeDone"}` (DOB remote.html:122) | each SendInputString is answered `data:"disable"` then `data:"enable"` (COUCH PROTOCOL.md:137) |
| `ms.remote.imeEnd` | `{"event":"ms.remote.imeEnd","from":"host"}` (STV-fx) | keyboard closed |
| `ms.remote.touchEnable` / `touchDisable` | `{"event":"ms.remote.touchEnable"}` (STV-fx) | the pointer is usable / not usable |
| `ms.voiceApp.hide` | `{"event":"ms.voiceApp.hide"}` (STV-fx) | ignore |
| `ed.edenTV.update` | `{"data":{"update_type":"ed.edenApp.update"},"event":"ed.edenTV.update"}` (STV-fx) | the launcher changed. OH and SMART re-poll the current app when it arrives. |
| `ed.installedApp.get` | `{"data":{"data":[{"appId":"111299001912","app_type":2,"icon":"/opt/share/webappservice/apps_icon/FirstScreen/111299001912/250x250.png","is_lock":0,"name":"YouTube"}]},"event":"ed.installedApp.get","from":"host"}` (STV-fx) | the reply. Only pre-2020 firmware answers (see (c)). |
| `ed.apps.launch` | `{"data":200,"event":"ed.apps.launch","from":"host"}` (STV-fx) | launch accepted |

The TV only answers events it knows. An unknown event gets no reply, so put a timeout on every request
(A2S SamsungRemoteClient.cs:333-335; HA media_player.py:44-45 waits 3 s because "some TVs simply ignore the request").

### Text input semantics (question 1)

- **SendInputString replaces the whole focused field; it does not append.** COUCH tested this on 2021 firmware:
  sending `ab` then `abc` leaves `abc` (PROTOCOL.md:137; RemoteChannel.swift:157). TT is built on the same rule
  (samsung.ts:2, `textMode = 'replace'`). One mild conflict: DEC found the handler calls
  `remote_control_send_commit_string`, a name that sounds like an insert (WEBSOCKET_DECOMPILED.md:121).
- It only works while the keyboard is open (COUCH RemoteChannel.swift:158). With no keyboard open the message gets no
  error and has no visible effect (A2S SamsungRemoteClient.cs:370-372: "a set that doesn't simply ignores the message").
  Confirm with `imeStart` / `imeUpdate`, not with a reply.
- Recommended sequence: wait for `imeStart` (or press OK on a field first), send `custom.remote.textReceived` once,
  send `SendInputString(fullText)`, check that the next `imeUpdate` decodes to `fullText`, then send `SendInputEnd`.
- Password fields have a REST alternative: `POST /api/v2/remoteControl/imeInput/<base64>?token=<token>`, 200 = OK
  (STV rest.py:73-87; the path is also in DEC RPC_INTERNALS.md:211-212). STV builds it on the connection's port, so
  on 8001 the token travels over plain http. Use 8002/https only.

## (c) REST catalogue (same paths on `http://:8001` and `https://:8002`)

| Call | Reply | Source |
|---|---|---|
| `GET /api/v2/` | device info JSON, see (e) | STV rest.py:53-55 |
| `GET /api/v2/applications/<appId>` | 200 `{"id":"111299001912","name":"YouTube","running":true,"version":"2.1.513","visible":true}`. `visible:true` means the app is in front. | STV-fx `rest_app_status.json`; COUCH PROTOCOL.md:69-75 |
| same, app not installed | **404** `{"code":404,"message":"Not found error.","status":404}` | COUCH PROTOCOL.md:75; STV#200 uses the same body |
| same, system app (Apps screen, Settings) | 404 | COUCH PROTOCOL.md:75 |
| `POST /api/v2/applications/<appId>` | `true` (launch) | COUCH PROTOCOL.md:79 |
| `DELETE /api/v2/applications/<appId>` | close; reply not documented | STV rest.py:65-67; DEC RPC_INTERNALS.md:233-236 |
| `PUT /api/v2/applications/<appId>` | install from the store | STV rest.py:69-71 |

- **Status codes:** STV ignores them and parses the body (STV#200 is open about this). A client must check the HTTP status itself.
- **Auth:** STV sends no token on any `applications` call (rest.py:57-71). COUCH: GET and POST work without pairing on
  2021 (PROTOCOL.md:9, 79). COUCH TVRest.swift:86 also notes "Some firmware refuses this without a token". A Samsung
  developer forum thread (forum.developer.samsung.com/t/7478; I read only the search snippet, the forum blocks
  fetching) reports **401 for POST from hosts other than the Developer-Mode IP**. Beaver's Mac is normally the
  Developer-Mode host, so this may not bite, but it is unverified.
- **App ids:** store apps are numeric, either `320`+YYMM+counter (`3202012022410`) or older 11-12 digit forms
  (`111299001912`). The same app can have different ids by year and region (Netflix `11101200001` / `3201907018807`).
  Every app also has a Tizen id `<10-char package>.<name>` (`9Ur5IzDKqV.TizenYouTube`). **REST accepts both forms**
  (COUCH PROTOCOL.md:75, 202; STV APPLICATIONS.md). Our Zapp debug builds are `<nanoid(10)>.theApp` (KB;
  `runner/sdb.js:7` regex `^[A-Za-z0-9]{10}\.\S+$`).
- **WebSocket app control:** there is a second socket at the bare `/api/v2` path, `wss://<tv>:8002/api/v2?name=<b64>[&token=]`
  (OH RemoteControllerWebSocket.java:61; SMART samsungws.py:56 opens it *without* a token, line 589-591). It takes
  `{"id":"<appId>","method":"ms.application.get","params":{"id":"<appId>"}}` (`.start` and `.stop` have the same
  shape; `ms.webapplication.*` are the web-app variants). Replies:
  - `{"id":"<appId>","result":{"id":…,"name":…,"running":…,"visible":…}}`
  - `{"id":…,"result":true}` for start
  - `{"id":…,"error":{"code":404,…}}`

  Sources: OH WebSocketV2.java:48-118, 256-281; SMART samsungws.py:646-718; DEC WEBSOCKET_DECOMPILED.md:66-72.
  `app_type` 4 apps always return an error on `.get` (OH WebSocketV2.java:260; SMART samsungws.py:703).
- **`ed.*` events:** `ed.installedApp.get` gets no reply on 2020+ firmware:
  - STV#23: 2020 Tizen 5.5 hangs;
  - STV#99: Q90T hangs;
  - COUCH PROTOCOL.md:83: "removed around 2020";
  - OH WebSocketRemote.java:195: "do not work on >2020 TV's".

  `ed.apps.launch` is ignored on 2021 (COUCH PROTOCOL.md:145) and reportedly on a 2023 QN85C (forum t/36812, search
  snippet only). It is not in the 2025 binaries as a string (DEC RPC_INTERNALS.md:283). `isSupport.EDEN_available`
  in the info JSON is the flag to check (STV#163).
- **Foreground app:** there is no "current app" call on these channels. Known approaches:
  - Ask each candidate id and take the one with `visible:true`: REST GET or `ms.application.get`. OH re-polls
    every 10 s and on `ed.edenTV.update` (RemoteControllerWebSocket.java:69, 302-334).
  - The Art channel's `current_app` request works on Frame TVs only (DEC WEBSOCKET_DECOMPILED.md:212).

  For Beaver the app id is known, so `GET /api/v2/applications/<ourId>` answers "is our app in front". "Which app is
  in front" is only answerable among ids we ask about; system UI answers 404.

## (d) Key table (neutral → `DataOfCmd`)

| Neutral | Key | Notes |
|---|---|---|
| UP DOWN LEFT RIGHT | `KEY_UP` `KEY_DOWN` `KEY_LEFT` `KEY_RIGHT` | tested on 2021 (COUCH PROTOCOL.md:115) |
| OK | `KEY_ENTER` | tested (COUCH) |
| BACK | `KEY_RETURN` | tested (COUCH); STV remote.py:180-182 |
| HOME | `KEY_HOME` | tested (COUCH) |
| MENU | `KEY_MENU` | STV remote.py:139-141 |
| INFO | `KEY_INFO` | used, not individually verified (COUCH PROTOCOL.md:116) |
| EXIT | `KEY_EXIT` | OH KeyCode.java:127 and WebSocketV2.java:317; A2S SamsungRemoteKeys.cs:28. Not in STV COMMANDS.md; HB maps EXIT to `KEY_RETURN` (remote.ts:13). |
| PLAY / PAUSE | `KEY_PLAY` / `KEY_PAUSE` | each does only that (GC:112-113, 2022) |
| (PLAYPAUSE) | `KEY_PLAY_BACK` | toggles in YouTube/ESPN on 2022 (GC:112-114); HB remote.ts:14 |
| STOP | `KEY_STOP` | STV COMMANDS.md:305 |
| REWIND | **`KEY_REWIND`** | STV COMMANDS.md:304; HB remote.ts:5; A2S SamsungRemoteKeys.cs:45; OH KeyCode.java:237. **No source uses `KEY_REW`, which our JS (samsung.js:65) and KB use.** |
| FASTFORWARD | `KEY_FF` | STV COMMANDS.md:307; HB; A2S |
| RED GREEN YELLOW | `KEY_RED` `KEY_GREEN` `KEY_YELLOW` | STV remote.py:215-225 |
| BLUE | `KEY_BLUE` or `KEY_CYAN` | STV remote.py:227-229 sends `KEY_BLUE`; OH KeyCode.java:105-106 sends `KEY_CYAN` for BLUE; STV COMMANDS.md lists only `KEY_CYAN` |
| 0-9 | `KEY_0` … `KEY_9` | STV remote.py:189-191; `KEY_1`-`KEY_5` tested (COUCH) |
| VOLUMEUP / VOLUMEDOWN / MUTE | `KEY_VOLUP` / `KEY_VOLDOWN` / `KEY_MUTE` | VOLUP and VOLDOWN tested (COUCH) |
| CHANNELUP / CHANNELDOWN | `KEY_CHUP` / `KEY_CHDOWN` | STV remote.py:193-199 |

- **Unknown key names are silently ignored, with no error event** (A2S SamsungRemoteKeys.cs:5-6). A wrong name fails
  without any signal.
- No effect on 2021: `KEY_HDMI1`, `KEY_HDMI2`, `KEY_APP_LIST`, `KEY_CONTENTS` (COUCH PROTOCOL.md:117).
- Keys sent back to back get dropped. A2S spaces them 120 ms apart (SamsungRemoteClient.cs:389-398); STV defaults to
  1 s (connection.py:44).

## (e) `/api/v2/` info JSON

Real example from a 2020 Q70 (STV#24, abridged):

```json
{"device":{"FrameTVSupport":"false","GamePadSupport":"true","ImeSyncedSupport":"true","Language":"en_GB","OS":"Tizen",
 "PowerState":"on","TokenAuthSupport":"true","VoiceSupport":"true","countryCode":"NZ","description":"Samsung DTV RCR",
 "developerIP":"0.0.0.0","developerMode":"0","duid":"uuid:77b0d669-…","firmwareVersion":"Unknown","id":"uuid:77b0d669-…",
 "ip":"10.1.1.200","model":"20_NIKEM_QTV","modelName":"QA85Q70TASXNZ","name":"[TV] Samsung Q70","networkType":"wireless",
 "resolution":"3840x2160","smartHubAgreement":"true","type":"Samsung SmartTV","udn":"uuid:77b0d669-…","wifiMac":"AA:BB:CC:DD:EE:FF"},
 "id":"uuid:77b0d669-…","isSupport":"{\"EDEN_available\":\"true\",\"TokenAuthSupport\":\"true\",\"remote_available\":\"true\",…}\n",
 "name":"[TV] Samsung Q70","remote":"1.0","type":"Samsung SmartTV","uri":"https://10.1.1.200:8002/api/v2/","version":"2.0.25"}
```

- **Model:** `device.modelName` (`QA85Q70TASXNZ`). `device.name` is a friendly name with a `[TV] ` prefix on some years (GC:14).
- **OS version:** there is no Tizen version field. `firmwareVersion` is usually `"Unknown"` (STV#24, STV#132; GC:12).
  Derive the year from the `model` prefix (`20_…` = 2020, GC:13) and map it with Samsung's table (SAM):
  2017 → 3.0, 2018 → 4.0, 2019 → 5.0, 2020 → 5.5, 2021 → 6.0, 2022 → 6.5, 2023 → 7.0, 2024 → 8.0, 2025 → 9.0, 2026 → 10.0.
  `OS` is just `"Tizen"`, and `version` (`2.0.25`) is the MSF server version, not the OS. With Developer Mode on,
  `sdb capability` gives the real `platform_version` (KB).
- **Other fields:**
  - `developerMode` / `developerIP` (KB);
  - `wifiMac`, which is the Wake-on-LAN target (COUCH PROTOCOL.md:65);
  - `isSupport`, which is a JSON **string** that holds an object, sometimes with a trailing `\n`; read it in two passes
    (STV#24; A2S SamsungRemoteClient.cs:124-133).
- **Standby:** `PowerState:"standby"`; the API still answers (COUCH PROTOCOL.md:63; GC:18-19, where the remote socket
  can stay open in network standby). A Frame in Art Mode also reports `standby` (STV#185). Older firmware omits
  `PowerState` (HA bridge.py:546-555).
- **Fully off:** no answer at all (COUCH PROTOCOL.md:63).
- **Stalls:** a 2024 model sometimes accepted TCP on 8001 and then said nothing for up to 12 s, while 8002 kept
  answering (GC:29-31).
- **Non-Samsung host:** HTML or a refusal (A2S SamsungRemoteClient.cs:80).

## (f) Connection behaviour (question 6)

- **Pings:** the TV sends WebSocket pings and the client must pong (SMART samsungws.py:506-507, 520-528). Ping
  interval is under 8-10 s according to HB and SMART timeouts (see (a) 7); I found no exact figure.
- **Idle close:** not documented. OH pings every 4 min "to avoid 5 minute idle timeout" (WebSocketBase.java:151-155);
  it is unclear whether that limit is the TV's or Jetty's.
- **Several sockets:** OH opens `samsung.remote.control`, `com.samsung.art-app` and `/api/v2` at once with the same
  name and token (RemoteControllerWebSocket.java:251-267), so one name on several channels is fine.
  `ms.channel.connect`'s `clients[]` and the `clientConnect` events show that the TV tracks several clients.
  I found no report about two sockets with the same name on the same channel.
- **Token binding:** COUCH says "The token belongs to the client name" (PROTOCOL.md:103). Use a fixed name, since a
  new name means a new prompt. Binding to IP or MAC is documented only for the different IP-Control service on port
  1515/1516 (DEC RPC_INTERNALS.md:426-446), not for 8002.

## (g) Screenshot (question 7)

The remote API has no screenshot or capture method. DEC lists every method `msf-server` dispatches (`ms.channel.emit`,
`ms.remote.control`, `ms.voice.control`, `ms.gamepad.control`, `ms.application.*`, `ms.webapplication.*`,
`ms.ocf.data`; WEBSOCKET_DECOMPILED.md:58-74), and none captures the screen. The Art channel's thumbnails are of
artwork only. CDP `Page.captureScreenshot` never answers on Tizen 4.0 and 6.5 (KB). Report "no screenshot".

## (h) Certificate (question 8)

- One dump, from El_Duderino's TV (OHF page 15):
  - issuer `C=KR, O=Samsung Electronics, OU=Visual Display Business, CN=SmartViewSDK Root CA G2`;
  - subject `… CN=Samsung SmartViewSDK Cert. G2`;
  - valid 2022-04-07 to **2072**-03-25;
  - no SAN (OHF post 286).
- Another TV's subject is `CN=SmartViewSDK` (OHF post 286).
- STV#196 warns that "multiple devices [may] share the same vendor certificate and private key".
- A generic subject plus a 50-year validity suggest a **certificate burned into the firmware and shared across TVs of
  one generation**, not one per TV. If so, the pin detects a change but cannot tell two TVs apart, and a firmware
  update could change it.
- GC pins the SubjectPublicKeyInfo hash instead of the whole certificate (protocol-notes.md:85-89).

## (i) What a fake TV must implement to test a client

1. **HTTP on one port and HTTPS on another (self-signed):**
   - `GET /api/v2/` returns a JSON body like (e), with switches: `TokenAuthSupport` `"true"`/`"false"`/absent;
     `PowerState` `on`/`standby`/absent; `isSupport` as a string.
   - A mode that answers HTML (non-Samsung host) and a mode that stalls (accepts and stays silent).
2. **`/api/v2/applications/<id>`:**
   - GET returns 200 with `{id,name,running,version,visible}`, or 404 with `{"code":404,"message":"Not found error.","status":404}`.
   - POST returns `true`; DELETE returns 200.
   - A mode that answers **401** to POST.
   - Record the method, path and any `token` query parameter.
3. **WebSocket `/api/v2/channels/samsung.remote.control`:**
   - Decode `name` from base64, read `token`, and reply 101.
   - Optionally send `ms.remote.touchEnable` and `ed.edenTV.update` before the verdict.
   - Play one scripted verdict:
     - (a) `ms.channel.connect` with a token, as a string or a **number**, plus `id` and `clients[]`;
     - (b) the same without a token;
     - (c) `ms.channel.unauthorized`;
     - (d) `ms.channel.timeOut`, then close with code 1002;
     - (e) silence until the client gives up;
     - (f) close the TCP socket before answering.
   - Token rules: if the token is in its allowed map for that `name`, reply (a) or (b) at once; otherwise run the
     "prompt" script. Optionally issue a **new** token on reconnect, to test renewal.
4. **Ping frames** every N seconds; record the pongs. Also a mode that stops pinging, to test the dead-connection timeout.
5. **Commands:**
   - Record every `ms.remote.control` / `ms.channel.emit` frame. Ignore unknown `KEY_*` silently.
   - Hold a `fieldText` / `keyboardOpen` state. A key that "focuses a field" (e.g. `KEY_ENTER` in a scripted
     state) sends `imeStart` (`data:"url"|"password"`, `entrylimit`) plus `imeUpdate(base64(fieldText))`.
   - `SendInputString` while the keyboard is open: **replace** `fieldText`, then send `imeDone "disable"`,
     `imeDone "enable"` and `imeUpdate(base64(fieldText))`, or `""` for a password field.
   - `SendInputString` while closed: do nothing.
   - `SendInputEnd`: send `imeEnd` and close the keyboard.
6. **`ed.installedApp.get`:** two modes, answer with the fixture shape or stay silent (2020+).
   **`ed.apps.launch`:** answer `{"data":200,…}` or stay silent.
7. **`ms.error`** for an unknown `method` (`"unrecognized method value : <m>"`), and `"No Authorized"` in standby mode.
8. **Optional bare `/api/v2` socket:** `ms.application.get` / `.start` / `.stop` with `{id,result}` / `{id,error:{code:404}}`.
9. **TLS cert switch** (two certificates) to test the pin-mismatch path.

## (j) Unverified or conflicting: check on a real TV

1. With a **stale or wrong token** for an already-allowed name, what does the TV do? Options: silently re-prompt and
   then send a *new* token; send `ms.channel.unauthorized`; or send `ms.channel.timeOut`. No source shows this case.
   samsungctl and TT infer "no answer, then retry without the token"; A2S and HA only show that tokens get renewed.
2. How long does the Allow prompt stay up, and does `ms.channel.timeOut` arrive when it expires (clients assume about
   30 s)? Does closing the socket remove the prompt? Does a Deny add the name to a persistent deny list that later
   answers `unauthorized` at once?
3. With Access Notification set to "Every Time" (README: the default on newer TVs), does a valid token still skip
   the prompt?
4. Does REST `POST /api/v2/applications/<id>` return 401 without a token or from a non-Developer-Mode IP on 2022+
   (our QN65S95B, Tizen 6.5) and on Tizen 4.0? Does adding `?token=` on 8002 help? What do DELETE and PUT return?
5. Does `GET /api/v2/applications/<10char>.<name>` work for a **sideloaded or dev-signed** app (our re-signed Zapp
   build), and is `visible` correct for it? (Store and package ids are confirmed only for store apps, COUCH.)
6. Is SendInputString **replace** on Tizen 4.0 and 6.5 too (confirmed on 2021 only)? Is `custom.remote.textReceived`
   required anywhere? Is a string sent with no keyboard open really dropped?
7. Do `imeUpdate` and `imeDone` appear on Tizen 4.0 (captures are 2021+)? Is the `imeStart` `data` set
   {`url`,`password`,…} complete?
8. Key names: does `KEY_REW` do anything, or only `KEY_REWIND`? `KEY_BLUE` vs `KEY_CYAN`? Does `KEY_EXIT` exit apps or
   act like BACK? Does `KEY_MENU` open settings on 2022+?
9. What is the TV's ping interval, and does it close an idle channel that answers pongs?
10. Does a second socket with the same name and token on `samsung.remote.control` kick the first, or do both stay?
11. Is the 8002 certificate the same on two different TVs of one year, and does it survive a firmware update? Compare
    `openssl s_client -connect <tv>:8002` fingerprints on our two TVs.
12. Does our JS's `Connection: Upgrade` handshake work in standby, or is `Upgrade,Keep-Alive` needed (A2S)?
13. Does `ed.apps.launch` or `ms.application.start` launch a dev-signed app on 2022+?

Sources consulted but not fetchable (search snippets only): Samsung developer forum threads t/7478 (401 on POST),
t/36812 (QN85C ignores `ed.apps.launch`), t/40467 and t/40511 (`ms.channel.timeOut` with no prompt, Tizen 9).
