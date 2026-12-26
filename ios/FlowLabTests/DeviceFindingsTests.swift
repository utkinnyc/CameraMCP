@testable import CameraKit
import CameraHub
import AVFoundation
import XCTest
@testable import FlowLab
import DeviceContracts

/// Regression tests for bugs found by testing on a real iPhone 17 Pro (iOS 27.2.1), 2026-12-13.
/// Each test names the finding. Hardware-only behaviour (does the file really have two audio
/// channels, which photo size does iOS deliver) is re-checked on the phone by
/// `tools/device_check.py`; these tests pin the app logic behind each fix.
@MainActor
final class DeviceFindingsTests: XCTestCase {

    // MARK: "changed" answers listed unchanged nested objects on every call

    /// Finding: format_detail, slate, timecode… appeared in every call's "changed" block because
    /// JSON keys weren't sorted and the diff compares JSON text.
    func testJSONTextIsStableForNestedObjects() {
        let a: [String: Any] = ["v": ["b": 1, "a": ["y": true, "x": "s"], "c": [1, 2]]]
        let b: [String: Any] = ["v": ["c": [1, 2], "a": ["x": "s", "y": true], "b": 1]]
        XCTAssertEqual(JSONText.encode(a), JSONText.encode(b))
        for _ in 0..<50 {   // dictionary order varies between runs of the same content
            let shuffled = Dictionary(uniqueKeysWithValues: (0..<12).shuffled().map { ("k\($0)", ["n": $0, "m": "\($0)"]) })
            let sorted = Dictionary(uniqueKeysWithValues: (0..<12).map { ("k\($0)", ["m": "\($0)", "n": $0]) })
            XCTAssertEqual(JSONText.encode(shuffled), JSONText.encode(sorted))
        }
    }

    // MARK: Apple Log was always refused

    private let logHEVC = VideoRequest(resolution: .uhd, fps: 30, color: .log, codec: .hevc)
    private let allProRes: Set<VideoCodec> = [.proRes422HQ, .proRes422, .proRes422LT, .proRes422Proxy]

    /// Finding: with Log active the movie output offers only ProRes, so "4K 30 Log" (HEVC) failed.
    func testLogSwitchesToTheBestProResOffered() throws {
        let swap = try XCTUnwrap(FormatSolver.recordingCodec(for: logHEVC, offered: allProRes, fits: { _ in true }))
        XCTAssertEqual(swap.codec, .proRes422HQ)
        XCTAssertTrue(swap.note.contains("only as ProRes"))
        var log2 = logHEVC
        log2.color = .log2
        XCTAssertEqual(FormatSolver.recordingCodec(for: log2, offered: allProRes, fits: { _ in true })?.codec, .proRes422HQ)
    }

    func testLogPicksALighterProResWhenSpaceIsShort() {
        let swap = FormatSolver.recordingCodec(for: logHEVC, offered: allProRes, fits: { $0 == .proRes422LT || $0 == .proRes422Proxy })
        XCTAssertEqual(swap?.codec, .proRes422LT)
        XCTAssertNil(FormatSolver.recordingCodec(for: logHEVC, offered: allProRes, fits: { _ in false }),
                     "no ProRes fits: keep the request so the normal refusal explains")
    }

    func testCodecIsKeptWhenOfferedOrNotLog() {
        XCTAssertNil(FormatSolver.recordingCodec(for: logHEVC, offered: allProRes.union([.hevc]), fits: { _ in true }),
                     "a phone that offers HEVC with Log keeps HEVC")
        let sdr = VideoRequest(resolution: .uhd, fps: 30, color: .sdr, codec: .hevc)
        XCTAssertNil(FormatSolver.recordingCodec(for: sdr, offered: allProRes, fits: { _ in true }), "only Log is swapped")
        var proRes = logHEVC
        proRes.codec = .proRes422LT
        XCTAssertNil(FormatSolver.recordingCodec(for: proRes, offered: [.proRes422HQ], fits: { _ in true }),
                     "an explicit ProRes choice isn't overridden")
    }

    // MARK: Stereo recorded mono

    /// Finding: the session's polar pattern alone, and then the capture mode alone, both recorded
    /// a 1-channel file. The capture mode comes first, and all three steps are applied.
    func testStereoUsesTheCaptureModeWithTheSessionSteps() {
        let decision = StereoDecision.choose(want: true, inputKind: .builtIn, captureSupportsStereo: true, dataSourceSupportsStereo: true)
        XCTAssertEqual(decision, .on(.capture))
        XCTAssertEqual(StereoSteps.for(decision),
                       StereoSteps(sessionStereoPattern: true, twoInputChannels: true, captureStereoMode: true))
        XCTAssertEqual(StereoSteps.for(.off), StereoSteps(sessionStereoPattern: false, twoInputChannels: false, captureStereoMode: false))
        XCTAssertEqual(StereoSteps.for(.unavailable("x")).captureStereoMode, false)
    }

    /// Finding: the capability report said "audio_session" while the recording used "capture".
    func testCapabilityReportNamesTheMethodReallyUsed() {
        XCTAssertEqual(StereoDecision.method(captureSupportsStereo: true, dataSourceSupportsStereo: true), "capture")
        XCTAssertEqual(StereoDecision.method(captureSupportsStereo: false, dataSourceSupportsStereo: true), "audio_session")
        XCTAssertEqual(StereoDecision.method(captureSupportsStereo: false, dataSourceSupportsStereo: false), "none")
    }

    /// Takes report the channels really in the file, so a mono "stereo" take can't hide again.
    func testRecordedChannelCountIsReadFromTheFile() async throws {
        for channels in [1, 2] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("channels-\(channels)-\(UUID().uuidString).m4a")
            defer { try? FileManager.default.removeItem(at: url) }
            try Self.writeTone(to: url, channels: channels)
            let counted = await MovieRecordingDelegate.audioChannels(AVURLAsset(url: url))
            XCTAssertEqual(counted, channels)
        }
    }

    func testSidecarCarriesTheChannelCount() throws {
        var log = TakeLog()
        log.begin(file: "FlowLab-S.mov", at: Date(), videoFormat: "4K 30", audioInput: "iPhone Microphone", audioStereo: true)
        let sidecar = try XCTUnwrap(log.finish(duration: 3, savedToPhotos: true, endedEarly: nil, audioClipped: false,
                                               produced: true, audioChannels: 1))
        XCTAssertEqual(sidecar.json["audio_channels"] as? Int, 1)
        XCTAssertEqual(sidecar.json["audio_stereo"] as? Bool, true, "both are kept, so a mismatch is visible")
    }

    private static func writeTone(to url: URL, channels: Int) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: AVAudioChannelCount(channels)))
        let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                                                              AVNumberOfChannelsKey: channels])
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        buffer.frameLength = 4800
        for c in 0..<channels {
            let data = try XCTUnwrap(buffer.floatChannelData?[c])
            for i in 0..<Int(buffer.frameLength) { data[i] = sin(Float(i) * 0.05) * 0.2 }
        }
        try file.write(from: buffer)
    }

    // MARK: Launch crash: the session was reconfigured during startRunning

    /// Finding: with stereo saved, a route change set the mic's mode from the main thread while
    /// the session queue was inside startRunning(); AVFoundation raised and the app crashed.
    func testMicChangesRunOnTheSessionQueue() {
        XCTAssertEqual(MicReconfiguration.route(attaching: false, hasSessionQueue: true), .onSessionQueue)
        XCTAssertEqual(MicReconfiguration.route(attaching: true, hasSessionQueue: true), .inline,
                       "while adding the mic the configuration is already open")
        XCTAssertEqual(MicReconfiguration.route(attaching: false, hasSessionQueue: false), .skip,
                       "never configure a session from the calling thread")
    }

    // MARK: Photo size claimed 24 MP but iOS delivered 12 MP

    /// Finding: 5712×4284 was offered and set, and every photo came out 3024×4032.
    func testTwentyFourMegapixelsIsNotOffered() {
        let listed = [CMVideoDimensions(width: 4032, height: 3024), CMVideoDimensions(width: 5712, height: 4284),
                      CMVideoDimensions(width: 8064, height: 6048)]
        XCTAssertEqual(FormatInfo.deliverablePhotoSizes(listed).map(\.megapixelsLabel), [12, 48])
        XCTAssertTrue(PixelSize(width: 5712, height: 4284).needsDeferredDelivery)
    }

    // MARK: ProRAW refusal blamed the phone

    /// Finding: in video mode it said ProRAW needs an iPhone 12 Pro, on an iPhone 17 Pro.
    func testProRAWRefusalPointsToPhotoMode() {
        let why = PhotoSolver.unavailable(.proRAW, PhotoCapabilities(heif: true, proRAW: false))
        XCTAssertTrue(why?.contains("photo mode") ?? false, why ?? "nil")
    }

    // MARK: iOS 27 priority modes were never used

    /// Finding: the support query passed numbers instead of Apple's documented constants, and the
    /// loop always took over without saying why.
    func testPriorityQueryUsesTheDocumentedConstants() throws {
        guard #available(iOS 27.0, *) else { throw XCTSkip("iOS 27 API") }
        let shutter = try XCTUnwrap(NativePriorityQuery(.shutterPriority))
        XCTAssertEqual(CMTimeCompare(shutter.duration, AVCaptureDevice.currentExposureDuration), 0)
        XCTAssertEqual(shutter.iso, AVCaptureDevice.autoISO)
        XCTAssertTrue(shutter.lockedDuration)
        XCTAssertFalse(shutter.lockedISO)
        let iso = try XCTUnwrap(NativePriorityQuery(.isoPriority))
        XCTAssertEqual(CMTimeCompare(iso.duration, AVCaptureDevice.autoExposureDuration), 0)
        XCTAssertEqual(iso.iso, AVCaptureDevice.currentISO)
        XCTAssertTrue(iso.lockedISO)
        XCTAssertNil(NativePriorityQuery(.manual))
        XCTAssertNil(NativePriorityQuery(.auto))
    }
}

/// Finding: the app crashed at launch when saved settings or a hub call reconfigured the
/// session on the main thread while its queue was inside startRunning(). SessionGate makes a
/// configuration wait for a start (and the other way round).
final class SessionGateTests: XCTestCase {
    func testConfigurationWaitsForAStartInFlight() {
        let gate = SessionGate()
        let queue = DispatchQueue(label: "test.session")
        let times = TimeLog()
        let started = expectation(description: "start began")
        queue.async {
            gate.running {
                times.add("start-begin")
                started.fulfill()
                Thread.sleep(forTimeInterval: 0.3)   // startRunning() takes a while
                times.add("start-end")
            }
        }
        wait(for: [started], timeout: 2)
        gate.beginConfiguring()
        times.add("configure")
        gate.endConfiguring()
        XCTAssertEqual(times.events, ["start-begin", "start-end", "configure"], "the configuration must not run mid-start")
    }

    func testAStartWaitsForAConfigurationAndNestingIsAllowed() {
        let gate = SessionGate()
        let times = TimeLog()
        gate.beginConfiguring()
        gate.beginConfiguring()   // nested, e.g. the mic is added inside the first setup
        let done = expectation(description: "start ran")
        DispatchQueue.global().async {
            gate.running { times.add("start") }
            done.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.2)
        times.add("configure-end")
        gate.endConfiguring()
        gate.endConfiguring()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(times.events, ["configure-end", "start"])
    }
}

private final class TimeLog: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var events: [String] = []
    func add(_ e: String) { lock.lock(); events.append(e); lock.unlock() }
}

/// Finding (a gimbal in FPV mode): each turn of the zoom wheel rolled the phone (the gimbal's
/// own behaviour) *and* zoomed the camera (our binding). One press, one action: the connector
/// marks presses its firmware already acted on, and the Device Manager skips them.
@MainActor
final class GimbalWheelInFPVTests: XCTestCase {
    func testDeviceManagerSkipsAPressTheDeviceAlreadyHandled() {
        let manager = DeviceManager(gimbalEnabled: true)   // bindings come from the connector's manifest
        let camera = RecordingCamera()
        manager.camera = camera
        manager.buttonsDriveCamera = true
        var claimed = GimbalInputEvent(device: "gimbal", seq: 1, label: "dial_wheel:dial_cw_single", t: 0)
        claimed.handledByDevice = true
        XCTAssertNil(manager.handle(claimed))
        XCTAssertEqual(camera.calls, [])
        let free = GimbalInputEvent(device: "gimbal", seq: 2, label: "dial_wheel:dial_cw_single", t: 1)
        XCTAssertEqual(manager.handle(free), .zoomIn)
        XCTAssertEqual(camera.calls, ["zoom+1"])
    }
}

@MainActor
private final class RecordingCamera: CameraInputTarget {
    var calls: [String] = []
    func shutterPressed() { calls.append("shutter") }
    func zoomStep(_ direction: Int) { calls.append("zoom\(direction > 0 ? "+" : "")\(direction)") }
    func cycleLens() { calls.append("lens") }
}

/// Findings from the first run on an iPhone 13 (iOS 27.2.1, 2026-12-13): a 12 MP phone with a
/// dual-lens camera, no telephoto, no Log, no ProRes, no ProRAW.
final class IPhone13FindingsTests: XCTestCase {
    private func fmt(_ i: Int, _ w: Int, _ h: Int, _ fps: ClosedRange<Double>, px: String = "420v",
                     cs: Set<CaptureColorSpace> = [.sRGB, .p3]) -> FormatInfo {
        FormatInfo(index: i, width: w, height: h, fpsRanges: [fps], pixelFormat: fourCCCode(px), colorSpaces: cs)
    }

    /// The iPhone 13's multi-lens camera: 4K up to 30, HD up to 60.
    private lazy var dualWide = [fmt(0, 3840, 2160, 1...30), fmt(1, 1920, 1080, 1...60), fmt(2, 1280, 720, 1...60)]
    /// Its main lens alone: 4K 60 and HD 240.
    private lazy var mainLens = [fmt(0, 3840, 2160, 1...60), fmt(1, 1920, 1080, 1...60), fmt(2, 1920, 1080, 1...240),
                                 fmt(3, 1280, 720, 1...240)]

    /// Finding: 4K 60 and slow motion were missing from the menu and refused over MCP, although
    /// the main lens records them (they appeared only after turning on manual exposure).
    func testRatesOnlyTheLensRecordsAreOffered() {
        let shown = FormatSolver.offered(VideoRequest(), in: dualWide, alsoOn: mainLens).map(\.rawValue)
        for rate in ["4K 60", "HD 120", "HD 240"] { XCTAssertTrue(shown.contains(rate), "\(rate) missing from \(shown)") }
        XCTAssertFalse(FormatSolver.offered(VideoRequest(), in: dualWide).map(\.rawValue).contains("4K 60"),
                       "the multi-lens table alone really lacks it")
    }

    func testOnlyRatesTheMultiLensCameraLacksMoveToOneLens() {
        let uhd60 = VideoRequest(resolution: .uhd, fps: 60, color: .sdr, codec: .hevc)
        let uhd30 = VideoRequest(resolution: .uhd, fps: 30, color: .sdr, codec: .hevc)
        let uhd120 = VideoRequest(resolution: .uhd, fps: 120, color: .sdr, codec: .hevc)
        XCTAssertTrue(FormatSolver.needsSingleLens(uhd60, multiLens: dualWide, lens: mainLens))
        XCTAssertFalse(FormatSolver.needsSingleLens(uhd30, multiLens: dualWide, lens: mainLens), "keeps seamless zoom")
        XCTAssertFalse(FormatSolver.needsSingleLens(uhd120, multiLens: dualWide, lens: mainLens), "nobody records it: refuse")
    }

    /// Finding: list_formats said "Use 12, or 48 on a single lens" on a phone with no 48 MP.
    func testTwentyFourMegapixelNoteFitsTheSensor() {
        let twelve = FormatCatalog.twentyFourMegapixelNote(offered: [12])
        XCTAssertFalse(twelve.contains("48"), twelve)
        XCTAssertTrue(twelve.contains("12 MP"), twelve)
        XCTAssertTrue(FormatCatalog.twentyFourMegapixelNote(offered: [12, 48]).contains("48"))
    }

    /// Finding: a HEIF still during a 4K HEVC recording never finished when the hardware encoder
    /// was shared (no toast, no file); a JPEG still always did.
    func testStillsDuringAnEncodedRecordingAreJPEG() {
        XCTAssertEqual(PhotoSolver.stillFormat(.heif, recording: .hevc), .jpeg)
        XCTAssertEqual(PhotoSolver.stillFormat(.heif, recording: .h264), .jpeg)
        XCTAssertEqual(PhotoSolver.stillFormat(.heif, recording: .proRes422HQ), .heif, "ProRes leaves the HEVC encoder free")
        XCTAssertEqual(PhotoSolver.stillFormat(.heif, recording: nil), .heif, "not recording: as asked")
        XCTAssertEqual(PhotoSolver.stillFormat(.jpeg, recording: .hevc), .jpeg)
    }

    /// Finding: in photo mode on the back camera it still said ProRAW "needs photo mode".
    func testProRAWRefusalInPhotoModeBlamesThePhone() throws {
        let why = try XCTUnwrap(PhotoSolver.unavailable(.proRAW, PhotoCapabilities(heif: true, proRAW: false, photoModeOnBack: true)))
        XCTAssertFalse(why.contains("needs photo mode"), why)
        XCTAssertTrue(why.contains("doesn't offer"), why)
    }
}
