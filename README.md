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
  <img src="docs/media/galaxy-connect-tour.webp" alt="A tour of Galaxy Connect: drag the phone onto the Mac, Multi Control, the device panel, the shared clipboard, messages and calls">
  <br>
  <a href="docs/media/galaxy-connect-tour.mp4">Watch the full video with sound</a>
</p>

## What it does

Galaxy Connect connects your Mac to your Samsung Galaxy phone and tablet. Sign in with the
Samsung account your phone uses, and the phones and tablets on that account connect over
Bluetooth whenever they are nearby. In **Devices**, drag one onto the Mac to start Multi
Control, or click it to open its panel with everything it can do.

| Feature | What you get | Status |
|---|---|---|
| Multi Control | The Mac's mouse and keyboard on the phone or tablet: move the pointer off the side of the screen the device is on, or press a shortcut you choose | Working |
| Shared clipboard | Copy on one, paste on the other. Text and images, both ways, with a history on the Mac | Working |
| Phone files in Finder | The phone's storage as a drive in Finder | Working |
| Auto Hotspot | Join the phone's hotspot from the Mac without typing a password | Working |
| Phone battery | The phone's battery level on the Mac | Working |
| Camera share | The phone's camera as a webcam through OBS's virtual camera, or in a preview window | Working |
| Continue apps | The page open in Samsung Internet on the device, offered in the menu bar: a click opens it in the Mac's browser | Beta |
| Take photo, scan document | From the menu bar: the phone takes it, the result lands in the clipboard and Downloads | Working |
| Calls | Calls to the phone ring on the Mac too, with the caller's name from the phone's contacts; answer and talk through the Mac. Music and videos on the Mac pause during the call | Beta |
| Messages | Read and send the phone's text messages (SMS) from the Mac. No MMS or RCS chats | Beta |
| Second screen | A Galaxy Tab as a second display, over a USB cable. Up to 120 Hz on Galaxy Tab S models that have it | Beta |
| Media control | What the phone plays, with play/pause, next, previous and volume, in the app and the menu bar | Beta |
| Galaxy Buds | Buds switch to the Mac by themselves when it starts playing audio | Beta |
| Find | The Mac in Samsung Find on your Galaxy devices, with its location and battery; "Search nearby" makes it play a sound | Beta |

Continue apps, Messages, callers' names, and Multi Control's side and shortcut are new: so far
they have been tried on one phone, a Galaxy S26 Ultra, and not on a tablet.

This list follows the latest beta, and the stable download can be behind it. To get
everything here, turn on **About > Receive beta versions** in the app.

<table>
  <tr>
    <td width="50%"><img src="docs/images/devices.png" alt="Devices: the Mac in the middle, the phone and tablet below, ready to be dragged onto it"></td>
    <td width="50%"><picture><source media="(prefers-color-scheme: light)" srcset="docs/images/device-panel-light.png"><img src="docs/images/device-panel.png" alt="A phone's panel with switches for Multi Control, with arrows for its side, Storage share, Camera share, Hotspot, Media control and Continue apps"></picture></td>
  </tr>
  <tr>
    <td>Drag a device onto the Mac to connect it.</td>
    <td>Each device has a panel with its features.</td>
  </tr>
  <tr>
    <td><img src="docs/images/clipboard.png" alt="The history of what was copied on each device, with the settings behind a gear"></td>
    <td><img src="docs/images/calls.png" alt="The current call and the list of recent calls, with the settings behind a gear"></td>
  </tr>
  <tr>
    <td>The clipboard history, from every device.</td>
    <td>Calls ring on the Mac too.</td>
  </tr>
  <tr>
    <td><img src="docs/images/messages.png" alt="The list of conversations beside an open one, with the settings behind a gear"></td>
    <td align="center"><picture><source media="(prefers-color-scheme: light)" srcset="docs/images/menu-bar-light.png"><img src="docs/images/menu-bar.png" width="220" alt="The menu bar menu: a page to continue from the phone, the devices, what the phone plays and the recent clipboard"></picture></td>
  </tr>
  <tr>
    <td>The phone's text messages.</td>
    <td>The menu bar menu, with a page to continue from the phone.</td>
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
   try the device hub, then link to the project on GitHub. You can see them again from
   **General > Advanced > Introduction**.

You need a Mac with macOS 15 or later and Bluetooth, and a Galaxy phone or tablet signed in
to the same Samsung account. The app is in English and Italian: it follows the system
language, or pick one under **General > Language**.

### Updates

Galaxy Connect checks GitHub for a new version at launch and every six hours. Click
**Install** in **About**: the app updates and opens again by itself. During a call, or while
files, the camera, Second screen or Multi Control are in use, it waits for you to click
**Restart Now** or quit. To get betas as well, turn on **About > Receive beta versions**.
Every release is signed with the project's update key, and the app installs only what that
key signed.

### Setting up some features

Keep Bluetooth on, and the Mac and the device on the same network: files, the camera, photos,
copied images and Multi Control don't travel over Bluetooth. macOS asks for the permissions
below the first time they are needed. "Panel" is what opens when you click a device in
**Devices**.

| Feature | On the phone or tablet | On the Mac |
|---|---|---|
| Multi Control | – | Allow Accessibility. The arrows on the **Multi Control** row of the panel choose which side of the Mac the device is on. For a shortcut, go to **General > Devices**. Esc three times comes back to the Mac |
| Phone files in Finder | Turn on **Storage share** in Settings > Connected devices | Turn on **Storage share** in the panel |
| Auto Hotspot, phone battery | Turn on **Auto Hotspot** in Settings > Connections > Mobile Hotspot and Tethering > Mobile Hotspot. Airplane mode turns it off | For the hotspot, allow Location |
| Camera share | – | For a webcam, install [OBS Studio](https://obsproject.com) and start its virtual camera once: the phone shows up as "OBS Virtual Camera" |
| Continue apps | Open a page in Samsung Internet | Nothing: it is on by default, with a switch in the panel |
| Calls | – | Turn on **Receive calls on this Mac** in **Calls** and allow the microphone |
| Callers' names | Pair it with the Mac over Bluetooth, and allow access to contacts when it asks | Turn on **Show names from the phone's contacts** behind the gear in **Calls** |
| Messages | Turn on texts in Settings > Connected devices > Call & text on other devices | Turn on **Messages on this Mac** in **Messages** |
| Second screen | Connect the tablet with a USB cable | Turn on **Second screen** in the panel and allow screen recording |
| Media control | Pair the phone with the Mac over Bluetooth | Turn on **Media control** in the panel |
| Galaxy Buds | – | Pair the Buds in System Settings > Bluetooth, then turn on **Automatic switching** in **Buds** |
| Find | – | Turn on **Find this Mac** in **Find** and allow Location. It works only while the Mac is awake and the app is open |

Good to know:

- **Phone battery:** Wi-Fi-only tablets don't report it.
- **Calls** and **Messages** stay on until you turn them off, also after the app is closed and
  opened again. They work only while it is open.
- **Callers' names** show in Messages too, where you can find a contact by name. **Also use the
  Mac's Contacts** fills in who isn't on the phone. Numbers saved without a country code are
  taken as numbers of the Mac's region (System Settings > General > Language & Region).
- **Continue apps** shows the page at the top of the menu bar menu. Samsung Notes and other
  apps are not offered.
- **Media control:** play/pause and track changes go through Multi Control and turn the
  phone's screen on.
- **Second screen** needs no `adb` or USB debugging. If Samsung's USB channel doesn't open, the
  app falls back to `adb` when it is installed (`brew install android-platform-tools`, with USB
  debugging on).

### Privacy

- No feature asks you to turn off System Integrity Protection or injects code into other
  apps.
- Your Samsung sign-in is kept in the macOS Keychain.
- The phone's contacts are copied to the Mac only if you turn that on: names and numbers, in an
  encrypted file, deleted when you turn it off or sign out. The Mac's Contacts are only read.
  Neither is ever sent anywhere.
- Text messages are read from Samsung's servers, where the phone puts them for your other
  devices, and stay in the Mac's memory only.
- Continue apps asks the device for the page only while the menu is open, and opens it only
  when you click it.
- With **Find this Mac** on, the Mac sends its location and battery to Samsung when Samsung Find
  asks for them. It is off by default.
- The app talks only to Samsung (sign-in, calls, messages and Find), to your own devices, and to
  GitHub to look for updates.
- The link to your devices uses Samsung's own encryption, which has known weaknesses: on a
  network you don't trust, someone watching it could work out what you type with Multi Control.
  Details in the [protocol notes](Sources/GalaxyConnect/Research/README.md#security-limits-of-samsungs-protocol).

## For developers

Galaxy Connect is written from scratch in Swift and SwiftUI.

| Path | What's there |
|---|---|
| `Sources/GalaxyCore` | The protocol: sign-in, BLE and Wi-Fi sessions, every feature's messages. No UI; builds and tests on Linux too |
| `Sources/GalaxyConnect` | The Mac app |
| `Sources/GalaxyCamera` | The camera extension behind Camera share |
| `Sources/GalaxyConnect/Research` | Debug-only tools and the protocol notes ([README](Sources/GalaxyConnect/Research/README.md)) |

### Build

Requires macOS 15 or later and Xcode 26 or later. The first build downloads the call audio
libraries; `GALAXY_SKIP_CALLING=1` skips them, and the app then has no call audio.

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

### Interface text

The interface is written in Italian, the source language. English lives in
`Sources/GalaxyConnect/Resources/Localizable.xcstrings`. After changing text in the app,
run `python3 -I scripts/update-strings.py` to add new strings to the catalog (and drop
unused ones), then translate the ones it lists. `--check` validates the catalog.

### Debugging

**About > Copy Log** copies what the app logged since it was opened, for a bug report. Names,
network addresses, accounts and IDs are replaced with labels such as `<ip-1>`. To see the log
live in Terminal, without those replacements:

```sh
GALAXY_CONNECT_DEBUG=1 "dist/Galaxy Connect.app/Contents/MacOS/GalaxyConnect"
```

The log includes every packet exchanged with phones and tablets (type and size, not the
contents). The same messages are in the system log:
`log show --last 10m --predicate 'subsystem == "io.github.mineraleyt.galaxyconnect"' --info`.
Anything private (tokens, keys, clipboard contents) shows as `<private>`.

### Demo mode

`GALAXY_CONNECT_DEMO=1` starts the app with made-up devices and data and no connections,
for screenshots and UI work. The screenshots above come from it.

| Variable | Values |
|---|---|
| `GALAXY_CONNECT_DEMO_PAGE` | `general`, `devices`, `clipboard`, `calls`, `texts`, `buds`, `find`, `about` |
| `GALAXY_CONNECT_DEMO_APPEARANCE` | `light`, `dark`, `system` |
| `GALAXY_CONNECT_DEMO_SIZE` | `WxH` (for example `1100x720`) or `full` |
| `GALAXY_CONNECT_DEMO_SIDEBAR` | `0` hides the sidebar, `1` shows it |
| `GALAXY_CONNECT_DEMO_DOCKED` | `1`: the tablet is connected with Multi Control on |
| `GALAXY_CONNECT_DEMO_HOTSPOT` | with `DOCKED=1`: `1` shows the Mac on the phone's hotspot |
| `GALAXY_CONNECT_DEMO_OFF` | `1`: calls and messages are turned off |
| `GALAXY_CONNECT_DEMO_TEXTS` | with `PAGE=texts`: `open` shows a conversation instead of the list |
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
[galaxy-continuity-mac](https://github.com/barnabe-jouanard/galaxy-continuity-mac)
by Barnabé Jouanard (MIT). The design follows
[T3 Code](https://github.com/pingdotgg/t3code). See [NOTICE.md](NOTICE.md).

The tour uses two 3D models under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), with
their screens and materials changed:
[MacBook Pro 14"](https://sketchfab.com/3d-models/f6b0b940fb6a4286b18a674ef32af2d3) by akshatmittal and
[Galaxy S25 Ultra](https://sketchfab.com/3d-models/9cdcd5cff5e9496e88820d306acf4455) by Roberto Domínguez.

Not affiliated with Samsung. Galaxy is a trademark of Samsung Electronics.

## License

MIT. See [LICENSE](LICENSE).
