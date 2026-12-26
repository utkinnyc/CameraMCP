import CameraKit
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(CameraController.self) private var camera
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                Section {
                    Toggle("Live view for connected devices", isOn: Binding(get: { camera.liveViewEnabled },
                                                                            set: { camera.setLiveViewEnabled($0) }))
                        .disabled(camera.isRecording)
                    if camera.isRecording { Text("Stop recording to change live sharing.").font(.footnote) }
                    if let problem = camera.liveViewProblem { Text(problem).font(.footnote).foregroundStyle(Theme.warn) }
                } header: { Text("Connection") } footer: {
                    Text("Allows connected devices and agents to see the camera preview. Your on-screen monitoring tools stay private.")
                }
                Section {
                    Toggle("Stay connected in the background", isOn: $model.stayConnectedInBackground)
                } footer: {
                    Text("Keeps connections open using silent audio. The camera pauses when you leave CameraMCP.")
                }
                Section {
                    if let host = model.labHub {
                        NavigationLink {
                            ScrollView { ManualConnectionCard(hub: host).padding(16) }
                                .background(Theme.bg)
                                .navigationTitle("Manual connection")
                        } label: { Label("Manual connection", systemImage: "network") }
                    }
                    NavigationLink { AddOnsPage() } label: { Label("Add-ons", systemImage: "puzzlepiece.extension") }
                    NavigationLink {
                        Form { RulesSection() }.navigationTitle("Buttons & automations")
                    } label: { Label("Buttons & automations", systemImage: "bolt.horizontal.circle") }
                }
            }
            .scrollContentBackground(.hidden).background(Theme.bg)
            .navigationTitle("CameraMCP").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
