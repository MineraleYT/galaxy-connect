<p align="center"><img src="Resources/AppIcon.png" width="160" alt="Galaxy Connect icon"></p>

# Galaxy Connect

Native macOS app that connects your Mac to your Samsung Galaxy phone and tablet:
shared clipboard, calls, phone files in Finder, Multi Control, hotspot, second
screen, phone camera as webcam, the phone's music controls and Galaxy Buds. Written from scratch in Swift and SwiftUI.

> Status: public beta. Expect rough edges; features marked "untested" have not
> yet been tried on every device. Bug reports are welcome in Issues.

## Features

| Feature | Status |
|---|---|
| Samsung account sign-in | working |
| Phone battery | working (tested with a Galaxy S26 Ultra); Wi-Fi-only tablets do not report it |
| Shared clipboard (text) | working (tested with a Galaxy S26 Ultra) |
| Shared clipboard (images, phone → Mac) | working, also across routed LANs (Mac on Ethernet, phone on another Wi-Fi subnet) |
| Shared clipboard (images, Mac → phone) | working, also across routed LANs |
| Devices hub (drag a device onto the Mac to start Multi Control) | beta |
| Calls | beta: incoming calls ring on the Mac and can be answered there |
| Phone files in Finder | working (tested with a Galaxy S26 Ultra); needs Storage share on in the phone's Connected devices settings |
| Multi Control | working (tested with a Galaxy S26 Ultra) |
| Auto Hotspot (without disabling SIP) | working (tested with a Galaxy S26 Ultra) |
| Galaxy Buds auto switch | beta |
| Second screen (Galaxy Tab) | beta, over a USB cable through Samsung's own USB channel, no `adb` or USB debugging needed (tested with a Galaxy Tab S9) |
| Phone media control (what plays, play/pause, next/previous, volume) | beta (tested with a Galaxy S26 Ultra): turn on **Media control** in the phone's panel; controls also in the menu bar. Needs the phone paired with the Mac over Bluetooth; play/pause and track changes go through Multi Control and turn the phone's screen on. No cover art |
| Take photo / scan document on the phone (menu bar) | working (tested with a Galaxy S26 Ultra): photos and image scans go to the clipboard and Downloads, text scans to the clipboard |
| Camera share (phone camera as webcam) | working (tested with a Galaxy S26 Ultra): as "OBS Virtual Camera" when OBS is installed, else in a preview window; own system webcam needs a paid Apple Developer signature, untested |

## Install

1. Download `GalaxyConnect.dmg` from the [latest release](https://github.com/MineraleYT/galaxy-connect/releases), open it and
   drag `Galaxy Connect.app` onto Applications.
2. The beta is not notarized: the first time, right-click the app and choose
   **Open**, or run `xattr -dr com.apple.quarantine "/Applications/Galaxy Connect.app"`.
3. Sign in with your Samsung account under **General**. Phones and tablets on the
   same account connect by themselves over Bluetooth when they are nearby.

Requires macOS 15 or later, on Apple Silicon or Intel Macs. The app is in English and
Italian: it follows the system language, or pick one under **General > Language**.

### Updates

From the release after 0.1.0-beta, the app checks GitHub for a new release at launch and every six hours,
and **About** shows the installed version. **Install** downloads the new disk image,
checks its checksum and signature, and the new version replaces the old one when you
press **Restart Now** or quit the app. Builds made from source only say that an update exists.

Stable releases (0.1.1, 0.1.2, …) are published by hand. Turn on **About > Receive beta
versions** to also get a beta built from every change on `main` (e.g. `0.1.1-beta.42`);
turn it off to stay on stable releases. Pull requests go to `dev`, which is merged into
`main` from time to time, so each beta collects several changes.

### Second screen (beta)

Connect the tablet to the Mac with a USB cable: the switch in the tablet's
panel becomes available. The picture goes over the same USB channel Samsung's Windows app uses, so
neither `adb` nor USB debugging is needed.

If that channel does not open, the app falls back to Android's `adb` when it
is installed (`brew install android-platform-tools`, then turn on **USB
debugging** on the tablet and accept its prompt).

## Build

Requires macOS 15 and Xcode 16 or later.

```sh
swift test                 # protocol tests (also run on Linux)
bash scripts/build-app.sh  # creates dist/Galaxy Connect.app
```

The app is a universal binary (Apple Silicon and Intel). For a quicker local build of one
architecture only, run `ARCHS=arm64 bash scripts/build-app.sh` (or `ARCHS=x86_64`).

The interface is written in Italian, the source language; English lives in
`Sources/GalaxyConnect/Resources/Localizable.xcstrings`. After changing text in
the app, run `python3 -I scripts/update-strings.py` to add new strings to the
catalog (and drop unused ones), then translate the ones it lists.

Camera share shows the phone's camera as a system webcam ("Galaxy Camera")
through a CoreMediaIO camera extension. macOS installs it only from an app in
/Applications signed by a team allowed to install system extensions (SIP stays
on). Build it in with:

```sh
TEAM_ID=XXXXXXXXXX APP_PROFILE=path/to/app.provisionprofile bash scripts/build-app.sh
```

Without it, Camera share feeds OBS Studio's free virtual camera (install OBS
and press "Start Virtual Camera" once), or shows a preview window.

### Debug

Turn on **Debug mode** in General to see the app's log live, then copy or
export it. To start with it on and the log printed in Terminal:

```sh
GALAXY_CONNECT_DEBUG=1 "dist/Galaxy Connect.app/Contents/MacOS/GalaxyConnect"
```

Use `GALAXY_CONNECT_DEBUG=2` (or **Verbose log** in General) to also log
every packet exchanged with phones and tablets.

The same messages are in the system log:
`log show --last 10m --predicate 'subsystem == "io.github.mineraleyt.galaxyconnect"' --info`.
Anything private (tokens, keys, clipboard contents) shows as `<private>`.

## Principles

- No feature requires disabling System Integrity Protection or injecting code
  into system processes.
- Credentials are stored in the macOS Keychain.
- Network traffic goes only to Samsung (sign-in) and to your own devices.

## Credits

The protocol knowledge comes from the reverse engineering in
[galaxy-continuity-mac](https://github.com/Clascheurduturfu/galaxy-continuity-mac)
by Barnabé Jouanard (MIT). The design follows
[T3 Code](https://github.com/pingdotgg/t3code). See [NOTICE.md](NOTICE.md).

Not affiliated with Samsung. Galaxy is a trademark of Samsung Electronics.

## License

MIT. See [LICENSE](LICENSE).
