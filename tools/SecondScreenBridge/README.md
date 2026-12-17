# Galaxy Connect Bridge (tablet)

A tiny Android app that lets Galaxy Connect start the tablet's **Second screen**
over the local Wi-Fi, without a cable, without wireless debugging and without
Wi-Fi Direct.

Samsung's `SecondScreenPlayer` only listens for a Miracast source it discovered
over Wi-Fi Direct; over the LAN it accepts the same `wfd://host:port` URI its
own Wi-Fi Direct launcher builds, but nothing on the tablet ever builds it.
Galaxy Connect cannot reach into the tablet on its own, so this app does exactly
that one job: the Mac asks it to open the player with the Mac's address, and the
ordinary RTSP/touch/video session follows.

## Install

1. Build: `bash tools/SecondScreenBridge/build.sh` — plain `javac` + `aapt2` +
   `d8` + `apksigner`; no Gradle, no Android Studio. The first run downloads
   the platform and build-tools (about 140 MB) into `tools/SecondScreenBridge/.android-sdk/`,
   which is git-ignored; `ANDROID_HOME` skips the download.
2. Copy `dist/SecondScreenBridge.apk` to the tablet (USB, Drive, e-mail…) and
   open it. Android asks to allow installs from that app; the system installer
   shows a warning because the app is not from Play.
3. Open **Galaxy Connect Bridge** once: it asks for notifications and starts its
   foreground service; it also restarts itself after a reboot.
4. Optional, to skip the tap: *Settings > Apps > Galaxy Connect Bridge > Display
   over other apps* (or *Special access > Display over other apps*). With that
   permission the service keeps a 1×1 invisible overlay, which makes Android
   allow it to start the player straight away.

Without the overlay permission Android refuses to start an activity from a
background service, so the app posts a notification instead: tap it, then
**Avvia**. Both paths end with the same player and the same stream; the only
difference is that tap.

App id `io.github.mineraleyt.secondscreenbridge`, min SDK 29, target 35. It has
no account, no analytics and only `INTERNET` plus the permissions above (Wi-Fi
neighbourhood is never requested).

## Protocol

One TCP connection, plain text, one line each way. The listener is on port
**7241** and only accepts sources from private (RFC 1918) addresses.

| Request | Reply |
| --- | --- |
| `HELLO` / `PING` | `OK bridge 1` |
| `START <rtsp port>` | `OK wfd://<mac>:<port>` (player started) |
| | `TAP` (no overlay permission: the notification is up) |
| | `ERR player-missing`, `ERR port`, `ERR private-only` |
| `STOP` | `OK` (the session itself ends from the Mac) |

The host in the URI is always **the peer address of the connection**, never
something the client sends, so only the machine that is actually talking to the
tablet can point the player at itself.

`START` opens `com.samsung.android.secondscreen.player.SecondScreenPlayer`
(exported, no permission) with:

```
uri=wfd://<mac>:<port>  ScreenSharing=true  pre_wifi_enable_status=true  isSamsungDevice=false
```

The player then connects back: RTSP from the tablet to the Mac on port 7236,
touch input on 7239, and the H.264 stream from the Mac to the tablet's own RTP
port (19000 by default). Closing RTSP (TEARDOWN and the socket) makes the
player exit on its own: no force-stop is needed.

## Notes

* Keep Wi-Fi on: the tablet has to be on the same network as the Mac, and the
  service re-arms itself after a reboot (`BOOT_COMPLETED`).
* Waking a sleeping tablet is left to Android; the player opens in the
  foreground as soon as the notification is tapped.
