import CameraKit
import SwiftUI

/// Connection tasks for the iPhone. Saved permissions and live peers are separate.
struct LabDashboard: View {
    @Environment(AppModel.self) private var model
    @Environment(HubClient.self) private var hub
    @Environment(\.dismiss) private var dismiss
    @Environment(CameraController.self) private var camera
    @State private var showPairing = false
    @State private var showBrowser = false
    @State private var approvedInvite: BrowserInvite?

    var body: some View {
        NavigationStack {
            Form {
                let others = hub.peers.filter { $0.id != hub.myPeerId }
                if hub.link.isOnline && !others.isEmpty {
                    Section("Connected now") {
                        ForEach(others) { peer in
                            Label(peer.label, systemImage: glyph(peer))
                        }
                    }
                }
                if let host = model.labHub {
                    Section {
                        browserRow(host.browser)
                        NavigationLink {
                            ScrollView { AgentCard(hub: host).padding(16) }
                                .background(Theme.bg)
                                .navigationTitle("AI apps")
                        } label: {
                            ConnectionLabel("Connect an AI app", "Claude, ChatGPT and other MCP clients", "sparkles")
                        }
                    }
                    Section {
                        NavigationLink {
                            ScrollView { AccessCard(hub: host).padding(16) }
                                .background(Theme.bg)
                                .navigationTitle("Manage access")
                        } label: {
                            ConnectionLabel("Manage access", "Apps, paired browsers and tokens", "person.badge.key")
                        }
                        addOnsRow
                    }
                } else {
                    Section { hubCard.buttonStyle(.borderless) }
                    Section { addOnsRow }
                }
            }
            .scrollContentBackground(.hidden).background(Theme.bg)
            .navigationTitle("Connect")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .sheet(isPresented: $showBrowser, onDismiss: {
            model.cameraWanted = true
            if let approvedInvite {
                model.labHub?.browser.pair(approvedInvite)
                self.approvedInvite = nil
                dismiss()
            }
        }) {
            BrowserPairing { approvedInvite = $0 }.onAppear { model.cameraWanted = false }
        }
        .sheet(isPresented: $showPairing, onDismiss: { model.cameraWanted = true }) {
            PairingView(isOnboarding: false).onAppear { model.cameraWanted = false }
        }
    }

    @ViewBuilder private func browserRow(_ browser: BrowserLink) -> some View {
        if browser.connecting || browser.connected {
            Button(role: .destructive) { browser.disconnect() } label: {
                Label(browser.connected ? "Disconnect browser" : "Cancel browser pairing", systemImage: "display")
            }
        } else {
            Button { showBrowser = true } label: {
                ConnectionLabel("Pair browser", camera.isRecording ? "Stop recording to scan a code" : "Scan a QR code on your computer", "qrcode.viewfinder")
            }
            .disabled(camera.isRecording)
            if let message = browser.message {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var addOnsRow: some View {
        NavigationLink { AddOnsPage() } label: {
            ConnectionLabel("Add-ons", "Set up and connect accessories", "puzzlepiece.extension")
        }
    }

    private func glyph(_ p: Peer) -> String {
        switch p.kind {
        case "iPhone", "Android": "iphone"
        case "iPad": "ipad"
        case "Apple Watch": "applewatch"
        case "Claude", "Agent": "terminal"
        default: "laptopcomputer"
        }
    }

    // MARK: Hub

    private var hubCard: some View {
        Card(title: "Hub") {
            VStack(alignment: .leading, spacing: 8) {
                row("Address", hub.address?.display ?? "—")
                row("Mac", hub.hubHostname ?? "—")
                row("Round trip", hub.rtt.map { "\(Int($0)) ms" } ?? "—")
                if case .offline(let why) = hub.link { row("Status", why) }
                HStack {
                    Button("Reconnect") { hub.connect() }.buttonStyle(ChipButtonStyle())
                    Button("Pair again") { showPairing = true }.buttonStyle(ChipButtonStyle()).disabled(camera.isRecording)
                    Spacer()
                    Button("Leave", role: .destructive) { model.resetRole() }.buttonStyle(ChipButtonStyle())
                }
            }
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(k).foregroundStyle(Theme.muted)
            Spacer()
            Text(v).multilineTextAlignment(.trailing)
        }
        .font(.callout)
    }
}

private struct ConnectionLabel: View {
    let title: String
    let subtitle: String
    let icon: String

    init(_ title: String, _ subtitle: String, _ icon: String) {
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
    }

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.medium)).foregroundStyle(.primary)
                Text(subtitle).font(.footnote).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: icon).foregroundStyle(Theme.accent)
        }
        .foregroundStyle(Theme.text)
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
    }
}
