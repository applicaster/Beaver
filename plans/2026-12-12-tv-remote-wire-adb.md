# ADB wire protocol over TCP 5555: spec for a native "TV remote" driver

Scope: a client that speaks the adbd protocol directly over TCP (no `adb` binary), plus a fake adbd for tests.
Researched 2026-12-12. Each fact carries its source tag; the source list is at the end. "(guess)" or "(unverified)" means I found no source for it.

---

## (a) Message framing

**Header: 24 bytes, six `uint32`, all little-endian** [P]:

| off | field | meaning |
|---|---|---|
| 0 | `command` | ASCII tag read as a LE uint32 (`"CNXN"` → `0x4e584e43`) |
| 4 | `arg0` | per command |
| 8 | `arg1` | per command |
| 12 | `data_length` | payload length (0 allowed) |
| 16 | `data_check` | checksum, see below |
| 20 | `magic` | `command ^ 0xffffffff` |

The payload (`data_length` bytes) follows immediately. There is no padding and no alignment.

**Command constants** [H] [P]:

| cmd | hex | args |
|---|---|---|
| CNXN | `0x4e584e43` | (version, maxdata, "system-identity") |
| AUTH | `0x48545541` | (type, 0, data). Types: TOKEN=1, SIGNATURE=2, RSAPUBLICKEY=3 [AS constants.py] |
| OPEN | `0x4e45504f` | (local-id, 0, "service\0") |
| OKAY | `0x59414b4f` | (local-id, remote-id, "") |
| WRTE | `0x45545257` | (local-id, remote-id, data) |
| CLSE | `0x45534c43` | (local-id, remote-id, "") |
| SYNC | `0x434e5953` | obsolete; never valid on the wire [P] |
| STLS | `0x534c5453` | (A_STLS_VERSION=0x01000000, 0, "") [H] [A send_tls_request] |

**Checksum.** `data_check` is the unsigned 32-bit sum of all payload bytes (it is not a CRC, despite the name `data_crc32` in protocol.md) [A `calculate_apacket_checksum`].
- When sending, adbd uses `data_check = 0` if the negotiated version is ≥ `A_VERSION_SKIP_CHECKSUM` (0x01000001); otherwise it sends the sum [T `send_packet`].
- When receiving: Android ≤ 8.x adbd **verifies** the sum and drops the packet or connection on a mismatch (`check_data()` in [L transport.c/transport_local.c], [O transport_local.cpp:80]). Pie and later never verify it; Pie's transport.cpp has no `check_data` [Pie] [T].
- The negotiated version is `min(peer's CNXN arg0, own A_VERSION)` [T `update_version`]. The transport starts at A_VERSION_MIN, so the client's own CNXN and AUTH always carry a checksum [A comment in `send_connect`].
- **Client rule:** *always compute and send the sum* (it costs almost nothing and is correct on every version). On receive, ignore `data_check`, or check it only when it is non-zero and the negotiated version is < 0x01000001.
- Also validate `magic == command ^ 0xffffffff` and `data_length <= our maxdata`; close the connection on violation [T `check_header`] [P "MUST result in closing"].

**Versions and max payload per Android release:**

| adbd | A_VERSION it sends | its maxdata (CNXN arg1) | verifies checksum |
|---|---|---|---|
| 5.x Lollipop, 6.x Marshmallow | 0x01000000 | 4096 | yes |
| 7.x Nougat, 8.x Oreo | 0x01000000 | 262144 | yes |
| 9 Pie … 14+ | 0x01000001 | 1048576 | no |

Sources: [L] [M] [N] [O] [Pie] [H]. Fire OS 5/6/7/8 are based on Android 5.1/7.1/9/11 (from memory, not checked against Amazon's docs).

- Packets sent before the peer's CNXN arrives (our CNXN and every AUTH) must be ≤ 4096 bytes [P] [A `send_connect` LOG(FATAL) > MAX_PAYLOAD_V1] [CA `send_auth_publickey` limit].
- After CNXN, a WRTE you send must be ≤ the device's maxdata. The device's packets to you are ≤ `min(your maxdata, its MAX_PAYLOAD)`.

**Recommended client CNXN** (no TLS, works on Android 5 → 14):
- `arg0 = 0x01000001`, the value stock adb sends [A]. Older adbd clamp it to 0x01000000 and keep using checksums, which the always-compute rule above already covers. adb_shell sends 0x01000000 and that works too [AS].
- `arg1 = 1048576` (1 MiB), as stock adb [H MAX_PAYLOAD] and adb_shell [AS MAX_ADB_DATA] do. Old adbd use its own smaller limit, so be ready to receive payloads up to the size you announced.
- Payload: `host::\0`, i.e. `"host::"` plus a NUL terminator. adb_shell sends `host::<hostname>\0` [AS]. The format is `<systemtype>:<serial>:<banner>` [P]. adbd only checks the first field ([A `parse_banner`]: anything other than bootloader/device/recovery/sideload/rescue counts as host).
- **Features: announce none.** The only host feature adbd acts on is `delayed_ack`. If both sides have it, OPEN's arg1 must be a non-zero send-buffer size, and adbd answers `CLSE` to any OPEN with arg1=0 [A handle_packet A_OPEN, `SupportsDelayedAck`] [T]. `shell_v2`, `cmd`, etc. are device features the host only reads, so announcing them changes nothing. The empty list is safe on every version.

Example bytes, CNXN(0x01000001, 0x100000, "host::\0"):
`43 4e 58 4e 01 00 00 01 00 00 10 00 07 00 00 00 32 02 00 00 bc b1 a7 b1 68 6f 73 74 3a 3a 00`

**Device CNXN payload**: `device::ro.product.name=<x>;ro.product.model=<y>;ro.product.device=<z>;features=a,b,c` [A `get_connection_string`]. This already gives you the model for free. On the SHIELD, adb listed it as `product:darcy model:SHIELD_Android_TV device:darcy` [SH]; adb shows spaces as `_`. Older banners end with `;` [A parse_banner comment].

---

## (b) Connect and auth sequence (classic port, no TLS)

1. TCP connect to `host:5555`. Disable Nagle (adbd does this on its side [TS]).
2. C→D `CNXN(0x01000001, 0x100000, "host::\0")`, with checksum.
3. The device reacts to the CNXN [A `handle_new_connection`]:
   - TLS port: `STLS(0x01000000, 0, "")`, see (b3).
   - Auth not required: `CNXN(version, maxdata, "device::…")`. The connection is online and you can skip to (d).
   - Normal case: `AUTH(1=TOKEN, 0, <20 random bytes>)` (TOKEN_SIZE=20 [H], read from /dev/urandom [DA]).
4. C→D `AUTH(2=SIGNATURE, 0, sig)`, where `sig` = the 256-byte RSA signature of the token.
   - adbd checks it with `RSA_verify(NID_sha1, token, 20, sig, key)` against every key in `/adb_keys` and `/data/misc/adb/adb_keys` [DA `adbd_auth_verify`] [LA IteratePublicKeys]. Lollipop does the same with mincrypt: `RSA_verify(key, sig, len, token, SHA_DIGEST_SIZE)` [L adb_auth_client.c].
   - Stock adb signs with `RSA_sign(NID_sha1, token, 20, …)` [CA `adb_auth_sign`]; adb_shell signs with `PKCS1v15()` + `Prehashed(SHA1())` [AS sign_cryptography.py].
   - So the 20-byte token **is treated as an already-computed SHA-1 digest**: EMSA-PKCS1-v1_5 with the SHA-1 DigestInfo prefix, no hashing.
   - **Apple:** `SecKeyCreateSignature(priv, .rsaSignatureDigestPKCS1v15SHA1, token20, &err)` is the matching algorithm; it takes a 20-byte digest and adds the DigestInfo. Do not use `.rsaSignatureMessagePKCS1v15SHA1` (that hashes again) or `…DigestPKCS1v15Raw` (no DigestInfo).
5. Signature accepted: D→C `CNXN(...)` [DA `adbd_auth_verified` → `send_connect`]. Done.
   Signature rejected (key unknown): D→C a **new** `AUTH(TOKEN)` with fresh random bytes [DA send_auth_request]. Modern adbd sleeps 1 s per retry after 256 failures, Lollipop after 10 [A] [L].
6. Once every key has been tried (with one key, after the first rejection), C→D `AUTH(3=RSAPUBLICKEY, 0, "<base64> <user>@<host>\0")`.
   - The payload **must** end in NUL: modern adbd reads it with `std::string(p->payload.data())` [A]; Lollipop silently ignores a key whose last byte is not `\0`, and the connection then hangs [L `adb_auth_confirm_key`].
   - It must be smaller than 4096 bytes [CA]. With a 2048-bit key it is about 720 bytes.
7. The device shows **"Allow USB debugging?"** with the key's fingerprint (TVs use the same dialog for network adb; see [AMZ]). **While the dialog is up, adbd sends nothing.**
   - Only one prompt is shown at a time; others queue [LA `DispatchPendingPrompt`].
   - adbd has no timeout on its side (I found none in [LA]/[DA]); the client must set its own wait, e.g. 60–120 s, and tell the user to look at the TV.
8. The user taps **Allow**: framework → adbd "OK" → D→C `CNXN(...)` [ADM MESSAGE_ADB_ALLOW] [DA `adbd_auth_key_authorized` → `adbd_auth_verified`]. The client does **not** need to sign again.
9. The user taps **Deny**: framework sends "NO"; adbd clears the prompt and **sends nothing** ([LA `DenyUsbDevice`]: "TODO: Do we want a callback if the key is denied?"; Lollipop ignores anything but "OK" [L adb_auth_event]). On the wire, a decline looks exactly like no answer at all.
   - Client behaviour: time out, close the connection, and report "Not authorized: accept 'Allow USB debugging' on the TV (tick 'Always allow')".
   - Do not resend RSAPUBLICKEY in a loop; reconnect instead.

**"Always allow from this computer".**
- With the box ticked, the framework adds the key to the stored key list and persists it (`mAdbKeyStore.setLastConnectionTime` + `sendPersistKeyStoreMessage` → `/data/misc/adb/adb_keys`) [ADM]. The next connection then gets past step 4 with no dialog.
- Without the box ticked, "OK" authorises **only this transport**. The key is held in memory for this connection id only [LA `keys_`], and verification reads only the two key files [LA IteratePublicKeys]. So every new TCP connection shows the dialog again. **Keep one long-lived connection** if the user did not tick the box.
- Android 11+ forgets stored keys that have not connected for `Settings.Global.ADB_ALLOWED_CONNECTION_TIME`, 7 days by default [ADM, the setting is referenced; the 7-day default is from memory]. Developer options has "Disable adb authorization timeout" to turn this off.

**Skipping auth.** Modern adbd requires auth unless the build is debuggable (userdebug/eng) or the bootloader is unlocked (`ro.boot.verifiedbootstate=orange`), **and** `ro.adb.secure=0` [DM `auth_required = GetBoolProperty("ro.adb.secure", false)` only inside that `if`]. Retail TVs are user builds, so expect AUTH. Lollipop skips auth whenever `ro.adb.secure != "1"` [L adb.c `auth_enabled`]. Some early Fire OS 5 builds reportedly accepted adb with no prompt (unverified). The client must handle both "CNXN right away" and "AUTH".

**Key reuse.** `~/.android/adbkey` (PEM private key) and `~/.android/adbkey.pub` (exactly the RSAPUBLICKEY string) are stock adb's key files [CA paths]. A TV that already trusts this Mac's adb skips the dialog if the client signs with that same key. A sandboxed app needs user-granted access to read the file; otherwise generate its own key and keep it in the Keychain.

### (b3) STLS: when, and what to tell the user
- adbd sends STLS **only** on transports created by the Wireless-debugging `TlsServer`: `register_socket_transport(..., use_tls=true)` in [TS daemon/adb_wifi.cpp]. The classic listener (`service.adb.tcp.port` / `persist.adb.tcp.port`, default 5555) registers with `use_tls=false` [TS transport_socket_server.cpp] [DM].
- [W] says it directly: the legacy socket "greets all communication attempts with an A_AUTH packet whereas this socket opens communication with A_STLS".
- mDNS service types: `_adb._tcp` (legacy tcpip, the 5555 kind) and `_adb-tls-connect._tcp` (TLS, random port, needs `adb pair`) [W].
- Client rule: if the first packet after our CNXN is STLS, close the connection and tell the user:
  > "This port is Android 11+ Wireless debugging (TLS + pairing), which Beaver does not support. Turn on 'Network debugging' / 'ADB debugging' (port 5555) on the TV, or run `adb tcpip 5555` once from a computer that is already paired."

  The same advice applies to any service advertised only as `_adb-tls-connect._tcp`.
- Which TVs offer classic 5555:
  - **NVIDIA SHIELD**: "Network debugging" toggle, `_adb._tcp`, port 5555 (verified [SH]).
  - **Fire TV**: "ADB debugging" → `adb connect <ip>:5555`, "Most Fire TV devices only allow network connections", and the "Allow USB debugging?" dialog [AMZ].
  - **Chromecast with Google TV / Google TV Streamer**: turning on "USB debugging" reportedly opens 5555 on the network (community reports; guess). Whether Google TV 12+ builds also offer "Wireless debugging" is unverified.

---

## (c) Android RSA public-key format (the RSAPUBLICKEY payload)

`struct RSAPublicKey`, packed, all little-endian, **524 bytes** for RSA-2048 [PK] [AS keygen.py `<LL256s256sL`]:

| off | size | field | value |
|---|---|---|---|
| 0 | 4 | `modulus_size_words` | 64 (= 256/4). adbd rejects any other value [PK decode] |
| 4 | 4 | `n0inv` | −1 / n mod 2³² |
| 8 | 256 | `n` | modulus as a **little-endian** byte array (least significant byte first) |
| 264 | 256 | `rr` | R² mod n, R = 2²⁰⁴⁸, little-endian |
| 520 | 4 | `exponent` | 65537 (3 is also allowed) |

- The key must be RSA-2048 (`RSA_size == 256` [PK encode]); stock adb uses e = 65537 [CK].
- Modern adbd ignores `n0inv`/`rr` and recomputes them [PK decode comment]. **Lollipop/Marshmallow (mincrypt) use them as given**, so they must be correct, or old Fire OS 5 / Android 5–6 devices reject every signature (inferred from [L] using mincrypt `RSA_verify(&key->key, …)`).

**Computing `n0inv`** [PK `android_pubkey_encode`]:
- n0 = low 32 bits of n (odd for any RSA modulus).
- inv = n0⁻¹ mod 2³². Newton iteration in wrapping UInt32: start with `x = n0` (already right in 3 bits), then repeat `x = x * (2 - n0 * x)` five times (3→6→12→24→48 bits).
- `n0inv = 0 &- x`, i.e. 2³² − inv.
- Check: `n0 &* n0inv == 0xFFFFFFFF`.

**Computing `rr = 2⁴⁰⁹⁶ mod n`** [PK `BN_set_bit(rr, 2048); BN_mod_sqr`] without a bignum library:
- Hold n as 64 × UInt32 little-endian words, plus a 65th word for the carry.
- n's top bit is set (2²⁰⁴⁷ ≤ n < 2²⁰⁴⁸), so start with r = 2²⁰⁴⁸ − n (that is 2²⁰⁴⁸ mod n): two's-complement negate n in 64 words.
- Then repeat 2048 times: r = r << 1; if r ≥ 2²⁰⁴⁸ or r ≥ n, then r −= n.
- The result is 2⁴⁰⁹⁶ mod n. Cost: about 2048 × 64 word operations, which is microseconds.
- Cross-check in a test against an independent bignum, e.g. Python's `pow(2, 4096, n)`, for one fixed key.

**Getting n from Security.framework**: `SecKeyCopyExternalRepresentation(pub)` returns PKCS#1 DER `SEQUENCE { INTEGER n, INTEGER e }`. Strip a leading `0x00` from n so it is 256 bytes big-endian, then **reverse** it for the struct.

**Wire string**: `base64(524-byte struct)` (standard alphabet, with padding, no line breaks: `EVP_EncodeBlock`, 700 chars) + `" "` + `user@host` + `"\0"` [CK `CalculatePublicKey`] [CA].
- adbd splits on space or tab and only decodes the first field [DA].
- The `user@host` part is the label the TV shows in its key list. Use something like `beaver@<Mac name>`.

---

## (d) Streams

IDs: `local-id` and `remote-id` are relative to the **sender** of the packet [P]. The client picks its own non-zero local ids (1, 2, 3, …) and must not reuse an id while that stream is open.

1. **Open.** C→D `OPEN(myId, 0, "exec:cmd\0")`.
   - arg1 must be 0, because no delayed_ack was negotiated [A]. Lollipop also requires `arg1 == 0` [L adb.c].
   - Always send the trailing NUL: Lollipop overwrites the **last payload byte** with `\0` (`name[data_length-1]=0`), so a payload without the NUL loses its last character [L adb.c A_OPEN]. Modern adbd strips trailing NULs [A].
   - An OPEN sent before the device's CNXN is ignored silently [A `if (!t->online …) break`].
2. **Reply.** D→C `OKAY(devId, myId)` (opened), or `CLSE(0, myId)` (failed, e.g. unknown service) [P].
3. **Data from the device.** D→C `WRTE(devId, myId, bytes)`. **After each WRTE you must send `OKAY(myId, devId)`**, or the device sends no more on that stream [P "an additional WRITE message may not be sent until another READY"]. Send the OKAY right after you have taken the bytes.
4. **Data to the device** (rarely needed: stdin). C→D `WRTE(myId, devId, ≤ device maxdata)`, then wait for D→C `OKAY` before the next WRTE. Breaking this rule makes the recipient close the connection [P].
5. **End.** When the remote process exits and its fd hits EOF, the device sends `CLSE(devId, myId)`.
   - **That CLSE is how you know the command finished**; the output is everything received before it.
   - You do not have to reply [P "recipient should not respond to a CLOSE"]. Stock adb replies anyway, and an extra CLSE for a closed id is ignored [P].
   - To abort a stream yourself, send `CLSE(myId, devId)`.
6. **Multiple streams.** Any number can be open on one connection at the same time, each with its own id pair and its own OKAY flow control. Route packets by arg1, which is your id.
7. Packets for an unknown id are ignored [P]. An unknown command, or a bad magic or length, means: close the connection [P] [T].

**Services**:
- `shell:<cmd>`: runs `/system/bin/sh -c <cmd>` [DS execle] [L services.c].
  - On Lollipop and Marshmallow `shell:` always uses a **PTY** [L services.c] [M services.cpp:464]. Output newlines become `\r\n`, so binary output (PNG) is corrupted.
  - On Nougat and later, `shell:<non-empty cmd>` defaults to raw [N services.cpp `type = command.empty() ? kPty : kRaw`] [DS].
- `exec:<cmd>`: always **raw** (no PTY), and also runs through `sh -c` [DS] [L services.c `create_subproc_thread(name+5, SUBPROC_RAW)`]. Available from Lollipop on (present in [L], [M], [N], main).
  - stdout and stderr are merged into the stream (`dup2` of the same fd onto 0/1/2) [L] [DS:345-347].
  - **Recommendation: use `exec:` for every command**, including `screencap -p`. It gives identical behaviour from 5 to 14 and never mangles bytes.
- `shell,v2,raw:<cmd>` (needs the device feature `shell_v2`, Nougat+). Each frame is `[id:u8][len:u32 LE][data]`, with ids stdin=0, stdout=1, stderr=2, exit=3 (1 byte of exit code), close-stdin=4, winsize=5 [DS shell_protocol.h].
  - It only adds an exit code and separate stderr. **Skip it.** If you need an exit status, append `; echo "<marker>$?"` to the command.

Exit status and errors over `exec:`: there is none on the wire, so parse the output text (see (e)).

---

## (e) Command table (run each as `OPEN … "exec:<command>\0"`)

`<pkg>` must match the package regex at the end of this section before it goes into a command.

| need | command | output | parse rule | version notes |
|---|---|---|---|---|
| keys | `input keyevent <c1> [<c2> …]` | none (exceptions on error) | any output = warn | Each invocation injects DOWN+UP per code, one after another, waiting for each to finish [IN L/Q/A14]. On ≤11, `input` is a script that runs `app_process` (a JVM start): **0.74 s for one call on the SHIELD (Android 11) [SH]**. On 12+, `input` is `cmd input …` (a binder call into system_server, no JVM; tens of ms, a guess) [IN Android 12 `cmds/input/input`]. **Put several codes in one call** to pay the startup cost once. `--longpress <code>` sends DOWN, a repeat with FLAG_LONG_PRESS, then UP [IN]; `--doubletap` exists on 14 [IN A14]. Names like `KEYCODE_HOME` or `HOME` also work [IN]. |
| keys via `cmd` | `cmd input keyevent …` | | | Same as `input` on 12+. **On 11 it prints `No shell command implementation.` [SH]**, so do not use it below API 31. |
| text | `input text '<escaped>'` | none | see rules | Escaping and limits below. |
| clear field | API ≥ 31: `input keycombination 113 29` (CTRL_LEFT+A), then `input keyevent 67`. Any API: `input keyevent 123 67 67 … ` (MOVE_END, then N × DEL; N = maximum expected length, e.g. 64) | none | — | `keycombination [-t ms] <k1> <k2>…` exists in InputShellCommand from Android 12 [IN A12/A13/A14], not in 10/11 [IN Q]. Ctrl+A selecting all depends on the widget (EditText supports it; unverified on Leanback search). Another way: `input keyevent 122` (MOVE_HOME), then N × `112` (FORWARD_DEL). |
| Enter | `input keyevent 66` | none | — | In a single-line EditText with an editor action, ENTER fires the IME action through TextView's key handling (from memory, unverified on Leanback). DPAD_CENTER (23) usually only toggles the on-screen keyboard. |
| foreground app | `dumpsys activity activities \| grep -E "mResumedActivity\|topResumedActivity\|ResumedActivity"` | e.g. `    mResumedActivity: ActivityRecord{d2752f3 u0 com.example.launcher/.MainActivity t4696}` [SH] | first match of `ActivityRecord\{[0-9a-f]+ u\d+ ([A-Za-z0-9_.]+)/([A-Za-z0-9_.$]+)` → group 1 = package. An activity starting with `.` is relative to the package | ≤11: `mResumedActivity:` (and on 11 also `ResumedActivity:`) [SH]. 12+: `topResumedActivity=` / `ResumedActivity:` (from memory, unverified). Full dump is 15 KB, 0.04 s on the device [SH]. |
| foreground (fallback) | `dumpsys window \| grep -E "mCurrentFocus\|mFocusedApp"` | `  mCurrentFocus=Window{71fde06 u0 com.example.launcher/com.example.launcher.MainActivity}` / `  mFocusedApp=ActivityRecord{d2752f3 u0 … t4696}` [SH] | regex `u\d+ ([A-Za-z0-9_.]+)/` | `mCurrentFocus` can name a non-activity window (`StatusBar`, `InputMethod`, a dialog), so prefer `mFocusedApp`. Full dump is 19 KB, 0.02 s [SH]. |
| installed apps | `pm list packages -3` | `package:<pkg>` per line [SH] | strip `package:` | ids only. Better for a remote: the launchable TV apps, see next row. |
| launchable TV apps | `cmd package query-activities --brief -c android.intent.category.LEANBACK_LAUNCHER -a android.intent.action.MAIN` | `N activities found:` then, per app, `  Activity #i:` / `    priority=… isDefault=…` / `    <pkg>/<activity>` [SH] | lines matching `^\s+([A-Za-z0-9_.]+)/(\S+)$` | `cmd package` exists from N (Android 7, API 24) [N+ PackageManagerShellCommand; exact first version unverified]. Prints `No activities found` when empty [PM]. Includes system apps (Settings, Play Store) [SH]. |
| app **titles** | — | — | — | **There is no cheap shell command that prints labels.** `pm`/`cmd package` print package names and components only [PM]; `dumpsys package <pkg>` has no label line (from memory, unverified). Options: show the package id, keep a small built-in table of well-known ids → names, or let the user rename. Getting real labels means pulling the APK and parsing `resources.arsc`, which is too heavy. |
| launch | `monkey -p <pkg> -c android.intent.category.LEANBACK_LAUNCHER 1`; if the output contains `No activities found`, retry with `-c android.intent.category.LAUNCHER` | success: `Events injected: 1` [MK]. Missing package or category: `** No activities found to run, monkey aborted.` [MK] | contains `Events injected: 1` = ok | monkey is also an `app_process` JVM (≈0.3 s just for usage on the SHIELD [SH]). Alternative with no monkey: `cmd package resolve-activity --brief -c android.intent.category.LEANBACK_LAUNCHER -a android.intent.action.MAIN <pkg>` → last line `<pkg>/<act>`, or `No activity found` [PM]; then `am start -n <pkg>/<act>`, whose error starts `Error:` (unverified). |
| close | `am force-stop <pkg>` | none | — | Silent with exit 0, believed silent for an unknown package too (unverified). |
| screenshot | `screencap -p` over **`exec:`** | PNG bytes (`89 50 4E 47 …`) | the whole stream until CLSE | **SHIELD at 1920×1080: 724 115 bytes, 0.96 s on the device, 1.45–1.63 s wall time over Wi-Fi [SH].** 4K: expect 4× the pixels, roughly 2–6 MB and 3–4 s (guess). The PNG size is the display mode, not the panel. FLAG_SECURE windows and DRM video come out black (SurfaceFlinger leaves secure layers out of shell captures; from memory, unverified on a device). On L/M **never** use `shell:` for this (PTY turns `\n` into `\r\n`). |
| model / OS | `getprop ro.product.model; getprop ro.product.manufacturer; getprop ro.build.version.release; getprop ro.build.version.sdk` (one exec, 4 lines) | `SHIELD Android TV` / `NVIDIA` / `11` / `30` [SH] | line i = value i (an empty line = unset) | Fire OS: `ro.product.manufacturer` = `Amazon`. `ro.build.version.fireos` and `ro.build.version.name` ("Fire OS x.y.z…") are reported to exist (unverified). The model also arrives in the CNXN banner (a). |

**Text rules (`input text`)** [IN L, Q, A14 `sendText`]:
1. The argument reaches the device through `sh -c`, so wrap it in single quotes and turn every `'` into `'\''`. Nothing else needs escaping inside single quotes (`$`, `` ` ``, `"`, `\`, `;` are all literal).
2. `input` turns every `%s` into a space. Any `%` followed by `s` is affected, and there is no escape for it. Spaces inside a quoted argument already work, so either send spaces as they are or turn them into `%s`. If the text itself contains `%s`, split it so that `%` ends one call and `s` starts the next.
3. Characters go through `KeyCharacterMap.load(VIRTUAL_KEYBOARD).getEvents(chars)`. That returns **null if any character cannot be mapped**, and the code then calls `events.length` → **NullPointerException, and nothing at all is typed** in that call.
   - This is the same on 5 → 14 (same code in L, Q, A14).
   - Characters that work: printable ASCII plus `\n` (which acts as ENTER and may submit the form). Anything else (é, ü, Cyrillic, CJK, emoji) **fails**.
   - So send only runs of printable ASCII (0x20–0x7E), and report the dropped characters to the caller.
   - Non-ASCII text needs an IME the app controls (e.g. a third-party "ADBKeyboard" broadcast), which is out of scope.
4. Strip control characters (except `\n` if the caller explicitly wants ENTER). Reject a NUL byte.
5. An empty string fails (`getNextArgRequired`), so skip the call.

**Package-name validation** (before interpolating into any command): `^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$`, length ≤ 223.
- This is a strict subset of Android's own rule [FP `validateName`: letters anywhere, digits or `_` not at the start of a segment, `.` separates segments, at least one `.`, `MAX_FILE_NAME_SIZE = 223`].
- Every allowed character is shell-safe, so no quoting is needed. Activity names from `query-activities` may also contain `$`, so single-quote them.

---

## (f) Keycodes [KE android14-release KeyEvent.java]

| key | code | key | code |
|---|---|---|---|
| UP / DOWN / LEFT / RIGHT | 19 / 20 / 21 / 22 | PLAY / PAUSE / PLAY_PAUSE | 126 / 127 / 85 |
| OK (DPAD_CENTER) | 23 | STOP | 86 |
| BACK | 4 | REWIND / FAST_FORWARD | 89 / 90 |
| HOME | 3 | NEXT / PREVIOUS | 87 / 88 |
| MENU | 82 | SKIP_FORWARD / SKIP_BACKWARD | 272 / 273 |
| INFO | 165 | RECORD | 130 |
| EXIT → none; use ESCAPE (111) or BACK (4) | 111 | RED / GREEN / YELLOW / BLUE (PROG_*) | 183 / 184 / 185 / 186 |
| 0 … 9 | 7 … 16 | VOLUME_UP / VOLUME_DOWN | 24 / 25 |
| ENTER | 66 | VOLUME_MUTE (speaker) | 164 (MUTE=91 is the *mic*) |
| DEL (backspace) / FORWARD_DEL | 67 / 112 | CHANNEL_UP / CHANNEL_DOWN | 166 / 167 |
| MOVE_HOME / MOVE_END | 122 / 123 | GUIDE / TV / TV_INPUT / LAST_CHANNEL | 172 / 170 / 178 / 229 |
| CTRL_LEFT / A (for keycombination) | 113 / 29 | SEARCH / SETTINGS / CAPTIONS | 84 / 176 / 175 |
| POWER / SLEEP / WAKEUP | 26 / 223 / 224 | ALL_APPS / NOTIFICATION / CLEAR | 284 / 83 / 28 |

Android has no `KEYCODE_EXIT`. TV apps vary: ESCAPE is handled like BACK by many Activities (unverified), so default EXIT to BACK. PLAY_PAUSE (85) is the safest single "play" toggle.

---

## (g) Fake adbd for tests (bind 127.0.0.1:0, pass the port to the client)

Minimum behaviour:
1. **Framing**: parse 24-byte headers. Check magic; check the checksum when configured as "old device"; reject `data_length > advertised maxdata`.
2. **States**: `waitCNXN → (authDisabled ? online : waitAUTH) → online`.
   - On client CNXN: depending on the scenario, reply CNXN, AUTH TOKEN (random 20 bytes, remembered), or STLS.
   - On AUTH SIGNATURE: verify it, or accept everything in "accept-any" mode. Valid → `CNXN(ver, maxdata, "device::ro.product.name=fake;ro.product.model=Fake TV;ro.product.device=fake;features=shell_v2,cmd")`. Invalid → a new AUTH TOKEN.
   - On AUTH RSAPUBLICKEY: assert that the payload ends in `\0`, that its base64 decodes to 524 bytes with words=64 and e=65537, and that **n0inv·n0 ≡ −1 (mod 2³²) and rr ≡ 2⁴⁰⁹⁶ (mod n)** (this catches the old-device bug in (c)). Then run the dialog script.
3. **Signature check in the test**: rebuild n and e from the struct; create a `SecKey` from DER `SEQUENCE{n,e}` with `SecKeyCreateWithData(kSecAttrKeyTypeRSA, kSecAttrKeyClassPublic)`; then `SecKeyVerifySignature(pub, .rsaSignatureDigestPKCS1v15SHA1, token, sig)`. Keep a set of "known keys" to stand for the device's adb_keys.
4. **Dialog scripts**:
   - `accept(after: Δ)`: send CNXN Δ after RSAPUBLICKEY.
   - `acceptAlways`: also add the key to known keys, so the next connection gets past the signature step.
   - `decline`: send nothing (as real adbd does).
   - `neverAnswer`: send nothing.
   - `declineThenClose`: close the TCP connection, a defensive extra case.
   - The client must tell timeout apart from socket-closed and handle both.
5. **Streams**: on OPEN, assert the payload ends in `\0` and arg1 == 0. Look up the service string in a script table: `"exec:getprop ro.product.model" → "Fake TV\n"`, a regex → handler, unknown → `CLSE(0, id)`.
   - Reply `OKAY(devId, id)`, then send the output as WRTEs of ≤ `min(clientMaxdata, fakeMaxdata)`. **Wait for the client's OKAY before each next WRTE**; fail the test on a timeout. Then send `CLSE(devId, id)`.
   - Record every command the client sends, so tests can assert exact strings (quoting, regex validation).
   - Handle several streams at once.
6. **Device profiles**:
   - `modern`: ver 0x01000001, maxdata 1 MiB, checksums 0, no checks.
   - `lollipop`: ver 0x01000000, maxdata 4096, checksums both ways and enforced, emulate overwriting the last OPEN payload byte, `shell:` adds `\r` before `\n`.
   - `tls`: answers STLS.
   - `noAuth`: answers CNXN right away.
7. **Fault injection**: bad magic, a truncated header, a WRTE for an unknown id (must be ignored), a CLSE in the middle of output, the connection dropping in the middle of a screenshot.
8. A canned PNG of about 700 KB for screencap tests; at 1 MiB per WRTE this is one packet on modern, about 180 packets at 4 KB on old.

---

## (h) Measured on a real device [SH]

An NVIDIA SHIELD (Android 11, API 30) with "Network debugging" on, advertised as `_adb._tcp` on port 5555, read-only, 2026-12-12:

- `getprop`: model `SHIELD Android TV`, manufacturer `NVIDIA`, release `11`, sdk `30`.
- `dumpsys activity activities | grep …` printed both `    mResumedActivity: ActivityRecord{d2752f3 u0 <package>/.MainActivity t4696}` and `  ResumedActivity: ActivityRecord{…}`; 0.04 s on the device, 15 KB before the grep.
- `dumpsys window | grep …` printed `  mCurrentFocus=Window{71fde06 u0 <package>/<package>.MainActivity}` and `  mFocusedApp=ActivityRecord{d2752f3 u0 <package>/.MainActivity t4696}`; 0.02 s, 19 KB.
- `pm list packages -3`: one `package:<id>` per line.
- `cmd package query-activities --brief -c android.intent.category.LEANBACK_LAUNCHER -a android.intent.action.MAIN`:

  ```
  7 activities found:
    Activity #0:
      priority=3 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=false
      com.android.tv.settings/.MainSettings
    Activity #1:
      priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=true
      com.android.vending/com.google.android.finsky.tvmainactivity.TvMainActivity
  ```
- `screencap -p` over `exec:`: a 1920×1080 PNG of 724 115 bytes; 0.96 s on the device, 1.45–1.63 s over Wi-Fi.
- `input` with no arguments (usage only): 0.74 s, because `/system/bin/input` is a script that runs `app_process`. `cmd input` prints `No shell command implementation.` `monkey` with no arguments: 0.30 s.
- An `adb` server started earlier by another process answered "No route to host" while the port was open; a fresh server connected at once. The usual cause is macOS Local Network privacy denied to the process that started the old server (inference). Beaver has `NSLocalNetworkUsageDescription`.

---

## (i) Unverified or conflicting: questions to check on a device

1. Android 12–14 `dumpsys activity activities`: is `mResumedActivity` gone, and are only `topResumedActivity=` and `ResumedActivity:` left? (Need a Google TV 12+ or 14 device.)
2. Does `input text` with non-ASCII print a stack trace to stdout over `exec:` (12+ via cmd: "Exception occurred while executing 'text'"?), or exit silently? The code says NPE on 5→14; confirm the exact text so the client can detect it.
3. Is `input keycombination 113 29` + `67` really a select-all-and-delete in a Leanback `SearchEditText` / a WebView input? Is MOVE_END + N×DEL more reliable?
4. Does KEYCODE_ENTER (66) submit Leanback search, YouTube TV search and Fire TV search, or is the IME action needed?
5. 4K device: PNG size and `screencap -p` time, and is screencap's resolution the UI resolution (often 1080p) or 2160p? A protected-content screenshot: all black, or black only in the video area?
6. `am force-stop <unknown pkg>`: really silent with exit 0? `am start -n` error text on 9/11/14?
7. Fire TV (Fire OS 6/7/8): does `ro.build.version.fireos` exist? Is the classic port always 5555? (Amazon's page also mentions "any number within the 5555 to 5585 range" [AMZ].) Does Fire OS 5 still skip auth?
8. Chromecast with Google TV / Google TV Streamer: does "USB debugging" open TCP 5555 (`_adb._tcp`)? Or is only "Wireless debugging" (`_adb-tls-connect._tcp`, STLS) available on newer builds?
9. How long does the TV's "Allow USB debugging?" dialog stay up? Does the framework dismiss it on its own (`ADB_ALLOWED_CONNECTION_TIME` is a different thing: key expiry)?
10. `cmd package query-activities` / `resolve-activity --brief`: the first API level with `--brief` (N or O?). Is it present on Fire OS 6 (API 25)?
11. `input` on 12+: measure the per-call latency to confirm the "tens of ms" guess. On ≤11 it is 0.74 s per call on the SHIELD [SH].
12. Does any Android TV build ship `delayed_ack` and reject OPEN arg1=0 even though the host announced no features? (By source it should not [A].)
13. Is `dumpsys package <pkg>` really without a label line on 11/14? (This decides whether app titles are cheap after all.)

---

### Sources
- [P] packages/modules/adb `docs/dev/protocol.md` (main; the old `protocol.txt` moved here). Lollipop/Oreo copies under system/core/adb/protocol.txt.
- [H] `adb.h` main (A_VERSION, A_VERSION_SKIP_CHECKSUM, MAX_PAYLOAD, TOKEN_SIZE, A_STLS*). [A] `adb.cpp` main. [T] `transport.cpp` main.
- [DA] `daemon/auth.cpp`. [CA] `client/auth.cpp`. [CK] `crypto/rsa_2048_key.cpp`. [DM] `daemon/main.cpp`. [TS] `daemon/transport_socket_server.cpp`, `daemon/adb_wifi.cpp`. [W] `docs/dev/adb_wifi.md`. [DS] `daemon/services.cpp`, `daemon/shell_service.cpp`, `shell_protocol.h`.
- [PK] platform/system/core `libcrypto_utils/android_pubkey.cpp`. [LA] platform/frameworks/native `libs/adbd_auth/adbd_auth.cpp`. [ADM] frameworks/base android14-release `services/core/java/com/android/server/adb/AdbDebuggingManager.java`.
- [L] system/core lollipop-release `adb/{adb.h,adb.c,transport.c,transport_local.c,adb_auth_client.c,services.c}`. [M] marshmallow-release `adb/{adb.h,services.cpp}`. [N] nougat-release `adb/{adb.h,services.cpp}`. [O] oreo-release `adb/{adb.h,transport.cpp,transport_local.cpp}`. [Pie] pie-release `adb/{adb.h,transport.cpp}`.
- [IN] frameworks/base `cmds/input/src/.../Input.java` (lollipop, pie, android10), `cmds/input/input` (android11: app_process; android12: `cmd input "$@"`), `services/core/java/com/android/server/input/InputShellCommand.java` (android12/13/14).
- [KE] frameworks/base android14-release `core/java/android/view/KeyEvent.java`. [PM] android14-release `PackageManagerShellCommand.java`. [MK] platform/development `cmds/monkey/.../Monkey.java`. [FP] android14-release `FrameworkParsingPackageUtils.java`.
- [AS] github.com/JeffLIrion/adb_shell master: `constants.py`, `adb_device.py`, `adb_message.py`, `auth/sign_cryptography.py`, `auth/keygen.py`.
- [AMZ] developer.amazon.com/docs/fire-tv/connecting-adb-to-device.html. [SH] the live SHIELD run, section (h).
