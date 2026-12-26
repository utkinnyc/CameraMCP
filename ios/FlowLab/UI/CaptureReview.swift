import CameraKit
import DeviceContracts
import SwiftUI

struct LastCaptureTile: View {
    @Environment(CameraController.self) private var camera
    var body: some View {
        ZStack {
            if let image = camera.captureThumbnail {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "photo.on.rectangle").font(.title3)
            }
        }
        .frame(width: 54, height: 54)
        .background(.white.opacity(0.09))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.15)))
    }
}

struct CaptureReview: View {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(CameraController.self) private var camera
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            if let capture = camera.lastCapture {
                ScrollView {
                    let wide = verticalSizeClass == .compact
                    let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 20)) : AnyLayout(VStackLayout(spacing: 12))
                    layout {
                        if let image = camera.captureThumbnail {
                            Image(uiImage: image).resizable().scaledToFit()
                                .frame(maxHeight: wide ? 240 : capture.videoSeconds == nil ? 510 : 340)
                                .clipShape(RoundedRectangle(cornerRadius: 16))
                                .frame(maxWidth: .infinity)
                        }
                        VStack(alignment: .leading, spacing: 12) {
                            Text(capture.message).font(.title3.bold())
                            Text(capture.at.formatted()).foregroundStyle(.secondary)
                            if let duration = capture.videoSeconds, let last = camera.takes.log.last {
                                Text(last.slate.heading).bold()
                                Text(String(format: "%.1f s · %@", duration, last.videoFormat ?? "Video"))
                                if !last.slate.notes.isEmpty { Text(last.slate.notes) }
                                if last.audioClipped == true { Text("Audio clipped during this take.").foregroundStyle(Theme.warn) }
                                if let issue = last.endedEarly ?? camera.takes.lastSidecarError { Text(issue).foregroundStyle(Theme.warn) }
                                ForEach(last.markers.indices, id: \.self) { i in
                                    let mark = last.markers[i]
                                    HStack {
                                        Label(mark.label, systemImage: "flag.fill")
                                        Spacer()
                                        Text(String(format: "%.2f s", mark.seconds)).monospacedDigit()
                                    }
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel(mark.label)
                                    .accessibilityValue(String(format: "%.2f seconds", mark.seconds))
                                    .accessibilityIdentifier("marker-\(i)")
                                }
                                Text("First frame shown. Play saved videos in Photos.").font(.footnote).foregroundStyle(.secondary)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.padding()
                }
                .navigationTitle("Last capture").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { dismiss() } }
            } else {
                ContentUnavailableView("No captures yet", systemImage: "photo.on.rectangle",
                                       description: Text("Your most recent shot from this session will appear here."))
                    .toolbar { Button("Done") { dismiss() } }
            }
        }
    }
}

struct SlateEditor: View {
    @Environment(CameraController.self) private var camera
    @Environment(\.dismiss) private var dismiss
    @State var slate: TakeSlate
    @State private var issue: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $slate.title)
                    TextField("Scene", text: $slate.scene)
                    Stepper("Take \(slate.take)", value: $slate.take, in: 1...9999)
                    TextField("Notes", text: $slate.notes, axis: .vertical).lineLimit(2...6)
                } footer: { Text("The take number advances after each video. Tap Mark while recording to save a timestamp.") }
                if let issue { Text(issue).foregroundStyle(Theme.warn) }
            }
            .navigationTitle("Slate").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do {
                            try camera.takes.setSlate(title: slate.title, scene: slate.scene, take: slate.take, notes: slate.notes)
                            dismiss()
                        } catch { issue = error.localizedDescription }
                    }
                }
            }
        }
    }
}

/// Preset changes made here should never be attributed to a remote client.
private final class PresetCaller: DeviceCaller {
    let id = "phone.preset"
    let label = OpticsOwner.phone
    let origin = CallerOrigin.person
    var att: Double?
    func countCommand(_ what: String, at t: Double) {}
}

struct CameraPresets: View {
    @Environment(AppModel.self) private var model
    @Environment(CameraController.self) private var camera
    @Environment(\.dismiss) private var dismiss
    @State private var presets = CameraPresetStore.standard.all()
    @State private var name = ""
    @State private var deleting: String?
    @State private var message: String?
    @State private var applying = false
    private let store = CameraPresetStore.standard
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Preset name", text: $name)
                    Button("Save current settings") { save() }
                        .disabled(trimmed.isEmpty || trimmed.count > 60)
                } footer: {
                    Text("Saves mode, camera, lens, video resolution and frame rate, stabilization, exposure, white balance and audio.")
                }
                if let message { Text(message).font(.footnote).foregroundStyle(Theme.warn) }
                Section("Saved presets") {
                    ForEach(presets, id: \.name) { preset in
                        HStack {
                            Button(preset.name) { apply(preset) }.frame(maxWidth: .infinity, alignment: .leading)
                            Button(role: .destructive) { deleting = preset.name } label: {
                                Image(systemName: "trash").frame(width: 44, height: 44)
                            }.accessibilityLabel("Delete \(preset.name)")
                        }.buttonStyle(.borderless)
                    }
                    if presets.isEmpty { Text("No saved presets").foregroundStyle(.secondary) }
                }
            }
            .disabled(applying)
            .overlay { if applying { ProgressView("Applying preset…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)) } }
            .interactiveDismissDisabled(applying)
            .navigationTitle("Presets").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() }.disabled(applying) }
            .confirmationDialog("Delete this preset?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let deleting { store.delete(deleting); presets = store.all() }
                }
            }
        }
    }

    private func save() {
        guard let device = model.devices.device("camera") else { return }
        guard store.named(trimmed) == nil else { message = "That name is in use. Choose another name."; return }
        do {
            try store.save(CameraPreset(name: trimmed, created: Date(), calls: PresetTable.capture(device.stateJSON())))
            presets = store.all()
            message = nil
            name = ""
        } catch { message = error.localizedDescription }
    }

    private func apply(_ preset: CameraPreset) {
        guard let device = model.devices.device("camera") else { return }
        applying = true
        Task {
            let report = await PresetRunner.apply(preset, to: device, caller: PresetCaller())
            applying = false
            if !report.failed.isEmpty || !report.skipped.isEmpty {
                var lines = Array(report.failed.values)
                if !report.skipped.isEmpty { lines.append("Stop recording to apply the remaining settings.") }
                message = lines.joined(separator: "\n")
            } else {
                dismiss()
                camera.flashToast("Applied \(preset.name)")
            }
        }
    }
}
