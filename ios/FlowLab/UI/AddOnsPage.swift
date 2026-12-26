import DeviceContracts
import SwiftUI

/// Gear the camera can control: one row per connector in the catalog, each off by default.
struct AddOnsPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Connected apps and browsers can control accessories you enable here.")
                    .font(.callout).foregroundStyle(Theme.muted)

                // One row per connector this build ships with (App/Connectors.swift).
                ForEach(model.addOnCatalog, id: \.id) { addOn in
                    let locked = model.isAddOnLocked(addOn.id)
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(isOn: Binding(get: { model.isAddOnOn(addOn.id) }, set: { model.setAddOn(addOn.id, $0) })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(addOn.name.cameraDisplayText).font(.headline).foregroundStyle(Theme.text)
                                if addOn.kind == "gimbal" {
                                    Text("Experimental").font(.caption).foregroundStyle(Theme.muted)
                                } else {
                                    Text(addOn.summary).font(.caption).foregroundStyle(Theme.muted)
                                }
                            }
                        }
                        .tint(Theme.accent)
                        .disabled(locked)
                        .frame(minHeight: 44)
                        if locked {
                            Text("Managed by CameraMCP on your Mac. Leave the Mac to turn this off.")
                                .font(.footnote).foregroundStyle(Theme.muted)
                        }
                        if addOn.kind == "gimbal" && model.isAddOnOn(addOn.id) {
                            GimbalConnection()
                        } else if addOn.needsBluetooth {
                            Text("Uses Bluetooth when you connect.").font(.footnote).foregroundStyle(Theme.muted)
                        }
                    }
                    .padding(14)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radius))
                    .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.line, lineWidth: 1))
                }
            }
            .padding(16)
        }
        .background(Theme.bg)
        .navigationTitle("Add-ons")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct GimbalConnection: View {
    @Environment(HubClient.self) private var hub

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !hub.gimbalReachable {
                Text("Waiting for your Mac.").font(.footnote).foregroundStyle(Theme.muted)
            } else if hub.gimbal.isConnected {
                GimbalPill()
            } else if !hub.gimbal.msg.isEmpty {
                Text(hub.gimbal.msg.cameraDisplayText).font(.callout).foregroundStyle(Theme.muted)
            } else {
                Text("Tap Connect gimbal to search nearby using Bluetooth.")
                    .font(.footnote).foregroundStyle(Theme.muted)
            }
            HStack(spacing: 8) {
                if hub.gimbal.isConnected {
                    Button("Disconnect") { hub.disconnectGimbal() }.buttonStyle(ChipButtonStyle())
                } else if hub.gimbal.isBusy {
                    Button("Stop looking") { hub.disconnectGimbal() }.buttonStyle(ChipButtonStyle())
                } else {
                    Button("Connect gimbal") { hub.connectGimbal() }
                        .buttonStyle(ChipButtonStyle(selected: true))
                        .disabled(!hub.gimbalReachable)
                }
                Spacer()
            }
            if hub.gimbal.isConnected {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 8)], spacing: 8) {
                    quick("Recenter", "scope", "back_center")
                    quick("Rotate", "rectangle.portrait.rotate", "toggle_vh")
                        .accessibilityLabel("Rotate, portrait or landscape")
                    quick("Flip 180°", "arrow.uturn.left.circle", "flip_180")
                    // Same red and white ink as STOP in the gimbal panel.
                    Button { hub.stopAll() } label: {
                        Label("STOP", systemImage: "stop.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(ChipButtonStyle(selected: true, tint: Theme.dangerDeep, ink: .white))
                    .accessibilityLabel("Stop the gimbal")
                }
            }
        }
    }

    private func quick(_ title: String, _ icon: String, _ cmd: String) -> some View {
        Button { hub.command(cmd) } label: { Label(title, systemImage: icon).frame(maxWidth: .infinity) }
            .buttonStyle(ChipButtonStyle())
    }
}
