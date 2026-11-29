# touchbridge

Use a USB touchscreen monitor as a touch input on macOS. macOS recognises many
touch monitors but does nothing with their touches; touchbridge reads the
monitor's HID touch reports and turns them into clicks, drags, scrolling and
Mission Control shortcuts.

Tested with the **Dell P2418HT** (LG Display "LGD AIT Touch Controller",
USB ID `1fd2:6103`) on Apple Silicon. Other monitors that use a standard
Windows-style multi-touch controller may work with `--vendor` / `--product`.

*Not affiliated with or endorsed by Dell or LG Display.*

## Gestures

| Gesture | Result |
|---|---|
| One-finger tap | Left click (tap twice for a double click) |
| One-finger hold or move | Click and drag |
| Two-finger move | Scroll |
| Two-finger tap | Right click |
| Three-finger swipe left / right | Next / previous space or full-screen app |
| Three-finger swipe up / down | Mission Control / App Exposé |

Three-finger swipes send the Mission Control keyboard shortcuts (Ctrl+arrow),
because macOS has no public API for injecting trackpad gestures. They switch
instantly rather than following your fingers. Pinch-to-zoom is not supported.

## Install

1. Connect the monitor's **USB upstream cable** to the Mac, as well as the
   video cable. Touch data travels over USB.
2. Install with [Homebrew](https://brew.sh). Homebrew only loads formulas
   from taps you trust, so add and trust the tap first:

   ```bash
   brew tap innamhunzai/tap
   brew trust innamhunzai/tap
   brew install touchbridge
   ```

3. Start it now and at every login:

   ```bash
   brew services start touchbridge
   ```

4. Grant permissions in **System Settings > Privacy & Security**:
   - **Accessibility**: enable `touchbridge`, so it can click and scroll.
   - **Input Monitoring**: enable `touchbridge`, so it can read the touchscreen.

   If `touchbridge` isn't in the list, click **+**, press Cmd+Shift+G and enter
   `/opt/homebrew/opt/touchbridge/bin/touchbridge`
   (`/usr/local/opt/touchbridge/bin/touchbridge` on Intel Macs).
   Then run `brew services restart touchbridge`.

> After `brew upgrade touchbridge`, macOS may treat the new build as a
> different app. If touch stops working, remove `touchbridge` from both lists,
> add it again, and restart the service.

To run it by hand instead (for testing), stop the service and run
`touchbridge --debug` in a terminal. In that case grant the permissions to your
terminal app.

## Options

```
--list              list connected HID touchscreens and exit
--vendor HEX        vendor ID of the touch controller  (default 1fd2)
--product HEX       product ID of the touch controller (default 6103)
--display N         map touch to screen N
--invert-scroll     flip two-finger scroll direction
--no-seize          do not take exclusive control of the touch device
--debug             print every touch frame
--raw               dump HID elements, values and raw reports
```

To pass options to the background service, run it by hand with the options
you want, or edit the service's plist.

By default touch maps to the screen whose name contains "P2418HT", otherwise
the first screen with "DELL" in its name. The screens and their numbers are
printed at start-up; use `--display N` to pick another.

Logs from the service: `$(brew --prefix)/var/log/touchbridge.log`.

## Trying another monitor

```bash
touchbridge --list                               # find your controller's ID
touchbridge --vendor 1234 --product 5678 --debug # then touch the screen
```

If touches print, it works. If nothing prints, run with `--raw` and open an
issue with the output.

## How it works

Many touch controllers stay silent until the host sets their *Device Mode*
feature to multi-input, which Windows does when the device is plugged in and
macOS does not. touchbridge does this on connect, takes exclusive access to
the device, parses the finger reports, and posts mouse, scroll and keyboard
events with `CGEvent`.

## Build from source

```bash
swiftc -O touchbridge.swift -o touchbridge
./touchbridge --debug
```

## Uninstall

```bash
brew services stop touchbridge
brew uninstall touchbridge
```

## License

MIT
