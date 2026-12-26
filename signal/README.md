# CameraMCP WebRTC

## Try it on a Mac

1. Put the Mac and iPhone on the same trusted Wi-Fi. In CameraMCP, choose **Use this iPhone as the hub**. Keep Live view enabled.
2. On Apple silicon, run **Start CameraMCP.command** inside the extracted **CameraMCP-Mac** folder. Allow local network access if prompted. Leave Terminal open.
3. Open [CameraMCP on this Mac](http://127.0.0.1:8787) in Chrome and select **Connect iPhone**. Use the loopback address in the browser so it can use Web Crypto.
4. On the iPhone tap **Hub → Pair browser**, scan the code and approve. Keep the app on the camera screen. Only approve a code from a browser you control. Each invitation lasts two minutes.
5. Disconnect from the camera screen or the browser's **Live** menu. Control-C in Terminal stops the pairing service. An established direct connection can outlive the service.

The Mac launcher listens on all interfaces on port 8787. If a VPN or multiple adapters cause it to advertise the wrong IP, set the environment variable `FLOWLAB_IP` to the Mac's private Wi-Fi IPv4 address before launching. Guest networks that isolate clients can block pairing. The iPhone Hub link remains available over Wi-Fi or Tailscale.

## How it works

- One Go process serves selected studio assets and a WebSocket at `/signal`. It holds pending offers in memory for up to two minutes, with 256 simultaneous signaling sockets and a 64 KiB message limit. It needs no user database or media storage.
- The browser generates a fresh 256-bit key. The QR contains that key and the signaling host. The phone accepts the configured production domain or a private IPv4 LAN host. The broker receives a SHA-256 room ID and AES-GCM encrypted session descriptions. The first phone request consumes the offer. The signaling connections close after the answer.
- WebRTC carries a video-only preview and an ordered control channel. H.264 is preferred. Preview resolution depends on the iPhone camera output and network, capped at 1080p and 30 fps. Photos and recordings stay on the iPhone. Use Manage access to revoke a paired browser.
- The paired browser can change camera settings, capture, record, steer, recenter and rotate the gimbal. The private Hub link still provides MCP and MJPEG.
- The public configuration uses Google STUN at `stun.l.google.com:19302` for address discovery. Local mode uses host candidates only. Neither mode has TURN. If a firewall or NAT prevents a direct connection, try the same Wi-Fi or use the private Hub link. A fresh code is required to reconnect.

## Build and test

From the repository root with Go 1.26 or newer installed, run the following.

```sh
(cd signal && go test -race ./... && go vet ./...)
tools/package_peer.sh
tools/package_peer.sh linux-amd64
tools/package_peer.sh linux-arm64
```

The packages are written to `dist/`. To run from source, use `cd signal` and `go run . -lan-ip <private IPv4 of Mac>`.

The integration test requires a Mac, Xcode, Chrome, Go and Node.js. It decodes a real QR in Swift and uses the app's WebRTC transport and generated video frames. It replaces the iOS camera and gimbal with fixtures, stops signaling and verifies continuing H.264 playback, command delivery, pause, resume and disconnect. It binds only to loopback.

```sh
export RTC_TMP="$(mktemp -d)"
npm install --prefix "$RTC_TMP" playwright-core
export NODE_PATH="$RTC_TMP/node_modules"
xcodebuild -resolvePackageDependencies -project ios/FlowLab.xcodeproj -scheme FlowLab -derivedDataPath "$RTC_TMP/build"
tools/rtc/build_fixture.sh
node --test tools/rtc/direct.test.cjs tools/test_web.cjs
```

## Claude from anywhere (MCP relay)

With `-relay-addr` the same process relays agents' MCP connections to phones, end-to-end encrypted. In the app: **Hub → Claude from anywhere**.

```
Claude ──TLS to <id>.cameramcp.example.invalid (443)──▶ relay ──WebSocket opened by the phone──▶ iPhone
                                                     reads only the name
```

- Each phone has a secret in its keychain; its name `<id>` is a hash of that secret, so the relay stores nothing. The phone keeps a WebSocket open to `/relay` while CameraMCP is open.
- The phone makes its own P-256 key and sends the relay a certificate request for exactly `<id>.cameramcp.example.invalid`. The relay completes Let's Encrypt's DNS challenge on Cloudflare and returns the certificate. The private key never leaves the phone.
- An agent's TLS connection is matched by the server name in its hello, then copied byte for byte to a WebSocket the phone opens for it (`/relay/stream`). TLS ends on the phone, and the hub checks the client’s credentials on the phone.
- What the relay can see: which phone names are online, when connections happen and their size, and the agent's IP. It can't see commands, snapshots or credentials sent inside TLS.
- Limits: 40 new certificates a week in total (Let's Encrypt allows 50 per domain, shared with the domain's other sites), 3 per phone, 16 open connections per phone. Certificates renew within 30 days of expiry.
- Caveat: whoever runs the relay or controls the domain's DNS could obtain a second certificate for a phone's name. Every certificate is published in public Certificate Transparency logs, so that would be visible.

End-to-end test (Go relay with a private CA, the app's relay code in the Simulator): `tools/relay_test.sh`.

### Self-hosting

The sample hostname `cameramcp.example.invalid` is intentionally offline. Local pairing works without a public service.

1. Choose a domain you control. In your own deployment copy, replace `example.invalid` with your DNS zone across the app, browser, Go server and deployment templates. Rebuild the app and site together. The phone only accepts the configured public host or a local network address.
2. For browser pairing, install the Linux package in `/opt/flowlab` and use the example [service](deploy/flowlab.service) and [reverse proxy](deploy/Caddyfile). Keep the HTTP backend on loopback. Verify the local health endpoint at `http://127.0.0.1:18787/healthz`.
3. For the optional relay, use an address separate from the reverse proxy’s HTTPS listener. Point the wildcard DNS record under the pairing hostname at that relay address. Use DNS-only routing so TLS reaches the phone.
4. Set `RELAY_ADDR` to the listener address and port and `CLOUDFLARE_API_TOKEN` to a DNS edit token scoped to your zone. Keep both in a root-owned file at `/etc/cameramcp/relay.env` with mode `0600`, outside the source tree. Restart the service after changes. Leave the file absent for pairing only.
5. Check local pairing before enabling remote access. Only run the opt-in production and staging tests on a deployment you control.
