# CameraMCP — iPhone app

A camera app that is also the **hub** for what you connect to it. Browsers, AI agents and
the watch connect to the phone; the phone drives its camera and any add-on gear (none ships
yet; each is a connector, off by default):

```
  iPhone screen / Watch shutter ───────────────────────────────▶ CameraController
  Add-on button ──▶ its driver ──▶ DeviceManager binding ──▶ CameraController
  Browser / MCP ──▶ LabHub ──▶ DeviceManager lookup ──┬──▶ CameraDevice ──▶ same camera
                                                     ├──▶ PhoneSensorsDevice ──▶ SensorController
                                                     └──▶ add-on driver ──▶ gear
```

`AppModel` creates one camera controller and one local `DeviceManager`. The manager owns the
device list, add-on lifecycle and button bindings. A local press acts once, even when the hub
also broadcasts the event. The camera screen and physical buttons work without a listener.
The app always hosts the hub itself.

Each device declares its controls through `HubDevice` in `FlowLab/Hub/Engine/HubTypes.swift`.
The camera adapter translates those controls into the same typed operations used locally.
For example, an explicit photo request always takes a still, while the physical shutter
starts or stops recording in video mode. The sensor controller supplies motion readings.
Height measurements reserve the camera before tilting and release it even on cancellation.

## The gimbal add-on

The gimbal is an add-on, switched on under **Connect → Add-ons** (`App/AddOns.swift`). Off, the
hub keeps the driver but leaves it off the device list and refuses to connect it, so iOS never
asks for Bluetooth, MCP has no `gimbal_*` tools, and every screen, the browser and the watch
leave the gimbal out. The hub's `hello` carries `addons: {<connector id>: …}` and the device
list, and the pages and the watch follow them. Switching sends every controller a fresh `hello`; switching on picks the
gimbal back up if it was connected last time, switching off keeps that preference.

- **Default off.**
- MCP texts with and without a gimbal are pinned in `FlowLabTests/AddOnTests.swift`, which uses
  a stand-in gimbal (`FlowLabTests/TestConnectors.swift`).

## Pair a WebRTC browser

Choose **Use this iPhone as the hub**. In the [WebRTC studio](../signal/README.md), click
**Connect iPhone**. On the iPhone tap **Connect → Pair browser** and scan the one-time code.
Approve to return to the camera. Use the disconnect button above the camera controls to
revoke access. The app shares a preview through WebRTC and accepts camera (and, with the
add-on, gimbal) commands on the data channel. Agent access is configured separately.

## The hub on the phone

Tap **Connect → Manage access** to review approved apps, paired browsers and tokens.
For a local script or Claude Code, choose **Create token**, select the minimum access
you need and save the token securely. The app shows the value only once. You can revoke it
in **Manage access**. Use local HTTP only on a trusted network because traffic is unencrypted.

### Agents (MCP)

Use the command shown on the phone. The following example uses placeholders.

```sh
claude mcp add --transport http cameramcp "http://<iphone>:8360/mcp" --header "Authorization: Bearer <token>"
```

The tools are generated from the devices' control lists: `camera_*` (shutter, zoom, exposure,
focus, format …), `phone_*` (motion, measure_height), with the gimbal add-on `gimbal_*` (move, point_at, recenter,
orientation, flip, angles, stop …), plus `hub_status`,
`list_controls` and `call_control` for everything that has no tool of its own. `gimbal_move`
holds the joystick for a while and returns the angles the gimbal ended at, `gimbal_point_at`
steers to absolute angles (it reads the angles back while it moves, and lands within about half a degree), and
`camera_snapshot` returns the current frame as a picture, so an agent can look, move, and look
again.

Read access includes snapshots when Live view is enabled. Turning off Live view
stops preview reads. A client with control access can still request a new photo
and receive a resized copy unless it sets `skip_image` to true. Revoke the
client in Manage access to stop further requests.

`camera_take_photo` always requests a still. `camera_shutter` follows the selected mode.
Completed captures report `saved_to_photos` and a human-readable `saved` message. A photo can
come back even when saving it failed. Recording starts wait for confirmation, and completed
recordings include `video_seconds` when available and `ended_early` if the file is playable
after an interruption. Allow time for Photos to finish saving before expecting a reply.

### Where the camera really is

The gimbal's angles are motor angles, measured from its own pan axis. That axis usually leans
(there is a hinge under the pan motor), so "pitch 0" is not level, and in FPV mode a pan tips
the horizon. The phone knows better, and reports it as the `phone` device:

- `phone_motion`: the camera's real tilt, how crooked the horizon is, and how far the phone
  has turned, from gravity and the gyroscope. Every `gimbal_*` reply carries the same in a
  `camera` block.
- `gimbal_level`: tilts until the camera is really level (or at a tilt you give).
- `phone_measure_height`: the camera's height above the floor from the LiDAR
  (`Devices/FloorProbe.swift`). A measurement needs the camera free of capture and save work.
  While `camera_status` reports `measuring`, new captures are refused. Live view pauses while
  LiDAR runs. If the measurement tilted the gimbal, it restores the previous tilt only when
  the current pitch is still within 4° of its target. The result also lists other flat
  surfaces in view, such as a table top, and the distance straight ahead.

The 3D twin page uses the same stream to draw the stand where it really is.

### Live picture

CameraKit’s `FrameTap` keeps the newest camera frame (a preview-sized video-data output next
to the photo and movie outputs). It feeds the snapshot tool, `/camera.jpg`, and the **Camera** page in the browser.
The preview starts automatically on this page. Use the **Live** menu to pause it. Nothing is encoded until someone asks, and the stream waits for
the network, so a slow link simply gets fewer frames. Turn it off under Settings → Connection →
*Live view for connected devices*. If the camera reports an error while the frame output is
attached, the app removes it by itself and keeps the camera running.

### Over the internet

Install [Tailscale](https://tailscale.com) on the iPhone and the Mac (same account). The Connect
card then lists a Tailscale link that works from anywhere. The connection is normally direct
between the two devices and always encrypted; no server of ours is involved.

### Safety

The joystick stream stops by itself 400 ms after the last update. That check runs on the phone,
next to the gimbal, so a dropped Wi-Fi or internet link can't leave it moving. Calibration,
reset and firmware commands are blocked.

## What's in it

- **Camera**: every back lens (0.5× / 1× / 2× crop / tele) + pinch zoom, front camera, tap to
  focus/expose, hold for AE/AF lock, EV, manual ISO + shutter (with shutter angle), manual focus,
  white balance in Kelvin + tint, live histogram, torch, flash, 4K/HD at 24/25/30/60, HEVC,
  saves to Photos. When the gimbal turns the phone to
  landscape, the capture follows (horizon-level rotation).
With the gimbal add-on on, also:

- **Gimbal buttons drive the camera**: shutter = photo / start-stop video, dial or touch ring =
  zoom, C button = next lens (Settings → Gimbal to turn off).
- **Gimbal sheet** over the live view: joystick (10 Hz, dead-man on release), recenter,
  portrait ↔ landscape, flip 180°, STOP, speed.
- **Connect sheet**: the gimbal card and its node in the live connections map; under Developer,
  every command in the hub's catalog (with parameters) next to the event stream.
- **Pairing**: scan the QR code from **Devices → Pair controller** on the Mac, or paste its link.

### Manual controls and lenses

iOS only allows manual exposure, manual focus and Kelvin white balance on a single physical
lens, not on the multi-lens camera that zooms seamlessly from 0.5× to tele. So while any of
those is on, the app runs the session on the one lens that matches the current zoom, and
changes lens (a brief blink) when you zoom past its range. With everything back on auto it
returns to the multi-lens camera. Lenses can't change while recording, so switch to manual
before you start. See *Single lens* in CameraKit’s `CameraController.swift`.

## Apple Watch remote

`FlowLabWatch/` is a watch app that installs with the iPhone app. It is a controller on the
hub like any other: it shows up in the app's *Live connections* and on the Lab's live map, and
what it does is logged as the watch's. With the gimbal add-on off it is a camera remote only:
the Gimbal page, steering and joystick speed are gone. Turn the Digital Crown to move between
the pages:

1. **Remote**: the camera's live picture. Drag on it to pan and tilt, like a joystick (it lets
   go when you lift your finger). Underneath: zoom out, the shutter (photo, or start / stop
   video, with the recording time), zoom in. With no picture it is a plain joystick, and with
   no gimbal it is still a camera remote.
2. **Gimbal**: recenter, level (truly level, judged by the phone's sensors, with the camera's
   real tilt shown), portrait ↔ landscape, flip 180°, and STOP.
3. **Camera**: photo / video, next lens, front / back camera, the light, joystick speed, and
   the phone's battery and heat.

The wrist taps when a recording starts or stops and when the gimbal connects, and a line at the
top says how an action ended ("Video saved", "Camera is level", or why it didn't work).

The watch never opens a network connection. watchOS only lets audio and calling apps do that,
so the watch talks to the iPhone app over WatchConnectivity, and the phone puts it on the hub
(`FlowLab/Watch/WatchBridge.swift`). The messages are defined once, in
`FlowLab/Watch/WatchWire.swift`, which is compiled into both apps.

```
Watch ──WatchConnectivity──▶ iPhone (CameraMCP: camera + hub) ──Bluetooth──▶ add-on gear
```

- **Joystick**: the watch sends one update at a time and waits for the phone's answer before
  the next, always sending the newest position, so a slow link gives fewer updates and never a
  queue of old ones. The phone re-sends the last position to the gimbal at a steady 10 Hz and
  lets go by itself if the watch is quiet for 0.6 s. Updates are numbered, and one that was
  sent before a STOP is ignored if it arrives after it.
- **Live picture**: small JPEG frames (about 400 px, 5–10 KB) from the camera's frame tap,
  only while the Remote page is on screen. The phone sends the next frame when the watch has
  the last one, at most 8 a second (4 while you are steering). *Live view* in the app's
  settings turns it off, as for browsers and agents.
- **Camera**: the camera is the phone's wherever the hub lives, so the watch's camera buttons
  work with the hub in the app or on a Mac. Level needs the hub in the app.

The watch only works while the iPhone app is running, which it usually is, since it's the camera.

### Trying the watch app on the Simulator

Boot a paired iPhone + Watch simulator, run the iPhone app, and install the watch app from
inside the built one (`FlowLab.app/Watch/FlowLabWatch.app`) with `xcrun simctl install`. The
simulated gimbal and the test-card camera make every page work, and the Simulator's
WatchConnectivity is real, only slow (about one message a second, so the picture and the
joystick stutter there).

Nothing can tap a watch Simulator from a script, so debug builds take one as a launch argument
(`FlowLabWatch/WatchScript.swift`):

```sh
xcrun simctl launch <watch> com.example.FlowLab.watchkitapp \
    -script "wait=6;hold=60,0,2;page=1;gimbal=level;wait=3;camera=shutter"
```

`demo=<variant>` in a script fakes a connected phone, gimbal and camera, for checking layouts on
a watch Simulator that has no phone paired. Terminate the watch app first: relaunching the
iPhone app starts it again by itself, and a running app ignores new launch arguments.

## Build & run

```sh
cd ios
xcodegen            # only after editing project.yml (the .xcodeproj is checked in)
open FlowLab.xcodeproj
```

- **Simulator**: pick an iPhone simulator and Run. There's no camera there, so the camera
  shows a test card and MCP works against it. The Simulator shares the Mac's network: reach the
  app's hub at `http://[::1]:8360/` if something on the Mac already holds port 8360 on IPv4.
- **Your iPhone**: select it as the run destination and Run. Select your own signing team and unique app and Watch bundle identifiers in Xcode.
  Keep the companion bundle identifier in sync. A different app identifier or Keychain namespace requires new client approvals and relay enrollment. On first launch allow Camera, Microphone,
  Local Network and (on first save) Photos.

## Device layer (Packages/CameraMCPKit)

```
DeviceContracts      HubDevice, ControlSpec/ParamSpec, DeviceCaller, DeviceHost, MotionReference,
                     DeviceInputEvent, and for accessories: ConnectorManifest/ConnectorEntry,
                     Accessory, GimbalControl, RawCommandDevice. Names no vendor.
DemoLight            a pretend light, linked into the tests only: proves a new accessory needs
                     no app edits (FlowLabTests/DemoLightTests.swift).
```

Adding an accessory: a new target here depending on `DeviceContracts` only, plus one line in
`FlowLab/App/Connectors.swift`, the app's composition root and the only app code that names a
vendor. The Device Manager lists accessories, switches them on and off, takes each one's
button bindings from its manifest, and finds "the gimbal" by capability (`GimbalControl`), not
by brand. Connectors are compiled into the app (iOS doesn't allow downloaded code), so a new
one ships in a new app version. `swift test` inside `Packages/CameraMCPKit` runs the connector tests on the Mac in
seconds; `tools/check_boundaries.sh` (repo root) fails if the camera or any shared layer (outside
`App/`) names a connector, the contracts name a vendor, a connector reaches into the app, or a
connector depends on anything but `DeviceContracts`.

## Rules: the rig reacting to itself

A rule is *when (device, input or event) → do (device, control, args)*, the same call an agent
makes. Devices only report what happened (`DeviceInputEvent` for button presses, `DeviceEvent`
for moments like `recording_started`, `disconnected`, `mode_changed`); the Device Manager runs the
matching rules (`Devices/DeviceManager+Rules.swift`). Defaults are each connector's button
bindings; people edit, add and switch rules off in Settings › Buttons & automations (saved in
UserDefaults); agents see them read-only in `hub_status`. Camera shutter/zoom/lens actions go
straight to the engine; anything else goes through `DeviceManager.call`. A loop guard pauses all
rules for 5 s when they trigger each other more than 8 times in 2 s.

| Device | Events |
|---|---|
| Camera | recording_started, recording_stopped, photo_saved, video_saved, mode_changed, camera_flipped, storage_low, too_hot |

## Camera engine

[CameraKit](https://github.com/utkinnyc/CameraKit) is an iOS Swift package.
Xcode needs GitHub read access to both repositories. The revision is pinned in
`project.yml` and the checked-in project. A sibling checkout is optional.
Use `-scmProvider system` with xcodebuild if Git handles your GitHub authentication.

The package owns capture, optics, image processing, audio and recording metadata.
This app owns the preview UI, device adapters, presets, access policy and WebRTC.
The browser attaches its encoder to the shared frame tap via CameraFrameSink.
Local monitoring can continue when sharing is disabled.

For independent testing, open the CameraKit checkout in Xcode and run its package
tests on an iPhone simulator. The standalone CameraPlayground project in that
repository accepts a test card, images, movies or a real camera. This app's tests
cover the hub integration and the hardware profiles under `camera-formats/data`.

## Regression tests

- **Unit tests** (Simulator): `xcodebuild -project FlowLab.xcodeproj -scheme FlowLab -destination 'platform=iOS Simulator,name=iPhone 17 Pro' test`.
  `FlowLabTests/DeviceFindingsTests.swift` pins every bug found on a real iPhone, one test per finding.
- **On the iPhone** (what the Simulator can't show: real formats, stereo files, delivered photo
  sizes, launch timing): open CameraMCP on its camera screen, then from the repo root
  `python3 tools/device_check.py` (adds one photo and one short clip to Photos; `--no-capture` skips
  them; `--relaunch <UDID>` also relaunches the app 3× while changing settings during start-up and
  checks for new crash logs). It reads the hub URL from `$CAMERAMCP_URL` or the `flowlab` MCP server
  in `~/.claude.json`. Add a check there, and a unit test, for every new device finding.
- **Gimbal** (with a gimbal add-on on, phone mounted): the same script then checks point_at,
  recenter, level, landscape and flip.

## TestFlight

1. In Xcode: destination **Any iOS Device (arm64)** → **Product → Archive**.
2. Before distribution, run `tools/rtc/archive_symbols.sh "/path/to/FlowLab.xcarchive"` from
   the repository root. This downloads the separate WebRTC M159 debug symbols and checks
   the checksum and binary UUID before adding the iOS symbols to the archive.
3. Organizer → **Distribute App → TestFlight Internal Only** (internal testing needs no review).
4. Bump `CURRENT_PROJECT_VERSION` in `project.yml` (then `xcodegen`) for every new upload.

The background keep-alive uses the `audio` background mode to hold a silent session. That's
fine for personal/internal builds but would be rejected in App Store review.

## Notes

- The hub lives only while the app runs. With *Stay connected in the background* on, it keeps
  serving when the phone is locked; swiping the app away stops it.
- The camera always pauses when the app is in the background — iOS requires that. The hub
  connection is what stays alive.
