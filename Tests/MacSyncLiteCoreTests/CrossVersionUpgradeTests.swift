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

    // Exercise the outstanding-operation journal across actual released/candidate
    // processes, including a verified update backup of the old configuration.
    func testPendingJournalAndBackupAcrossUpgrade() throws {
        let env = ProcessInfo.processInfo.environment
        guard let stage = env["MACSYNC_UPGRADE_STAGE"],
              let rootPath = env["MACSYNC_UPGRADE_FIXTURE"],
              let helperPath = env["MACSYNC_LITE_TEST_RCLONE"] else {
            throw XCTSkip("Cross-version upgrade fixture not requested")
        }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: rootPath, isDirectory: true).resolvingSymlinksInPath().appendingPathComponent("pending-lab", isDirectory: true)
        let state = root.appendingPathComponent("state", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let target = root.appendingPathComponent("target", isDirectory: true)
        let dbURL = state.appendingPathComponent("snapshot.sqlite3")
        let manifestURL = root.appendingPathComponent("manifest.json")
        let settingsURL = state.appendingPathComponent("settings.json")
        let helper = URL(fileURLWithPath: helperPath)
        let pendingName = "Album pendente"
        if stage == "seed" {
            for folder in [state, source, target] {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let pair = MirrorPair(source: source.path, destination: target.path)
            let sourceFolder = source.appendingPathComponent(pendingName)
            try fm.createDirectory(at: sourceFolder, withIntermediateDirectories: false)
            do {
                let engine = try MirrorEngine(stateDirectory: state, transfer: .rclone(helper), minimumStableAge: 0)
                _ = try engine.verifyArchive([pair])
            }
            let db = try SnapshotDatabase(dbURL)
            let saved = try XCTUnwrap(db.read(pair.id))
            let intent = MutationIntent(pair: pair.id, path: pendingName, kind: .directory, previous: nil,
                source: try FileStamp(rawStat(sourceFolder)), sourceParents: [:], bootSession: nil)
            try db.beginMutation(intent)
            try fm.createDirectory(at: target.appendingPathComponent(pendingName), withIntermediateDirectories: false)
            XCTAssertTrue(try XCTUnwrap(db.read(pair.id)).dirty)
            XCTAssertEqual(try db.pending(pair.id), intent)
            let settings: [String: Any] = [
                "pairs": try JSONSerialization.jsonObject(with: JSONEncoder().encode([pair])),
                "mirror": false, "rectify": false, "operationalDefaultsApplied": true,
                "auditEnabled": true, "syncEnabled": true, "backgroundAtLogin": true,
                "reconnectSMB": true,
                "audit": try JSONSerialization.jsonObject(with: JSONEncoder().encode(SyncSchedule(frequency: .weekly, interval: 1, hour: 9, minute: 0, weekday: 2))),
                "sync": try JSONSerialization.jsonObject(with: JSONEncoder().encode(SyncSchedule.standard)),
                "calendarPlan": try JSONSerialization.jsonObject(with: JSONEncoder().encode(LiteCalendarPlan()))
            ]
            let settingsData = try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys])
            try settingsData.write(to: settingsURL)
            let backup = try LiteUpdateBackup.create(in: state)
            XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent("settings.json")), settingsData)
            let copy = try SnapshotDatabase(backup.appendingPathComponent("snapshot.sqlite3"), readOnly: true)
            XCTAssertEqual(try copy.pending(pair.id), intent)
            XCTAssertTrue(try XCTUnwrap(copy.read(pair.id)).dirty)
            try JSONEncoder().encode(Manifest(pair: pair, cycle: UUID(), verifiedAt: saved.verifiedAt)).write(to: manifestURL)
            try Data(backup.lastPathComponent.utf8).write(to: root.appendingPathComponent("backup-id"))
            print("LITE_UPGRADE_013_PENDING_SEED journal=true backup=true")
        } else if stage == "verify" {
            let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
            let pair = manifest.pair
            let backupID = try String(contentsOf: root.appendingPathComponent("backup-id"), encoding: .utf8)
            let backup = state.appendingPathComponent("update-backups").appendingPathComponent(backupID)
            let originalSettings = try Data(contentsOf: backup.appendingPathComponent("settings.json"))
            XCTAssertEqual(try Data(contentsOf: settingsURL), originalSettings)
            let db = try SnapshotDatabase(dbURL)
            let pending = try XCTUnwrap(db.pending(pair.id))
            XCTAssertEqual(pending.path, pendingName)
            XCTAssertFalse(pending.quiescent)
            XCTAssertTrue(try XCTUnwrap(db.read(pair.id)).dirty)
            let copy = try SnapshotDatabase(backup.appendingPathComponent("snapshot.sqlite3"), readOnly: true)
            XCTAssertEqual(try copy.pending(pair.id), pending)
            let engine = try MirrorEngine(stateDirectory: state, transfer: .rclone(helper), minimumStableAge: 0)
            // An unproven worker must block all mutations and archive scans.
            XCTAssertThrowsError(try engine.synchronize([pair], mirrorEnabled: false))
            XCTAssertThrowsError(try engine.verifyArchive([pair]))
            XCTAssertEqual(try db.pending(pair.id), pending)
            // Test harness now explicitly supplies proof of quiescence. It
            // does not change the production crash/boot policy.
            try db.markQuiescent(pair.id)
            var scans: [MirrorEngine.ScanSide] = []
            let recovered = try engine.synchronize([pair], mirrorEnabled: false, onScan: { scans.append($0) })
            XCTAssertEqual(recovered.recoveredOperations, 1)
            XCTAssertEqual(recovered.createdDirectories, 1)
            XCTAssertEqual(recovered.errors, 0)
            XCTAssertFalse(scans.isEmpty)
            XCTAssertTrue(scans.allSatisfy { $0 == .source })
            XCTAssertNil(try db.pending(pair.id))
            let after = try XCTUnwrap(db.read(pair.id))
            XCTAssertFalse(after.dirty)
            XCTAssertEqual(after.verifiedAt, manifest.verifiedAt)
            XCTAssertNotNil(after.entries[pendingName])
            XCTAssertEqual(try Data(contentsOf: settingsURL), originalSettings)
            XCTAssertEqual(try copy.pending(pair.id), pending)
            print("LITE_UPGRADE_PENDING_CANDIDATE blocked_unknown=true recovered=true snapshot=true backup=true settings_bytes=true")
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
