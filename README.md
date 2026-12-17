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
Controls are Vivecraft's default Oculus Touch bindings: right trigger attack, A use/place, B radial menu,
left trigger teleport, left stick move (click: jump), right stick turn (click: sneak), grips hotbar, X inventory,
Y menu (hold: keyboard). In menus: right trigger click, A right-click, right stick scroll.

## Wireless

Should work, but it is untested and slower than the cable. Put the Mac and the Quest on the same network (5 GHz/Wi-Fi 6),
then:

```sh
adb shell setprop debug.macvr.host 192.168.x.y   # the Mac's IP
MACVR_LISTEN=0.0.0.0                              # environment variable for the game (e.g. in the launcher's instance settings)
-Dmacvr.bitrate=50                                # JVM argument, optional, if the Wi-Fi can't keep up with the default 100 Mbit/s
```

Restart the headset app afterwards. To go back to the cable: `adb shell setprop debug.macvr.host 127.0.0.1`.

## Pieces

- `protocol/protocol.h` - wire format (TCP, Quest = client, Mac = server, port 9944)
- `quest/` - native OpenXR app: sends tracking every frame, decodes HEVC with MediaCodec,
  submits each frame posed where the Mac rendered it (the runtime's timewarp corrects the rest)
- `mac/MacVRCore.swift` -> `libmacvr.dylib` - server, BGRA->NV12 (vImage), VideoToolbox HEVC encoding, used by the mod
- `mac/streamer.swift` - standalone test: renders a wireframe room instead of Minecraft
- `mac/fakequest.swift` - stands in for the headset on the Mac (decodes, saves PNGs), for testing without a Quest
- `mac/encbench.swift` - encoder benchmark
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
- `debug.macvr.host` / `debug.macvr.port` - where to connect, default 127.0.0.1:9944

Game: JVM argument `-Dmacvr.bitrate=100` (Mbit/s), environment `MACVR_LISTEN` (listen address, default 127.0.0.1),
`MACVR_ADB` (adb path). Stats are logged every 10 s (`MacStream` in latest.log).

## Performance (M4 Pro, Quest 3S, USB-C)

72 fps, ~12 ms HEVC encode, ~100 Mbit/s, ~65 ms motion-to-photon (the headset's timewarp hides most of it for head rotation).
