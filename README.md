# MacVR Stream

> [!WARNING]
> **This project is heavily AI-assisted.** Nearly all of the code and documentation here was written by an AI
> coding assistant (Claude), with a human testing it and steering. It is an experiment that works on one setup
> (M4 Pro Mac, Quest 3S, Minecraft 26.3 on NeoForge). Expect rough edges, and review the code before you rely on it.

Play Vivecraft (Minecraft VR) on a Mac with a Quest headset. There is no SteamVR or OpenXR runtime for macOS, so
instead the game renders on the Mac, the frames are streamed to the headset as HEVC video, and the headset's
tracking and controller input go back to the game.

It has two parts:

- this repo: the Quest app, the Mac streaming library and the wire protocol
- a Vivecraft fork with a new VR backend that uses the library: [HannesGitH/VivecraftMod/tree/mac-stream](https://github.com/HannesGitH/VivecraftMod/tree/mac-stream)

## Play Minecraft in VR

1. Build and install as described below: the Quest app on the headset, the patched Vivecraft jar in your mods folder.
2. Plug the Quest into the Mac with a USB-C cable, with developer mode on (adb must see it: `adb devices`).
3. Start Minecraft.
4. In the headset open **Library > Unknown Sources > MacVR Stream**.
5. In Minecraft click the **VR** button on the title screen (VR provider setting: OpenVR).

The mod runs `adb reverse` on every connected device every 2 s while no headset is connected, so replugging the cable
just reconnects. While the headset is not connected the game shows the normal desktop view.
Game sound plays in the headset while it is connected (the sound engine switches to an OpenAL loopback device and
streams 48 kHz stereo PCM next to the video) and on the Mac otherwise.
Controls are Vivecraft's default Oculus Touch bindings: right trigger attack, A use/place, B radial menu,
left trigger teleport, left stick move (click: jump), right stick turn (click: sneak), grips hotbar, X inventory,
Y menu (hold: keyboard). In menus: right trigger click, A right-click, right stick scroll.

## Wireless

Put the Mac and the Quest on the same network (5 GHz / Wi-Fi 6 recommended) and switch on
**VR Settings > Quest Wi-Fi Streaming** in Minecraft (only shown on macOS). Then just open MacVR Stream on the Quest
without a cable: the app tries USB first and otherwise asks the local network for a Mac with Wi-Fi streaming on
(UDP broadcast on port 9944) and connects to it. macOS may ask whether Java may accept incoming connections or access
the local network; allow it.

While the setting is on, anyone on your network could connect to the game, so leave it off on untrusted networks.
If the Wi-Fi can't keep up, lower the bitrate with the JVM argument `-Dmacvr.bitrate=50`.
To pin a specific Mac instead of discovery: `adb shell setprop debug.macvr.host 192.168.x.y`.

## Pieces

- `protocol/protocol.h` - wire format (TCP, Quest = client, Mac = server, port 9944)
- `quest/` - native OpenXR app: sends tracking every frame, decodes HEVC with MediaCodec,
  submits each frame posed where the Mac rendered it (the runtime's timewarp corrects the rest), plays the audio with AAudio
  from a ~50 ms jitter buffer
- `mac/MacVRCore.swift` -> `libmacvr.dylib` - server, BGRA->NV12 (vImage), VideoToolbox HEVC encoding, used by the mod
- `mac/streamer.swift` - standalone test: renders a wireframe room instead of Minecraft
- `mac/fakequest.swift` - stands in for the headset on the Mac (decodes, saves PNGs), for testing without a Quest
- `mac/encbench.swift` - encoder benchmark (codecs, rate control, per-eye sessions) on a real frame
- `mac/transcode.swift` - re-encodes a recorded stream at a given bitrate with the streamer's settings
- `mac/abrtest.swift` - drives libmacvr like the game does (real frames, no Minecraft), for testing the adaptive bitrate
- `quest/dectest/` - decoder latency test that runs on the Quest (`adb shell`), plays a recorded stream at 72 fps
  (record one with `fakequest secs outdir port stream.bin`)
- Vivecraft fork: backend in `common/src/main/java/org/vivecraft/client_vr/provider/macstream/`; on macOS the OpenVR
  provider choice uses it

## Build

Needs Xcode command line tools, the Android SDK + NDK, and Java 25 for Vivecraft.

```sh
mac/build.sh
git clone -b mac-stream https://github.com/HannesGitH/VivecraftMod ../vivecraft-mac-stream
cp mac/build/libmacvr.dylib ../vivecraft-mac-stream/common/src/main/resources/natives/macos/
(cd ../vivecraft-mac-stream && ./gradlew :neoforge:build -x test)   # -> neoforge/build/libs/vivecraft-*-neoforge.jar
(cd quest && ./gradlew assembleDebug) && adb install -r quest/app/build/outputs/apk/debug/app-debug.apk
```

## Test scene instead of Minecraft

```sh
adb reverse tcp:9944 tcp:9944
mac/build/streamer --bitrate 100
```

## Settings

Headset (`adb shell setprop ...`, then restart the app):
- `debug.macvr.hz` - display refresh rate, default 72
- `debug.macvr.scale` - per-eye resolution scale, default 1.0
- `debug.macvr.host` / `debug.macvr.port` - pin the Mac to connect to (default: USB, then Wi-Fi discovery) and the port (9944)

Game: JVM argument `-Dmacvr.bitrate=150` (Mbit/s, the ceiling of the adaptive bitrate, default 150), environment `MACVR_LISTEN=0.0.0.0` (same as the Wi-Fi setting),
`MACVR_ADB` (adb path). Stats are logged every 10 s (`MacStream` in latest.log).

## Adaptive bitrate

The bitrate setting is a ceiling. About 10 times a second the headset reports its decode time, transfer time and lost
frames, and the Mac adjusts the bitrate:

- down 20 % when decoding takes longer than 12.5 ms (smoothed), frames get lost or the encoder falls behind;
- down 20 % when more than ~4 frames (at least 300 KB) stay in the send queue for 0.4 s without draining, which is
  what a Wi-Fi link that carries less than we send looks like;
- down 10 % when the transfer time stays far above the connection's baseline for almost a second, but never below 30 % of
  the ceiling for that reason alone: Wi-Fi is slower and jumpier than USB at any bitrate, and blurring the image
  doesn't fix that;
- otherwise up again after 2 s: quickly back to what the link last carried, then slowly above it.

Each new connection starts over at 100 Mbit/s and relearns the link. It also corrects for the encoder missing its average
(it overshoots a lot at low frame rates). The current target and the reason for the last decrease are in the stats.
`fakequest` can pretend a Wi-Fi link: `FAKE_NET_MS=15` reports a jittery transfer time, `FAKE_LINK_MBIT=60` reads no
faster than such a link, `FAKE_DECODE_MS` a slow decoder.

## Performance (M4 Pro, Quest 3S, USB-C)

Per frame at 100 Mbit/s: Minecraft renders both eyes + readback ~9-11 ms, HEVC encode ~12.5 ms (H.264 is ~29 ms on the
M4 Pro, the M4 Pro has no AV1 encoder, per-eye sessions don't help), transfer ~4 ms, Quest decode ~8 ms.

Measured with `dectest` on the Quest 3S, input -> decoded image at 72 fps:

| bitrate | default | `vendor.qti-ext-dec-picture-order.enable` (used) |
|---|---|---|
| 50 Mbit/s | 12.1 ms | 7.3 ms |
| 100 Mbit/s | 16.9 ms | 7.9 ms |
| 150 Mbit/s | 18.7 ms | 10.5 ms |

`low-latency` and `vendor.qti-ext-dec-low-latency.enable` make no difference. Taking images from the AImageReader only
once per headset frame loses 5-7 % of them (the decoder's output queue replaces unacquired images), so the app takes them
in the reader's listener as soon as they are ready.
