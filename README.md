# BetterDisplayOSS

A tiny macOS menu bar app (one Swift file, no dependencies) that does two things:

1. **Brightness keys follow the mouse.** Press the keyboard brightness keys and the display under the mouse pointer changes, not just the built-in one. The native macOS brightness indicator appears on that display.
2. **Disable / re-enable displays** from the menu bar, without unplugging them.

Plus **Launch at Login**.

## How brightness is controlled

| Display | Method |
|---|---|
| Built-in & Apple displays | `DisplayServices` (real backlight) |
| External, DDC/CI reachable | DDC/CI over `IOAVService` (real backlight, Apple Silicon) |
| External, no DDC (e.g. behind an MST dock) | Software dimming via the gamma table (min 10%) |

DDC is tried first; if the bus rejects the write, the display switches to software dimming automatically. Many Thunderbolt/USB-C docks with DisplayPort MST hubs block DDC — connect the monitor directly to get real backlight control.

## Build & run

Requires an Apple Silicon Mac, macOS 13+, and Xcode command line tools.

```sh
./build.sh
open build/BetterDisplayOSS.app
```

`build.sh` signs with your first *Apple Development* identity if you have one (so permissions survive rebuilds), otherwise ad-hoc. Override with `SIGN_ID=<identity> ./build.sh`.

On first launch grant **Accessibility** (and **Input Monitoring** if asked) in System Settings → Privacy & Security. The menu shows a "Grant Accessibility…" item until the brightness keys are hooked.

### Diagnostics

```sh
build/BetterDisplayOSS.app/Contents/MacOS/BetterDisplayOSS --selftest   # pure-logic checks
build/BetterDisplayOSS.app/Contents/MacOS/BetterDisplayOSS --probe      # list displays, DDC matches, read DDC brightness
```

## Safety

- The last active display can't be disabled.
- Disabling the built-in display asks for confirmation (on some Macs, e.g. M3, it may not come back until restart).
- **Quit** re-enables every display the app disabled and restores normal colors.

## How it works

- **Target display:** an active `CGEventTap` catches `NX_SYSDEFINED` brightness key events, reads `NSEvent.mouseLocation`, finds the `NSScreen` whose frame contains it, and maps it to a `CGDirectDisplayID` via `NSScreenNumber`.
- **Disabling:** `CGBeginDisplayConfiguration` → private `CGSConfigureDisplayEnabled` → `CGCompleteDisplayConfiguration`. Disabled displays are found again with private `CGSGetDisplayList`.
- **OSD:** private `OSDManager` from `OSD.framework`.

Private symbols are resolved at runtime with `dlsym`, so they may break in a future macOS release.

## Limitations

- Apple Silicon only for DDC (no Intel `IOFramebuffer` I2C path).
- Two identical monitors: the first EDID vendor/model match wins.
- No fine-step modifier keys.

## License

[MIT](LICENSE). Independent open-source project, not affiliated with or endorsed by BetterDisplay or its developer.
