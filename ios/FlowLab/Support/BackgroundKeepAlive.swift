import CameraKit
import AVFoundation

/// iOS suspends an app a few seconds after it leaves the screen, which would close the
/// socket to the hub. Playing silence under the `audio` background mode keeps the process
/// alive so the phone stays on the hub's map and keeps receiving gimbal events.
///
/// Fine for a personal / TestFlight-internal build; App Store review would reject it.
/// The audio session belongs to `CameraAudio` (the app's one audio owner): play-and-record,
/// mixing with others, so it coexists with the camera's microphone and never interrupts music
/// or calls. This player only asks that owner to apply its plan.
@MainActor
final class BackgroundKeepAlive {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var running = false
    private var configObserver: NSObjectProtocol?

    static func configureAudioSession() {
        CameraAudio.shared.applySession()
    }

    func start() {
        guard !running else { return }
        Self.configureAudioSession()
        let format = engine.outputNode.inputFormat(forBus: 0)
        guard format.sampleRate > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate)) else { return }
        buffer.frameLength = buffer.frameCapacity // zero-filled = silence
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0
        do {
            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            player.play()
            running = true
        } catch {
            engine.detach(player)
            running = false
        }
        watchConfigurationChanges()
    }

    func stop() {
        guard running else { return }
        player.stop()
        engine.stop()
        engine.detach(player)
        running = false
    }

    var isRunning: Bool { running }

    /// A new audio route or session plan (a microphone choice, AirPods) stops the engine;
    /// start it again on the new output so the app stays alive.
    private func watchConfigurationChanges() {
        guard configObserver == nil else { return }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.running else { return }
                self.stop()
                self.start()
            }
        }
    }
}
