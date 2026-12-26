<img src="assets/icon.svg" width="64" height="64" alt="">

# CameraMCP: an iPhone camera AI agents can use

CameraMCP turns an iPhone into a camera that Claude (or any app that speaks
[MCP](https://modelcontextprotocol.io)) can look through and operate. An agent can see the live
picture, set exposure, focus, white balance and zoom, take a photo, look at the photo it took,
and adjust. You can drive the same camera from a browser on your laptop, from the Apple Watch,
or from the phone itself, all at the same time.

Try: *"make this product shot look moody"*, then watch the agent change the colour
temperature and exposure, take test shots, look at them and try again.

Built with Claude Code.

## What an agent can do

| Tool | What it does |
|------|--------------|
| `camera_snapshot` | Returns what the camera sees right now, as a picture |
| `camera_take_photo` | Takes a photo, saves it to Photos, and sends a copy back to the agent |
| `camera_set_exposure`, `camera_set_exposure_bias` | Auto, or manual ISO and shutter time |
| `camera_set_focus`, `camera_focus_at` | Auto, manual focus distance, or focus on a point in the picture |
| `camera_set_white_balance` | Auto, or a colour temperature in Kelvin plus tint |
| `camera_set_zoom`, `camera_flip_camera` | Every back lens and the front camera |
| `camera_start_recording`, `camera_stop_recording`, `camera_set_video_format` | Video, up to 4K 60 |
| `camera_meter` | Brightness of the picture, to judge exposure |
| `phone_motion` | Where the camera really points, and whether the horizon is level |
| `phone_measure_height` | The camera's height above the floor, from the LiDAR |
| `hub_status`, `list_controls`, `call_control` | Everything else, by name |

The tools are generated from each device's list of controls, so the browser, the watch and
agents all reach the same controls.

## Get started

Local camera control works without a hosted relay. The public hostname in this
source tree is a placeholder. For remote access, [configure a relay](signal/README.md#self-hosting)
on your own domain and build the phone app with that hostname.

1. Install the CameraMCP app on your iPhone (build it from [`ios/`](ios/README.md); a public
   build is not out yet) and keep it open on its camera screen.
2. Tap **Connect** at the top of the camera screen.
3. Add the camera to your AI app:
   - **Claude, with a configured relay:** turn on *Reach this iPhone over the internet*, choose
     **Claude** and tap **Add to Claude**. Claude opens with CameraMCP filled in; click Add,
     then Connect, then tap **Allow** on the phone. ChatGPT and other apps that add remote MCP
     servers with sign-in work the same way with the link the card gives you.
   - **Claude Code on trusted Wi-Fi:** choose **Connect → Manage access → Create token**.
     Use the command shown on the phone. Keep the token private. Local HTTP is unencrypted.

     ```sh
     claude mcp add --transport http cameramcp "http://<iphone>:8360/mcp" --header "Authorization: Bearer <token>"
     ```

4. Ask the agent to take a photo.

Over the internet, the connection is encrypted between the AI app and the phone. The relay
in between (`cameramcp.example.invalid`, code in [`signal/`](signal/README.md)) passes it along
but can't read it. Revoke individual credentials under **Connect → Manage access**.

## How it fits together

```mermaid
flowchart LR
    A[AI agent] <-->|MCP| H["iPhone<br/>CameraMCP app"]
    B[Browser] <-->|WebRTC or Wi-Fi| H
    W[Apple Watch] <-->|WatchConnectivity| H
    H <-->|AVFoundation| C["Camera<br/>Saves to Photos"]
    H -.->|Bluetooth LE, add-on| G[Add-on gear]
```

The phone is the hub: everything that controls the camera connects to it, and it controls the
camera and any add-on gear. Pairing a browser over WebRTC goes through a small signalling
service once per session:

```mermaid
flowchart LR
    B[Browser] <-->|WebSocket| S["Go signaling<br/>Encrypted offer and answer"]
    S <-->|WebSocket| P[iPhone]
    B -.->|Scan QR and approve within 2 min| P
```

## CameraMCP in the browser

- **WebRTC** — Start the [pairing service](signal/README.md) on your Mac. Open the studio,
  choose **Connect iPhone**, then scan and approve the code under **Connect → Pair browser**
  on the phone. Video and controls travel directly between devices.
- **Private link** — Tap **Connect** on the phone and share the Wi-Fi or Tailscale link with
  your laptop. The phone serves both the web interface and the MJPEG feed, and the page offers
  the MCP configuration.

- **Camera** starts live view automatically. Tap the picture to focus, use the lock to hold
  focus and exposure, and choose Photo or Video before pressing the shutter. Captures go to
  Photos on the iPhone. Use the **Live** menu to pause the stream.
- Change ISO or shutter time to switch to manual exposure. Each **Auto** switch restores
  automatic adjustment for its section. Video format, shutter angle, stabilization and fine
  zoom are under **Advanced settings**. Some lens changes require stopping a recording first.
- **Connect** shows active connections and how to add another device.
- **MCP setup** provides the server URL and Claude Code command. Keep the link and the MCP
  configuration private. Both grant control of the camera.

When no camera is connected, **Demo mode** uses a sample photo. Camera adjustments and captures
are simulated.

## Add-ons

Gear the camera can control (gimbals, lights, microphones) is an **add-on**: a connector
compiled into the app, off by default and switched on under **Connect → Add-ons**. Off, the
app never asks for Bluetooth for it, and nothing in the app, the browser or MCP mentions it.
This build ships with none; how to add one is in [`ios/README.md`](ios/README.md#device-layer-packagescameramcpkit).

## Publish a demo

Run `python3 tools/export_demo.py` and upload the extracted contents of `dist/cameramcp-demo.zip`
to a static web host. The archive includes the sample scene; it omits pairing keys and the hub
server. The demo opens the private link from the iPhone's Connect screen directly in the browser
when you choose to connect. For live operation, rebuild the iPhone app with the updated `web/`
folder.

## Browser smoke test

With Chrome and Node.js installed, run the following from the project root. The test uses a
simulated hub and sends no commands to hardware.

```sh
test_dir=$(mktemp -d)
npm install --prefix "$test_dir" playwright-core
NODE_PATH="$test_dir/node_modules" node --test tools/test_web.cjs
```

## Layout

| path | what |
|------|------|
| `ios/` | iPhone and Watch apps, hub, MCP and device layer (`ios/Packages/CameraMCPKit`) |
| [CameraKit](https://github.com/utkinnyc/CameraKit) | Swift package for camera capture and monitoring. Xcode resolves the pinned revision when building the iPhone app. |
| `web/` | the browser studio, served by the phone's hub and the relay |
| `signal/` | the Go signalling service and relay (WebRTC pairing, remote MCP) |
| `tools/` | boundary check, browser smoke test, relay test, on-phone checks, camera-format dumps |
| `camera-formats/` | every tested phone's camera formats |
| `docs/` | design notes and App Store text |

## Tests

| What | Command (from the repo root) | Needs |
|------|------------------------------|-------|
| Device layer (Swift package) | `cd ios/Packages/CameraMCPKit && swift test` | Mac |
| App unit tests | `cd ios && xcodebuild -project FlowLab.xcodeproj -scheme FlowLab -destination 'platform=iOS Simulator,name=iPhone 17 Pro' test` | Simulator |
| Relay end to end | `tools/relay_test.sh "iPhone 17 Pro"` | Go, Simulator |
| Relay and signalling | `cd signal && go test ./...` | Go |
| Layer boundaries | `sh tools/check_boundaries.sh` | — |
| Browser smoke test | see above | Chrome, Node |
| On a real iPhone | `python3 tools/device_check.py` | the phone |
