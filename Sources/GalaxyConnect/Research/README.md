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
| `callPopup`, `callNotification` | `<name>\|<number>` or none; the pop-up also takes `\|<picture's path>` | Shows the incoming call pop-up or notification with an example caller. The pop-up looks the number up in the contacts the app has read |
| `phoneMedia` | `<kind>:on` or `<kind>:off` | The device panel's Media control switch |
| `showDevice` | `phone`, `tablet` | Opens that device's panel in the main window |
| `nowPlaying` | – | Prints what the phone media switch shows (track, status, position, errors) to stdout |
| `mediaKey` | `<kind>:<key>`, key `playPause`, `next`, `previous`, `volumeUp`, `volumeDown` | Phone media control: the key as the Now playing buttons send it |
| `continueApp` | `phone`, `tablet` or none | Continue apps: opens the first suggestion, like a click in the menu |
| `remoteMedia` | `phone:1` photo, `phone:4` scan, `phone:0` cancel | Take photo / scan document |
| `rawCommand` | `<kind>:<handler>:<command>:<1 req, 2 resp, 3 event>:<hex>` | Sends any command |

Read the app's own logs with `/usr/bin/log` (in zsh, plain `log` is a shell builtin):
`/usr/bin/log stream --info --predicate 'subsystem == "io.github.mineraleyt.galaxyconnect"'`.
How long each reconnection took, and what was heard meanwhile, stays in the system log of every build:
`/usr/bin/log show --last 1d --predicate 'subsystem == "io.github.mineraleyt.galaxyconnect" AND category == "link"'`
prints `Bluetooth link ready: scan …, connect …, channel …, handshake …, down for …` and `Scan …` lines. In these,
`our device: adverts=0` means the phone was silent or out of range; adverts without `account`, `noHint` or `noPSM`
mean we heard it but could not use what it sent.
Android side: enable wireless debugging, then `adb logcat | grep MCFDs`.

## Findings (One UI 8, MCFDs on Galaxy S26 Ultra and Tab S9)

### Bluetooth channel (PSM) and reconnecting

- The phone moves to a new L2CAP PSM when its Bluetooth is turned off and on (0xa0, 0xa3, 0xa6, 0xa8 in a row).
  Its old advertisement can still be heard for a while; opening the old PSM fails with `CBErrorDomain` 0.
- After a loss of signal the PSM stays the same. In four tests the first advertisement was heard 6 to 22 s after
  the loss, and the link was ready 0.7 to 1.9 s after that.
- Bluetooth turned on (Tab S9, One UI 9): MCFDs starts advertising, then 5 s later stops and starts it again, each
  time with a new random address. A Mac that began connecting to the first address gets no answer, and did
  not hear the second one until it gave up (then after 0.4 s).

### Copy event in the context

- The phone puts its latest copy (sequence and kind) in the context of its commands
  and advertisements for about 3 minutes, then leaves it out (measured once: gone
  after 182 to 191 s, still there after 172 s).
- It survives Bluetooth being turned off and on. A copy made while Bluetooth is off is in the
  first command context after linking, 0.1 s later.
- The first command after linking can have no context at all.
- So after a longer absence the phone does not say whether it copied something.

### Handlers the device registers

| # | Name | Status |
|---|---|---|
| 1 | AutoSwitch | Buds switching between devices: `BUDS_SWITCH` request/response, auto resume, device state, calls (`CmcConnect`). Not implemented (the app switches Buds over RFCOMM itself). Media state is only "playing or not" (see Phone media control) |
| 2 | CopyPaste | clipboard, implemented |
| 3 | Handoff | "continue apps": see below. Implemented for Samsung Internet (`GalaxyCore/Handoff.swift`) |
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

- The device announces a continuable app in its context (BLE advertisement,
  and the extended context of its commands), LTV type 2:
  `03 <event seq> <app code> <version>`. App codes: 1 Samsung Internet,
  2 Samsung Notes, 3 Samsung Internet beta, 0x81+ third parties. In Samsung
  Internet both the event sequence and the version move at every page change
  (seen: `42 03 1a 01 00` → `42 03 1d 01 03` → `42 03 1e 01 07`…).
- Between two pages the item can be missing from one or two advertisements
  (~2 s), so the app withdraws a suggestion only after 4 s without it, or
  after 2 min without any context confirming it. Leaving the app removes the item
  (seen on a Galaxy S26 Ultra: back on the Home screen, the suggestion goes away).
- At a page change the old and the new announcement alternate for a while, 1.6 s in one log (version
  13, 12, 13, 12…: advertisements still going around). For 10 s after a new announcement the app
  ignores the ones that come before it. Versions start over after 15 (seen: 14, 15, 0, 1).
- After a reconnection the device announces the page still open again. The app remembers the
  announcement (sequence, app, version) of the last page opened from each device and does not offer
  it again; only in memory, so it does after a restart of the Mac app. On a Galaxy S26 Ultra
  the opened page did not come back after Bluetooth was turned off and on.
- `GET_DATA`: command 1 request `[app code]` → response `[app code, result
  (1 ok, 2 no data, 4 unknown app)] + UTF-8 data`. Verified on Galaxy S26 Ultra
  (One UI 8): asked while the item is missing → `01 02`; unknown app `05` → `05 04`.
  - Samsung Internet answers JSON, not a bare URL:
    `{"handoffDataType":1,"handoffDataUrl":"https:\/\/…","handoffDataWebState":"…"}`,
    where `handoffDataWebState` is itself JSON:
    `{"web_state":{"current_url":…,"node_in_view":{"scrollY":0,"scroll_to_text":"<text in view>","is_image":false,"is_media":false,"media_url":"",…}}}`.
    No page title. The reply takes ~60 ms over Bluetooth.
  - Samsung Notes answers JSON (`sdoc_uuid`, cursor, page, zoom, `app_id`
    `com.samsung.android.app.notes`). Ignored: there is no Notes app on macOS.
- `DATA_RECEIVED`: command 2 event `[app code]` acknowledges. The device sends
  no answer, and its context does not change.
- What the app does: the suggestion appears in the menu bar menu as soon as the
  item is announced. The menu asks `GET_DATA` only while the suggestion is on
  screen (to show the domain); a click opens `handoffDataUrl` (only `http`/`https`)
  with `NSWorkspace`, then sends `DATA_RECEIVED`. When the page changes, the previous domain stays
  until the answer comes (2 s at most), and clicks are ignored meanwhile. Windows sends `GET_DATA` only on
  the click.

### Caller names from the phone's contacts

Calls bring a number, rarely a name. Where can the phone's own contacts come from? Studied on
24 December 2026. "Read in the source" is AOSP's branch `android16-release`; "tried" is a Galaxy S26 Ultra
(One UI 9, Android 17) with macOS 27.3. Names show on real calls.

| Route | On the phone | Verdict |
|---|---|---|
| Bluetooth PBAP | allow access to contacts once | **implemented, works on the S26 Ultra** |
| Samsung account and calling service (CMC) | – | no source of contacts found |
| Own Android app (PR #229) | install an APK, one more permission | fallback |

#### Tried on the phone

- One UI offers PBAP on RFCOMM channel 19, shows AOSP's request (`BluetoothPermissionActivity`) and remembers
  the yes: later connections go straight through.
- CONNECT and a GET of `telecom/pb.vcf` with a maximum of 0 entries (count only) work, 5 to 7 s from start to end,
  most of it bringing up the classic link.
- The app reads all the contacts (over 300) and saves its encrypted copy. With the properties asked for, the copy is about 60 bytes
  a contact.
- **`performSDPQuery` never answers while only the BLE link is up.** `IOBluetoothDevice.isConnected()` is true
  for the BLE link too, so macOS returns success, opens no classic link and never calls back. `openConnection` before it
  does not help. `openL2CAPChannelAsync` does bring the classic link up, so the app opens SDP (PSM 1)
  and asks by itself (`PhoneBookSearch`).
- With the channels closed macOS drops the classic link in about 4 s. `closeConnection()` is not
  needed, and `isConnected()` can't tell when it would be.
- The continuity link stayed up in the three runs that closed their channels before quitting. It dropped once, for 2 s, during
  runs of a test tool that quit right after closing its channel; the cause was not confirmed.

#### Read in the source

**PBAP, the phone's side** (`packages/modules/Bluetooth`, `com.android.bluetooth.pbap`).
- The server listens on RFCOMM and on L2CAP, both "secure": the other side must be paired and the
  link encrypted (`ObexServerSockets`). Its SDP record (service `0x112F`) carries the RFCOMM channel.
- It does not look at the client's device class or SDP record. `checkOrGetPhonebookPermission` looks
  only at the permission saved for that device: allowed, refused, or unknown.
- *Unknown*: Settings shows a dialog if its Bluetooth page is open, else a notification. Without an answer
  within 30 s the connection is refused and nothing is saved, so the next one asks again.
- *Answered*: `BluetoothPermissionActivity` saves both yes and no. After a no the phone does not
  ask again; a switch for contacts then appears in the device's Bluetooth settings
  (`BluetoothDetailsProfilesController`). Unpairing clears it.
- Refused, or not answered, looks the same to the client: OBEX CONNECT answers `0xD3`. The same code to a GET
  means the phone was not unlocked since it started.
- No OBEX password. CONNECT needs only the PBAP target UUID. A GET of `telecom/pb.vcf` (type
  `x-bt/phonebook`) returns every contact with a number; entry 0 is the phone's own number.
  The property selector drops what isn't asked for (photos, notes, addresses). Packets are 8 KB at most.

**PBAP, the Mac's side.** macOS has no PBAP client API, only the service UUIDs. The public
IOBluetooth has what a client needs: L2CAP and RFCOMM channels (the app already uses both) and
`IOBluetoothOBEXSession`. We write OBEX ourselves: three kinds of packet, testable without Bluetooth.

**Samsung account and CMC.** The incoming INVITE has the number in the From display name and a
token as SIP user. The device enrollment has services for calls, messages and their logs, none for
contacts. PR #182 read `MdecService` and found no store of contacts among its paths either
(`msgstore`, `logstore`, `contentstore`). Samsung's
[support page](https://www.samsung.com/in/support/mobile-devices/using-call-and-text-on-other-devices)
tells tablet owners to sync contacts through their Samsung or Google account to see them there: the
tablet uses its own contacts, not ones sent with the call. No endpoint was called to look for more.

#### Hypotheses, still to check on a phone

- Some thousands of contacts take seconds, not minutes.
- Samsung Cloud syncs contacts for Samsung's own apps, but whether this Mac's sign-in could read them is
  unknown. It would also hold only the contacts saved in the Samsung account.

#### Prototype

`GalaxyCore/PhoneBook.swift` (OBEX, vCard, encrypted copy), `Platform/PhoneBookReader.swift`
(Bluetooth), `Model/PhoneBook.swift` (when to read).

- Needs the phone paired with the Mac in System Settings > Bluetooth, as for Media control.
- Off until the user turns it on. Read then, and again once a day when the phone is linked. Never during a call:
  one that starts ringing stops the reading.
- After a refusal the app deletes its copy and does not ask again by itself.
- The copy has names and numbers only, in a file encrypted with AES-GCM; the key is in the Keychain.
  Turning the switch off, signing out, resetting preferences or a different phone deletes both.
- Order of names: phone, the Mac's Contacts if turned on, the call's own name, the number.

#### The Android app as a fallback

PR #229 plans a small app with its own encrypted channel to the Mac. With `READ_CONTACTS`, a normal
runtime permission, it could send names and numbers and say when they change, without Bluetooth
classic. But it has to be installed from outside the store, which One UI's Auto
Blocker stops by default, and one more sensitive permission on an app that reads notifications is a lot to
ask. Worth it only for those who install it anyway, or if PBAP fails on One UI.

### Texts on other devices (CMC message sync, NMS)

Implemented in `GalaxyCore/TextMessages.swift` (requests), `TextInbox.swift` (conversations, what to
read) and `CMCEnrollment.swift` (the device). Observed on a Tab S9 (One UI 9, `MdecService` 9.1.00.15) as the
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
`cmc_service_type.message_sync.supported = true` (`CallingAccount.enrollment`).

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

**What the Mac assumes** (written to be safe either way, not seen live):
- `minDate` may compare the text's own date, not when the store last changed it. The phone can
  also upload a text late. So each read goes back 10 minutes, up to an hour while a sent text is
  still `\Pending`, and a whole day every 10 minutes (`TextSync`).
- A refused token answers 401 or 403. Reads and sends then retry once with a new one, which is
  also asked for 2 minutes before the known expiry.
- An MMS comes from the same search with `multimedia-message`; the Mac shows that it is there,
  with its text if `TextContent` has it.
- `\Seen` on an incoming text means it was read on the phone: it stops being unread on the Mac.

**Open.** Read state set from the secondary device (`bulkUpdate`?); how a failed send looks; the
attributes of an MMS and its files (`/nms/v1/contentstore/`); how long the store keeps objects.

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

**Multi Control layout.** `DEVICE_LAYOUT_CHANGED` lists both screens in one plane, y down;
the Mac stays at (0, 0). The phone's log (`adb logcat`, `MultiControl@…`) shows what
`inputshare` 2.8 does with it:
- `InputInjector: [startShare] startPoint` is the X, Y of FOCUS_DEVICE_CHANGED minus the
  phone's own LEFT, TOP, in signed arithmetic: a phone-local X sent while LEFT was the
  Mac's width gave `startPoint : -2876, 1019`, with no error.
- `FocusChangeDetector: [startDetecting] in [LEFT]`: the edge that hands the focus back is
  the one that touches the Mac in the layout. It is a few pixels wide (`Rect(0, -5 - 6, 2345)`).

So a phone on the left goes at LEFT = -width, RIGHT = 0, and is entered near its right
edge. galaxy-continuity-mac lays it out the same way. **The left side has not been tried on a
device yet**: to check, look for `startDetecting] in [RIGHT]` and a positive `startPoint`.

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

### Phone notifications on the Mac

Feasibility study, 24 December 2026. **Nothing is implemented, and nothing here was tried on a
phone.** "Verified" below means read in the source code or official page named; the AOSP files
are from branch `android16-release`, and One UI may differ. No extra app on the phone is a
requirement, so the choice is Phone Link's protocol, if passing through Microsoft is acceptable.

| Route | Every app | Codes (OTP) | On the phone | Verdict |
|---|---|---|---|---|
| Samsung continuity (MCFDs) | – | – | – | no known notification handler |
| Phone Link's protocol, with Link to Windows on the phone | yes | reported to work on Galaxy | already there on most Galaxy phones; Microsoft account | **only full route without an extra app**, but through Microsoft's servers |
| Bluetooth MAP | no, messages only | SMS | allow message access | not enough |
| Own Android app (`NotificationListenerService`) | yes | yes, with a companion association | install an APK, two approvals | the private route; set aside, it is an extra app |
| KDE Connect's Android app, protocol on the Mac | yes | hidden, unless `adb` is used once | app from the Play Store | set aside, extra app |
| Samsung Flow's Android app, protocol on the Mac | yes, says Samsung | unknown | app from a store | set aside, extra app and unknown protocol |
| `adb shell dumpsys notification` | yes | yes | wireless debugging always on | rejected |

#### Verified

**Samsung's protocol.** None of the handlers listed above carries notifications.
A Galaxy Book gets them from Microsoft's Phone Link and its app on the phone, Link to Windows
(`com.microsoft.appmanager`), which Samsung
[preinstalls on select phones](https://support.microsoft.com/en-us/topic/phone-link-requirements-and-setup-cd2a1ee7-75a7-66a6-9d4e-bf22e735f9e3).

**Phone Link's protocol.** Read in two independent MIT projects, without running them:
[phone-link](https://github.com/nnnlog/phone-link) (Rust, macOS and Linux, commit `71f1896`) and
[linkmyphone](https://github.com/YMGPwcca/linkmyphone) (Go, Linux, commit `a8712ac`).
- *Path.* Phone and computer each open a WebSocket to Microsoft's relay
  (`dcg.microsoft.com/relayhub/`, SignalR with MessagePack). Neither project has a local path for
  notifications; phone-link's direct connection serves screen mirroring, files and the camera.
- *Privacy.* The connection to the relay is TLS. Both projects read a notification straight out of
  the relayed packets, with no decryption step, so **there is no end-to-end encryption and
  Microsoft's relay is able to read the text**, codes included. Whether it keeps any is not known.
- *Identity.* The computer signs in to a Microsoft account, creates a P-384 key and certificate,
  enrols as a Phone Link device (`PL`), and gets the account's phones with their certificates.
  A new phone is paired with a QR code or a PIN.
- *Two ways to sign in.* phone-link imitates Windows' token broker and recovers a device key from
  Microsoft's obfuscated licence data. linkmyphone uses the ordinary device code page, which is
  much simpler. Both present Phone Link's own client ID.
- *Messages.* The phone sends `/legacy/phonecontent` with `contentType=notifications`: a list of
  keys, operations (1 posted, 2 removed, 3 already there) and JSON bodies with app, title, text,
  icons and actions. The computer sends `/notifications` to dismiss, resynchronise, run an action
  or reply. Settings per app exist too.

linkmyphone's authors report arrival, dismissal and reply working on a Galaxy S23 that was
already linked to a Windows PC. We have not repeated that.

*Codes.* phone-link models a separate permission for sensitive notifications, off until the phone
grants it. Sources disagree on the result: Microsoft says they
[stay hidden on Android 15 and later](https://support.microsoft.com/en-US/Windows/apps/phonelink/troubleshooting-notifications-in-the-phone-link),
while Android Authority describes
[a prompt that allows them](https://www.androidauthority.com/phone-link-sensitive-notifications-fix-3540158).

*Risks.* The protocol is private: Microsoft can change it or refuse clients that are not its own,
and phone-link's README warns of possible action on the account. Microsoft's terms were not reviewed.

**Bluetooth MAP** carries messages, not notifications.
- The phone's server declares SMS/MMS, plus e-mail or IM only for apps that ship a content
  provider made for MAP (`BluetoothMapMasInstance.createMasSdpRecord`,
  `BluetoothMapAccountLoader.parsePackages`). An ordinary app's notification never goes through it.
- macOS has no MAP client API. The public IOBluetooth headers have only the UUIDs
  (`0x1132`–`0x1134`) and the pieces to write one: `IOBluetoothOBEXSession`, and
  `publishedServiceRecordWithDictionary:` for the Mac's own notification server record.
- It needs a Bluetooth classic link, which stops the continuity link from opening if it is
  there first (see "Classic link blocks the continuity link").
- For texts, PR #182 already has a route without Bluetooth.

**`NotificationListenerService`** gives an app every notification posted, changed or removed,
once the user grants "Notification access". Two Android rules shape the design:
- *Hidden codes.* Since Android 15, listeners that are not trusted get "Sensitive notification
  content hidden" in place of notifications with codes. A listener is trusted if it holds
  `RECEIVE_SENSITIVE_NOTIFICATIONS` (signature or role only), is signed by the platform, has the
  matching app op, or **has an association in `CompanionDeviceManager`**
  (`NotificationManagerService.isAppTrustedNotificationListenerService`). The
  `COMPANION_DEVICE_COMPUTER` role is for system apps only, but the association needs no role.
  A self-managed association needs a privileged permission; a Bluetooth one does not, and a
  request for one address also looks among the devices already paired
  (`CompanionDeviceDiscoveryService.checkBoundDevicesIfNeeded`).
- *Restricted settings.* For an app installed from a downloaded or local file, "Notification
  access" is blocked until the user picks "Allow restricted settings" in the app's info page
  (`EnhancedConfirmationService.isPackageEcmGuarded`). `requestNotificationAccess` of
  `CompanionDeviceManager` checks the same thing.

**Installing an APK on a Galaxy.** Samsung's Auto Blocker stops apps from outside the stores and
is on by default on models released with One UI 6.1.1 or later
([Samsung](https://www.samsung.com/ie/support/mobile-devices/protect-your-galaxy-device-with-the-new-auto-blocker-feature/)).
Google's [developer verification](https://developer.android.com/developer-verification) started in
some countries on 30 September 2026 and goes global in 2027: an unregistered developer's app will
then need the "advanced flow". A limited distribution account is another way, and installs over
`adb` are exempt.

**KDE Connect** (Android 1.37.8, source read) does most of this today: mutual TLS with
certificates kept from pairing, a verification code shown on both sides, per-app choice, and a
cancel packet when a notification goes away. But it creates no companion association, so codes
arrive hidden; [its wiki](https://userbase.kde.org/KDEConnect) gives an `adb appops` command that
may not work on every phone. It also asks for many permissions we don't need (files, SMS, call
log, location), and its code is GPL: this MIT project could implement the protocol, not copy it.

**Samsung Flow** still lists notification sync, and is
[on Google Play](https://play.google.com/store/apps/details?id=com.samsung.android.galaxycontinuity)
for Android 12 and later. It is a separate app with its own pairing, not part of MCFDs.

**adb.** `dumpsys notification --noredact` prints the full text, but it has to be polled and keeps
a debugging channel open on the phone that can do far more than read notifications.

#### Hypotheses, still to check on a phone

- The device code sign-in works from a Mac, and QR pairing works after it with no Windows PC involved.
- Codes arrive in full through Link to Windows on One UI.
- The phone keeps delivering with the screen off, and can stay linked to a Windows PC as well.

For the routes set aside:

- One UI applies the same companion association rule, so codes arrive in full.
- One UI keeps the listener bound in the background without a battery exception.
- The association finds a Mac already paired over Bluetooth, and does not disturb the continuity link.
- An APK installed over `adb` skips "Allow restricted settings".
- Galaxy phones offer MAP to a Mac, and a Mac can register for its new message events.
- Samsung Flow's protocol can be reproduced: its pairing, its encryption and how it treats codes are unknown.

#### Proposed design, if Microsoft's relay is acceptable

- **Transport.** Port to Swift only what notifications need: device code sign-in, enrolment, QR
  pairing, relay and the notification messages. phone-link covers far more than we need, and
  embedding it would add a Rust toolchain to the build.
- **Consent.** Off at first. Before sign-in the app says that notifications, codes and private
  messages included, pass through Microsoft's servers and can be read there.
- **Account.** Tokens and private keys go in the Keychain. Turning the feature off signs out and
  deletes them.
- **Switch and apps.** One switch per device. Excluded apps are set on the phone through the
  protocol's own settings, so that they are never sent, and dropped on the Mac as well.
- **Updates.** The phone's key identifies the Mac's notification: an update replaces it and a
  removal takes it away.
- **No duplicates.** Skip ongoing and group summary notifications and media players. Skip calls
  while Calls is on, and the default SMS app while Texts (PR #182) is on.
- **Privacy.** Contents never reach logs or files of ours. macOS does keep delivered notifications in
  Notification Center and may show them on the lock screen: the switch has to say so.

Replying from the Mac comes later; the protocol supports it. If the relay is not acceptable, no
route found covers every app without an extra app on the phone.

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

### Camera share and Buds fields the app does not read

- Camera share, streaming commands (type 10): TYPE 1 also names the video in
  `CONFIGURE_OPTION`, `VC` codec (`H264`) and `VR` resolution (`Q1920p`). The app
  takes both from the stream's SDP and SPS. TYPE 5 answers a server info request
  (which the app never sends) with the RTSP `PORT`.
- Camera share, SDP: the video track is `a=control:trackID=1`, which SETUP hardcodes.
- Buds: `0x43` with payload `04 03 04 00 00 0C <1 playing, 2 not>` tells them the
  Mac's playback state. TLV tag `0x0117` in their `0x44`/`0x45` packets: first byte
  not 0 when they support multipoint.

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
- `adb reverse` forwards from a session over the adb fallback stay on the
  tablet after it ends, and the channel then fails with "could not open port
  7236 (status 12)". `SecondScreenController` removes them and tries again.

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
- **120 Hz works; the 60 is only a label.** The sink's video format tables
  stop at 60 fps and `mVideoFPS` comes from them, but it only ends up as
  MediaCodec's `frame-rate` hint. `DirectRenderer` has no rate limit.
  What failed at 120 fps before was the Mac: H.264 with low-latency rate
  control encodes one frame at a time (~9 ms at 2560x1600, so ~108 fps at
  most), then `VTCompressionSessionEncodeFrame` blocks and frames pile up
  (delays of 0.4-1.8 s).
- **HEVC for 120 Hz.** The sink lists H.265 in `wfd2_video_formats` (codec 02)
  and takes it. HEVC without low-latency rate control and with
  speed-over-quality keeps 120.0 fps, 7.8 ms median per frame at 2560x1600 and
  10 ms at 2960x1848 (M4 Pro). At 60 Hz, or when the sink does not list H.265,
  the stream stays H.264. `DataRateLimits` made frame sizes worse, not better;
  VBV limits slowed the encoder to 2-4 fps.
- **Bitrate and 10 bits.** That fast HEVC mode needs far more bits: at 22 Mbps
  the menu bar (a dark gradient) flickered while other things moved, PSNR 39 dB
  against 50 for the old H.264 at 60 Hz. 60 Mbps gives 49 dB, and Main10, from the
  same 8-bit capture, 52; nothing flickers on a still screen. The sink takes Main10
  although it only lists Main, and a Tab S9 keeps 10 bits up to its display
  controller. At 80 Mbps it no longer decodes 2960x1848 in time (103-108 fps).
- **HEVC access units.** The sink's parser releases a frame only when it sees
  the next one start, so the access unit delimiter goes at the end of each
  frame, not at the start: otherwise every frame waits for the next.
- **Any size.** `wfd_sec_sink_resolution: WxH` in M4 replaces the size from
  the format tables. The S9 Ultra's 2960x1848 plays at 120 Hz on a Tab S9
  (scaled to its panel), with touches in the right place; not tried on an Ultra.
- **Refresh rate by model.** The tablet does not report its panel's refresh rate
  (`wfd_sec_framerate: none`), so it comes from the model number
  (`SecondScreen.refreshRate`). `experimental.secondScreen.fps` overrides it.
- **Measuring.** The test content must really change at 120 Hz: a layer moved
  from a display link on the main thread was composed only every second
  refresh, and looked like a capture limit. A Core Animation animation with
  `preferredFrameRateRange` 120 gave 240 changed frames in 2 s.
- **The sink's clock, and how we set it.** It hands each frame to
  SurfaceFlinger at once, with the time to show it: PTS + (arrival − PTS of a
  reference frame). The reference is the first frame, a big key frame that
  arrives late by a random amount (frames were held ~57 ms, or not at all).
  But `WifiDisplaySink::onMediaReceiverNotify` takes a new reference when PTS
  goes backwards to less than 100 ms after the stream's first PTS ("Reset
  mTimeOffsetValid because of reversed PTS"). `SinkPacing` does that on
  purpose after 2 s, then every minute against clock drift (after 10 s
  already while the screen is still), and schedules each frame a constant time
  after its capture. The reference must be a small frame with nothing ahead of it
  in the cable: with a big one, sessions held frames for 14 ms or 22, and showed
  90 fps or 118. Showing frames as soon as they are decoded (PTS always late, what
  we did before) gives 99-116 fps, because two frames land in one refresh and the
  next stays empty.
- **Result** (Tab S9, 2560x1600, USB channel): 119.6-119.8 fps in light use,
  119.9-120.0 with full-screen scrolling text. What is still missed in light use are
  refreshes macOS did not deliver a frame for. A change of the whole screen at
  once still costs a few refreshes (see Big frames).
- **Measuring it.** SurfaceFlinger's
  `dumpsys SurfaceFlinger --latency '<hash> SurfaceView[…SecondScreenPlayer]@0(BLAST)#<id>'`
  (the hash prefix is required) gives desired present, actual present and
  buffer-ready times per frame.
- **The margin** (`experimental.secondScreen.leadMs`, 28): from a frame's
  arrival to the refresh that shows it. With 20 ms scrolling varied between 107 and
  118 fps from one session to the next. Part of it is luck: SurfaceFlinger needs a
  frame ~8.5 ms before a refresh, and where our times fall between two refreshes is
  random and stays so until the next reference. We cannot see it without adb. The
  frames' size adds to the margin, as big ones take longer in the cable and the
  decoder. In all about 40 ms from capture to the scheduled time in light use, 50
  when everything moves. The sink holds decoded frames ~31 ms at most (few picture
  buffers); beyond that they wait compressed, which costs nothing.
- **Startup.** The first frames take up to half a second through a cold encoder.
  Counted in the delay, they left it at 250 ms, which looks perfectly smooth
  in a frame rate measurement: check the delay too (`stats`).
- **RTCP.** The sink sends receiver reports to the port after our `server_port`,
  with how early frames arrive for their time. Not used: it is measured before
  decoding, where the big delays are.
- **PTS from the composition time.** Stamping frames when they reached the
  encoder carried ScreenCaptureKit's callback jitter; the tablet then put two
  frames in one refresh and skipped the next (46 fps shown out of 60 in some
  sessions). The sample's own timestamp is evenly spaced: 60.0 fps shown.
- **Capture interval.** At `minimumFrameInterval` 1/60 ScreenCaptureKit
  delivered 57–58 fps from a 60 Hz display; 1/120 delivers every refresh.
- **Key frames.** One per second (~120 KB for a busy 2560x1600 desktop) took
  15-20 ms through the tablet's daemon; HEVC ones reach 1 MB, a 90 ms freeze.
  Over the cable we send none unless the sink asks (`wfd_idr_request`).
- **Big frames.** A full-screen change can be 0.4-1.5 MB, and the daemon takes
  about 13 MB/s: whole frames are skipped until it catches up, instead of
  dropping packets of frames already sent.
- **Daemon that forwards nothing.** After many sessions without a USB mode
  change in between (only our test program does that), the daemon still opens
  ports but no longer passes on the tablet's connections. `svc usb
  setFunctions mtp`, then `mtp,conn_gadget`, restarts it.
- **Datagram size.** The sink's RTP receiver truncates datagrams above an
  MTU: 21 TS packets per datagram broke the stream (and after 20 s "source is
  not sending any RTP packets" → TEARDOWN). 7 per datagram is the limit.
- **Encoder.** ~9.3 ms per 2560x1600 frame with low-latency rate control
  (16.5 ms without), whatever the content; it refuses speed-over-quality. H.264 only: see HEVC above.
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

### Samsung Find on PC (Windows app `9MWD59CZJ1RN`, 1.80.13.0)

Not implemented. Studied from the Store package (`SAMSUNGELECTRONICSCO.LTD.SamsungFind_3c1yjt4zspk6g`),
by strings only: the client is UWP .NET Native (`SamsungFindClient.dll`, ~86 MB of
native code, no IL), so request bodies are not readable yet.

- **Separate service.** The Mac's Continuity certificate (`play.samsungcloud.com`)
  does not make it appear in Samsung Find. Find has its own backend, the "FMM"
  servers on `samsungdive.com` (`.cn` in China), each with `us.`, `eu-` and
  `stg-` variants:
  - `up` (registration): `/v1/sup/fmx/device`, `/v1/sup/fmx/device/model/support`,
    `/v1/sup/fmx/device/nickname`. Device type `NOTE_PC`.
  - `mg` (push): `/v2/smg/device/push/register`, `/v2/smg/device/push/deliveryreport`.
    Device type `notepc`.
  - `dm` (remote operations: ring, lock, location): `/v2/sdm/device/operation`,
    `/v2/sdm/device/result/{operation}`.
  - `kms` (offline finding and E2EE keys): `/v1/kms/device/find/on|off|config`,
    `/v1/kms/device/e2ee/{OnOff}`, `/v1/kms/device/e2ee/key`.
  - `api.samsungfind.com` (AWS API Gateway; the app's device list, location
    reports, lost mode): `/devices`, `/devices/{id}/location-report`,
    `/devices/{id}/operation/{type}`. Headers `x-sec-sa-authtoken`,
    `x-sec-sa-userid`, `x-sec-sa-countrycode`, `x-sec-sa-authserverurl`,
    `x-sec-find-client-type`.
  - Samsung account client id `2a6tmruo33` (staging `938bo0lzaq`), not our
    `boz0m1awhe`.
- **Model gate.** The client has `IsOfflineFindingSupportedModel`,
  `IsFindingEnabledInBios`, `SupportedModelListData` (from `model/support`) and
  reads SMBIOS (`smbios` capability, `SystemProductName`). Without credentials,
  `up.samsungdive.com/v1/sup/fmx/device/model/support` answers 400 "Essential
  parameter is missing" whatever query is given, so the required parameter is
  probably a header.
- **Offline finding needs PC firmware.** Advertising while the PC sleeps or is
  off goes through the Bluetooth firmware: custom capabilities
  `Intel.iBTAdvertiser` and Qualcomm `BleAddOn`, with `ModeS0ix`/`ModeS4`/`ModeS5`
  parameters, plus a Windows service that keeps Bluetooth powered through ACPI
  (`BtPowerControl.cpp`). macOS can only advertise while the Mac is awake, so at
  most online finding (location, ring, lock while the app runs) could be done.
- **Android app (`com.samsung.android.fmm` 7.3.22.30, decompiled with jadx).**
  Same servers (`up`, `dm`, `mg` on `samsungdive.com`, built in `k8/e`). Every
  request to them (`o8/m`) carries headers `x-osp-usrId`, `x-osp-appId: dlw5n54c92`
  and `fmm-token: SAK`, and a body `{"data": <json>, "signature": ..., "certs": ...}`:
  the JSON signed SHA256withRSA by an attested key (`common/security/a`). The key is
  either **SAK** (Samsung Attestation Key, made in the phone's hardware keystore
  and certified by Samsung's root) or **Maze**: a BKS keystore whose bytes and
  password come obfuscated from the native `libfmm_ct.so` (`maze/FmmFontJNI`),
  the same for every install. Answers are checked against the bundled
  `res/raw/dmservercert`. A Mac has no SAK; using the Maze key would mean
  extracting a secret Samsung hides in its app, so this path stops here.
- **Windows client authentication (from its metadata).** No attestation: the
  `FmmHeaderKey` constants are `Authorization` (`Bearer <Samsung account access
  token>`), `appId`, `userId`, `serverUrl` and `modelId`. The API interfaces are
  Refit (`IFmmUpApis`, `IFmmDmApis`, `IFmmKmsApis`, `IFmmMgApis`). Request bodies
  include `AddDeviceBodyParam` and `UpdateDeviceNameBodyParam` (fields
  `ModelNumber`, `OperationList`, `NickName`, `SwVersion`), `RegisterDeviceBodyParam`
  (push, answered with `DmUrl`, `DsUrl`, `OspUrl`, `MgdrUrl`) and
  `GetSupportFeatureResponse` (`FmmSupport`, `OfflineFinding`). The app also has a
  hidden test page with `FmmAddDevice_Click`, `FmmRegisterDevice_Click` and
  similar buttons. Tested without an account: `GET up.samsungdive.com/v1/sup/fmx/device/model/support`
  needs `Authorization`, `appId` and `userId` (without any of them: 400 "Essential
  parameter is missing"); with a fake token it gets to validation and fails with 500.
- **Tested with a real account.** The server takes only tokens issued to the Find
  client: our Continuity token (`boz0m1awhe`) gets 401 "Invalid user ". The same
  `/auth/oauth2/v2/authorize` flow we use for Continuity (master token, PKCE,
  `offline.access`) with `client_id=2a6tmruo33` issues one without any prompt.
  With it, `GET /v1/sup/fmx/device/model/support` with headers `Authorization`,
  `appId: 2a6tmruo33`, `userId`, `serverUrl` (the full auth server URL) and
  `modelId` answers `{"fmmSupport":"Y","offlineFind":"Y"}` for `NP960XJG`
  (Galaxy Book6 Pro) and `{"fmmSupport":"N","offlineFind":"N"}` for `Mac`. The
  server gates on the model: a Mac would have to register under a Galaxy Book
  model code.
- **Registration test.** `POST mg.samsungdive.com/v2/smg/device/push/register`
  names each missing field. It accepts `{"registrationId", "deviceId"` (the Samsung
  account physical address the token was issued for), `"pushType": "WNS"`,
  `"clientType": "DMW"`} (Android uses `DMD` for FCM and `DMA` for SPP; others are
  "invalid"; 1 character or 6 is "length not suitable"). Optional fields, from
  the Android `PushRegisterVO`: `modelName`, `dvcNickName` (Base64), `dvcBrandName`,
  `clientVersion`, `deviceType`, `isUpdate`, … It answers `BIZ-0010` "device info
  is added" (then `BIZ-0011` "updated") with the per-region URLs (`dmUrl`, `mgUrl`,
  `upUrl`, `kmsUrl`, `locUrl`, …). `POST up.samsungdive.com/v1/sup/fmx/device`
  with `modelNumber`, `nickName` (Base64), `operationList`, `swVersion` still
  answers 400 "Essential parameter is missing" without naming it. On Android the
  same `up` endpoint registers wearables under a phone (`parentDevice`,
  `physicalAddress`, `uid`, …), so for a PC it may not be the main registration.
  `POST dm.samsungdive.com/v2/sdm/device/operation` with an empty body says
  `[no userId]`, so the PC probably polls it for pending operations.
- **Device add, from the disassembly** (`scripts`: xrefs to frozen UTF-16 string
  objects in `.data`, function bounds from `.pdata`, capstone). `FmmDeviceRepository.AddDevice`
  passes the settings `DEVICE_ID` and `MODEL_NAME`, the host name, the package
  version (`{0}.{1}.{2}.{3}`) and the Bluetooth address to `FmmDataSource.AddDevice`,
  which fills a 7-field body: a constant `"PC"`, device id, model, `["LOCATION"]`
  (set by its constructor), Base64 host name, version, Bluetooth address. Headers
  (`FmmDataSource` 0x4d2cfb0): only `Authorization`, `appId: 2a6tmruo33`, `userId`,
  `serverUrl`. The JSON names are not in the binary as such; a body with every
  candidate name (`clientType`/`deviceType`/`type`/`dvcType` = `PC`,
  `deviceId`/`dvcId`/`physicalAddress`/`dvcePhslAddr` = the account device id,
  `modelNumber`/`modelName` = `NP960XJG`, `operationList`, `nickName`, `swVersion`,
  `btAddress`/`bluetoothAddress`) answers `{"message":"OK","activeMode":0,"regionCode":0,"result":false}`,
  and **the Mac then appears in Samsung Find** on the phone and tablet, as a
  laptop with its name and "can't get location". Which names the server really
  reads is still to narrow down.
- **Answering commands (works).** Same headers on `dm.samsungdive.com`:
  - `POST /v2/sdm/device/operation` `{"userId", "deviceId", "deviceType": "notepc"}`
    (`FmmDataSource.GetOperations`) lists the pending ones, e.g.
    `{"sessionId":"30B1","requestId":"…","operation":"GetMyLocation","oprnStatusCode":"4000","data":{"requesterId":…,"region":"EU"}}`
    and `OnlineBeaconing` (`data` a JSON string with `advtInterval`, `interval`,
    `findingId`: the BLE beacon behind "Search nearby"). Every refresh in the app
    queues a new `GetMyLocation`. Without a push channel the Mac has to poll.
  - `POST /v2/sdm/device/result/GetMyLocation` `{"userId", "deviceId", "operations":
    [{"sessionId", "requestId", "operation", "oprnStatusCode": "2800", "oprnResultCode": "1200",
    "data": {"latitude", "longitude", "horizontalUncertainty", "verticalUncertainty",
    "gpsUtcDt": "yyyyMMddHHmmss" UTC, "locationType": "basic"}}]}` answers `{}` and
    the Mac's position and "now" show in Samsung Find right after. Failure codes
    (`ReportOperationResult`): `2900`/`1505`. The location format is Android's
    (`w5/b.P`).
  - The device page offers only "Navigate", "Search nearby" and a battery row
    (no data). Registering with `operationList: ["LOCATION","RING"]` adds no Ring
    button: Samsung Find shows no ring for PCs.
- **Push channel (needed).** The app at first skipped `push/register`, since it
  polls. On 22 December 2026 Samsung Find accepted requests for the Mac
  (`api.samsungfind.com/find/devices/<id>/operation?type=PC` answered 200) but
  every poll returned `{"operations":[]}`. After `push/register` with a made-up
  `registrationId`, `GetMyLocation` and `ConnectionCheck` arrived at the next
  poll, also after a restart. The account was signed in again in the same test,
  so that is not fully ruled out as the cause.
- **One entry per device ID.** Samsung Find lists the Mac once per Samsung device
  ID. A new ID at each sign-in left the old entry behind when it could not be
  removed (expired access), so the ID is kept after signing out.
- **Battery (works).** The battery row is not filled from `GetMyLocation`: a
  `battery` field there is ignored. Opening the device page queues a
  `ConnectionCheck` (no `data`) next to the `GetMyLocation`. It expires within
  seconds, so the Mac must poll fast while someone looks at the page. Answering
  `POST /v2/sdm/device/result/ConnectionCheck` with the same envelope and
  `"data": {"status": 0, "isConnected": true, "type": "mobile", "battery": "90",
  "remoteControl": "N"}` (Android `h9/b.i`; battery as a percent string) shows
  "Battery 90% · now" on the tablet. The Windows client never sends the battery:
  it reads `Windows.Devices.Power.Battery` only for its own UI.
- **Search nearby (not possible with CoreBluetooth).** "Search nearby" in the
  app (`FinderActivity`) calls `api.samsungfind.com /devices/<id>/operation/BEACON`,
  which queues `OnlineBeaconing` for the device with `data` as a JSON string
  `{"advtInterval":"200","interval":"1800000","findingId":<base64, 12 bytes>}`.
  The tablet's FMM then scans for the `findingId` for 5 minutes. The device
  answers like Android `h9/j` + `FmeSupportFindingService.f`: a connectable BLE
  advertisement with service UUID `0xFD69` and 14 bytes of service data
  `[0x01 (version 0, advtType 1 = online), findingId (12), flags]`. The flags
  byte is `region << 4` (KMS region: 5 EU, 4 US) `| e2e << 3 | uwb << 2 | mcf << 1`.
  The seeker parser (`fmm.common.util.i.N`) also knows advtType 4/5/6
  ("Window"), which adds the PC's Bluetooth address at bytes 14-19; the
  Windows client sends these through the Intel/Qualcomm vendor drivers
  (`BluetoothCustomAdvertiserIntel/Qualcomm`), not through the WinRT publisher.
  On the Mac, `CBPeripheralManager.startAdvertising` accepts
  `CBAdvertisementDataServiceDataKey` (with string keys; `CBUUID` keys crash)
  and reports success, but `bluetoothd` debug logs show
  `Advertising Data:''(0)--><private>(4)`: only the 16-bit UUID list goes on
  air, the service data is dropped. The tablet never matched the beacon. Raw
  advertising data needs private Apple entitlements, so a Mac cannot answer
  Search nearby without external BLE hardware.
  Other Mac routes tried, none of them puts the beacon on air:
  - The private `IOBluetoothHostController` HCI methods
    (`BluetoothHCILESetAdvertisingParameters:…`, `BluetoothHCILESetAdvertisingData:advertsingData:`,
    `BluetoothHCILESetAdvertiseEnable:`) all return 0, but `bluetoothd` logs
    nothing and the tablet still finds nothing in a real search.
  - `-[CBPeripheralManager startAdvertisingForUsecase:withOptions:]` goes
    through `bluetoothd` use cases, which are limited to Apple formats (Find My,
    Proximity) and an allow-list of hashed Apple bundle ids.
  - `bluetoothd` has the restricted entitlements `com.apple.bluetooth.internal`
    and `com.apple.bluetooth.system`, which third-party apps cannot get.
  The `findingId` stays the same between searches (same value in two searches
  20 minutes apart). What remains: an external BLE dongle (nRF52840 or ESP32
  over USB serial) that advertises the beacon, or reacting to `OnlineBeaconing`
  on the Mac itself (sound plus notification) as a stand-in for Ring.
  Second round on the Mac (`bluetoothd` debug stream, `log stream --level debug`):
  - The HCI methods of `IOBluetoothHostController` are stubs. Read-only
    commands (`BluetoothHCILERand:`, `BluetoothHCILEReadLocalSupportedFeatures:`)
    also return 0 with all-zero output.
  - The undocumented key `kCBAdvDataNonAppleMfgData` (an `NSData` that starts
    with the company id) is honored: `bluetoothd` logs "non-apple manufacturer
    data [ … ]" and adds a `0xFF` AD element to its non-connectable instance
    (24 → 44 bytes). The Samsung parser only reads `0x16` service data, so this
    cannot carry the beacon.
  - These are dropped without an error: `kCBAdvDataServiceData` as
    dictionary/`NSData`/array, `kCBAdvDataRawBytesData`,
    `kCBAdvDataRawBytesDataAdvInd`, `kCBAdvDataManufacturerData`,
    `kCBAdvDataAppleMfgData`. `kCBAdvDataSolicitedServiceUUIDs` fails with
    error 3.
  - The Find app (2.0.01.12) has only two nearby scanners,
    `NearbyScannerFmeGatt` (FMM monitoring, BLE `0x16`) and
    `NearbyScannerTagImpl` (SmartTag), so no other channel exists.
  An external controller remains possible without custom firmware: a generic
  USB Bluetooth dongle has no macOS driver on Apple silicon, so it can be opened
  with libusb and driven with raw HCI (as Google Bumble does).
