# CameraMCP on iPhone

**Architecture proposal · No runtime changes**

A photographer should be able to switch off remote access and still tap the shutter, pinch to zoom, or press the button on a connected gimbal. When a browser or MCP agent connects, it should be able to operate the same camera **and** any accessory the photographer has shared.

The key decision is to put the **device registry and button mappings in Device Manager**. They must work for the entire camera session, even when CameraHub has never started. Each device controller remains responsible for its own hardware.

[One phone](#one-phone) · [Controllers and adapters](#controllers-and-adapters) · [Connected clients](#connected-clients) · [Future rig](#future-rig) · [Refactor map](#refactor-map) · [First implementation](#first-implementation)

## One phone

![Three paths on one iPhone. Native controls go straight to Camera Engine. Gimbal events and authorized hub requests enter Device Manager, which selects the camera or an accessory controller.](iphone.svg)

*Blue routes stay on the phone. Green marks the direct camera path. Purple marks optional remote access. Dashed amber marks future examples. The arrows show calls at runtime.*

| Component | Owns | Lifetime |
| --- | --- | --- |
| **Camera Engine** | The capture session, exposure, lenses, focus, recording transitions, photo saves, frame access and actual camera state. Exposes typed Swift operations. | The app owns one engine. The camera screen controls when the session runs. |
| **Device Manager** | The local device directory, add-on lifecycle, device adapters, input mappings and lookup by device ID. Routes actions to the controller that owns the operation. | Available locally. Only enabled add-ons start their drivers. |
| **CameraHub** | MCP sessions and tools, browser command translation, access policy, argument validation, request tracking and distribution of results and state. | An embedded Swift library. Start remote services when needed. Stopping them leaves local hardware running. |

### How the app starts

1. **Create the local objects.** `AppModel` builds the engine and manager. Give the camera screen and the registered camera adapter the **same** controller instance. Register phone sensors and enabled accessories with the manager. The camera can be registered while its session is idle.
2. **Wire the local paths.** SwiftUI and the iPhone side of WatchBridge call typed camera methods. Accessory buttons use the manager's input mappings. Local gimbal controls call the gimbal controller. None of these paths needs a network listener, JSON serialization or a round trip through a peer.
3. **Enable connected control.** Construct the proposed `CameraHub(devices: manager)` with a narrow interface for listing devices, dispatching commands and observing changes. Connect the existing iOS HTTP, WebSocket and WebRTC adapters. The app can preserve its current startup preferences during migration.
4. **Stop sharing independently.** End remote sessions, subscriptions and remote motion ownership. Keep the camera, local button bindings and any local recording intact. App backgrounding and camera-session shutdown remain separate iOS decisions.

**Swift package boundary.** Use one local Swift package with a small `DeviceContracts` target and a `CameraHub` target that imports it. The app implements the directory interface and builds the device controllers. The engine can remain in the existing iOS target during extraction. Keep UIKit, AVFoundation, Bluetooth, Photos, Keychain access, transport listeners and approval prompts in iOS. The package receives an authenticated caller and knows only the device contracts. This keeps package dependencies pointing in one direction.

## Controllers and adapters

A **controller** decides whether a requested operation can run and reports the outcome. An **adapter** translates between the vocabulary of a vendor or client and the app's operations. A gimbal can send an input to the camera and receive a command to move. Those are independent capabilities.

![A physical shutter click travels through the vendor adapter and the local button mapping to the camera. In the other direction, an authorized connected client can command a specific gimbal or light.](adapters.svg)

### Trace a physical shutter press

**Today**, the gimbal driver decodes a button packet, broadcasts it through LabHub, and [HubClient forwards the label](../../../ios/FlowLab/Hub/HubClient.swift#L300) to [AppModel's switch](../../../ios/FlowLab/App/FlowLabApp.swift#L162). Even on the phone that owns the gimbal, the event travels through a local hub peer.

**Proposed**, the adapter emits a typed event containing the source device ID, event ID, control and gesture. Device Manager applies the binding once on the phone holding the Bluetooth connection. It then invokes the selected target. The hub may observe the outcome. A copy sent to observers must never trigger the binding a second time.

| Input | Default local binding to preserve | Owning controller |
| --- | --- | --- |
| Shutter, single click | Press shutter. Take a photo in photo mode or start/stop video in video mode. | Camera Engine |
| Wheel or touch ring | Zoom one step in the reported direction. | Camera Engine |
| Middle button, single click | Select the next lens. | Camera Engine |
| A supported spare button, future example | Set the selected light to 40% brightness. | Light controller |

Keep the existing **Gimbal buttons control the camera** setting. With it off, the handle must not trigger those camera actions. Preserve the difference between a physical shutter press and an explicit `takePhoto` request. A remote caller asking for a still should never accidentally toggle video recording.

### Add a different accessory

Each registered device supplies a stable instance ID, a kind, supported input events, named controls with parameter schemas, current availability and a way to observe state. Two lights can have the same capabilities and different IDs. A friendly name can change without breaking bindings.

| Example | What the adapter provides | What stays shared |
| --- | --- | --- |
| Gimbal | Decode existing button packets and translate pan, tilt, stop and recenter into gimbal commands. | Input mappings, motion ownership and client-facing control descriptions. |
| Another gimbal, such as DJI | Implement a separate adapter for the events and actions the specific model actually exposes. A button-only device can omit motion controls. | The same event types and camera operations. A new model needs no camera-specific switch. |
| Dimmable light | Introduce a lighting capability with on/off and brightness, then implement the model's driver and state reporting. | Device registration, permission checks, MCP tool generation, browser discovery and routing. |

DJI and lighting are design examples. Support depends on the model's available interface. A new capability needs a definition and validation rules. A second implementation of an existing capability can reuse them.

## Connected clients

**One local directory feeds every connected client.** Each client sees the devices and actions that are both available to it and permitted for that session. Device Manager owns the entries. CameraHub creates a filtered view for each caller and rechecks the requested action when it runs.

| Client | How it finds controls | How it acts |
| --- | --- | --- |
| MCP agent | Generate named tools from descriptors and preserve `list_controls`. | Keep `camera_take_photo`, `gimbal_recenter` and the generic `call_control`. Apply the same access policy to both named and generic calls. |
| Browser over WebSocket or paired WebRTC | Publish a filtered catalog and follow changes in enabled devices, availability and state. | Send the same device ID, control and arguments through either browser adapter. Keep the paired browser's narrower access unless the user explicitly shares more. |
| Rig director, future | Combine permitted catalogs from paired phones. | Select a phone and one of its devices. The destination phone checks permission and executes locally. |

**Concrete example.** An authorized agent or browser can address the camera for a photo, the gimbal for recentering, and a future light for 40% brightness. Those requests use different client formats but resolve to the same operations on the same controller instances. The manager must reject an unavailable target rather than silently picking another light or camera.

- **Commands and results.** Keep the caller, request ID, target, action and arguments together. Return the applied value or a specific error. A capture can succeed while the Photos save fails. Preserve both outcomes and return a resized copy of the actual shot when requested.
- **Continuous input.** Keep local sliders direct and use the latest joystick sample. Retain the gimbal driver's 400 ms timeout. Have the gimbal controller cancel an automated move when a person takes over. An explicit stop takes priority.
- **State and media.** Publish observed changes after local and remote actions. Send results to the caller and only permitted state to subscribers. Keep video on the existing preview and FrameTap paths. Logging, encoding and slow clients must stay out of local input handling.
- **Add-on changes.** Refresh browser discovery when an accessory is added or disabled. Refresh MCP discovery on the next listing or reconnect for clients that cache tools. Reject stale calls immediately. Keep experimental raw commands confined to explicitly permitted Lab operations.

## Future rig

**Design only.** The present refactor needs stable local device IDs and explicit targets. Pairing phones, electing or switching directors, synchronized capture and cross-phone routing are outside this implementation.

![A future director on iPhone A sends actions to local devices or paired phones B and C. Every phone owns its own devices and recordings.](rig.svg)

A rig groups devices owned by one or more phones. In this example, A is both director and wide camera. B hosts a camera and key light. C hosts a camera and microphone. A client could request a change to B's key light and then capture on A and C.

- **Addressing.** The director resolves a role such as “key light” to a stable pair of phone ID and device ID. An existing local ID like `camera` can remain unchanged.
- **Group shutter.** The originating phone applies its binding once. The director creates one capture request per selected camera with a shared take ID and distinct target IDs. Owners suppress duplicate deliveries. Report per-camera success, failure or unknown status. Avoid automatically retrying an unconfirmed shutter press.
- **Loss of connectivity.** Phones continue local capture and saving. The director marks disconnected targets unavailable and reconciles the take when they return. Previews are optional. A shared target time alone cannot guarantee frame-accurate synchronization.

## Refactor map

The current devices already describe controls and the MCP endpoint already generates tools. Preserve those investments. The largest change is removing the requirement for hardware objects to hold a live `LabHub` reference.

| Existing code | Reuse and proposed change |
| --- | --- |
| [FlowLabApp.swift](../../../ios/FlowLab/App/FlowLabApp.swift#L130) and [AddOns.swift](../../../ios/FlowLab/App/AddOns.swift) | Keep AppModel as the place that creates and connects objects. Move registration outside `startHosting()`. Move button bindings to Device Manager. Keep add-on preferences in the app. |
| [CameraController.swift](https://github.com/utkinnyc/CameraKit/blob/main/Sources/CameraKit/CameraController.swift), [CaptureDelegates.swift](https://github.com/utkinnyc/CameraKit/blob/main/Sources/CameraKit/CaptureDelegates.swift) and [FrameTap.swift](https://github.com/utkinnyc/CameraKit/blob/main/Sources/CameraKit/FrameTap.swift) | Form Camera Engine around the existing implementation. Keep lens selection, clamping, focus conversion and frame processing. Centralize recording restrictions and return typed capture and save outcomes. |
| [CameraDevice.swift](../../../ios/FlowLab/Devices/CameraDevice.swift#L244) | Keep the control descriptions and result formatting in a thin adapter. Call the same engine methods as native input. Replace the [timed shutter success message](../../../ios/FlowLab/Devices/CameraDevice.swift#L365) with the actual capture result. Publish state without calling LabHub directly. |
| [HubTypes.swift](../../../ios/FlowLab/Hub/Engine/HubTypes.swift#L98) | Start DeviceContracts with `HubDevice`, `ControlSpec` and `ParamSpec`. Separate typed actions, events, results and caller identity from transport-specific `HubPeer` and JSON dictionaries. |
| [LabHub.swift](../../../ios/FlowLab/Hub/Engine/LabHub.swift#L91) | Move registry, driver lifecycle and ordered add-on switching to Device Manager. Keep sessions, remote access and dispatch in CameraHub. Replace driver-to-hub callbacks with narrow event and state subscriptions. |
| The gimbal driver, link and protocol | Keep the tested packet parser, Bluetooth transport and simulator. Put vendor commands behind a vendor adapter. Separate motion ownership and the joystick timeout from logging and peer accounting. |
| [PhoneSensorsDevice.swift](../../../ios/FlowLab/Devices/PhoneSensorsDevice.swift#L187) and [FloorProbe.swift](../../../ios/FlowLab/Devices/FloorProbe.swift) | Keep sensing local. Extract height measurement into a small local operation that coordinates the camera, LiDAR and optional gimbal. Reserve the camera before yielding, respect recording and restore only resources still owned by the operation. |
| [CameraScreen.swift](../../../ios/FlowLab/UI/CameraScreen.swift#L99), [ProControls.swift](../../../ios/FlowLab/UI/ProControls.swift#L16), [GimbalPanel.swift](../../../ios/FlowLab/UI/GimbalPanel.swift#L11) and [WatchBridge.swift](../../../ios/FlowLab/Watch/WatchBridge.swift#L299) | Preserve native gestures and direct camera calls. Route local gimbal controls through its controller even when the hub is off. Move duplicate hardware decisions out of the Watch bridge. |
| [MCPEndpoint.swift](../../../ios/FlowLab/Hub/Engine/MCPEndpoint.swift#L181) and [LabHub dispatch](../../../ios/FlowLab/Hub/Engine/LabHub.swift#L308) | Reuse tool generation, session handling and image responses. Resolve named tools and generic calls through the same permitted catalog. Translate legacy `cmd`, `joy` and `remote` messages at the boundary while clients migrate. |
| [BrowserLink.swift](../../../ios/FlowLab/Peer/BrowserLink.swift#L60), [web/devices.js](../../../web/devices.js#L82) and [web/studio.js](../../../web/studio.js#L86) | WebRTC currently advertises only the camera and permits selected gimbal messages. Reuse the browser's generic device calls and pass a session-specific device catalog through both transports. Keep preview handling separate. |
| [HubServer.swift](../../../ios/FlowLab/Hub/Engine/HubServer.swift#L155), [HubOAuth.swift](../../../ios/FlowLab/Hub/Engine/HubOAuth.swift), [HubClient.swift](../../../ios/FlowLab/Hub/HubClient.swift#L242) and [RelayLink.swift](../../../ios/FlowLab/Hub/Relay/RelayLink.swift) | Retain iOS listeners, pairing, approval and relay connections. Supply verified caller context to CameraHub. Keep the existing Mac client path compatible. Local accessory events no longer depend on the in-process hub peer. |

## First implementation

| Step | Change | Evidence that it works |
| --- | --- | --- |
| 1 · Camera Engine | Unify the typed shutter, photo and recording operations first. | A native press and an MCP request use the same capture implementation. Simulate capture failure and Photos denial separately. Verify shutter latency and pinch responsiveness against the current app. |
| 2 · Device Manager | Extract local registration and Flow input mapping. | With CameraHub never started, one simulated handle click produces one capture. Disabling the binding produces zero. The dial and middle button retain their existing behavior. |
| 3 · CameraHub | Connect the existing MCP and browser adapters to the local directory. | The same registered camera and gimbal respond through authorized MCP and browser sessions. A test-only light proves discovery, targeting and removal without adding a vendor branch. |
| 4 · Independence | Exercise startup, shutdown and concurrent control. | Stopping remote access leaves the local controller instances alive. Manual motion preempts automation. An active recording prevents height measurement from taking over. |

Reuse the existing [add-on tests](../../../ios/FlowLabTests/AddOnTests.swift), [photo copy tests](../../../ios/FlowLabTests/PhotoCopyTests.swift), [simulated gimbal](../../../ios/Packages/CameraMCPKit/Sources/DeviceContracts/Accessory.swift) and [browser checks](../../../tools/test_web.cjs). These are proposed verification steps. No production modules, new drivers, rig code or interface changes are included in this document.
