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
| `hotspot`, `hotspotStop` | – | Auto Hotspot: ask the first connected phone and join it; leave it |
| `callPopup`, `callNotification` | `<name>\|<number>` or none | Shows the incoming call pop-up or notification with an example caller |
| `phoneMedia` | `<kind>:on` or `<kind>:off` | The device panel's Media control switch |
| `showDevice` | `phone`, `tablet` | Opens that device's panel in the main window |
| `nowPlaying` | – | Prints what the phone media switch shows (track, status, position, errors) to stdout |
| `mediaKey` | `<kind>:<key>`, key `playPause`, `next`, `previous`, `volumeUp`, `volumeDown` | Phone media control: the key as the Now playing buttons send it |
| `remoteMedia` | `phone:1` photo, `phone:4` scan, `phone:0` cancel | Take photo / scan document |
| `rawCommand` | `<kind>:<handler>:<command>:<1 req, 2 resp, 3 event>:<hex>` | Sends any command |

Read the app's own logs with `/usr/bin/log` (in zsh, plain `log` is a shell builtin):
`/usr/bin/log stream --info --predicate 'subsystem == "io.github.mineraleyt.galaxyconnect"'`.
Android side: enable wireless debugging, then `adb logcat | grep MCFDs`.

## Findings (One UI 8, MCFDs on Galaxy S26 Ultra and Tab S9)

### Handlers the device registers

| # | Name | Status |
|---|---|---|
| 1 | AutoSwitch | Buds switching between devices: `BUDS_SWITCH` request/response, auto resume, device state, calls (`CmcConnect`). Not implemented (the app switches Buds over RFCOMM itself). Media state is only "playing or not" (see Phone media control) |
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
  reply, which Wi-Fi-only tablets never send. Phones send it only while
  "Auto Hotspot" is on (`settings get secure wifi_ap_smart_tethering_settings`
  is 1); they ignore the request otherwise, without an error. One UI turns the
  setting off when airplane mode goes on and does not turn it back on after.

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

### Texts on other devices (CMC message sync, NMS)

Not implemented. Observed on a Tab S9 (One UI 9, `MdecService` 9.1.00.15) as the
secondary device of an S26 Ultra: logcat (`[NMS2]` lines log every request and
response body, tokens masked) and the decompiled `MdecService`.

**Not SIP.** Texts never touch the P-CSCF used for calls (`dumpsys secims` shows
only REGISTER/SUBSCRIBE/NOTIFY). They go through Samsung's Network Message Store, a
REST store in the style of OMA NMS. Samsung Messages hands a text to `MdecService`
through the `cmcopenapi.INmsService` AIDL (`CMC_OPEN_CMD_SEND_RELAY_SMS`), and
`MdecService` posts it to the store; the phone picks it up and sends the real SMS.

**Gates.** A secondary device gets the `message` service only when the phone's own
`cmc_activation_info.message_activation` is 1 (Settings > Connected devices > Call &
text on other devices > Texts, on the phone) and its own switch is on
(`ActiveServices`: local switch && active on PD && allowed by PD). Until then texts
sent on the tablet wait in its outbox, and they go out by themselves once the
service comes up. The enrollment must declare it too: the tablet has
`active_services ["message","msglogv2","callforking","calllogv2"]` and
`cmc_service_type.message_sync.supported = true`; this Mac enrolls with
`["callforking","calllogv2"]` and `message_sync` false (`CallingAccount.enrollment`).

**Server.** `nms_address` in `configurations` of the `deviceconfiguration` answer
(next to `pcscf_address_list`, which the Mac already reads), e.g.
`nms-m0-ec1.samsungmdec.com`. Paths, with `<box>` = `box:<line id>`:
- `/nms/v1/msgstore/<box>/objects`: POST one message; answers 201 with
  `reference.resourceURL` (`…/objects/<uuid>`). GET `…/objects/<uuid>` reads one.
- `/nms/v2/msgstore/<box>/subscriptions`: POST `nmsSubscription` (below).
- `/nms/v1/msgstore/<box>/objects/operations/search`, `…/bulkUpdate`,
  `…/bulkDelete`, `…/bulkCreation`; `/relayrequest`; `/notifications/operations/…`
  (`msgAppSetting` answers gzip+base64).
- `/nms/v1/msgstore/<box>/push/<pushId>?objectType=message&subId=<id>`: the events
  of a push too large for FCM (`nmsEventList`).
- `/nms/v2/logstore/<box>/…`: the same for call and message logs (`x-call-log`,
  `x-msg-log`).

**Headers.** The same as the Mac's calling requests (`Access-Token`,
`Auth-Server-Url`, `x-osp-appid`, `x-osp-clientmodel`, `x-osp-clientosversion`,
`x-osp-packagename` `com.samsung.android.mdecservice`, `x-osp-packageversion`) plus
`X-Device-ID` (the device's CMC id). The Phone client's token (`8f9l37bswj`), the
one the Mac uses for calls, works here too.

**Tried from the Mac** (`tools/textprobe`, `GalaxyCore/TextMessages.swift`): a second
`pc_` device enrolled with `device_type` `PC`, `active_services ["message","msglogv2"]`
and `message_sync` true is accepted, and the phone relays its texts at once, with no
switch to turn on for it. It sent an SMS through the phone and read it back as
incoming, by polling `objects/operations/search` (`ObjectType` `message`, `minDate`,
pages of 100 with `cursor`/`fromCursor`). Removing the device is a `DELETE` of
`…/devices/<id>` like the calling one.

**One device for calls and texts.** The app enrolls this Mac's one `pc_` device with the
services that are on (`CMCEnrollment`, `SamsungAccount.enrollDevice`), like a tablet:
`["callforking","calllogv2"]` for calls, `["message","msglogv2"]` for texts, with
`call_activation`/`message_activation` to match. Turning one on or off updates the
enrolled device in place with `PUT …/devices/<id>` (same body as the POST,
`Auth-Device-Id` = the device; `UpdateDeviceInformation` in `MdecService`); tried live
both ways, and Samsung then lists exactly the new `active_services`. The last one off
removes the device.

**Sending a text** (`POST …/objects`):
```
{"object":{"correlationTag":"<16 hex>","flags":{"flag":["\\Pending"]},
 "attributes":{"attribute":[
  {"name":"Direction","value":["OUT"]},
  {"name":"Message-Context","value":["pager-message"]},
  {"name":"DeviceId","value":["<own CMC device id>"]},
  {"name":"From","value":["<line number>"]},
  {"name":"To","value":["<recipient>"]},
  {"name":"TextContent","value":["<text>"]},
  {"name":"Date","value":["2026-12-12T10:24:11.760Z"]},
  {"name":"SdSimIndex","value":["0"]},{"name":"SimIndex","value":["-1"]},
  {"name":"NotificationStatus","value":["3"]},
  {"name":"ThreadId","value":["<local thread>"]}, … ]}}}
```
The tablet sends every attribute of `MessageAttribute`, most empty, plus lowercase
copies (`date`, `recipientslist`, `rowid`, `thread_id`, `txtcontent`). The log
masks `From`, `To` and `TextContent` (it prints them as `"[+*****414]"` and `"XXX"`),
so their exact shape is not in it. `Message-Context` is `pager-message` for SMS, `multimedia-message` for MMS.

**Receiving a text.** The phone posts it; the store pushes
`{"nmsEventList":{"callbackData":"eventTypeMessage","index":N,"nmsEvent":[{"changedObject":{…}}]}}`
and the device GETs the object: same attributes with `Direction` `IN`, `From` the
sender, a `Conversation-ID`/`Contribution-ID`, flags `\Recent`, and `lastModSeq`.
A matching log entry lands in the logstore (`Message-Context` `x-msg-log`,
`Call-Type` `sms`, `sec_msg_id` = the message's `correlationTag`). Other event kinds:
`deletedObject`, `stateMsg`, `relayData`, `relayResponse` (answers to `relayRequest`,
e.g. RCS capabilities).

**Subscription** (secondary device):
```
{"nmsSubscription":{"clientCorrelator":"message-sim0-<device id>","duration":86400,
 "pushReference":{"push_token":"<FCM token>","push_type":"GCM","callbackData":"eventTypeMessage"},
 "filter":{"criterion":[{"type":"PresetSearch","name":"Push_capability",
  "value":"relayResponse,NonDeleted,contactRCSCapa,groupChat,msgAppSetting,ddmMsg,stateMsg,ftUploadStatus,mmsnotiMsg,sseMsg,rcsnotiMsg,chatbot,icon"}]}}}
```
The answer adds `resourceURL` (`…/subscriptions/<subId>`) and `index`.

**Push is FCM only.** Firebase project `cmcnms-9c5ad` (sender `504363609517`, app id
and API key in `FcmProfile`). Small events come inside the FCM message; large ones
as a `pushId` to fetch. `NMS_SSE_MSG_POSTFIX` (`/nms/v1/ssemsg/`) and `OkSseController`
exist but nothing uses them. A Mac client needs either an FCM registration of its
own or polling `objects/operations/search`.

**Sent and delivered.** The phone keeps the posted object and changes its flag from
`\Pending` to `\Delivered` once the SMS is delivered; incoming texts read on the
phone carry `\Seen`. The tablet got no push for those flag changes, a search shows
them.

**Open.** Read state set from the secondary device; failed sends; MMS upload through
`/nms/v1/contentstore/`; how long the store keeps objects.

### Phone media control

What plays on the phone and its controls. Implemented in `GalaxyCore/PhoneMedia.swift`
(`PhoneMediaSession`, `MultiControlWire.MediaKey`) and `Platform/PhoneMediaController.swift`.

**Dead ends (One UI 8, MCFDs 4.6.12.16, Bluetooth `CP2A.260605.016`).**
- *MCFDs* (decompiled) reads media sessions only for Buds switching
  (`MediaStateObserver`: a state, 1 idle or 3 playing). Its only media actions are
  play (auto resume after a switch), pause and mute/unmute of the music stream,
  all inside the Buds flow. No titles, no next/previous. `mdx.kit`, `mcfserver`
  and `bluetoothagent` touch no media session either.
- *LE Audio media control* (GATT Generic Media Control Service `0x1849`): the phone
  hosts it and CoreBluetooth reads it, but AOSP's `McpService` authorizes only LE
  Audio devices; everyone else reads placeholders (empty title, state inactive) and
  control point writes wait for an authorization that never comes. The
  "MCS access not permitted" lines in logcat come from other devices (a watch).
- *Phone Link* needs Microsoft's app on the phone; Samsung's PC software has no player.

**AVRCP (works).** The Mac opens AVCTP (L2CAP PSM `0x17`, `IOBluetoothDevice.openL2CAPChannelAsync`)
to the phone, which is paired with the Mac once it connected over Bluetooth (dual-mode
bond: the phone lists the Mac with `AudioSource Avrcp Handsfree_AG`). The phone accepts
the channel without A2DP (`AcceptorControlCb` checks nothing else) and answers as AVRCP
1.6 target: `GetElementAttributes` (title, artist, album, duration), `GetPlayStatus`,
`RegisterNotification` (playback status, track changed; one-shot, register again).
Events supported: 1, 2, 5, 8, 9, 0x0A, 0x0B.
- Right after connecting the phone registers for `VOLUME_CHANGED` on the Mac (macOS's
  own SDP record says AVRCP 1.5 with category 2); without an answer it logs
  `VolumeEventTimeout` and `DisableAVC`. The Mac answers every command NOT IMPLEMENTED.
- **Byte stream, not packets.** macOS 27 hands an app's L2CAP channel to bluetoothd
  as a stream (`packetBased:0` in its log): frames written back to back reach the phone
  merged into one L2CAP packet (it rejects the first, "Request packet is not valid", and
  never sees the rest), and two frames from the phone may arrive in one read (on a player
  switch: playback status and track changed together). The app writes one frame every
  50 ms and splits what it reads by the AV/C lengths (vendor: parameter length,
  passthrough: operand length).
- **Volume keys count twice.** One UI adjusts the volume on the press and again on the
  release (`sendMediaKeyEvent` checks the key before the key state), so the app sends
  only the press: one step per click. Volume keys do not wake the phone's screen.
- **Stale channel.** If the app's Bluetooth session ends while a channel is opening
  (seen with a command line test tool), bluetoothd keeps the L2CAP channel with no owner
  ("Could not find a session, endpoint or pipe for cid"): the phone keeps one AVRCP
  device, refuses new channels, and even the continuity BLE link fails ("No such L2CAP
  connection"). `IOBluetoothDevice.closeConnection()` does not clear it; turning the
  phone's Bluetooth off and on does. A normal quit closes the channel cleanly.
- **Classic link blocks the continuity link.** While a Bluetooth classic link (ACL) to
  the phone is up, even without channels, CoreBluetooth cannot open the continuity BLE
  L2CAP channel to the same phone ("No such L2CAP connection"); opened in the other
  order (BLE first) both live together. So the AVRCP channel opens only while the
  continuity link is up, and when that link drops (or the switch goes off) the app
  closes the channel and the classic link (`IOBluetoothDevice.closeConnection()`).
- **Coming back.** Phone's Bluetooth off and on: the channel closes at once, the
  continuity link returns ~10 s after Bluetooth is back and AVRCP ~2 s later.
- **Passthrough keys.** Samsung's `AvrcpTargetService.sendMediaKeyEvent` forwards
  VOLUME_UP/DOWN as `adjustSuggestedStreamVolume` on the music stream (works), but
  drops every other key unless the sender is a connected A2DP sink
  ("sendMediaKeyEvent : not connected", "ignore passthrough key to disconnected
  device"; PLAY/PAUSE/STOP only set a pending play key). So play, pause, next and
  previous cannot go over AVRCP from a Mac.
- **Cover art.** The cover art OBEX server (L2CAP PSM in `dumpsys bluetooth_manager`,
  4103 here, basic mode) accepts CONNECT with the BIP cover art target
  `7163DD54-4A7E-11E2-B47C-0050C2490048`, but attribute 8 (image handle) never comes
  in `GetElementAttributes`: the phone sends it only to controllers whose SDP record
  declares cover art (AVRCP 1.6), and the Mac's record belongs to macOS. Handles are
  random 7-digit numbers (e.g. `9610190`). Not implemented.
- Two channels opened back to back (or within a second of the previous close) may
  close at once; one long-lived channel is fine.

**Multi Control keys (works).** The phone's Multi Control service
(`com.samsung.android.inputshare` 2.8) writes the 16-bit code of a `K` packet
unchanged to a uinput keyboard (`libKeyboardLib.so`, `sendNativeKey`), so codes are
Linux input codes: `KEY_PLAYPAUSE` 164, `KEY_NEXTSONG` 163, `KEY_PREVIOUSSONG` 165,
`KEY_VOLUMEUP` 115, `KEY_VOLUMEDOWN` 114. Keys are dropped ("[handleKeyData] is
pause") unless the phone has the focus: the Mac sends FOCUS_DEVICE_CHANGED to the
phone, waits ~0.4 s (the injector resumes ~0.1 s after the message), sends the key and
gives the focus back. That turns the phone's screen on (also from the lock screen).
While a Multi Control session is open the phone shows a "Connesso al PC" notification:
the app opens one only for keys and closes it after 20 s without keys. Opening takes
~0.35 s. Keys pressed while it opens are queued and all delivered; with Multi Control
already on, the keys use that session. Basic Windows Set 1 scan codes equal Linux codes; extended ones (`E0xx`, as
`ScanCodes` sends arrows, Home/End, Cmd) are outside Linux's range (untested).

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

Feature 9 is always declared (Second screen runs over Samsung's USB channel,
adb only as a fallback) and starts Second screen like the
Mac's own switch. Features 7/8 are not declared: the switch changes the device's
activation on Samsung's server, and this Mac enrolls only while calls are on.

### Samsung TVs

**Multi Control (untested).** According to Samsung's support pages, Multi Control
works on 2024 TVs (DU7000 and up), on 2025 TVs (U8000F and up) and on Smart
Monitors. It is turned on on the TV in Settings > All Settings > Connection >
Multi Control. Every device needs the same Samsung account, the same Wi-Fi
network and Bluetooth on. The TV is only ever the device being controlled: a
Galaxy Book or a Smart Monitor drives it, a phone or a tablet never does. The
Mac signs in as a PC (`deviceType` `pc`), the same role as a Galaxy Book, so
it should be able to drive one. These TVs should then show in Devices, but
nobody has tried one with this app yet. Open questions:
- Is the TV in the certificate's device list (`CertificateBundle.devices`)?
  If it is, it shows in Devices, because `DeviceInfo(peer:)` maps any unknown
  `deviceType` to `.other`. The `Profile:` log line prints every peer's type.
- How does the link to it work? Samsung requires the same Wi-Fi network for
  TVs; phones and tablets need only Bluetooth.

**Older TVs.** A 2020 Q80T (Tizen) has no Multi Control and is not in the
account's device list: Devices shows only the phone and the tablet.

**Smart View works only near the TV.** The phone offers Smart View (screen
mirroring) to the 2020 TV only when it is close to it: the TV shows up in
the pop-up for nearby devices and in the Smart View list. From another floor
it disappears from both, even though the TV is still reachable on the
network (the Mac finds it over AirPlay). This matches mirroring over Wi-Fi
Direct, which no network setting extends.


### USB channel without adb (`conn_gadget`, Samsung "CSSVC")

What Windows' Second Screen app (Store 9PLTXW5DX5KB) uses instead of adb.
Verified on Tab S9 (One UI 8) from macOS userspace with libusb, no driver.

**Tablet side.** When `sys.usb.config` contains `conn_gadget` (the Second
screen app sets it with `UsbManager.semSetMode(10)`; with or without adb),
init starts `/system/bin/ss_conn_daemon2` ("CSSVC" 2.19.1.0, user `system`,
logs `CSSVC_*` warnings/errors to logcat). The gadget is a plain byte pipe
(`/dev/android_ssusbcon`, no control requests): interface class
`FF/40/03` (number 3 with adb), bulk IN `0x85`, bulk OUT `0x03`, VID/PID
`04E8:6860`. The daemon is a port forwarder between the cable and the
tablet's `127.0.0.1`, for TCP and UDP. Windows' side of it is
`ss_conn_service2.exe` (Samsung USB driver package) behind `ss_conn_lib2.dll`.

**Framing.** Every message: header of five little-endian u32 —
`"CONN"`, type, total length (header included), kind (1 request,
2 response, 3 indication), sequence number (each side counts its own;
a response echoes the request's). Responses start their body with a u32
status (0 = ok). Several messages may share one USB transfer. **A message
longer than 4095 bytes stalls the daemon's reader** until the USB device is
reset (unbind/bind).

| Type | Direction | Body (after header) |
|---|---|---|
| `0x02` version | Mac → tab | – ; resp: status, 2, 0, version string (64) |
| `0x09` device info | Mac → tab | – ; resp: status, uuid (64, new at every daemon start), model (64), version (64) |
| `0x0b` host attached | Mac → tab | – ; resp: status |
| `0x0a` keepalive | Mac → tab | – ; resp: status. Without one for ~11 s the daemon ends the session (`0x0d`) and drops all ports. Windows sends one every few seconds |
| `0x0d` session closed | tab → Mac | indication, 16-byte header only (no seq) |
| `0x14` open port | Mac → tab | handle u32 (ours), uuid (64), `CONN_CONNECTION_PARAM` (28): u8 type 1, u8 rev 1, u16 size 28, op (1 listen on the tablet, 2 connect to the tablet), family 4, proto (6 TCP, 17 UDP), port, dynamic 0, client port 0; resp: status, handle, port, 0 |
| `0x15` close port | Mac → tab | uuid (64), handle; resp: status |
| `0x03` open stream (TCP) | either way | handle, IP string (16), stream id of the sender; resp: status, errno, handle, IP string (16), stream id of the responder. Status 4 = connect failed (errno 111 = refused). UDP ports answer status 1: no streams |
| `0x05` data | either way | proto, handle, family 4, sender's stream id, receiver's stream id, port, port, 0x38, payload length; then payload. resp (ack, after the bytes are written to the socket): status (0 ok, 9 stream closed), message length, error |
| `0x04` close stream | either way | handle, IP string (16), receiver's stream id; resp: status |
| `0x17` | Mac → tab | – ; resp: status (meaning unknown) |

UDP `0x05`: from the tablet, sender id = the listening port and receiver id =
the datagram's source port; towards the tablet (connect ports) the sender id
picks the daemon's sending socket: use the port.

**Measured.** RTT ~5 ms; UDP 1400-byte datagrams ~500 Mbit/s sent, ~350
reach `nc`; TCP 4039-byte chunks with a 256 KB unacked window ~26 Mbit/s.

**Daemon quirks.** Releasing the interface on the Mac makes the daemon see
EINTR on the gadget; after 11 it exits and init restarts it, and the new
one reads nothing until the device re-binds (USB reset from the Mac fixes
it). Keep the interface claimed for the whole session.

**Pipe details** (found while implementing `USBTunnelLink`):
- An OUT transfer whose length is a multiple of the packet size (1024 at
  SuperSpeed) waits in the gadget until more bytes arrive (~2 s with
  keepalives): follow it with a zero-length packet, which the daemon ignores.
- While video flows, a stray `0x5A` byte sometimes precedes a data ack
  (`0x05` response) on the IN pipe. The decoder resynchronises on the next
  `"CONN"` header.
- A session's closing `0x0d` stays in the IN pipe and is read by the next
  session: ignore `0x0d` until "host attached" is answered.
- Only an explicit close of the interface counts towards the daemon's 11
  EINTRs (killing the app does not). After a restart Android's Second screen
  start re-binds the gadget, so a fresh session worked without a USB reset.

**Implementation.** `GalaxyCore/USBTunnel.swift` (framing and session, no
I/O, tested) and `Platform/USBTunnelLink.swift` (IOUSBHost pipes, local
listeners). `SecondScreenController` uses it first and falls back to adb
when the channel does not open (`defaults write io.github.mineraleyt.galaxyconnect
experimental.secondScreen.usbTunnel -bool NO` skips it): MICE 7250 to the tablet,
RTSP 7236 and UIBC 7239 from it, RTP to the negotiated port as UDP.

**Windows' ports** (`SecondScreenUsb.OpenConnections`): listen TCP 7260,
7236 (RTSP), 50000 (UIBC); connect TCP 7250 (MICE), 25030 (HDCP); connect
UDP 19000/19001 (RTP/RTCP), 50001/50002 (hardware cursor).

### Latency and frame rate (Tab S9, `libremotedisplay_wfd`)

- **One message per OUT transfer.** Batching several channel messages in
  one bulk transfer made the daemon drop one now and then when a message
  straddled two of its reads: ~50 RTP packets lost per 30 s (frozen frames,
  a stuck pointer). One message per transfer, up to 8 queued: 0 lost.
- **Reference frames.** VideoToolbox's default SPS declares
  `max_num_ref_frames` / `max_dec_frame_buffering` 11; the Qualcomm decoder
  then sizes its output delay to 17 frames. `ReferenceBufferCount = 1`
  makes the SPS declare 1 (lower bound of glass-to-glass latency 28 → 11 ms).
- **M3 extras.** The sink answers `wfd_sec_low_latency_mode: none`,
  `wfd_sec_framerate: none`, `wfd_sec_sink_resolution` 2560x1600 and lists
  H.265; we only turn low latency on when it is offered.
- **No audio** (`wfd_audio_codecs: none`) and the PTS−PCR gap (40 vs 0 ms,
  `experimental.secondScreen.ptsDelayMs`) made no measurable difference.
- **120 Hz is not reachable.** The sink's video format table stops at
  60 fps and `mVideoFPS` comes from it (width/height can be overridden, fps
  cannot). At 120 fps (`experimental.secondScreen.fps`) the Mac sent ~75–84
  fps, frames queued in the sink and latency grew to ~300 ms (2560x1600;
  1920x1200 also stayed at ~75 fps sent). The renderer shows frames on arrival only while the
  tablet's screen is being touched (non-AVSync), otherwise at their PTS.
- **The sink's PTS schedule held frames ~57 ms.** It shows each frame at
  PTS + (arrival − PTS of the first frame). SurfaceFlinger's
  `dumpsys SurfaceFlinger --latency '<hash> SurfaceView[…SecondScreenPlayer]@0(BLAST)#<id>'`
  (the hash prefix is required) gives desired present, actual present and
  buffer-ready times per frame: ready → on glass was 63 ms. Letting PTS fall
  behind real time (5% until 500 ms behind, then steady;
  `experimental.secondScreen.ptsLagMs`) makes every frame late for that
  schedule, so the sink shows it as soon as it is decoded: 24–28 ms (about
  1.5 refreshes, SurfaceFlinger's own pipeline). A small lag meant to keep a
  few ms of slack is unreliable: the natural hold differs between sessions.
- **PTS from the composition time.** Stamping frames when they reached the
  encoder carried ScreenCaptureKit's callback jitter; the tablet then put two
  frames in one refresh and skipped the next (46 fps shown out of 60 in some
  sessions). The sample's own timestamp is evenly spaced: 60.0 fps shown.
- **Capture interval.** At `minimumFrameInterval` 1/60 ScreenCaptureKit
  delivered 57–58 fps from a 60 Hz display; 1/120 delivers every refresh.
- **Key frames.** One per second (~120 KB for a busy 2560x1600 desktop) took
  15–20 ms through the tablet's daemon, which relays ~6 MB/s of 1.3 KB
  messages (8 or 32 transfers in flight made no difference). Now one every
  10 s; the sink asks for one when it needs it (`wfd_idr_request`).
- **Datagram size.** The sink's RTP receiver truncates datagrams above an
  MTU: 21 TS packets per datagram broke the stream (and after 20 s "source is
  not sending any RTP packets" → TEARDOWN). 7 per datagram is the limit.
- **Encoder.** ~9.3 ms per 2560x1600 frame with low-latency rate control
  (16.5 ms without), whatever the content; speed-over-quality changed nothing.
- `experimental.secondScreen.stats` logs per-stage timings every 2 s
  (capture, encode, USB send, frame sizes, frame interval).

### Security limits of Samsung's protocol

The phone and tablet require these choices, so Galaxy Connect reproduces them;
nothing on the Mac's side alone can change them. What the encryption does
**not** protect against, for someone who can watch or tamper with the Wi-Fi
(or Bluetooth) traffic between the Mac and the devices:

- **Handshake** (`GalaxyCore/Handshake.swift`). Every handshake message, from
  every device, is sealed with AES-256-GCM under the long-lived account key
  and a fixed all-zero nonce. Reusing a nonce gives away the XOR of the
  plaintexts and the GHASH key, so an observer of two handshakes can forge
  GCM tags under that key. No practical man-in-the-middle was found: each
  side proves the other's ephemeral public key with 6 bytes of its SHA-256,
  which the attacker cannot produce without the keystream at that position.
- **Session key.** The raw P-256 ECDH secret is the AES key, with no key
  derivation step.
- **Command channel** (`GalaxyCore/SessionCrypto.swift`, `Session.swift`).
  AES-256-CBC with a random IV and **no MAC**. Commands can be altered
  predictably (bit flips in a block garble the one before) and replayed
  within a session. Incoming sequence numbers are not checked; whether the
  phones would accept a check (in order, no repeats) is still to be tried.
- **Feature channels** (`GalaxyCore/FeatureProtocol.swift`: Multi Control,
  Storage Share, Camera Share). CBC with one fixed IV per channel and no MAC,
  so the encryption is deterministic: the same message always gives the same
  ciphertext. Multi Control key events are 4 bytes, one block each, so
  someone watching the network sees which key events repeat and could
  recover typed text by frequency analysis.

In practice: on a network you don't trust (public Wi-Fi), Multi Control
typing and commands sent over Wi-Fi are not confidential or tamper-proof in
the way TLS would be.
