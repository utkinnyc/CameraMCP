import CameraKit
import AVFoundation
import SwiftUI

extension CameraController {
    var formatTitle: String {
        if mode == .photo {
            let size = photoSize.map { " · \($0.megapixelsLabel) MP" } ?? ""
            return photoRequest.format.label + size
        }
        let color = activeFormat?.colorSpace.color ?? videoRequest.color
        return "\(videoFormat.rawValue) · \(color.rawValue.uppercased())"
    }

    var mbPerMinute: Double? {
        let codec = isRecording ? recordingCodec ?? videoRequest.codec : videoRequest.codec
        if let info = activeFormat?.info, let bytes = RecordingBudget.bytesPerSecond(codec, width: info.width, height: info.height, fps: Int(videoFormat.fps)) {
            return bytes * 60 / 1_000_000
        }
        return VideoBitrateTable.megabytesPerMinute("\(videoFormat.rawValue) \(codec.label)")
    }
}

struct CapacityLabel: View {
    @Environment(CameraController.self) private var camera
    var body: some View {
        TimelineView(.periodic(from: .now, by: 10)) { _ in
            if let bytes = CameraStorage.shared.freeBytes() {
                if camera.mode == .video, let rate = camera.mbPerMinute {
                    let minutes = Int(RecordingBudget.minutesLeft(freeBytes: bytes, megabytesPerMinute: rate))
                    Label("\(minutes)m", systemImage: "internaldrive")
                        .foregroundStyle(minutes < 5 ? Theme.warn : .white.opacity(0.8))
                        .accessibilityLabel("About \(minutes) minutes left")
                } else {
                    Label(String(format: "%.1f GB", Double(bytes) / 1e9), systemImage: "internaldrive")
                }
            }
        }.labelStyle(.titleAndIcon).lineLimit(1).fixedSize()
    }
}

struct AudioBars: View {
    @Environment(CameraController.self) private var camera
    @State private var levels: [Float] = []
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: levels.isEmpty ? "mic.slash" : "mic.fill")
                .foregroundStyle(camera.audio.clippedThisTake ? Theme.danger : .white)
            VStack(spacing: 3) {
                ForEach(levels.indices, id: \.self) { index in
                    HStack(spacing: 2) {
                        ForEach(0..<12, id: \.self) { n in
                            let color = n > 10 ? Theme.danger : n > 8 ? Theme.hot : Theme.ok
                            Capsule().fill(levels[index] >= Float(n * 5 - 60) ? color : Color.white.opacity(0.2))
                                .frame(width: 3, height: 5)
                        }
                    }
                }
            }
        }
        .task(id: camera.previewReady) {
            guard camera.previewReady else { levels = []; return }
            while !Task.isCancelled {
                levels = camera.audio.displayLevels()
                try? await Task.sleep(for: .milliseconds(125))
            }
        }
    }
}

struct CaptureSettings: View {
    let audioFirst: Bool
    @Environment(CameraController.self) private var camera
    @Environment(\.dismiss) private var dismiss
    @State private var notice: String?
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                if audioFirst && camera.mode == .video { audio }
                Section {
                    HStack {
                        Text(camera.formatTitle).bold()
                        Spacer()
                        CapacityLabel()
                    }
                    if camera.mode == .video, let rate = camera.mbPerMinute {
                        Text(String(format: "About %.0f MB per minute", rate)).font(.footnote).foregroundStyle(.secondary)
                    }
                    if camera.isRecording {
                        Label("Stop recording to change the format or microphone.", systemImage: "lock.fill").font(.footnote)
                    }
                    if let note = notice ?? formatNote { Text(note).font(.footnote).foregroundStyle(Theme.warn) }
                }
                if camera.mode == .video {
                    video.disabled(camera.isRecording)
                    if !audioFirst { audio }
                } else { photo.disabled(camera.isRecording) }
            }
            .navigationTitle(camera.mode == .video ? "Video & audio" : "Photo format")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .alert("Setting unavailable", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK") { failure = nil }
            } message: { Text(failure ?? "") }
        }
    }

    private func change(_ action: () throws -> [String]) {
        do {
            let notes = try action()
            notice = notes.isEmpty ? nil : notes.joined(separator: "\n")
        } catch { failure = error.localizedDescription }
    }

    private func videoBinding<T>(_ key: WritableKeyPath<VideoRequest, T>) -> Binding<T> {
        Binding(get: { camera.videoRequest[keyPath: key] }, set: { value in
            var r = camera.videoRequest
            r[keyPath: key] = value
            change { try camera.setVideoRequest(r) }
        })
    }

    private var video: some View {
        Section("Recording") {
            Picker("Resolution & frame rate", selection: Binding(get: { camera.videoFormat }, set: { format in
                var request = camera.videoRequest
                request.resolution = format.resolution
                request.fps = Int(format.fps)
                change { try camera.setVideoRequest(request) }
            })) {
                ForEach(formats) { Text("\($0.rawValue) fps").tag($0) }
            }.accessibilityIdentifier("video.format")
            Picker("Aspect ratio", selection: videoBinding(\.aspect)) {
                ForEach(VideoAspect.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.accessibilityIdentifier("video.aspect")
            Picker("Color", selection: videoBinding(\.color)) {
                ForEach(VideoColor.allCases, id: \.self) { Text($0.label).tag($0) }
            }.accessibilityIdentifier("video.color")
            Picker("Codec", selection: videoBinding(\.codec)) {
                ForEach(VideoCodec.allCases, id: \.self) { Text($0.label).tag($0) }
            }.accessibilityIdentifier("video.codec")
            Picker("Stabilization", selection: Binding(get: { camera.stabilizationMode }, set: { mode in
                change { try camera.setStabilization(mode) }
            })) {
                ForEach(StabilizationMode.allCases.filter { $0 == .off || $0 == camera.stabilizationMode || camera.videoStabilizationModes?.contains($0) == true }, id: \.self) {
                    Text($0.rawValue.replacingOccurrences(of: "_", with: " ").capitalized).tag($0)
                }
            }.accessibilityIdentifier("video.stabilization")
        }
    }

    private var formats: [CameraVideoFormat] {
        var choices = camera.supportedFormats
        for fps in FormatSolver.standardFPS {
            var request = camera.videoRequest
            request.resolution = .hd720
            request.fps = fps
            if camera.offers(request) {
                choices.append(request.shorthand)
            }
        }
        return choices.contains(camera.videoFormat) ? choices : [camera.videoFormat] + choices
    }

    // A request can carry over from a different lens. The header already
    // shows the actual size, and other edits must work on this camera.
    private var currentPhotoRequest: PhotoRequest {
        var request = camera.photoRequest
        if request.megapixels != camera.photoSize?.megapixelsLabel { request.megapixels = nil }
        return request
    }

    private var formatNote: String? {
        if camera.mode == .photo, camera.activeFormat?.forPhotos == true,
           currentPhotoRequest.megapixels != camera.photoRequest.megapixels { return nil }
        return camera.formatNote
    }

    private func photoBinding<T>(_ key: WritableKeyPath<PhotoRequest, T>) -> Binding<T> {
        Binding(get: { currentPhotoRequest[keyPath: key] }, set: { value in
            var r = currentPhotoRequest
            r[keyPath: key] = value
            change { try camera.setPhotoRequest(r) }
        })
    }

    private var photo: some View {
        Section("Photo") {
            Picker("File format", selection: photoBinding(\.format)) {
                ForEach(PhotoFileFormat.allCases, id: \.self) { Text($0.label).tag($0) }
            }.accessibilityIdentifier("photo.file")
            let sizes = camera.photoResolutions
            if sizes.count > 1 {
                HStack {
                    Text("Resolution")
                    Spacer()
                    ForEach(sizes, id: \.self) { mp in
                        let selected = camera.photoSize?.megapixelsLabel == mp
                        Button("\(mp) MP") {
                            change { try camera.setPhotoResolution(mp) }
                        }
                        .buttonStyle(ChipButtonStyle(selected: selected, tint: Theme.hot))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            } else if let size = camera.photoSize {
                LabeledContent("Resolution", value: "\(size.megapixelsLabel) MP")
            }
            Picker("Priority", selection: photoBinding(\.quality)) {
                ForEach(PhotoQuality.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
            }.accessibilityIdentifier("photo.priority")
            if camera.photoQualityInUse != camera.photoRequest.quality {
                Text("Using \(camera.photoQualityInUse.rawValue) for this format and exposure.").font(.footnote)
            }
        }
    }

    private var audio: some View {
        let mic = camera.audio
        return Section("Audio") {
            HStack { Text(mic.current?.name ?? "No microphone"); Spacer(); AudioBars() }
            Group {
                Picker("Input", selection: Binding(get: { mic.prefs.input.text }, set: { input in
                    change { try mic.setInput(input); return [] }
                })) {
                    Text("Automatic").tag("auto")
                    Text("Built-in").tag("built_in")
                    Text("Wired or USB").tag("wired")
                    Text("Bluetooth").tag("bluetooth")
                    ForEach(mic.inputs.filter { $0.kind != .builtIn || mic.prefs.input.uid == $0.uid }, id: \.uid) {
                        Text($0.name).tag($0.uid)
                    }
                }.accessibilityIdentifier("audio.input")
                Toggle("Stereo", isOn: Binding(get: { mic.prefs.stereo }, set: { on in
                    change { try mic.setStereo(on); return [] }
                }))
                if mic.prefs.input.wantsBluetooth && CameraAudio.highQualityBluetoothSupported {
                    Toggle("High-quality Bluetooth", isOn: Binding(get: { mic.prefs.bluetoothHighQuality }, set: { on in
                        change { try mic.setBluetoothHighQuality(on); return [] }
                    }))
                }
            }.disabled(camera.isRecording)
            if let gain = mic.gain {
                LabeledContent("Gain") {
                    Slider(value: Binding(get: { Double(gain) }, set: { v in
                        change { try mic.setGain(v); return [] }
                    }), in: 0...1).accessibilityLabel("Microphone gain")
                }
            }
            if let issue = mic.micProblem ?? mic.problem { Text(issue).foregroundStyle(Theme.warn).font(.footnote) }
        }
    }
}
