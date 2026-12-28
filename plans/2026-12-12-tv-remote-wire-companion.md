# Apple TV Companion protocol: wire-level spec for a native client and a fake TV

Research date 2026-12-12. Sources (abbreviations used in every citation):

| Abbrev | File |
|---|---|
| `init` | pyatv 0.18.0 `pyatv/protocols/companion/__init__.py` |
| `api` | `pyatv/protocols/companion/api.py` |
| `proto` | `pyatv/protocols/companion/protocol.py` |
| `conn` | `pyatv/protocols/companion/connection.py` |
| `cauth` | `pyatv/protocols/companion/auth.py` |
| `cpair` | `pyatv/protocols/companion/pairing.py` |
| `csrv` | `pyatv/protocols/companion/server_auth.py` (server side of auth) |
| `karch` | `pyatv/protocols/companion/keyed_archiver.py` |
| `rti` | `pyatv/protocols/companion/plist_payloads/rti_text_operations.py` |
| `srp` | `pyatv/auth/hap_srp.py` |
| `tlv` | `pyatv/auth/hap_tlv8.py` |
| `hpair` | `pyatv/auth/hap_pairing.py` |
| `sconst` | `pyatv/auth/server_auth.py` (test constants) |
| `cc20` | `pyatv/support/chacha20.py` |
| `opack` | `pyatv/support/opack.py` |
| `srpctx`/`srpcom`/`srpcli`/`srpsrv`/`srputil` | srptools 1.0.1 `context.py`/`common.py`/`client.py`/`server.py`/`utils.py` |
| `fake` | pyatv master `tests/fake_device/companion.py` (fetched 2026-12-12) |
| `doc` | pyatv master `docs/documentation/protocols.md`, "Companion Link" section |
| `#NNNN` | github.com/postlund/pyatv issue/PR number (real-device reports, 2025–2026) |

Installed: pyatv **0.18.0**, srptools **1.0.1** (`~/.local/share/uv/tools/pyatv/lib/python3.13/site-packages`).
`hap_session.py` / `hap_channel.py` are AirPlay-only (1024-byte HAP blocks); Companion does not use them.

Test vectors marked "computed" were produced by running pyatv 0.18.0's own code (scratch scripts, not committed).

---

## 1. Discovery

- Bonjour type `_companion-link._tcp.local.` (`init` 627-634). Instance name = device name.
- **Port is dynamic** (seen: 49153, 49158 on Apple TVs; 55392/55640 on Macs; 57816 in #2837). Re-resolve on every connect; never persist the port.
- TXT keys (`doc` 383-395; key case on the wire is `rpFl`, `rpMd`…; pyatv lower-cases them; Bonjour TXT keys are case-insensitive):

| Key | Example | Meaning |
|---|---|---|
| `rpMd` | `AppleTV14,1` | model (`init` 640-644 maps it to a model name). Absent on Macs. |
| `rpFl` | `0x36782` | flags, hex string with `0x` (`init` 654 parses `int(v, 16)`) |
| `rpVr` | `715.2` | protocol/rapportd version |
| `rpHA` | rotating | HomeKit auth tag |
| `rpHN` | rotating | discovery nonce |
| `rpAD` | rotating | Bonjour auth tag |
| `rpHI` | rotating | HomeKit rotating id |
| `rpBA` | rotating | Bluetooth address |
| `rpMac`, `rpMRtID` | `2`, uuid | seen in scans (§10, #2837), meaning undocumented |

- **Pairability rule** (`init` 60, 79, 648-660), applied in this order:
  1. `rpFl & 0x0004` → pairing **Disabled** (the TV's "Allow Access" excludes us).
  2. `rpFl & 0x4000` → pairing **Mandatory** (PIN shown on TV; this is the "pairable" case).
  3. else → **Unsupported** (Macs `0x20000`, iPads `0x30000`, HomePods `0x627B2`; comments `init` 55-78).
  The bit meanings are pyatv's empirical guesses (comment `init` 59 even computes a different mask, 0x20); there is no Apple documentation.
- pyatv does not set up Companion at all without credentials (`init` 665-668).

## 2. Framing and transport encryption

Plain TCP. Every message is one frame (`conn` 98-119, 126-153; `doc` 397-430):

```
+--------+----------------------+------------------------------+
| type 1B| length 3B big-endian | payload (length bytes)       |
+--------+----------------------+------------------------------+
```

`length` counts the payload **as sent**, i.e. including the 16-byte Poly1305 tag when encrypted. Max 2^24-1.

FrameType (`conn` 21-40):

| Val | Name | Used by pyatv | Notes |
|---|---|---|---|
| 0 | Unknown | | |
| 1 | NoOp | no | could be a keep-alive; unverified |
| 3 | PS_Start | yes | pair-setup M1 only |
| 4 | PS_Next | yes | pair-setup M2..M6 (both directions) |
| 5 | PV_Start | yes | pair-verify M1 only |
| 6 | PV_Next | yes | pair-verify M2..M4 (both directions) |
| 7 | U_OPACK | no | presumably unencrypted OPACK |
| 8 | E_OPACK | yes | all commands/events after verify |
| 9 | P_OPACK | no | unknown |
| 10/11 | PA_Req / PA_Rsp | no | |
| 16/17/18 | SessionStartRequest/Response, SessionData | no | |
| 32/33/34 | FamilyIdentityRequest/Response/Update | no | |

Payload of types 3-9 is one OPACK value, always a dictionary (`proto` 188-207; non-dict → ignored).

**Which frames are encrypted:** nothing during pair-setup or pair-verify (PS/PV frames are plaintext, including PV M4). Encryption switches on, in both directions, for the first frame after PV M4 (`proto` 114-123; fake server enables it right after sending M4, `csrv` 138-142). A frame with an empty payload is never encrypted and has length 0 (`conn` 104, 115, 148).

**AEAD** (ChaCha20-Poly1305, IETF 12-byte nonce) per frame (`conn` 90-119; `cc20` 12-73):
- Keys: see §5 (`ClientEncrypt-main` encrypts client→TV, `ServerEncrypt-main` decrypts TV→client).
- Nonce = the per-direction message counter as a **12-byte little-endian integer**: counter bytes first, zeros after. `Chacha20Cipher(..., nonce_length=12)` → `counter.to_bytes(12, "little")` (`cc20` 30-34). This is **not** the `00000000 ‖ 8-byte LE` layout used for pair-setup/verify messages. Computed: nonce 0 = `000000000000000000000000`, nonce 1 = `010000000000000000000000`.
- Separate counters per direction, both start at 0 at the first encrypted frame of the connection, +1 per frame (`cc20` 19-20, 57-59, 68-70). Empty-payload frames do not consume a nonce.
- AAD = the 4-byte header as transmitted, i.e. with the length that already includes the 16-byte tag (`conn` 103-116). Example from `doc` 794-796: 3 bytes of E_OPACK data → AAD `08 00 00 13`.
- Ciphertext = encrypted payload ‖ 16-byte tag.

Computed vector: key = 32×`02`, counter 0, plaintext = OPACK of `{"_i":"_hidC","_t":2,"_c":{"_hBtS":1,"_hidC":6},"_x":1234}`
```
plaintext e4425f69455f68696443425f740a425f63e2455f6842745309a10e425f7831d204   (33 B)
frame     08000031 ae886c1808cb23880ac924bd21e214f194b44e1bc83fe698ce0f1c23d42ce4388c647a99ad7562cf9113ff0e8ad2cfee0f
```

## 3. OPACK

Little-endian everywhere unless noted. Decoder `opack` 135-241, encoder `opack` 33-132, table `doc` 444-479.

| Tag | Type | Payload | pyatv dec/enc |
|---|---|---|---|
| `00` | invalid | | |
| `01` / `02` | true / false | – | both |
| `03` | terminator of endless collection | – | both |
| `04` | null | – | both |
| `05` | UUID | 16 bytes big-endian (RFC 4122 order) | both |
| `06` | absolute time | 8 bytes (pyatv reads LE int; real type probably Float64 seconds since 2001, unverified) | dec only |
| `07` | integer −1 (`doc` 453) | – | **pyatv cannot decode it** |
| `08`–`2F` | integer 0…39 = tag − 8 | – | both |
| `30` `31` `32` `33` | integer, 1/2/4/8 bytes LE | **signed** on tvOS (see below) | both (pyatv treats as unsigned) |
| `35` | float32 LE | 4 | dec only |
| `36` | float64 LE | 8 | both (pyatv encodes every float as 36) |
| `40`–`60` | UTF-8 string, length = tag − 0x40 (0…32 bytes) | | both |
| `61` `62` `63` `64` | UTF-8 string, length in next 1/2/3/4 bytes LE | | both |
| `6F` | NUL-terminated string (`doc` 467) | | neither |
| `70`–`90` | data, length = tag − 0x70 (0…32 bytes) | | both |
| `91` `92` `93` `94` | data, length in next N bytes LE | pyatv: N = 1/2/**4/8**; `doc`: 1/2/**3/4** | both |
| `A0`–`C0` | pointer, index = tag − 0xA0 (0…32) | | both |
| `C1` `C2` `C3` `C4` | pointer, index in next N bytes LE | pyatv dec: N = 1/2/3/4; pyatv enc: 1/2/**4/8** (inconsistent) | both |
| `D0`–`DE` | array with 0…14 elements | elements | both |
| `DF` | endless array | elements … `03` | both |
| `E0`–`EE` | dict with 0…14 pairs | key, value, … | both |
| `EF` | endless dict | pairs … `03` | both |

Encoder size choices (pyatv): 15 or more elements → `DF`/`EF` + `03` (`opack` 101-112, so exactly 15 already uses the endless form). Strings ≤ 32 bytes inline. Practical messages never need `63`/`64`/`93`/`94`/`C3`/`C4`; a client can refuse to encode them and decode them per pyatv.

**Integers are signed on the TV** (#2957, verified on a real TV): pyatv encodes XID `0xFF80` as `31 80 FF`; tvOS reads −128 and replies with `_x` = `30 80`, so pyatv's reply matching fails for XIDs `0xFF80`…`0xFFFE`, and `0xFFFF` triggers an OPACK decode error on the TV. Rules for a correct port:
- Encode: 0…39 → `08+v`; otherwise smallest of `30` (int8), `31` (int16), `32` (int32), `33` (int64) whose **signed** range holds the value. −1 may use `07`.
- Decode `30`–`33` as signed two's complement.
- pyatv itself sends `_clFl: 128` as `30 80` (= −128 on the TV) and it still works, so the TV evidently ignores that field.
- pyatv cannot encode negative ints at all (comment `init` 372), hence `_skpS` is sent as a float.

**Pointers (back-references).** The object table is built in decode order (post-order: a value is appended after it is fully decoded). Appended: strings, data, UUID, `06` dates, floats, and integers encoded with `30`–`33`. Not appended: `01`, `02`, `04`, `08`–`2F` small ints, arrays and dicts (`opack` 144-162, 207, 225, 238-239; `doc` 503-505). Pointer `A0+i` / `C1..C4 i` yields `table[i]`. pyatv's decoder skips appending a value equal to one already in the table (`opack` 238); for Apple-encoded input this is the same as "append every literal", because Apple replaces repeats with pointers.
- **A decoder MUST handle pointers.** pyatv itself emits them in ordinary requests (every `_hidC`, see example 1), and TV replies can contain them (app list with two apps of the same name, repeated keys in nested dicts).
- **An encoder SHOULD NOT emit pointers.** pyatv's encoder adds every packed value longer than 1 byte, **including whole dicts and arrays**, to its table (`opack` 116-130), while its decoder does not. Computed proof: pyatv packs `{"a":{"b":1},"c":"xx","d":"xx"}` as `e3 4161 e1 4162 09 4163 427878 4164 a4` and decodes it back as `{"a":{"b":1},"c":"xx","d":"d"}`. Literal repeats are always valid OPACK; that pyatv's pointer-ful messages work only shows the TV accepts pointers, not that it needs them (low risk; confirm once on a TV).

Worked examples (computed with pyatv's `opack.pack`):

1. `_hidC` request with a nested dict and a pointer:
```
e4                        dict, 4 pairs
  42 5f69                 "_i"            table[0]
  45 5f68696443           "_hidC"         table[1]
  42 5f74                 "_t"            table[2]
  0a                      2
  42 5f63                 "_c"            table[3]
  e2                      dict, 2 pairs
    45 5f68427453         "_hBtS"         table[4]
    09                    1
    a1                    pointer → table[1] = "_hidC"
    0e                    6
  42 5f78                 "_x"            table[5]
  31 d204                 1234 (int16 LE)
```
2. Pair-setup M1 dict `{"_pd": <6 bytes>, "_pwTy": 1}`:
```
e2 435f7064 76 000100060101 455f7077547909
   "_pd"    data(6): TLV 00 01 00 | 06 01 01      "_pwTy" 1
```
   On the wire pyatv also appends `"_x"` (see §4), making it `e3 … 425f78 31xxxx`.
3. `_interest` event with an array and a 4-byte int:
```
e4 425f69 495f696e746572657374 425f74 09 425f63 e1 4a5f7265674576656e7473 d1 445f694d43 425f78 32 70110100
   "_i"   "_interest"          "_t"   1  "_c"   {   "_regEvents"         [1] "_iMC"      "_x"   70000
```
Extra: `{"_mcc":7,"_skpS":-10.0}` → `e2 445f6d6363 0f 455f736b7053 36 00000000000024c0`; `["foo","bar","foo","bar"]` → `d4 43666f6f 43626172 a0 a1`; endless `["a"]` → `df 4161 03`.

## 4. Pair-setup (PIN flow)

All on **one TCP connection** (pyatv opens it in `begin()` and uses it until `finish()`, `cpair` 21-68). Every message is a frame whose OPACK dict carries `_pd` = TLV8 bytes (`cauth` 19). Responses to `PS_Start` arrive as `PS_Next`; pyatv matches auth replies by frame type, not `_x` (`proto` 125-141, 209-215). pyatv's `send_opack` adds `"_x": <xid>` to every dict it sends, auth frames included (`proto` 178-186; visible on the wire in #2837: `e3435f7064…455f7077547909425f78317da8`).

**TLV8** (`tlv` 13-34, 77-123): `tag(1) len(1) value(len)`. Values > 255 bytes are split into consecutive 255-byte chunks with the same tag; the reader concatenates same-tag chunks. Items are written in insertion order. Integer values (SeqNo, Error, BackOff) are little-endian (`tlv` 145-155).

| Tag | Name | | Tag | Name |
|---|---|---|---|---|
| 0x00 | Method | | 0x07 | Error |
| 0x01 | Identifier | | 0x08 | BackOff (seconds) |
| 0x02 | Salt | | 0x09 | Certificate |
| 0x03 | PublicKey | | 0x0A | Signature |
| 0x04 | Proof | | 0x0B | Permissions |
| 0x05 | EncryptedData | | 0x0C/0x0D | FragmentData/Last |
| 0x06 | SeqNo (state) | | 0x11 | Name (Companion: OPACK dict) |
| | | | 0x13 | Flags (0x10 = transient pairing; not used by Companion, #1535) |
| | | | 0x1B | seen in TV's M2 = `01`, meaning unknown (`doc` 613, `csrv` 150) |

Error codes (`tlv` 43-52): 1 Unknown, 2 Authentication, 3 BackOff, 4 MaxPeers, 5 MaxTries, 6 Unavailable, 7 Busy. pyatv raises on any Error TLV in a reply (`cauth` 22-36).

### Messages

| # | Dir | Frame | OPACK dict | `_pd` TLV items (in order) | Source |
|---|---|---|---|---|---|
| M1 | C→TV | `03` PS_Start | `{_pd, _pwTy: 1, _x}` | `00`=`00` (Method PairSetup), `06`=`01` | `cauth` 54-62 |
| M2 | TV→C | `04` PS_Next | `{_pd}` (fake adds `_pwTy: 1`) | `06`=`02`, `02` Salt (16 B), `03` B (384 B, chunks 255+129), `1B`=`01` | `doc` 639-648, `csrv` 144-153 |
| M3 | C→TV | `04` | `{_pd, _pwTy: 1, _x}` | `06`=`03`, `03` A, `04` M1 proof (64 B) | `cauth` 78-94 |
| M4 | TV→C | `04` | `{_pd}` | `06`=`04`, `04` M2 proof (64 B) — or on wrong PIN: `07`=`02` (+ `08` BackOff on real TVs) | `csrv` 155-168, #2837 |
| M5 | C→TV | `04` | `{_pd, _pwTy: 1, _x}` | `06`=`05`, `05` EncryptedData | `cauth` 100-113 |
| M6 | TV→C | `04` | `{_pd}` | `05` EncryptedData, `06`=`06` | `doc` 704-713, `csrv` 214-216 |

`_auTy` is **not** sent in pair-setup (only in pair-verify M1). The PIN appears on the TV when it receives M1 (`doc` 640, 614).

### SRP-6a exactly as srptools computes it

Parameters (`srp` 138-149; `srpctx` 21-46): group RFC 5054 3072-bit, `g = 5`, hash **SHA-512**, username `I = "Pair-Setup"`, password `P` = the PIN as ASCII digits, zero-padded to 4 (`cpair` 75-77: `str(pin).zfill(4)`; e.g. `"0427"`).

N (384 bytes, `srptools/constants.py` 38-49):
```
FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3BE39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA051015728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864D87602733EC86A64521F2B18177B200CBBE117577A615D6C770988C0BAD946E208E24FA074E5AB3143DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF
```

**Padding rule that decides everything** (`srpctx` 64-102; `srputil` 22-53): `H(a, b, …)` = SHA-512 of the concatenation, where every integer argument becomes its **minimal big-endian bytes** (`int_to_bytes`: hex with an even number of digits, i.e. leading zero bytes dropped) and bytes arguments are used as-is. Only `PAD(v)` (= left-pad with zeros to `len(N)` = 384 bytes) pads. `H` returns an integer unless `as_bytes`.

| Value | Formula | Byte encoding inside the hash | Source |
|---|---|---|---|
| a | client private | **32 random bytes = the client's new Ed25519 seed (LTSK)**, as a 256-bit int | `srp` 68-73, 147-149 |
| A | g^a mod N | sent in M3 TLV 3 as **minimal** bytes (383 B if it has a leading zero) | `srpcli` 25, `srpcom` 57-59, `srp` 160 |
| s | salt | raw bytes exactly as received in M2 (16 B) | `srp` 154, `srpcom` 109-111 |
| k | H(N ‖ PAD(g)) | N minimal (= 384 B), g padded to 384 B | `srpctx` 42-43 |
| x | H(s ‖ H_bytes(I ‖ ":" ‖ P)) | inner = SHA-512("Pair-Setup:0427") 64 B; s raw | `srpctx` 193-203 |
| v | g^x mod N | (server side) | `srpctx` 205-211 |
| u | H(PAD(A) ‖ PAD(B)) | **both padded** to 384 B | `srpctx` 120-127 |
| S (client) | (B − k·v)^(a + u·x) mod N, v = g^x | reduce B − k·v into [0, N) before exponentiation (Python's `pow` does this for negatives) | `srpctx` 129-141 |
| S (server) | (A · v^u)^b mod N | | `srpctx` 151-160 |
| K | H_bytes(S) | S **minimal, NOT padded** → K is 64 B | `srpctx` 143-149 |
| M1 (client proof) | H_bytes( H(N) xor H(g) ‖ H(I) ‖ s ‖ A ‖ B ‖ K ) | H(N): N minimal; **H(g) = SHA-512 of the single byte `05`** (g not padded); xor result and H(I) as minimal ints (both happen to be 64 B: first bytes `b3`, `cd`); **A and B minimal, NOT padded**; K 64 B | `srpctx` 213-232 |
| M2 (TV proof) | H_bytes( A ‖ M1 ‖ K ) | A minimal | `srpctx` 234-242 |

Precomputed constants (computed):
```
k          = a9c2e2559bf0ebb53f0cbbf62282906bede7f2182f00678211fbd5bde5b285033a4993503b87397f9be5ec02080fedbc0835587ad039060879b8621e8c3659e0
H(N)^H(g)  = b3d63ef6aafb2e9796dae006fe60f20e5326fe1e1c52a5021eb21747ca33dfea8ff203bd45a2544395d73d19899c174a683c9e783296dd1693ebc71cf5a53da3
H("Pair-Setup") = cd3fa890ac891aa9a9d23346f1e4f698b01240ad810cf029d5d57fc79f1b1fc4e2c40862dfb3828ed2c58aa80f678a45a7f4d78b9c4ac33fdc5546f2a10430b3
```
Full vector (computed with srptools; a = 32×`11`, b = 32×`aa`, s = `0102…10` (16 B), PIN `1111`):
```
x  = 430c95770d3e2060db8331782c648dba7e073b13ad6cb0dfa7ace5f6abac25e1e5ff3aac1a5e9713edf1ea434b60cb0f9af4fcf2347effcc7a88ca70cd0f782d
A  = 384 B, starts c95341372ca4d0b4, ends 9c7b39b5eb2b45fb
B  = 384 B, starts 8a68cfc16b392740, ends 5935461eb57be4ed
u  = 938b50b41f468f62790e46a42953dde34a004394c513d29ffbdd65ac4ee388ba2916f2891b0b82ca36bcd989dfee988e19a13d370171e3bb587fb0c5ceb20f65
K  = 9479a5eb47bd1d3ca04e97a69a1ad26291c86fb18a16eaf17466e23f40e6a816600ad2ce5c42e0655a011707c2a442a382e68687afa805ea2fe0a524da9f5299
M1 = 2e173d16f4c026ebf0738e47a88b0a89d53436fa4276e89fa2912977095060894c19d4d54864532aba34443bb1878b3dd9ff640903d237d7d4f0680e2882dbfd
M2 = 638d54dc96af41842d272fd4495889b19d58c655c3782cdd4fc27f26e67455bbef188c9e003a8d3081f953731ce1d6d19b2684e746a42270a145c978310206c9
```
**Big-integer needs:** unsigned integers up to 3072 bits; operations: from/to big-endian bytes (minimal and padded-to-384), add, subtract (with mod-N fix-up), multiply, `mod N`, and `modpow` with exponents up to ~3072+512 bits (a + u·x is ~256+512+512 bits; b·… server side). Montgomery is optional; a simple 32/64-bit limb schoolbook with square-and-multiply does ~4 modpows per pairing.

pyatv checks: rejects B ≡ 0 mod N (`srpcom` 122-123). It does **not** check the TV's M2 proof: `step2` calls `verify_proof(self._session.key_proof_hash)`, comparing the session's own value with itself (`srp` 157), and `finish_pairing` only logs M4's proof (`cauth` 96-98). A port should compare M4 TLV 4 with its computed M2 (cheap and catches padding bugs in a fake-TV test).

### M5 / M6

Keys from K (64 B) via HKDF-SHA512, 32-byte output, salt/info are ASCII (`srp` 32-41, 171-181):
- `iOSDeviceX` = HKDF(K, salt `"Pair-Setup-Controller-Sign-Salt"`, info `"Pair-Setup-Controller-Sign-Info"`)
- `SessionKey` = HKDF(K, salt `"Pair-Setup-Encrypt-Salt"`, info `"Pair-Setup-Encrypt-Info"`)
- TV side: `AccessoryX` = HKDF(K, `"Pair-Setup-Accessory-Sign-Salt"`, `"Pair-Setup-Accessory-Sign-Info"`) (`csrv` 177-181)

M5 plaintext TLV (`srp` 183-203), in this order:
- `01` Identifier = **client pairing id**: `str(uuid.uuid4()).encode()` → 36 ASCII bytes, lowercase (`srp` 50)
- `03` PublicKey = client Ed25519 public key (32 B), derived from the same 32-byte seed used as SRP `a`
- `0A` Signature = Ed25519-sign(LTSK, `iOSDeviceX ‖ pairingId ‖ LTPK_client`) (64 B)
- `11` Name = OPACK `{"name": <display name>}` (pyatv default name `"pyatv"`, `cpair` 24). e.g. `{"name":"Beaver"}` → `e1 446e616d65 46426561766572`. iOS sends more keys here (`altIRK`, `accountID`, `model`, `wifiMAC`, `name`, `mac`, `doc` 679-693); pyatv sends only `name`.

Encrypted with ChaCha20-Poly1305, key `SessionKey`, nonce = `00 00 00 00` ‖ ASCII `"PS-Msg05"` (12 B: `00000000 50532d4d73673035`), no AAD; output = ciphertext ‖ tag (`srp` 202-203; `cc20` 49-51, 60-61). Sent as TLV `05`.

M6: decrypt TLV `05` with the same key, nonce `00000000 ‖ "PS-Msg06"`. Plaintext TLV: `01` TV identifier, `03` TV Ed25519 LTPK (32 B), `0A` signature over `AccessoryX ‖ TVid ‖ TV LTPK`, `11` OPACK info dict (fake: `altIRK`, `accountID`, `model`, `wifiMAC`, `name`, `mac`; `csrv` 190-207). pyatv does **not** verify this signature (`srp` 229) — a port should.

**Stored credentials** (`hpair` 32-86, 127-147; `srp` 231-233): pyatv string = 4 hex fields joined by `:`:

| Field | Content | Length |
|---|---|---|
| 1 `ltpk` | TV's Ed25519 public key (from M6) | 32 B |
| 2 `ltsk` | client's Ed25519 private **seed** (also SRP `a`) | 32 B |
| 3 `atv_id` | TV identifier from M6 TLV `01` (opaque bytes; ASCII UUID in the fake, 36 B) | variable |
| 4 `client_id` | client pairing id sent in M5 (ASCII UUID) | 36 B |

Example (test constants, `sconst` 5-11): `E734EA…6B58:80FD82…37B1:35443739…3641:34443739…3641`. Store per TV, keyed by a stable TV id (Bonjour name or the TV's `_i`/MAC), not by IP/port.

### Errors, PIN screen and backoff (real-TV reports; none of this is in pyatv's code)

- Wrong PIN → M4 with `07`=`02` Authentication and a `08` BackOff (#2837 comment: `Error=Authentication, SeqNo=M4, BackOff=…`). The fake sends only `07`=`02` (`csrv` 162-166).
- After failures the TV escalates BackOff 1 s → 16 → 32 → 64 s (also 12 s, 123 s seen) and then answers **M1** with `07`=`03` BackOff + `08` seconds instead of showing a PIN; the backoff persisted across multi-minute waits and only a TV restart cleared it (#2837 comments 2026-07-13, 2026-11-07).
- A new pair-setup (new M1) shows a **new** PIN (#2837 comment 2026-11-07). Whether a second M1 on another connection replaces a PIN that is still showing: not confirmed.
- With no M3, the TV closed the connection after ~30 s (#2837 comments, no-PIN variant). How long a shown PIN stays and whether closing the TCP connection dismisses it: **not in any source**. Design consequence: "start pairing" and "finish with PIN" must share one open socket and one SRP state; a driver that splits them into two tool calls must keep the connection alive between the calls and finish within ~30 s.
- **Current tvOS status (critical):** #2837 (open) reports, on tvOS 26.3–27.2 across Apple TV 4K gen 1/2/3, either no PIN shown at all, or the PIN shown but the correct PIN always rejected at M4. One user (#2866) paired Companion fine on tvOS 27.0 beta. The AirPlay equivalent was fixed by sending the client name before the PIN (`X-Apple-Client-Name`, #2894); Companion has no known fix. A workaround that made the PIN appear: be on Settings → AirPlay and HomeKit on the TV while pairing (#2837 comment 2026-10-19).

## 5. Pair-verify (every connection)

| # | Dir | Frame | OPACK dict | `_pd` TLV | Source |
|---|---|---|---|---|---|
| M1 | C→TV | `05` PV_Start | `{_pd, _auTy: 4, _x}` | `06`=`01`, `03` client ephemeral X25519 public (32 B) | `cauth` 134-144 |
| M2 | TV→C | `06` PV_Next | `{_pd}` | `05` EncryptedData, `06`=`02`, `03` TV ephemeral X25519 public (32 B) | `doc` 746-756, `csrv` 99-136 |
| M3 | C→TV | `06` | `{_pd, _x}` (no `_auTy`) | `06`=`03`, `05` EncryptedData | `cauth` 151-160 |
| M4 | TV→C | `06` | `{_pd}` | `06`=`04` (= bytes `06 01 04`) | `doc` 772-781, `csrv` 138-142 |

Computation (`srp` 84-136):
1. `shared` = X25519(client ephemeral private, TV ephemeral public).
2. `PVKey` = HKDF-SHA512(shared, salt `"Pair-Verify-Encrypt-Salt"`, info `"Pair-Verify-Encrypt-Info"`, 32 B).
3. Decrypt M2's `05` with `PVKey`, nonce `00000000 ‖ "PV-Msg02"` (`0000000050562d4d73673032`). Plaintext TLV: `01` TV identifier, `0A` signature.
4. Check identifier == stored `atv_id`, else fail (`srp` 100-101). Verify the signature with stored TV LTPK over `TVEphPub ‖ TVid ‖ ClientEphPub` (`srp` 103-109; server side `csrv` 113-114).
5. Client signs `ClientEphPub ‖ client_id ‖ TVEphPub` with LTSK (`srp` 111-115). TLV `01` client_id, `0A` signature; encrypt with `PVKey`, nonce `00000000 ‖ "PV-Msg03"`; send as M3 `05`.
6. On M4: session keys (`proto` 40-42, 119-123; `srp` 126-136):
   - **output (client→TV)** = HKDF-SHA512(shared, salt = empty, info `"ClientEncrypt-main"`)
   - **input (TV→client)** = HKDF-SHA512(shared, salt = empty, info `"ServerEncrypt-main"`)
   - The TV uses them mirrored (`csrv` 131-132). Empty salt in `cryptography` HKDF equals the RFC 5869 default (HMAC pads the key with zeros either way).
   Computed, shared = 32×`01`: Client `5ce8d03998f4b54a1ce6d654e32fe3ac42ed1787abd60716807eb5d49be82e18`, Server `a6d7fdbbbc5ff657f38c822afe96a67adf6f37b187f0d068d4f5d04a9f9ea1d2`, PVKey `560b2d9963c033fb26c4de8205f3e1cb2b98b1ef2b311b0ce48ee4a360fc0c38`.

**"Unknown client" / revoked pairing:** pyatv does not look at M4 (`cauth` 162 "TODO: check status code"; PR #2397 proposes `_pd[2] != 4` → error, unmerged). The TV only learns the client's identity in M3, so rejection can only show up in M4 or after it. By HAP convention the TV sends M4 with `07`=`02` Authentication; this is **unverified for Companion**. A driver should classify:
- TCP connect refused / timeout / no Bonjour record → **unreachable**.
- M2 with Error TLV, M2 identifier ≠ stored `atv_id`, bad M2 signature (TV was reset / different TV) → **pair again**.
- M4 with an Error TLV, or the TV closing the socket right after M3/M4, or the first encrypted frame failing to decrypt / getting no reply → **credentials rejected, pair again** (but retry once first, see §8: tvOS also drops connections for other reasons).

## 6. Session bring-up after verify

Envelope of every E_OPACK message (`api` 161-185, 247-265; `proto` 54-59, 143-186, 217-234; `doc` 849-863):

| Key | Meaning |
|---|---|
| `_i` | message name, e.g. `"_hidC"` (requests and events) |
| `_t` | 1 = event, 2 = request, 3 = response |
| `_c` | content dict |
| `_x` | transaction id (XID). pyatv: random start 0…65536, +1 per sent message, events included (`proto` 89, 150-152, 181-183). The response echoes it; match responses by `_x`. Use values that fit the signed rules in §3 (e.g. start random in 1…0x3FFFFFFF). |
| `_em` / `_ec` / `_ed` | error message / code / domain, e.g. `"No request handler"`, `58822`, `"RPErrorDomain"` for an unknown `_i` (`doc` 860-863, `fake` 331-348) |
| `_eu` | underlying error dict `{_ec, _ed}` (#2868, #2939) |
| `_rT` | in TV responses, int seen as 0, 1, 2, 3, 8, 1097 (#2845, #2656, #2939); probably response time in ms; ignore |
| `_btHP` | `false` in iOS requests (`doc` 811, 1082); pyatv omits it |

Treat a response as failed if **any** of `_em`, `_ec`, `_ed` is present. pyatv only checks `_em` (`proto` 173-174), so a refused `_launchApp` on tvOS 26/27 (`_ec: 4`, `_ed: "FBSOpenApplicationServiceErrorDomain"`, no `_em`) looks like success (#2868, PR #2939). Per-request timeout in pyatv: 5 s (`proto` 38). Responses have no `_i` on real TVs (#2845 log); the fake echoes `_i` (`fake` 309-318). Events (`_t: 1`) carry `_i` and `_c`.

Order pyatv performs (`api` 135-159), each a request (`_t: 2`) waiting for its response unless noted:

1. `_systemInfo` (`api` 187-211):
```
{"_i":"_systemInfo","_t":2,"_x":X,"_c":{
  "_bf":0, "_cf":512, "_clFl":128,
  "_i":"<12 lowercase hex chars, stable per client>",
  "_idsID":<client_id, sent as DATA bytes by pyatv>,
  "_pubID":"FF:70:79:61:74:76",       // pyatv's fake device id
  "_sf":256, "_sv":"170.18",
  "model":"iPhone10,6", "name":"pyatv"}}
```
   Which fields are required is unknown. Known: `_c._i` must be non-null and must not be the old constant `"cafecafecafe"`: tvOS 18.4+ then closes the connection within ~100 ms (#2656), and a null `_i` stops `TVSystemStatus` pushes (`api` 200-201, `doc` 989-990). pyatv uses a random 6-byte hex `rp_id` persisted in settings (pyatv `settings.py` 85). `model`/`name` are what tvOS shows in its device list (assumption). Real response (`#2845`): `_c` = `{_msSt, _sf: 65536, _msRo, _lP: 49153, _hkID, _cf: 512, _pubID, _stA: ["com.apple.bluetooth.remote","com.apple.tvremoteservices",…], _sv: "715.2", _spID, _mrID, name, _i: "<12 hex>", _dCapF, model: "AppleTV14,1", _osV: "26.5.0", _roomName, _dC}` — handy for showing TV model/OS.
2. `_touchStart` `{"_height":1000.0,"_tFl":0,"_width":1000.0}` (floats) → real reply `_c: {"_i": 1}` (`api` 464-471; #2845).
3. `_sessionStart` `{"_srvT":"com.apple.tvremoteservices","_sid":<random uint32>}` → `_c: {"_sid": <remote uint32>}`. Session id = `(remote << 32) | local` (`api` 213-225; `doc` 865-951). Keep local `_sid` < 2^31 (signed ints). Some commands (notably `_launchApp`) may not work without it (`doc` 927-951).
4. `TVRCSessionStart` `{"ProtocolVersionKey":"1.2"}` → echoes the version; older TVs return an error, ignore it (`api` 227-239; `doc` 953-969). On tvOS 26.x without it, `FetchAttentionState` and `FetchLaunchableApplicationsEvent` time out and the TV drops the connection (#2845, #2868 comment 2026-10-12).
5. `_tiStart` `{}` → see §7 text input (`api` 401-404).
6. `_interest` **event** (`_t: 1`, no response) `{"_regEvents":["_iMC"]}` (`api` 267-271). The TV then pushes `_iMC` events `{"_mcF": <MediaControlFlags>}` (bits `init` 87-101). pyatv then (power module, `init` 219-246) sends `FetchAttentionState` `{}` → `{"state": 1..4}` (1 asleep, 2 screensaver, 3 awake, 4 idle; `api` 77-85) and registers `SystemStatus` and `TVSystemStatus` (events `{"state": n}`). Unsubscribe: `{"_deregEvents":[…]}` (`api` 273-277).

Teardown (`api` 109-128): `_interest` deregister for each event, `_sessionStop` `{"_srvT":"com.apple.tvremoteservices","_sid":<64-bit combined>}` (`api` 241-245; the fake requires the combined value, `fake` 482-487), `_touchStop` `{"_i":1}`, `_tiStop` `{}`, then close TCP. Errors are ignored.

## 7. Commands

### HID buttons — `_hidC` request (`api` 305-309; `doc` 1052-1068)
`{"_i":"_hidC","_t":2,"_c":{"_hBtS":<1 down | 2 up>,"_hidC":<code>},"_x":X}` → `{"_c":{},"_t":3,"_x":X}`.

| Code | Button | Code | Button |
|---|---|---|---|
| 1 | Up | 11 | Screensaver |
| 2 | Down | 12 | Sleep |
| 3 | Left | 13 | Wake |
| 4 | Right | 14 | PlayPause |
| 5 | Menu (Back) | 15 | ChannelIncrement |
| 6 | Select | 16 | ChannelDecrement |
| 7 | Home (TV button) | 17 | Guide |
| 8 | VolumeUp | 18 | PageUp |
| 9 | VolumeDown | 19 | PageDown (pyatv: opens Control Center, `init` 398-400) |
| 10 | Siri | | |

Timing (`init` 402-425): single tap = down, wait for its response, up, no added delay. Hold = down, 1 s, up. Double tap = two taps back to back. Touch-click uses 20 ms between down and up (`api` 381-383). The fake rejects an "up" without a matching "down" (`fake` 393-397). Sleep/Wake are sent as **up only** (`_hBtS: 2`, `init` 285, 292; `fake` 387-392).

Touch (not needed for buttons): `_touchStart` as in §6, then `_hidT` **events** `{"_ns":<ns since touchStart>,"_tFg":1,"_cx":0..1000,"_cy":0..1000,"_tPh":<1 press|3 hold|4 release|5 click>}` every ~16-20 ms (`api` 311-362; `doc` 1070-1127).

### Media control — `_mcc` request (`api` 59-74, 395-399; `init` 343-380)
`{"_mcc": <code>, …args}`: 1 Play, 2 Pause, 3 NextTrack, 4 PreviousTrack, 5 GetVolume (→ `_c: {"_vol": 0.0…1.0}`), 6 SetVolume (`"_vol": float 0…1`), 7 SkipBy (`"_skpS": float seconds`, negative = back; default 10), 8 FastForwardBegin, 9 FastForwardEnd, 10 RewindBegin, 11 RewindEnd, 12 GetCaptionSettings (→ `_mcs`), 13 SetCaptionSettings (`_mcs`, #2325). Works only when the `_iMC` flags allow it (`init` 591-597).

### Apps
- List: request `FetchLaunchableApplicationsEvent` `{}` → `_c` = `{ "<bundleID>": "<display name>", … }` (endless dict `EF…03` when ≥ 15 apps; names are localized and may contain U+00A0) (`api` 291-293; `init` 168-175; `doc` 1042-1050; real dump #2656).
- Launch: `_launchApp` with `{"_bundleID": "com.netflix.Netflix"}` or `{"_urlS": "<url>"}` (pyatv picks `_urlS` when the string has a URL scheme, `api` 279-289, `support/url.py` 12-15) → `{}`; refused launch → `_ec: 4`, `_ed: "FBSOpenApplicationServiceErrorDomain"`, `_eu: {_ec: 4, _ed: "FBSOpenApplicationErrorDomain"}` (#2868, #2939).
- Accounts (bonus): `FetchUserAccountsEvent` `{}` → `{accountID: name}`; `SwitchUserAccountEvent` `{"SwitchAccountID": id}` (`api` 295-303).
- **Close an app: no Companion command.** pyatv has none (no `close_app`/`CloseApp` anywhere in pyatv 0.18.0); the supported-feature list has only `AppList` and `LaunchApp` (`init` 117-157). Only UI emulation exists: Home double-press opens the app switcher, then an "up" swipe (`_hidT`) or, reportedly, double "Up" closes the focused app (#2325, unverified).
- **Foreground app: not available over Companion.** pyatv's `FeatureName.App` (foreground app) comes only from MRP (`protocols/mrp/__init__.py` 1001, 1159), and `metadata.app` raises NotSupported on a Companion-only connection (#2868 table). `_iMC` gives only control flags; `SystemStatus` only power state.

### Text input (RTI)
Flow pyatv uses for get/set/append/clear (`api` 401-452; `init` 490-533):
1. `_tiStop` request `{}` (restart so the data is fresh), then `_tiStart` request `{}`.
2. Reply `_c` has `_tiD` (data: a **binary plist** keyed archive) only if a text field is focused. Real TV with nothing focused: `_c: {}` (#2845 log). **No `_tiD` = "no text field is focused"**: pyatv then returns `None` and sends nothing, with no error (`api` 418-421).
3. Read from `_tiD` by following UIDs from `$top` (`karch` 7-28):
   - session UUID = `$top["sessionUUID"]` → object = **raw 16-byte data** (not an NSUUID object; `api` 423-428, fake `fake` 159-192);
   - current text = `$top["documentState"]` → `["docSt"]` → `["contextBeforeInput"]` (string; missing → `""`). This is only the text **before the cursor**.
4. Send `_tiC` as an **event** (`_t: 1`, no reply) with `{"_tiV": 1, "_tiD": <bplist>}`: first the clear payload if clearing/setting, then the input payload if there is text (`api` 432-450).

Payload templates (`rti` 12-147). Both: binary plist, `$version` = 100000, `$archiver` = `"RTIKeyedArchiver"`, `$top` = `{"textOperations": UID(1)}`. `$objects` (index: value):

Clear (`rti` 37-74):
```
0 "$null"
1 {"$class": UID(7), "targetSessionUUID": UID(5), "keyboardOutput": UID(2), "textToAssert": UID(4)}
2 {"$class": UID(3)}
3 {"$classname": "TIKeyboardOutput", "$classes": ["TIKeyboardOutput", "NSObject"]}
4 ""
5 {"NS.uuidbytes": <16-byte session uuid data>, "$class": UID(6)}
6 {"$classname": "NSUUID", "$classes": ["NSUUID", "NSObject"]}
7 {"$classname": "RTITextOperations", "$classes": ["RTITextOperations", "NSObject"]}
```
Insert text (`rti` 106-143):
```
0 "$null"
1 {"keyboardOutput": UID(2), "$class": UID(7), "targetSessionUUID": UID(5)}
2 {"insertionText": UID(3), "$class": UID(4)}
3 <text string>
4 {"$classname": "TIKeyboardOutput", "$classes": ["TIKeyboardOutput", "NSObject"]}
5 {"NS.uuidbytes": <16-byte session uuid data>, "$class": UID(6)}
6 {"$classname": "NSUUID", "$classes": ["NSUUID", "NSObject"]}
7 {"$classname": "RTITextOperations", "$classes": ["RTITextOperations", "NSObject"]}
```
Only the session UUID bytes and the text vary. Byte-exact references (computed, Python `plistlib` with `sort_keys=False`; uuid = ASCII `0123456789abcdef`):
```
insert "hi" (440 B): 62706c6973743030d4010203040506070a582476657273696f6e592461726368697665725424746f7058246f626a6563747312000186a05f10105254494b657965644172636869766572d108095e746578744f7065726174696f6e738001a80b0c1317181e222555246e756c6cd30d0e0f1011125e6b6579626f6172644f75747075745624636c6173735f101174617267657453657373696f6e55554944800280078005d2140e15165d696e73657274696f6e5465787480038004526869d2191a1b1c5a24636c6173736e616d655824636c61737365735f101054494b6579626f6172644f7574707574a21b1d584e534f626a656374d21f0e20215c4e532e7575696462797465734f1010303132333435363738396162636465668006d2191a2324564e5355554944a2231dd2191a26275f1011525449546578744f7065726174696f6e73a2261d00080011001a0024002900320037004a004d005c005e0067006d00740083008a009e00a000a200a400a900b700b900bb00be00c300ce00d700ea00ed00f600fb0108011b011d01220129012c013101450000000000000201000000000000002800000000000000000000000000000148
clear (437 B):       62706c6973743030d4010203040506070a582476657273696f6e592461726368697665725424746f7058246f626a6563747312000186a05f10105254494b657965644172636869766572d108095e746578744f7065726174696f6e738001a80b0c15171d1e222555246e756c6cd40d0e0f10111213145624636c6173735f101174617267657453657373696f6e555549445e6b6579626f6172644f75747075745c74657874546f4173736572748007800580028004d10d168003d218191a1b5a24636c6173736e616d655824636c61737365735f101054494b6579626f6172644f7574707574a21a1c584e534f626a65637450d21f0d20215c4e532e7575696462797465734f1010303132333435363738396162636465668006d218192324564e5355554944a2231cd2181926275f1011525449546578744f7065726174696f6e73a2261c00080011001a0024002900320037004a004d005c005e0067006d0076007d009100a000ad00af00b100b300b500b800ba00bf00ca00d300e600e900f200f300f801050118011a011f01260129012e01420000000000000201000000000000002800000000000000000000000000000145
fake _tiD, text "abc" (184 B): 62706c6973743030d2010203085424746f7058246f626a65637473d2040506075b73657373696f6e555549445d646f63756d656e74537461746580018002a5090a0b0e1155246e756c6c4f101030313233343536373839616263646566d10c0d55646f6353748003d10f105f1012636f6e746578744265666f7265496e707574800453616263080d121b202c3a3c3e444a5d6066686b80820000000000000101000000000000001200000000000000000000000000000086
```
The TV need not get byte-identical plists; these are for unit tests of a hand-written writer.

Focus events: the TV pushes `_tiStarted` (with `_tiD`) and `_tiStopped` when a text field gains/loses focus, to clients that did `_tiStart` (`init` 497-512; `fake` 141-157). `_tiStarted` is not sent if the field was already focused when `_tiStart` ran (`init` 497).

Feasibility: typing works **only while a text field is focused** (on-screen keyboard showing). Fragile because (a) `_tiC` is fire-and-forget: success is only visible by re-reading `contextBeforeInput`; (b) the archive layout is reverse-engineered from iOS and can change with tvOS; (c) "set" = clear + insert relies on `textToAssert: ""`.

### Power
`_hidC` Sleep 12 / Wake 13 (up only); state via `FetchAttentionState` and `SystemStatus`/`TVSystemStatus` events (§6). `FetchAttentionState` gets no reply on some tvOS 26.5 builds (#2845).

### Screenshot
**None.** No frame type, command or pyatv feature captures the screen (no "screenshot" string anywhere in pyatv 0.18.0; frame list `conn` 21-40). Screen capture of an Apple TV needs Xcode/devicectl or AirPlay mirroring, not Companion.

## 8. Connection lifetime

- pyatv sends **no keep-alive or heartbeat** on Companion (no such message in `api`/`proto`). NoOp frame type 1 exists but is unused.
- Real TVs close the socket on their own: "from time to time, for no apparent reason" (#2325), within 0–10 s on tvOS 27.2 beta (#2928, seen by pyatv as a clean close), ~100 ms after connect with a bad `_systemInfo._i` (#2656), after unanswered `FetchAttentionState` (#2845).
- Two clients at once: the fake supports several (`fake` 89, 242-247). Real TVs: reports that a second pyatv client makes the first one disconnect randomly (#2845 comment 2026-06-04, #2928). Whether the iPhone Remote app and our client coexist: unknown.
- Reconnect is cheap (TCP + pair-verify, no PIN). Design for: connect on demand, keep the socket while commands flow, reconnect transparently on close, and re-run the §6 bring-up each time.

## 9. Fake Apple TV on 127.0.0.1 (what tests need)

Summarised from `fake` 199-563 and `csrv` 28-229:

Setup: fixed Ed25519 seed (pyatv: 32×`aa`, `sconst` 13) used for both the TV's Ed25519 identity and its X25519 verify key (`csrv` 28-44); identifier ASCII `"5D797FD3-3538-427E-A47B-A32FC6CF3A6A"`; PIN `1111` (`sconst` 3, 12). Listen on an ephemeral port; tests pass host+port directly (no Bonjour).

Auth frames (dispatch on SeqNo, `csrv` 86-97):
- **PS M1** → SRP server: random salt (128 bits, `csrv` 55), `x` from salt+PIN, `v = g^x`, private `b` (pyatv uses the 32-byte seed), `B = (k·v + g^b) mod N` (`srpctx` 184-191, `srpsrv` 22-27). Reply `PS_Next {_pd: 06=02, 02=salt, 03=B, 1B=01; _pwTy: 1}` (`csrv` 144-153).
- **PS M3** → `u` from A,B; `S = (A·v^u)^b mod N`; `K = H(S)`; recompute M1 from A/B/s/K and compare with TLV `04`. Match → `{_pd: 04=M2, 06=04}`; else `{_pd: 07=02, 06=04}` (`csrv` 155-168; `srpsrv` 29-40). A better fake also emits `08` BackOff and refuses M1 during backoff.
- **PS M5** → derive SessionKey/AccessoryX; decrypt (`PS-Msg05`), optionally verify the client signature and remember `(client_id, client LTPK)`; reply M6 encrypted with `PS-Msg06`: `01` id, `03` LTPK, `0A` sig over `AccessoryX ‖ id ‖ LTPK`, `11` OPACK info (`csrv` 170-217). pyatv's fake never verifies the client signature and accepts any client in pair-verify; a Beaver fake should store paired clients so "unknown client" can be tested.
- **PV M1** → X25519 with its fixed key, sign `TVPub ‖ id ‖ ClientPub`, encrypt (`PV-Msg02`), reply `{_pd: 06=02, 03=TVPub, 05=enc}`; precompute session keys (`csrv` 99-136).
- **PV M3** → (should decrypt `PV-Msg03`, check client_id is paired, verify signature; send `07`=`02` if not) reply `{_pd: 06=04}`, then enable encryption with output = `ServerEncrypt-main`, input = `ClientEncrypt-main` (`csrv` 138-142).
- Non-auth frame before verify → reject/close (`fake` 296-297).

E_OPACK handlers (`fake` 309-563), all replying `{_i?, _x, _t: 3, _c}`:
- unknown `_i` → error `{_em: "No request handler", _ec: 58822, _ed: "RPErrorDomain"}`
- `_systemInfo` → `{}` (store it); `_touchStart` → `{}`; `_sessionStart` → `{_sid: 5555}`; `_sessionStop` → `{}` if `_sid == 5555<<32 | local`; `TVRCSessionStart` → echo `_c`
- `_interest` (event, no reply) → record; if `_iMC` registered push event `_iMC {_mcF: flags}`
- `_hidC` → track down/up per code, record last button, `{}`; volume buttons also push `_iMC`
- `_mcc` → GetVolume `{_vol}`, SetVolume (push `_iMC`), SkipBy, others record
- `FetchLaunchableApplicationsEvent` → `{bundle: name}`; `_launchApp` → record bundle/URL, `{}` (add: unknown bundle → `_ec 4` FBS error, per PR #2939)
- `FetchAttentionState` → `{state}`; system-status changes push `SystemStatus`
- `_tiStart` → if focused: create session uuid, reply `{_tiD: bplist}` and add client to RTI listeners; if not: `{}`; `_tiStop` → `{}`; `_tiC` (event) → parse `textOperations.targetSessionUUID["NS.uuidbytes"]`, `textToAssert`, `keyboardOutput.insertionText`; apply clear/append; focus changes push `_tiStarted`/`_tiStopped`.

## Unverified / risky (what a Swift port is most likely to get wrong, and questions for a real TV)

1. **Pairing may not work at all on current tvOS** (#2837: no PIN, or correct PIN always rejected at M4, on 26.3–27.2; one success on 27.0 beta). Before building the driver, someone should run `atvremote --id <tv> --protocol companion pair` against an Apple TV on tvOS 27.2.1 and one on 26.6.1. If pyatv fails there, a byte-exact pyatv port fails too. Ask: does the TV need the client name before the PIN (as AirPlay now does, #2894) — e.g. in M1's OPACK dict? Does being on Settings → AirPlay and HomeKit matter?
2. **SRP padding.** srptools hashes A, B (in M1/M2) and S (for K) at minimal length, pads only in k and u, and hashes g as the single byte `05`. Implement exactly that. Open question: does Apple's side also strip leading zeros of S/A/B? If it pads, ~3 in 256 (about 1 in 85) pairings would fail with a correct PIN (A, B or S starting with `00`). Test: log M4 failures together with whether A/B/S had a leading zero byte.
3. **SRP private key = Ed25519 seed** (32 bytes), not srptools' default 1024-bit random. Harmless but surprising; keep it or use a separate random `a`.
4. **Nonces differ by layer:** transport = 12-byte LE counter (counter first); pair messages = `00000000 ‖ "PS-Msg05"` etc. Mixing them up fails only at the first encrypted frame.
5. **AAD length includes the tag;** empty payloads are not encrypted and do not advance the counter.
6. **OPACK ints are signed on the TV** (#2957); pyatv's unsigned handling breaks XIDs 0xFF80–0xFFFF. Decide widths by signed range; decode signed.
7. **OPACK pointers:** must decode; do not encode (pyatv's encoder counts containers in its table and produces streams its own decoder misreads). Unconfirmed: whether Apple counts containers in the table; whether `C3`/`C4` and `93`/`94` mean 3/4 or 4/8 length bytes (pyatv and its doc disagree; never seen in practice). Tag `07` (−1) and `6F` are undecodable by pyatv; a port should accept `07`.
8. **Error detection:** check `_em`, `_ec`, `_ed` (and `_eu`), not just `_em` (#2939).
9. **`_systemInfo._i`:** a stable random 12-hex id per Beaver install; null or the old pyatv constant gets the connection dropped (#2656). `_idsID` is sent as bytes by pyatv; whether a string is accepted is untested.
10. **`TVRCSessionStart` is required** on tvOS 26.x for `FetchLaunchableApplicationsEvent`/`FetchAttentionState` (#2845, #2868); `_launchApp` may need `_sessionStart` first.
11. **Text input:** binary plist with real UID objects. `PropertyListSerialization` cannot directly create UID values; options are a small hand-written bplist writer (the payloads are fixed shapes, see the hex references) or building XML with `{"CF$UID": n}` dicts and converting (to verify). Reading `_tiD` needs UID resolution too (opaque type in Foundation). Ask on a TV: is `$top.sessionUUID` always raw 16-byte data? Does `_tiC` still work on tvOS 27? Does "set" (clear + insert) leave the cursor/autocorrect in a sane state?
12. **Pair-verify rejection shape is unknown** (Error TLV in M4 vs. socket close vs. silent drop). Test on a TV: remove the client under Settings → Remotes and Devices, then connect; record M4 bytes and socket behaviour.
13. **PIN-screen lifetime:** how long the PIN stays, whether closing the socket removes it, whether a second M1 replaces it, and how the backoff counter resets (reports: only by restart). Test with a stopwatch; build the pairing UI around "one socket, finish within ~30 s, one attempt per PIN".
14. **Idle and multi-client drops** (#2325, #2928, #2845): measure idle timeout; test Beaver together with the iPhone Remote app; consider whether NoOp (frame type 1) keeps the session alive.
15. **Unknown fields:** TLV `0x1B` in M2, `_rT` in replies, the M5 `0x11` dict (pyatv sends only `name`; iOS sends `altIRK`, `accountID`, `model`, `wifiMAC`, `mac`), `rpFl` bit meanings beyond 0x04/0x4000.
16. **Not available over Companion:** close app, foreground app, screenshot. Close app only via UI emulation (Home double-press + swipe/double-Up, unverified); foreground app needs MRP over AirPlay (separate pairing and protocol).
