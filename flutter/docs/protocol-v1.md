# sim-bridge link protocol v1

The protocol between the Android phone (holds the SIM, the
**peripheral**) and the iPhone (the **central**). It is
transport-independent: the core in `lib/src/protocol/` (framing,
handshake, sealed records, messages) only moves `Record` bytes, and
the transport (`lib/src/link/`) only moves those bytes. The primary
transport is BLE L2CAP (CoC) with a GATT fallback; the same core
also runs over a WebRTC data channel (far mode) and over TCP in
tests. Nothing in this document is secret: the UUIDs and labels are
public, and security comes from the keys, not from obscurity.

Modeled on EasyCall's `docs/protocol-v1.md` (MIT); the values below
are sim-bridge's own, verified against the code cited in each
section. Fixed values for interoperability tests are in
`test/fixtures/vectors.json`.

## 1. BLE transport

The Android phone advertises a connectable BLE GATT service. The
iPhone is the central: it reads the L2CAP PSM from the PSM
characteristic and opens a CoC channel; GATT RX/TX carries the same
record stream when L2CAP is unavailable. These UUIDs are public and
carry no personal data.

| Attribute | UUID | Operation |
| --- | --- | --- |
| sim-bridge service | `5ABF5C3C-2BF1-4B1C-9E8E-5D153F835BD5` | Discover |
| PSM | `6C0D1EB1-67F4-4181-9752-9CC90D6EFF88` | Read (2 bytes, little-endian PSM) |
| RX | `214E1CD9-F397-4A0F-BB6C-ED1D8C7A38A5` | Write / Write without response |
| TX | `7BA52139-0888-4234-A49D-0271E0F2A647` | Notify, standard CCCD |
| Wake | `9A3F1C52-7E0B-4D8A-B1E6-2C5D4F7A8E31` | Notify, standard CCCD |
| CCCD | `00002902-0000-1000-8000-00805F9B34FB` | Standard descriptor |

Sources: `lib/src/link/ble_transport.dart` (`bleServiceUuid`),
`android/app/src/main/kotlin/com/simbridge/sim_bridge/BlePeripheral.kt`
(characteristics), `ios/Runner/BleCentral.swift` (same UUIDs on iOS).

Each direction is a byte stream of records (see §2). A record may
be split across any number of writes/notifications and reassembled
by the reader; a framing error closes the connection, and all
session state is discarded on disconnect.

## 2. Record framing

```
+----------------+-----------+-----------------+
| len : uint16   | kind: u8  | body (len-1 B)  |
+----------------+-----------+-----------------+
```

`len` counts `kind` + `body`, so the largest body is 65534 bytes.
All integers are big-endian. Source: `lib/src/protocol/records.dart`.

| Kind | Value | Meaning |
| --- | --- | --- |
| `hello` | `0x01` | HELLO (central → peripheral) |
| `helloAck` | `0x02` | HELLO_ACK (peripheral → central) |
| `reject` | `0x03` | REJECT, body is one reason byte |
| `sealed` | `0x10` | AES-256-GCM sealed record (§5) |

Any other kind closes the connection. REJECT reasons:

| Reason | Value |
| --- | --- |
| `badVersion` | 1 |
| `unknownDevice` | 2 |
| `pairingClosed` | 3 |
| `busy` | 4 |

## 3. Pairing

An explicit request on Android opens a pairing window and shows a
QR code:

```
tether1:<base64url(S_P)>.<base64url(token)>.<base64url(name)>
```

- `S_P` is the peripheral's long-term static P-256 public key
  (65 bytes, uncompressed X9.63 point `0x04 ‖ X ‖ Y`).
- `token` is 16 random bytes. The code is open for **5 minutes**
  and **one use** (`KeyStore.pairingTtl`); completing a pairing
  closes it.
- A pair-mode HELLO repeated by the same central within **10
  minutes** of a completed pairing is still accepted with that
  pairing's token (`KeyStore.repeatGrace`) — the central may have
  lost the peripheral's FIN.

Both sides keep a long-term static P-256 key pair (in secure
storage: Keychain on iOS, EncryptedSharedPreferences on Android).
After pairing, the central is recognised by its static public key
alone; pairing a second device never forgets the first. Up to **8**
paired devices are stored, each with its own pairing-secret state
and timestamps (name, paired date, last seen); pairing a ninth
forgets the least-recently-seen one, and any device can be
forgotten on its own. Source: `lib/src/link/key_store.dart`,
`lib/src/protocol/crypto.dart` (`PairingCode`).

## 4. Handshake

Both sides generate a fresh ephemeral P-256 key pair per handshake.
The central sends HELLO (148 bytes):

```
ver: u8 = 1 | mode: u8 | E_C: 65 | n_C: 16 | S_C: 65
```

`mode` is `0` (resume) or `1` (pair). `E_C` is the central's
ephemeral public key, `n_C` a 16-byte nonce, `S_C` the central's
static public key. The peripheral answers HELLO_ACK (82 bytes):

```
ver: u8 = 1 | E_P: 65 | n_P: 16
```

Resume mode accepts any static key in the paired list; pair mode
requires the pairing token (or, after rotation, one of the
candidate PSKs in §6). Unknown device, closed pairing, or a bad
version is answered with REJECT instead of HELLO_ACK.

Both sides compute the transcript hash and the session keys:

```
th  = SHA-256("TETHER-HS-1" ‖ HELLO ‖ HELLO_ACK)
dh1 = ECDH(E_C, E_P)      ephemeral × ephemeral
dh2 = ECDH(E_C, S_P)      central ephemeral × peripheral static
dh3 = ECDH(E_P, S_C)      peripheral ephemeral × central static
okm = HKDF-SHA256(salt = th, ikm = dh1 ‖ dh2 ‖ dh3 ‖ psk,
                  info = "tether/1 keys", L = 64)
c2p = okm[0:32]           central → peripheral
p2c = okm[32:64]          peripheral → central
```

`psk` is the pairing token in pair mode and empty in resume mode.
The central then sends its FIN: a sealed record (§5) on channel
`0xff` whose plaintext is `th`; the peripheral verifies it and
answers with its own FIN sealed the same way. A failed FIN (wrong
PSK, wrong transcript) ends the handshake. Source:
`lib/src/protocol/crypto.dart` (`Hello`, `KeySchedule`,
`PeripheralHandshake`, `CentralHandshake`).

## 5. Sealed records

Each direction counts sealed records from 0 and adds 1 per record.
A sealed record body is:

```
ctr: u64 BE ‖ ciphertext ‖ tag (16 bytes)
```

The plaintext is `channel ‖ payload`, with channels `0x00`
control, `0x01` audio, `0xff` finish. AES-256-GCM with:

```
nonce = 0x00000000 ‖ ctr (u64)        12 bytes
aad   = 0x10 ‖ ctr (u64)              9 bytes
```

The receiver requires `ctr` to equal the next expected value
exactly; anything else (replay, gap, reorder, bad tag) throws and
closes the session. A session never sends 2³² records; it
reconnects instead. Source: `lib/src/protocol/crypto.dart`
(`SecureSession`).

## 6. Key rotation (rekey)

A copied QR must stop working after the first registration. Both
sides derive the rotated pairing secret ("next key") from the
pairing token — the central from the QR code, the peripheral
because it generated the token — so it is never sent:

```
next = HKDF-SHA256(
  salt = SHA-256("tether/1 next salt"),
  ikm  = token,
  info = "tether/1 next",
  L    = 32)
```

The label lives in the same `tether/1` namespace as the session
key schedule's `"tether/1 keys"`; it deliberately differs from
EasyCall's `xcall/v1/next`, because this is a different protocol.
The derivation does not depend on the handshake transcript, so the
peripheral can accept the `next` key as a pair-mode PSK before any
session exists. Source: `KeySchedule.deriveNext`.

The central's first authenticated message is `sync` (§7); while
the central holds a `next` key it adds `"rekey": "1"` to its `sync`
body. On receiving it, the peripheral replaces that device's stored
pairing secret with `next` and keeps the old secret as the previous
one. Rotation happens at most once per pairing, so a repeated
`rekey` flag is harmless.

Until the rotation is confirmed, the peripheral accepts a
pair-mode HELLO proving any of these PSKs, in trial order
(`KeyStore.pskCandidatesFor`, tried by `PeripheralHandshake`):

1. the device's current pairing secret,
2. its previous secret, while the 10-minute repeat grace lasts,
3. the derived `next` key — accepted even before the rotation is
   confirmed, so a lost `rekey` sync never locks the peer out.

A copied QR presented by a *different* device is rejected: the
candidates are looked up per central static key, and pairing is
closed after the first registration. A pair-mode HELLO from an
unknown device with no open pairing is rejected with
`pairingClosed`.

## 7. Messages

Messages are UTF-8 JSON objects on the control channel (`0x00`),
in the envelope `{"t": "<type>", "id": <int>?, "re": <int>?,
"b": { ... }?}`. `id` is set on requests that expect an answer; the
answer carries `re`. Unknown types are ignored. Times are Unix
epoch milliseconds. Source: `lib/src/protocol/messages.dart`
(`Message`, `MessageType`); senders are `lib/src/link/client.dart`
(central) and `lib/src/link/hub.dart` (peripheral).

| Sender | Type | Fields |
| --- | --- | --- |
| Central | `ping` | `ts` |
| Peripheral | `pong` | `ts` |
| Central | `sync` | `sms`, `calls` (highest ids held), `contacts` (version), `codecs`, `client` (`kind`, `name`, optional `barkKey`), optional `rekey` (`"1"`, see §6) |
| Peripheral | `sync.ids` | `sms`, `calls` (id ranges still held), `contacts` (version) |
| Peripheral | `sms.batch` | `items` (SMS objects), `more` |
| Peripheral | `contacts.batch` | `items` (contact objects), `more`, `version`, `full` |
| Peripheral | `calls.batch` | `items` (call rows), `more` |
| Peripheral | `sms.new` | SMS fields |
| Peripheral | `sms.unread` | `ids` |
| Central | `sms.send` | `to`, `body`, optional `sub`, `draft` |
| Peripheral | `sms.result` | `ok`, `state`, `err` |
| Central | `sms.read` | `thread`, `upTo` |
| Central | `sms.delete` | `ids`, optional `thread` |
| Peripheral | `sms.deleted` | `ids` |
| Central | `calls.delete` | `ids` |
| Peripheral | `calls.deleted` | `ids` |
| Central | `lists.set` | block / mute lists |
| Peripheral | `lists` | block / mute lists |
| Central | `contact.add` / `contact.update` | contact object |
| Central | `contact.star` | `id`, `on` |
| Peripheral | `contact.result` | `ok`, `err` |
| Peripheral | `call.state` | `cid`, `num`, `state` (`ringing`, `active`, `ended`), `dir` |
| Peripheral | `call.list` | live calls |
| Central | `call.answer` / `call.reject` / `call.end` | `cid` |
| Central | `call.hold` | `cid`, `on` |
| Central | `call.mute` | `on` |
| Central | `call.dtmf` | `cid`, `d` (one digit) |
| Central | `call.dial` | `num`, `cid`, optional `sub` |
| Peripheral | `call.dialed` | `ok`, `err` |
| Central | `call.take` | claims call audio |
| Peripheral | `audio.start` | `codec`, `rate`, `ms` (20), `up`, `bitrate` |
| Peripheral | `audio.stop` | — |
| Peripheral | `status` | battery / SIM / network state |
| Central | `net.get` / `net.set` | network switch request |
| Peripheral | `net.state` | observed network state |
| Central | `selftest` | — |
| Peripheral | `selftest.result` | `methods` |
| Central | `unpair` | — |
| Peripheral | `error` | `err` (reply to a failed request) |

An SMS object has integer `id`, `thread`, string `address`,
`body`, numeric `date`, `box` (1 inbox, 2 sent, 3 draft, 4
outbox, 5 failed, 6 queued), boolean `read`, optional `sub`. A
contact object has integer `id`, string `name`, `phones`
(`{n, type, label}`), `emails`, optional `photo`, boolean
`starred`. A call row has integer `id`, string `num`, `name`,
numeric `date`, `dur`, `type`.

The peripheral sends `sync.ids` and the batches in answer to a
`sync`; snapshot pages, command replies, and SMS receipts go to
the requesting device only. Disconnect pauses authentication for
that device until it reconnects. `unpair` tells the peripheral to
forget this device at once.

## 8. Audio

Live call audio travels on the audio channel (`0x01`) as sealed
records (§5) whose payload is one encoded frame per record.
`audio.start` announces the stream: `codec` is `opus` when the
central advertised it, else `pcmu`; `rate` is 16 kHz over BLE and
48 kHz over LAN or any non-BLE transport (far mode); `ms` is 20;
`bitrate` is 32000 for Opus, 64000 for µ-law; `up` says the uplink
is live. G.711 µ-law is always 8 kHz. Opus frames are 20 ms
(320 samples at 16 kHz, 960 at 48 kHz). Audio frames older than
60 ms at send time are dropped, never queued. Source:
`lib/src/protocol/audio.dart`, `lib/src/link/audio_session.dart`.

## 9. Test vectors

`test/fixtures/vectors.json` holds shared vectors usable by Dart
and native tests: the pair- and resume-mode handshakes, the
pairing code, G.711, OTP, and the `rekey` section — the same fixed
keys as the pair-mode handshake, with the central using the derived
`next` key as its pair-mode PSK, the resulting session keys and
FIN records, and the first sealed control record after FIN: a
`sync` carrying `"rekey": "1"`. The fixed token and keys in the
vectors are for tests only and must never be used by the app.
