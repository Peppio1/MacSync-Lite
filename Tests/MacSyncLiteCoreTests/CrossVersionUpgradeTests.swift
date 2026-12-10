import Foundation
import XCTest
@testable import MacSyncLiteCore

// The same test source is compiled first by the exact v0.1.3 release
// and then by the candidate, in separate processes on the same runner.
final class CrossVersionUpgradeTests: XCTestCase {
    private struct Manifest: Codable {
        let pair: MirrorPair
        let cycle: UUID
        let verifiedAt: Date
    }

    func testDirectUpgradeFromReleased013() throws {
        let env = ProcessInfo.processInfo.environment
        guard let stage = env["MACSYNC_UPGRADE_STAGE"],
              let rootPath = env["MACSYNC_UPGRADE_FIXTURE"],
              let helperPath = env["MACSYNC_LITE_TEST_RCLONE"] else {
            throw XCTSkip("Cross-version upgrade fixture not requested")
        }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: rootPath, isDirectory: true).resolvingSymlinksInPath()
        let state = root.appendingPathComponent("state", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let target = root.appendingPathComponent("target", isDirectory: true)
        let manifestURL = root.appendingPathComponent("manifest.json")
        let databaseURL = state.appendingPathComponent("snapshot.sqlite3")
        let helper = URL(fileURLWithPath: helperPath)
        let filename = "Foto PROSSIMITÀ.jpg"
        let initial = Data("released-013".utf8)
        let changed = Data("candidate-update-contents".utf8)
        XCTAssertTrue(fm.isExecutableFile(atPath: helper.path))

        if stage == "seed" {
            XCTAssertFalse(fm.fileExists(atPath: manifestURL.path))
            for folder in [state, source, target] {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try initial.write(to: source.appendingPathComponent(filename))
            let pair = MirrorPair(source: source.path, destination: target.path)
            let cycle = UUID()
            do {
                let engine = try MirrorEngine(stateDirectory: state, transfer: .rclone(helper), minimumStableAge: 0)
                _ = try engine.verifyArchive([pair])
                // Only this disposable fixture receives a synthetic estimate.
                let volume = try VolumeFingerprint.read(at: target)
                let measured = try XCTUnwrap(DestinationCapacity.measure(root: target, volume: volume))
                guard !volume.isNetworkVolume, measured.measuredFreeBytes >= 100_000_000 else {
                    throw LiteError.blocked("Upgrade fixture requires a local disk with at least 100 MB free")
                }
                let db = try SnapshotDatabase(databaseURL)
                try db.saveCapacities([DestinationCapacity(key: DestinationCapacity.key(for: volume), network: false, volume: "upgrade-fixture", totalBytes: 100_000_000, measuredFreeBytes: 90_000_000, estimatedFreeBytes: 90_000_000, measuredAt: Date())])
                let result = try engine.synchronize([pair], mirrorEnabled: true, cycle: cycle)
                XCTAssertEqual(result.copied, 1)
                XCTAssertEqual(result.errors, 0)
            }
            let db = try SnapshotDatabase(databaseURL)
            let saved = try XCTUnwrap(db.read(pair.id))
            XCTAssertFalse(saved.dirty)
            XCTAssertEqual(Set(saved.entries.keys), [filename])
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(filename)), initial)
            XCTAssertTrue(try LiteFileHistory.events(stateDirectory: state, cycle: cycle, kind: .new).contains { $0.path == filename })
            try JSONEncoder().encode(Manifest(pair: pair, cycle: cycle, verifiedAt: saved.verifiedAt)).write(to: manifestURL)
            print("LITE_UPGRADE_013_SEED snapshot=true history=true")
        } else if stage == "verify" {
            let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
            let pair = manifest.pair
            let engine = try MirrorEngine(stateDirectory: state, transfer: .rclone(helper), minimumStableAge: 0)
            let db = try SnapshotDatabase(databaseURL)
            let before = try XCTUnwrap(db.read(pair.id))
            XCTAssertFalse(before.dirty)
            XCTAssertEqual(before.verifiedAt, manifest.verifiedAt)
            XCTAssertEqual(Set(before.entries.keys), [filename])
            XCTAssertNotNil(before.entries[filename]?.sourceProof)
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(filename)), initial)
            var scans: [MirrorEngine.ScanSide] = []
            let noop = try engine.synchronize([pair], mirrorEnabled: true, onScan: { scans.append($0) })
            XCTAssertEqual(noop.copied, 0)
            XCTAssertEqual(noop.deleted, 0)
            XCTAssertEqual(noop.errors, 0)
            XCTAssertFalse(scans.isEmpty)
            XCTAssertTrue(scans.allSatisfy { $0 == .source })

            try changed.write(to: source.appendingPathComponent(filename))
            scans = []
            let next = UUID()
            let delta = try engine.synchronize([pair], mirrorEnabled: true, onScan: { scans.append($0) }, cycle: next, retainedCycles: [manifest.cycle])
            XCTAssertEqual(delta.updatedFiles, 1)
            XCTAssertEqual(delta.errors, 0)
            XCTAssertFalse(scans.isEmpty)
            XCTAssertTrue(scans.allSatisfy { $0 == .source })
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(filename)), changed)
            let after = try XCTUnwrap(db.read(pair.id))
            XCTAssertFalse(after.dirty)
            XCTAssertEqual(after.verifiedAt, manifest.verifiedAt)
            XCTAssertTrue(try LiteFileHistory.events(stateDirectory: state, cycle: manifest.cycle, kind: .new).contains { $0.path == filename })
            XCTAssertTrue(try LiteFileHistory.events(stateDirectory: state, cycle: next, kind: .updated).contains { $0.path == filename })
            print("LITE_UPGRADE_013_CANDIDATE snapshot=true history=true no_recopy=true no_destination_scan=true delta=true")
        } else {
            XCTFail("Unknown upgrade fixture stage")
        }
    }

    func testNonConsecutiveSignedUpdatePolicy() throws {
        for version in ["0.1.5", "0.1.6", "0.2.0", "1.0.0"] {
            let asset = try XCTUnwrap(SignedUpdatePolicy.assetURL(version: version))
            XCTAssertTrue(SignedUpdatePolicy.accepts(installed: "0.1.3", requested: version, offered: version, channel: nil, asset: asset))
            XCTAssertFalse(SignedUpdatePolicy.accepts(installed: version, requested: "0.1.3", offered: "0.1.3", channel: nil, asset: SignedUpdatePolicy.assetURL(version: "0.1.3")))
        }
    }
}
