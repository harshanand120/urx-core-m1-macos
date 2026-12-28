# URX Core M1 — HID protocol (Rongyuan)

Source: URX hub (hub.urx.co.in) JS bundle + its `wasm/rt.wasm` packet builders, run offline in Node.
Status legend: **✅ verified on device** · **🧪 from hub code / WASM output, not yet sent to the mouse**

## Devices

| Mode | VID | PID | Interface | Transport |
|---|---|---|---|---|
| Wired | 0x3151 | 0x5043 | usage page 0xFFFF, usage 0x02 | 64-byte feature report, report ID 0 ✅ (no receiver steps; battery read unknown) |
| 2.4G dongle | 0x3151 | 0x5045 | usage page 0xFFFF, usage 0x02 | 64-byte feature report, report ID 0 ✅ |
| Bluetooth (LE) | 0x3151 | 0x503C | one HID device (primary usage 1/6); vendor collection 0xFF55/0x0202 | output + input report ID 6, 65 bytes, wrapped (see end) ✅ |

Measured report rate while moving (`./rate.sh`, 2026-12-27): USB 501/s at 500 Hz, 1000/s at 1000 Hz;
Bluetooth 123/s at 1000 Hz (Bluetooth LE connection interval, not the polling setting).

Capabilities (hub metadata): 8 profiles · 8 DPI slots · DPI 50–24000 step 50 · polling 125/250/500/1000 Hz ·
standby up to 18 h · 16 remappable buttons · no RGB.

macOS note ✅: `IOHIDDeviceGetReport` reports `len = 65` but data starts at byte 0 (no report-ID prefix).

## Packet format

Every command is 64 bytes:

```
byte 0     cmd        (< 0x80 = write/set, >= 0x80 = read; read = set | 0x80)
bytes 1-6  args
byte 7     checksum = ~(sum of bytes 0..6) & 0xFF
bytes 8-63 payload (zero-filled)
```

Receiver commands (0xF6, 0xF7, 0xFC, 0xFD) carry **no checksum**. Replies are not checksum-validated by the hub.

## 2.4G receiver commands

| Cmd | Bytes | Purpose |
|---|---|---|
| GET_STATUS ✅ | `f7 00…` | receiver status (send, wait 10 ms, read feature report) |
| SPECIFY_TARGET | `f6 05 00…` mouse · `f6 0a 00…` keyboard | route next command to that device (no reply) |
| FILL_BUFFER | `fc 00…` | ask receiver to load the device's reply into the feature report |
| QUERY_IDENTITY | `fd 00…` | receiver identity (send, wait 10 ms, read) |

GET_STATUS reply ✅:

| Byte | Field |
|---|---|
| 0 | inDataReady (1 = a device reply is waiting) |
| 1 | keyboard battery % |
| 2 | **mouse battery %** |
| 3 | keyboard disconnected |
| 4 | mouse disconnected |
| 5 | setReportReady (1 = receiver can accept a command) |
| 6 | connected device count |
| 7 | usbMode |

### Transaction sequence (2.4G, from hub `safeTransfer`) — reads ✅, writes ✅ (polling rate set from the app, confirmed in the hub)

If GET_STATUS byte 4 = 1 the mouse is asleep: commands go nowhere and `inDataReady` never sets. Byte 2 still holds the last battery value.

Writes (cmd < 0x80):
1. Poll GET_STATUS every 100 ms (max 5) until `setReportReady == 1`
2. Send `SPECIFY_TARGET(mouse)`, wait 10 ms
3. Send the command, wait ~30 ms. No reply.

Reads (cmd >= 0x80): steps 1–3, then
4. Poll GET_STATUS every 100 ms (max 5) until `inDataReady == 1`
5. Send FILL_BUFFER, wait 10 ms
6. Get feature report → reply

Hub retries the whole thing up to 3×, and serialises all HID traffic through one queue.
Wired mode skips the receiver steps: send the command, then read (reads) or wait 30 ms (writes).

## Mouse commands 🧪

Exact bytes produced by `rt.wasm` (trailing zeros omitted; `P` = profile 0–7).

### Reads

| Command | Bytes | Reply parsed as |
|---|---|---|
| Device info ✅ | `8f 00 00 00 00 00 00 70` | deviceId = u32 LE @1 (0x0F25 = 3877); firmware = `${b[8]}${pad2(b[7])}` ("005") |
| Current profile ✅ | `82 00 00 00 00 00 00 7d` | profile = b[1] (reply echoes the 8-byte header, so b[1] may just be the echo) |
| All params (P) ✅ | `9f P 00 00 00 00 00 cs` | see below |
| DPI (P) ✅ | `90 P 00 00 00 00 00 cs` | see below |
| Keymapping (P) | `81 P 01 00 00 00 00 cs` | 16 buttons × 4 bytes (layout unverified) |
| Sleep | `86 00 00 00 00 00 00 79` | standby; parser offsets look odd — prefer All params |
| Performance | `88 00 00 00 00 00 00 77` | hub parser is a stub (all fields = b[1]) — prefer All params |
| Sensor | `92 00 00 00 00 00 00 6d` | not parsed by hub |
| Battery | `8a 00 00 00 00 00 00 75` | not parsed by hub; hub uses GET_STATUS instead. Over USB ✅ the reply is the echoed header + zeros: no battery data |

e.g. P=0: All params `9f 00 … 60`, DPI `90 00 … 6f`, Keymapping `81 00 01 … 7d`.

**All params reply** (byte offsets in raw reply). Live sample, profile 0:
`9f 00 00 00 00 00 00 60 00 03 03 1e 00 1e 00 02 00 00 01 01 02 01 01 01 01 01 01 01 00…`

| Byte | Field |
|---|---|
| 9 | debounce (ms) |
| 10 | scroll release / emulation |
| 11–12 | 2.4G standby, seconds, u16 LE (0 = off) |
| 13–14 | BT standby, seconds, u16 LE (0 = off) |
| 15 | polling rate code (1=1000, 2=500, 4=250, 8=125 Hz) |
| 17 | angle snap (0/1) |
| 18 | ripple correction (0/1) |
| 40 | low latency mode (0/1) |

**DPI reply** (same layout as DPI write). Live sample, 1 slot @ 1600 ✅:
`90 00 00 08 00 00 00 6f 40 06 00… | @24: 40 06 00… | @40: ff 00 00 00 ff 00 00 00 ff ff ff 00 …` (colours are factory defaults; mouse has no LEDs)

| Byte | Field |
|---|---|
| 2 | active slot (0-based) |
| 3 | slot count |
| 8 + 2i | slot i X DPI, u16 LE (0 = slot disabled) |
| 24 + 2i | slot i Y DPI, u16 LE |
| 40 + 3i | slot i colour R,G,B |

### Writes

| Command | Bytes |
|---|---|
| Polling rate ✅ | `08 RATE 00 00 00 00 00 cs` — RATE 1=1000 `…f6`, 2=500 `…f5`, 4=250 `…f3`, 8=125 `…ef` |
| Switch profile | `02 P 00 00 00 00 00 cs` — P=0 `…fd` |
| DPI slots | `10 00 ACTIVE COUNT 00 00 00 cs` + payload (layout as DPI reply, X @8, Y @24, RGB @40) |
| Angle snap | `12 ON 00 00 00 00 00 cs` |
| Ripple correction | `13 ON 00 00 00 00 00 cs` |
| Low latency | `0c ON 00 00 00 00 00 cs` |
| Debounce ✅ | `04 LEVEL 00 00 00 00 00 cs` — hub slider "Click Debounce Delay", level 1–10 (3→4→3 over USB, read back) |
| Scroll emulation ✅ | `05 MS 00 00 00 00 00 cs` — hub "Emulated Scroll Release Delay", 1–255 ms (3→4→3 over USB, read back) |
| 2.4G standby | `06 SECS_LO SECS_HI 00 00 00 00 cs` — 0 = never, hub max 18 h |
| BT standby ✅ | `07 SECS_LO SECS_HI 00 00 00 00 cs` — set to 300 over Bluetooth, read back |

DPI example — slots 400/800/1600/3200, slot 0 active, hub always sends COUNT=8:

```
10 00 00 08 00 00 00 e7  90 01 20 03 40 06 80 0c  00×8  90 01 20 03 40 06 80 0c  00…
```

Open questions (need a live read to confirm):
- DPI write byte 1 is always 0 — probably "current profile"; reads take P there.
- Whether slot X≠Y is honoured (hub has `hasSplitDpi: false` and sends X for Y).
- Exact keymapping / sleep / sensor reply layouts.

## Bluetooth ✅ (battery, all-params and DPI reads verified on device)

From hub `safeTransfer`. No receiver steps, no checksum on the wrapper.

- Send: output report ID 6, 65 bytes. Commands go wrapped `55 <64-byte command>`; `0x77` (info), `0x88`,
  `0xAA` (OTA) go raw, zero-padded. macOS: pass 66 bytes to `IOHIDDeviceSetReport`, report ID `06` first.
- Writes: wait 100 ms, send, wait 30 ms. No reply.
- Reads: listen for input report 6, wait 100 ms, send, take the reply (hub times out at 2 s). A leading `06`
  report-ID byte may be present; strip it. Reply starts with:
  - `55` → the same 64-byte reply as wired/2.4G follows (echoes the command byte)
  - `77` → info: b[1] battery %, firmware = b[3] == 0 ? `${b[2]}` : `${b[3]}${pad2(b[2])}` ✅ (`77 64 00 01` →
    100 %, fw "100"). The hub shows this version on Bluetooth: the wrapped 0x8F reply there is
    `8f 25 0f 00 00 00 01 00 00…` (same device ID, zeros where 2.4G has fw "005").
  - `88` → mouse in low-power mode (hub sets `btLpm`); treat as asleep
- Hub polls `0x77` every 30 s for battery.

macOS ✅: the Bluetooth device includes a keyboard collection, so `IOHIDDeviceOpen` returns
`kIOReturnNotPermitted` (0xE00002E2) until the app has Input Monitoring permission. The grant is tied to the
code signature, so sign with a real certificate (ad-hoc signatures change every build).
