# Protocol research tools

Everything in this folder is compiled only in **debug** builds (`#if DEBUG`);
release builds contain none of it. It stays compiled so it keeps working as the
app changes.

```sh
CONFIG=debug bash scripts/build-app.sh   # dist/Galaxy Connect.app with the tools
```

## Recorder (`ResearchRecorder`)

One per device connection. Files land in `~/Library/Logs/GalaxyConnect`,
named after the device kind (`phone`, `tablet`), never its name or address.

| Switch | Output |
|---|---|
| `defaults write io.github.mineraleyt.galaxyconnect debug.dumpResources -bool YES` | `resources-<kind>-<time>.json`: the device's resource tree (handler 9), at every connection |
| `defaults write io.github.mineraleyt.galaxyconnect debug.logContext -bool YES` | `context-<kind>.log`: context LTV items from BLE advertisements (`adv`) and command packets (`cmd`), de-obfuscated, when they change |
| always on | `research-<kind>.log`: commands on handlers the app does not implement, and every `rawCommand` sent |

Turn the switches off with `defaults delete io.github.mineraleyt.galaxyconnect <key>`.

## Hooks (`DebugHooks.swift`)

Distributed notifications named `io.github.mineraleyt.galaxyconnect.debug.<hook>`
with an optional string object. A tiny poster:

```swift
// post.swift — swiftc -o post post.swift; ./post rawCommand phone:3:1:1:02
import Foundation
DistributedNotificationCenter.default().postNotificationName(
    .init("io.github.mineraleyt.galaxyconnect.debug." + CommandLine.arguments[1]),
    object: CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : nil, deliverImmediately: true)
```

| Hook | Object | Does |
|---|---|---|
| `secondScreen`, `secondScreenStop` | – | Second screen on the tablet |
| `camera`, `cameraStop` | `tablet` or none | Camera share |
| `dumpResources` | – | Saves every device's resource tree now |
| `storage`, `storageStop` | `phone`, `tablet` or none | Phone files in Finder |
| `multiControl`, `multiControlStop` | `phone`, `tablet` or none | Multi Control |
| `hotspot` | – | Auto Hotspot: ask the phone and join it |
| `remoteMedia` | `phone:1` photo, `phone:4` scan, `phone:0` cancel | Take photo / scan document |
| `rawCommand` | `<kind>:<handler>:<command>:<1 req, 2 resp, 3 event>:<hex>` | Sends any command |

Read the app's own logs with `/usr/bin/log` (in zsh, plain `log` is a shell builtin):
`/usr/bin/log stream --info --predicate 'subsystem == "io.github.mineraleyt.galaxyconnect"'`.
Android side: enable wireless debugging, then `adb logcat | grep MCFDs`.

## Findings (One UI 8, MCFDs on Galaxy S26 Ultra and Tab S9)

### Handlers the device registers

| # | Name | Status |
|---|---|---|
| 1 | AutoSwitch | Buds switching between devices: `BUDS_SWITCH` request/response, auto resume, device state, calls (`CmcConnect`). Not implemented (the app switches Buds over RFCOMM itself) |
| 2 | CopyPaste | clipboard, implemented |
| 3 | Handoff | "continue apps": see below. Not implemented |
| 4 | KeyboardShare | tablet cover keyboard shared with the phone over Bluetooth HID. Not applicable |
| 5 | Context | device found/lost/updated |
| 6 | Client | SDK features (Multi Control, Storage Share, Camera share, hotspot), implemented |
| 7 | Nearby | – |
| 8 | Vst | XR headset (video see-through): OOBE, block auto disconnection. Not applicable |
| 9 | Resource | resource tree, implemented (both directions: the Mac answers and, in debug, asks) |
| 10 | RemoteMedia | take photo / scan document, implemented (`GalaxyCore/RemoteMedia.swift`) |
| 11 | MyDevice | "My devices" panel switches, implemented |
| 13 | LogSharing | diagnostics |
| 14 | AmbientDetect | proximity info exchange |

### Resource tree attributes

- `0104xxxx` Wi-Fi capabilities: `1101` country, `1202..1205` 2.4/5/6/60 GHz,
  `1301/1305/1308..130A` UNII-1/3/6/7/8, `1401` RSDB, `1503` Wi-Fi standard,
  `1601` P2P, `1603` NAN, `1607` SoftAP, `1608` TDLS, `1609` TDLS enabled.
- `0105000B` supported remote media request types: bit 1 photo, bit 4 document scan.
- `0105xxxx` others: session eligibility flags (`0007`/`0008` gate some session types).
- `0106xxxx` continuity: `0103` feature availability bits (see `DeviceResources`),
  `0104` the device's id in Samsung's call service (CMC), `0105` updatability,
  `0106` Storage share roles, `0107` family support.
- `0306` Camera share entry: present on tablets too, but tablets are guests only
  (`CSServiceGuest`): they refuse app 6 with code 4, no host listener.
- No battery attribute: the battery comes only from the Auto Hotspot status
  reply, which Wi-Fi-only tablets never send.

### Handoff (handler 3)

- The device announces a continuable app in its context (BLE advertisement),
  LTV type 2: `03 <event seq> <app code> <version>`; the version grows with
  every change. App codes: 1 Samsung Internet, 2 Samsung Notes, 3 Samsung
  Internet beta, 0x81+ third parties.
- `GET_DATA`: command 1 request `[app code]` → response `[app code, result
  (1 ok, 2 no data, 4 unknown app)] + UTF-8 data`. Samsung Notes answers JSON
  (`sdoc_uuid`, cursor, page, zoom); Samsung Internet should answer the URL
  (untested).
- `DATA_RECEIVED`: command 2 event `[app code]` acknowledges.

### Remote media data channel

Same data channel as clipboard images (handler 100 command 2, Mac listens) with
`HI` 10; frames carry handler 10 commands (field 1) and 100 KB chunks (field 2).
The device names files `TEMP<number>` (photos) or `remoteMediaScan.txt` (text scans).

### "My devices" panel (`com.samsung.android.mydevice`)

The panel builds a device's feature list from its availability bits (`0106 0103`,
bit `0x80000000 >> n` for feature n, Multi Control at n = 1), its app data in the
context (bit set = feature on) and per-type rules. For a PC (type 5):

| Feature | Shown |
|---|---|
| 2 Multi Control | phone and tablet |
| 5 Camera share, 6 Storage share | never before a session runs: the PC starts them |
| 7 Calls, 8 Texts | phone: a switch that acts on the CMC device named by `0106 0104` |
| 9 Second screen | tablet: tapping it sends handler 11 command 2 `[9, seq, 1]` |

Feature 9 is declared when adb is installed and starts Second screen like the
Mac's own switch. Features 7/8 are not declared: the switch changes the device's
activation on Samsung's server, and this Mac enrolls only while calls are on.

