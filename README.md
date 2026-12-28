# urx-core-m1-macos

macOS menu bar app for the URX Core M1 mouse, over the 2.4 GHz dongle, USB cable or Bluetooth.

Shows battery and connection; sets polling rate, DPI slots, sleep timers, click debounce, scroll release,
angle snapping, ripple correction and low latency mode. Low-battery notifications and launch at login.

![The menu bar panel, connected over Bluetooth](docs/panel.png)

Protocol notes (Rongyuan, decoded from the URX web hub): [PROTOCOL.md](PROTOCOL.md).

## Build

```sh
./build.sh                                   # Release build + self-test, copied to ./CoreM1.app
CODESIGN_IDENTITY="Apple Development: …" ./build.sh   # sign with your own certificate
```

Bluetooth needs **Input Monitoring** (System Settings › Privacy & Security): macOS sees the mouse as one device
that includes a keyboard. Sign with a real certificate so the permission survives rebuilds.

## Tools

- `CoreM1.app/Contents/MacOS/CoreM1 --selftest` — packet builders and parsers, no device I/O
- `open -n -W --stdout out.txt CoreM1.app --args --dump` — read-only: link, firmware, battery, settings
- `./rate.sh` — measured report rate per connection (move the mouse while it runs)

## License

MIT, see [LICENSE](LICENSE).
