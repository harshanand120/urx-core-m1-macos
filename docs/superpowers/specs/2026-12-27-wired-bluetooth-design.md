# Wired + Bluetooth support — design

**Intent:** the menu bar app works however the Core M1 is connected (2.4G dongle, USB cable, Bluetooth), not just the dongle.

**Goals:** battery + settings read/write over all three links. **Non-goals:** profiles, keymaps, Bluetooth standby settings. **Anti-goal:** anything that writes to the mouse without the user acting in the panel.

## Approaches
- **One `Receiver` with a link enum (picked):** packets, parsing and UI are shared; only the transfer differs per link.
- Separate class per link: duplicates the packet/settings plumbing for three small transfer functions.
- Wired only via the existing feature-report path, Bluetooth later: user wants all three.

## Design
- **Matching**, in priority order: wired `0x3151:0x5043` (usage page 0xFFFF/2) → Bluetooth `0x503C` (whole device, primary usage 1/6) → dongle `0x5045` (0xFFFF/2). If the mouse is on Bluetooth the dongle only reports it disconnected, so Bluetooth beats the dongle.
- **Dongle:** unchanged (F7 status / F6 target / FC fill).
- **Wired:** feature report ID 0: send cmd; writes wait 30 ms; reads read the feature report back.
- **Bluetooth:** output report 6 (65 bytes + report-ID byte). Commands go wrapped `[0x55, cmd64]`; `0x77` (info) goes raw. Replies arrive as input report 6: `0x55` + 64-byte reply, `0x77` = info (byte 1 battery %), `0x88` = low-power mode (treated as asleep). Wait up to 2 s.
- **All links:** a read reply must echo the command byte, else "No reply".
- **Battery:** dongle F7, Bluetooth `0x77`, wired unknown → panel/menu bar shows "USB".
- **Permission:** Bluetooth device includes a keyboard collection, so opening it needs Input Monitoring. On `kIOReturnNotPermitted`, request access and tell the user where to allow it.
- **Signing:** `build.sh` re-signs `CoreM1.app` with the "Apple Development: Harsh Anand" cert so the Input Monitoring grant survives rebuilds (ad-hoc signatures change every build).

## Testing
- Self-test: Bluetooth framing (wrap, raw 0x77, report-ID strip, unwrap).
- On device, reads only (user-approved): Bluetooth `0x77`, `0x9F`, `0x90` via `--dump`. Writes are done by the user from the panel. Wired is untested until the cable is plugged in.

## Left to the builder
Exact Swift shape; source: hub.urx.co.in `safeTransfer` (decoded 2026-12-27).
