<p align="center"><img src="Resources/AppIcon.png" width="128" alt="Galaxy Connect icon"></p>

<h1 align="center">Galaxy Connect</h1>

<p align="center">
  A native Mac app for Samsung Galaxy phones and tablets.<br>
  <a href="https://github.com/MineraleYT/galaxy-connect/releases/latest"><b>Download</b></a>
  · macOS 15 or later · Apple Silicon and Intel
</p>

> **Public beta.** Galaxy Connect is not finished yet. Expect rough edges, and treat
> the features marked **Beta** below as lightly tested. Bug reports are welcome in
> [Issues](https://github.com/MineraleYT/galaxy-connect/issues).

<p align="center">
  <img src="docs/media/galaxy-connect-tour.gif" alt="A tour of Galaxy Connect: drag the phone onto the Mac, Multi Control, the device panel and the shared clipboard">
  <br>
  <a href="https://github.com/user-attachments/assets/2e5a6a4f-e881-43eb-91a4-932c1b5988c1">Watch the full video with sound</a>
</p>

## What it does

Galaxy Connect connects your Mac to your Samsung Galaxy phone and tablet. Sign in with the
Samsung account your phone uses, and the phones and tablets on that account connect over
Bluetooth whenever they are nearby. In **Devices**, drag one onto the Mac to start Multi
Control, or click it to open its panel with everything it can do.

| Feature | What you get | Status |
|---|---|---|
| Multi Control | The Mac's mouse and keyboard on the phone or tablet: move the pointer off the right edge of the screen | Working |
| Shared clipboard | Copy on one, paste on the other. Text and images, both ways, with a history on the Mac | Working |
| Phone files in Finder | The phone's storage as a drive in Finder | Working |
| Auto Hotspot | Join the phone's hotspot from the Mac without typing a password | Working |
| Phone battery | The phone's battery level on the Mac | Working |
| Camera share | The phone's camera as a webcam, through OBS's virtual camera or in a preview window | Working |
| Take photo, scan document | From the menu bar: the phone takes it, the result lands in the clipboard and Downloads | Working |
| Calls | Calls to the phone ring on the Mac too; answer and talk through the Mac | Beta |
| Second screen | A Galaxy Tab as a second display, over a USB cable | Beta |
| Media control | What the phone plays, with play/pause, next, previous and volume, in the app and the menu bar | Beta |
| Galaxy Buds | Buds switch to the Mac by themselves | Beta |

<table>
  <tr>
    <td width="50%"><img src="docs/images/devices.png" alt="Devices: the Mac in the middle, the phone and tablet below, ready to be dragged onto it"></td>
    <td width="50%"><img src="docs/images/device-panel.png" alt="A phone's panel with switches for Multi Control, Storage share, Camera share, Hotspot and Media control"></td>
  </tr>
  <tr>
    <td>Drag a device onto the Mac to connect it.</td>
    <td>Each device has a panel with its features.</td>
  </tr>
  <tr>
    <td><img src="docs/images/clipboard.png" alt="Clipboard settings and the history of what was copied on each device"></td>
    <td><img src="docs/images/calls.png" alt="Calls settings and the list of recent calls"></td>
  </tr>
  <tr>
    <td>The clipboard history, from every device.</td>
    <td>Calls ring on the Mac too.</td>
  </tr>
</table>

<sub>Screenshots from the app's demo mode, with made-up devices and data.</sub>

## Install

1. Download `GalaxyConnect.dmg` from the
   [latest release](https://github.com/MineraleYT/galaxy-connect/releases/latest), open it
   and drag **Galaxy Connect** onto Applications.
2. The app is not notarized, so macOS blocks it the first time. Run
   `xattr -dr com.apple.quarantine "/Applications/Galaxy Connect.app"` in Terminal, then
   open it again.
3. The welcome screens walk you through signing in with your Samsung account and let you
   try the device hub. You can see them again from **General > Advanced > Introduction**.

You need a Mac with macOS 15 or later and Bluetooth, and a Galaxy phone or tablet signed in
to the same Samsung account. The app is in English and Italian: it follows the system
language, or pick one under **General > Language**.

### Updates

Galaxy Connect checks GitHub for a new version at launch and every six hours. Click
**Install** in **About**, and the new version takes over when you click **Restart Now** or
quit the app. To get betas as well, turn on **About > Receive beta versions**.
Every release is signed with the project's update key, and the app installs only what that
key signed.

### Setting up some features

- **Phone battery:** the phone sends it only while **Auto Hotspot** is on: Settings >
  Connections > Mobile Hotspot and Tethering > Mobile Hotspot. Airplane mode turns it off.
  Wi-Fi-only tablets don't report it.
- **Phone files in Finder:** turn on **Storage share** in the phone's Connected devices
  settings.
- **Media control:** pair the phone with the Mac over Bluetooth, then turn on **Media
  control** in the phone's panel. Play/pause and track changes go through Multi Control and
  turn the phone's screen on.
- **Second screen:** connect the tablet with a USB cable; the switch in its panel becomes
  available. No `adb` or USB debugging needed. If Samsung's USB channel doesn't open, the app
  falls back to `adb` when it is installed (`brew install android-platform-tools`, with USB
  debugging on).
- **Camera share:** with [OBS Studio](https://obsproject.com) installed and its virtual
  camera started once, the phone shows up as "OBS Virtual Camera" in any app. Otherwise it
  opens in a preview window.

### Privacy

- No feature asks you to turn off System Integrity Protection or injects code into other
  apps.
- Your Samsung sign-in is kept in the macOS Keychain.
- The app talks only to Samsung (sign-in and calls), to your own devices, and to GitHub to
  look for updates.
- The link to your devices uses Samsung's own encryption, which has known weaknesses: on a
  network you don't trust, someone watching it could work out what you type with Multi Control.
  Details in the [protocol notes](Sources/GalaxyConnect/Research/README.md#security-limits-of-samsungs-protocol).

## Linux (preview)

A Linux client is in progress: `galaxy-connect`, a GTK 4 app with a tray icon. Its interface
is in Italian only for now.

**What works today:** Samsung sign-in, the device list, the connection to the phone over
Bluetooth and then Wi-Fi, the shared clipboard (text and images, both ways), Auto Hotspot
through NetworkManager, what the phone plays as an MPRIS player (track and volume; play and
pause need Multi Control), and notifications for connections, received images and low
battery. The window has the Devices, General, Clipboard and About pages; the tray icon opens
the same panel as the Mac's menu bar. Multi Control, calls, phone files, Camera share, Galaxy
Buds and second screen are shown but turned off.

### Requirements

- The clipboard uses `wl-clipboard` on Wayland sessions and `xclip` on X11 sessions.
- Bluetooth through BlueZ, with the adapter on.
- GTK 4 (4.14 or later), D-Bus and [gtk4-layer-shell](https://github.com/wmww/gtk4-layer-shell)
  from your distribution. The AppImage carries the Swift runtime but not these.
- For the tray icon, a desktop with StatusNotifierItem support (KDE Plasma; on GNOME, the
  AppIndicator extension).

```sh
sudo dnf install gtk4 gtk4-layer-shell wl-clipboard bluez             # Fedora
sudo apt install libgtk-4-1 wl-clipboard bluez                        # Ubuntu 24.04 (*)
sudo pacman -S gtk4 gtk4-layer-shell wl-clipboard bluez               # Arch
```

(*) Ubuntu 24.04 doesn't package gtk4-layer-shell: build it with
`sudo scripts/install-gtk4-layer-shell.sh` (needs `meson ninja-build libgtk-4-dev
libwayland-dev wayland-protocols`).

### Install

Download `GalaxyConnect-x86_64.AppImage` from the artifacts of the newest
[CI run](https://github.com/MineraleYT/galaxy-connect/actions/workflows/ci.yml) (or build it, below), make it executable and run it:

```sh
chmod +x GalaxyConnect-x86_64.AppImage
./GalaxyConnect-x86_64.AppImage
```

Keep it in a fixed place, such as `~/Applications`: the sign-in handler and **Open at login**
point to the AppImage's path, so after moving it, sign in again or toggle the setting.

### First sign-in

From the window, **General > Sign in with Samsung**, or from a terminal:

```sh
./GalaxyConnect-x86_64.AppImage signin
```

Both open Samsung's login page in your browser. The app registers itself as the handler of
Samsung's `ms-app://` redirect, so the browser hands the login back by itself; if it
doesn't, copy the `ms-app://…` address and paste it in the terminal. Other commands:
`devices`, `run [device]` (connect without the tray icon), `scan` and `signout`.
The sign-in is kept in the desktop keyring (GNOME Keyring, KWallet) through libsecret;
without a keyring it falls back to a file in `~/.config/galaxy-connect`, readable only by you.

## For developers

Galaxy Connect is written from scratch in Swift and SwiftUI.

| Path | What's there |
|---|---|
| `Sources/GalaxyCore` | The protocol: sign-in, BLE and Wi-Fi sessions, every feature's messages. No UI; builds and tests on Linux too |
| `Sources/GalaxyConnect` | The Mac app |
| `Sources/GalaxyCamera` | The camera extension behind Camera share |
| `Sources/GalaxyConnect/Research` | Debug-only tools and the protocol notes ([README](Sources/GalaxyConnect/Research/README.md)) |

### Build

Requires macOS 15 and Xcode 16 or later.

```sh
swift test                              # protocol tests
bash scripts/build-app.sh               # dist/Galaxy Connect.app, universal
ARCHS=arm64 bash scripts/build-app.sh   # quicker: one architecture
CONFIG=debug bash scripts/build-app.sh  # with the research tools
```

Camera share can also appear as a system webcam ("Galaxy Camera") through a CoreMediaIO
extension. macOS installs it only from an app in /Applications signed by a team allowed to
install system extensions:

```sh
TEAM_ID=XXXXXXXXXX APP_PROFILE=path/to/app.provisionprofile bash scripts/build-app.sh
```

`APP_PROFILE` must be a provisioning profile of that team with the System Extension
capability; the script stops before building if it isn't. These builds use the hardened runtime.
The extension takes the app's version, and macOS replaces an installed extension only with
a different version: set `APP_VERSION` and `BUILD_NUMBER` (as releases do) to update it.

On Linux (Swift 6, plus the `-dev` packages of D-Bus, GTK 4 and gtk4-layer-shell):

```sh
swift test                              # protocol tests, builds the client too
swift run galaxy-connect                # the client from the build folder
bash scripts/build-appimage.sh          # dist/GalaxyConnect-<arch>.AppImage
```

The AppImage runs only where glibc is as new as on the machine that built it; CI builds it on
Ubuntu 24.04 (glibc 2.39) and keeps it as a workflow artifact.

### Interface text

The interface is written in Italian, the source language. English lives in
`Sources/GalaxyConnect/Resources/Localizable.xcstrings`. After changing text in the app,
run `python3 -I scripts/update-strings.py` to add new strings to the catalog (and drop
unused ones), then translate the ones it lists. `--check` validates the catalog.

### Debugging

Turn on **Debug mode** in General to see the app's log live, then copy or export it. To start
with it on and the log printed in Terminal:

```sh
GALAXY_CONNECT_DEBUG=1 "dist/Galaxy Connect.app/Contents/MacOS/GalaxyConnect"
```

`GALAXY_CONNECT_DEBUG=2` (or **Verbose log**) also logs every packet exchanged with phones
and tablets. The same messages are in the system log:
`log show --last 10m --predicate 'subsystem == "io.github.mineraleyt.galaxyconnect"' --info`.
Anything private (tokens, keys, clipboard contents) shows as `<private>`.

### Demo mode

`GALAXY_CONNECT_DEMO=1` starts the app with made-up devices and data and no connections,
for screenshots and UI work. The screenshots above come from it.

| Variable | Values |
|---|---|
| `GALAXY_CONNECT_DEMO_PAGE` | `general`, `devices`, `clipboard`, `calls`, `buds`, `about` |
| `GALAXY_CONNECT_DEMO_APPEARANCE` | `light`, `dark`, `system` |
| `GALAXY_CONNECT_DEMO_SIZE` | `WxH` (for example `1100x720`) or `full` |
| `GALAXY_CONNECT_DEMO_SIDEBAR` | `0` hides the sidebar, `1` shows it |
| `GALAXY_CONNECT_DEMO_DOCKED` | `1`: the tablet is connected with Multi Control on |
| `GALAXY_CONNECT_DEMO_SHEET` | with `DOCKED=1`: `phone` or `1` (the tablet) opens that device's panel |
| `GALAXY_CONNECT_WALLPAPER` | a picture's path to use instead of the desktop's behind the Devices hub, or `none` for the plain gradient (the welcome screens have their own backdrop) |

`GALAXY_CONNECT_ONBOARDING=1` shows the welcome screens for one run (with or without demo
mode), without changing whether they were already finished.

```sh
GALAXY_CONNECT_DEMO=1 GALAXY_CONNECT_DEMO_PAGE=clipboard GALAXY_CONNECT_DEMO_APPEARANCE=dark \
  "dist/Galaxy Connect.app/Contents/MacOS/GalaxyConnect" -AppleLanguages '(en)'
```

### Contributing

Open pull requests against `dev`. `dev` is merged into `main` for each release.

## Credits

The protocol knowledge comes from the reverse engineering in
[galaxy-continuity-mac](https://github.com/Clascheurduturfu/galaxy-continuity-mac)
by Barnabé Jouanard (MIT). The design follows
[T3 Code](https://github.com/pingdotgg/t3code). See [NOTICE.md](NOTICE.md).

Not affiliated with Samsung. Galaxy is a trademark of Samsung Electronics.

## License

MIT. See [LICENSE](LICENSE).
