@testable import CameraKit
import CameraHub
import XCTest
@testable import FlowLab

/// The format logic run against real phones' camera-format dumps (camera-formats/data). Every dump added there is tested here with no phone
/// attached: drop a new phone's file in and these tests cover it.
final class CameraProfileTests: XCTestCase {
    struct Camera {
        let type: String
        let position: String
        let virtual: Bool
        let constituents: [String]
        let table: [FormatInfo]
    }

    struct Profile {
        let file: String
        let model: String
        let identifier: String
        let cameras: [Camera]

        func back(_ type: String) -> Camera? { cameras.first { $0.position == "back" && $0.type == type } }
        /// The multi-lens camera CameraMCP opens on the back: the one with the most lenses.
        var multiLens: Camera? { cameras.filter { $0.position == "back" && $0.virtual }.max { $0.constituents.count < $1.constituents.count } }
    }

    static let dataFolder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("camera-formats/data")

    static func loadProfiles() throws -> [Profile] {
        let files = (FileManager.default.enumerator(at: dataFolder, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }
        return try files.map { url in
            let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            let device = root["device"] as? [String: Any] ?? [:]
            let cameras = (root["cameras"] as? [[String: Any]] ?? []).map { c in
                Camera(type: c["device_type"] as? String ?? "", position: c["position"] as? String ?? "",
                       virtual: c["virtual"] as? Bool ?? false, constituents: c["constituents"] as? [String] ?? [],
                       table: (c["formats"] as? [[String: Any]] ?? []).enumerated().map { formatInfo($1, index: $0) })
            }
            return Profile(file: url.deletingPathExtension().lastPathComponent, model: device["model_name"] as? String ?? "",
                           identifier: device["model_identifier"] as? String ?? "", cameras: cameras)
        }
    }

    /// The same reduction `FormatInfo(_:index:)` makes from a live AVCaptureDevice.Format.
    static func formatInfo(_ f: [String: Any], index: Int) -> FormatInfo {
        var info = FormatInfo(index: index, width: f["width"] as? Int ?? 0, height: f["height"] as? Int ?? 0,
                              fpsRanges: (f["fps_ranges"] as? [[Double]] ?? []).compactMap { $0.count == 2 && $0[0] <= $0[1] ? $0[0]...$0[1] : nil },
                              pixelFormat: fourCCCode(f["pixel_format"] as? String ?? "    "))
        let names = Set(f["color_spaces"] as? [String] ?? [])
        info.colorSpaces = Set(CaptureColorSpace.allCases.filter { names.contains($0.name) })
        info.videoHDR = f["video_hdr"] as? Bool ?? false
        info.binned = f["binned"] as? Bool ?? false
        info.highPhotoQuality = f["high_photo_quality"] as? Bool ?? false
        info.highestPhotoQuality = f["highest_photo_quality"] as? Bool ?? false
        let dims = (f["max_photo_dimensions"] as? [[Int]] ?? []).map { PixelSize(width: $0[0], height: $0[1]) }
        info.photoSizes = dims.filter { !$0.needsDeferredDelivery }
        info.stabilization = Set((f["stabilization"] as? [String] ?? []).compactMap(StabilizationMode.init(rawValue:))).union([.off])
        return info
    }

    private var profiles: [Profile] = []

    override func setUpWithError() throws {
        profiles = try Self.loadProfiles()
        try XCTSkipIf(profiles.isEmpty, "No dumps in \(Self.dataFolder.path)")
    }

    private func profile(_ identifier: String) throws -> Profile {
        guard let p = profiles.first(where: { $0.identifier == identifier }) else {
            throw XCTSkip("No dump for \(identifier) yet: run tools/camera_dump.py with that phone")
        }
        return p
    }

    // MARK: Every phone

    /// Each rate a back camera lists can really be set up there by the solver.
    func testEveryOfferedRateSolves() {
        for p in profiles {
            for cam in p.cameras where cam.position == "back" {
                for color in [VideoColor.sdr, .hdr, .log] {
                    var r = VideoRequest()
                    r.color = color
                    for f in FormatSolver.offered(r, in: cam.table) {
                        var q = r
                        (q.resolution, q.fps) = (f.resolution, Int(f.fps))
                        if case .failure(let why) = FormatSolver.solve(q, in: cam.table) {
                            XCTFail("\(p.model) \(p.file) \(cam.type): \(f.rawValue) \(color) is offered but refused: \(why.reason)")
                        }
                    }
                }
            }
        }
    }

    /// The iPhone 13 finding, checked on every phone: whatever the main lens records that the
    /// multi-lens camera doesn't is still offered, and is what moves the session onto the lens.
    func testRatesOnlyTheMainLensRecordsAreOfferedEverywhere() {
        for p in profiles {
            guard let multi = p.multiLens, let main = p.back("builtInWideAngleCamera") else { continue }
            let both = Set(FormatSolver.offered(VideoRequest(), in: multi.table, alsoOn: main.table))
            for f in FormatSolver.offered(VideoRequest(), in: main.table) {
                XCTAssertTrue(both.contains(f), "\(p.model) \(p.file): \(f.rawValue) missing from the menu")
                var r = VideoRequest()
                (r.resolution, r.fps) = (f.resolution, Int(f.fps))
                let multiHasIt = !FormatSolver.candidates(r, in: multi.table).isEmpty
                XCTAssertEqual(FormatSolver.needsSingleLens(r, multiLens: multi.table, lens: main.table), !multiHasIt,
                               "\(p.model) \(p.file): \(f.rawValue) single-lens decision")
            }
        }
    }

    // MARK: Our phones (what the hardware runs found, 2026-12-13)

    func testIPhone13() throws {
        let p = try profile("iPhone14,5")
        let multi = try XCTUnwrap(p.multiLens), main = try XCTUnwrap(p.back("builtInWideAngleCamera"))
        XCTAssertEqual(multi.type, "builtInDualWideCamera")
        let uhd60 = VideoRequest(resolution: .uhd, fps: 60, color: .sdr, codec: .hevc)
        XCTAssertTrue(FormatSolver.needsSingleLens(uhd60, multiLens: multi.table, lens: main.table), "4K 60 is main-lens only")
        let menu = FormatSolver.offered(VideoRequest(), in: multi.table, alsoOn: main.table).map(\.rawValue)
        for rate in ["4K 60", "HD 120", "HD 240"] { XCTAssertTrue(menu.contains(rate), "\(rate) not in \(menu)") }
        XCTAssertEqual(PhotoSolver.offeredMegapixels(in: main.table).max(), 12)
        XCTAssertTrue(p.cameras.allSatisfy { $0.table.allSatisfy { !$0.supports(.log) } }, "no Apple Log on an iPhone 13")
    }

    func testIPhone17Pro() throws {
        let p = try profile("iPhone18,1")
        let multi = try XCTUnwrap(p.multiLens), main = try XCTUnwrap(p.back("builtInWideAngleCamera"))
        XCTAssertEqual(multi.type, "builtInTripleCamera")
        let uhd120 = VideoRequest(resolution: .uhd, fps: 120, color: .sdr, codec: .hevc)
        let uhd60 = VideoRequest(resolution: .uhd, fps: 60, color: .sdr, codec: .hevc)
        XCTAssertTrue(FormatSolver.needsSingleLens(uhd120, multiLens: multi.table, lens: main.table), "4K 120 is main-lens only")
        XCTAssertFalse(FormatSolver.needsSingleLens(uhd60, multiLens: multi.table, lens: main.table), "4K 60 keeps seamless zoom")
        XCTAssertTrue(PhotoSolver.offeredMegapixels(in: main.table).contains(48))
        let log = VideoRequest(resolution: .uhd, fps: 30, color: .log, codec: .proRes422HQ)
        if case .failure(let why) = FormatSolver.solve(log, in: multi.table) { XCTFail("Apple Log refused: \(why.reason)") }
    }
}
