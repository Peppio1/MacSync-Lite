import Foundation
import XCTest
@testable import MacSyncLiteCore

/// Compile the same fixture against the exact released v0.1.6 core and
/// against the candidate, in separate processes. No user's archive involved.
final class Upgrade016RecoveryTests:XCTestCase {
    private struct Fixture:Codable {
        let pair:MirrorPair
        let cycle:UUID
        let workspace:String
        let backup:String
    }

    func testInterrupted016Upgrade()throws {
        let env=ProcessInfo.processInfo.environment
        guard let stage=env["MACSYNC_016_STAGE"],let rootPath=env["MACSYNC_016_FIXTURE"],
              let executable=env["MACSYNC_LITE_TEST_RCLONE"] else{
            throw XCTSkip("Exact v0.1.6 upgrade fixture not requested")
        }
        let root=URL(fileURLWithPath:rootPath,isDirectory:true).resolvingSymlinksInPath()
        let fm=FileManager.default
        let helper=URL(fileURLWithPath:executable)
        let payload=Data([1,2,3,4])
        let sentinel=Data([9,8,7])
        let settings=Data("{\"fixture\":\"v0.1.6\",\"mirror\":false}".utf8)
        for scenario in ["audit","reset","unknown"] {
            let base=root.appendingPathComponent(scenario)
            let source=base.appendingPathComponent("source")
            let target=base.appendingPathComponent("target")
            let state=base.appendingPathComponent("state")
            let dbURL=state.appendingPathComponent("snapshot.sqlite3")
            let manifestURL=base.appendingPathComponent("manifest.json")
            let names=["a.jpg","b.jpg"]
            if stage=="seed" {
                for directory in [source,target,state] {try fm.createDirectory(at:directory,withIntermediateDirectories:true)}
                let pair=MirrorPair(source:source.path,destination:target.path)
                let cycle=UUID()
                try payload.write(to:source.appendingPathComponent("existing.jpg"))
                do {
                    let engine=try MirrorEngine(stateDirectory:state,transfer:.rclone(helper),minimumStableAge:0)
                    _=try engine.verifyArchive([pair])
                    let volume=try VolumeFingerprint.read(at:target)
                    let space=try XCTUnwrap(DestinationCapacity.measure(root:target,volume:volume))
                    guard !volume.isNetworkVolume,space.measuredFreeBytes>=100_000_000 else{throw LiteError.blocked("Insufficient fixture space")}
                    try SnapshotDatabase(dbURL).saveCapacities([DestinationCapacity(key:DestinationCapacity.key(for:volume),network:false,volume:"upgrade-016-fixture",totalBytes:100_000_000,measuredFreeBytes:90_000_000,estimatedFreeBytes:90_000_000,measuredAt:Date())])
                    let result=try engine.synchronize([pair],mirrorEnabled:false,cycle:cycle)
                    XCTAssertEqual(result.copied,1)
                }
                for name in names {try payload.write(to:source.appendingPathComponent(name))}
                let binding=try BoundPair(pair)
                let workspace=try LocalBatchWorkspace.create(pair:binding,check:{try binding.verify()})
                let boot=MutationIntent.currentBootSession()
                let intents=try names.map{path -> MutationIntent in
                    var intent=MutationIntent(pair:pair.id,path:path,kind:.copy,previous:nil,
                        source:try FileStamp(rawStat(source.appendingPathComponent(path))),sourceParents:[:],bootSession:boot)
                    intent.localWorkspace=workspace.proof
                    return intent
                }
                do {
                    let db=try SnapshotDatabase(dbURL)
                    try db.beginNewFileBatch(intents)
                    if scenario != "unknown" {try db.markBatchQuiescent(pair.id)}
                    XCTAssertTrue(try db.hasActiveBatch())
                }
                try payload.write(to:workspace.url.appendingPathComponent(names[0]))
                try sentinel.write(to:workspace.url.appendingPathComponent("unverified.jpg"))
                try settings.write(to:state.appendingPathComponent("settings.json"))
                if scenario=="unknown" { XCTAssertThrowsError(try LiteFactoryReset.schedule(in:state,configuredPaths:[pair.source,pair.destination])) }
                do {
                    let engine=try MirrorEngine(stateDirectory:state,transfer:.rclone(helper),minimumStableAge:0)
                    if scenario=="unknown" { XCTAssertThrowsError(try engine.scanDestinations([pair])) }
                }
                let backup=try LiteUpdateBackup.create(in:state)
                let fixture=Fixture(pair:pair,cycle:cycle,workspace:workspace.url.path,backup:backup.path)
                try JSONEncoder().encode(fixture).write(to:manifestURL)
            } else if stage=="verify" {
                let fixture=try JSONDecoder().decode(Fixture.self,from:Data(contentsOf:manifestURL))
                let pair=fixture.pair
                let workspace=URL(fileURLWithPath:fixture.workspace)
                let backup=URL(fileURLWithPath:fixture.backup)
                XCTAssertEqual(try Data(contentsOf:state.appendingPathComponent("settings.json")),settings)
                XCTAssertEqual(try Data(contentsOf:backup.appendingPathComponent("settings.json")),settings)
                do {
                    let db=try SnapshotDatabase(dbURL)
                    XCTAssertTrue(try db.hasActiveBatch())
                    XCTAssertEqual(try db.batch(pair.id).count,2)
                    XCTAssertEqual(try db.batch(pair.id).allSatisfy{$0.quiescent},scenario != "unknown")
                    XCTAssertNotNil(try db.read(pair.id)?.entries["existing.jpg"]?.sourceProof)
                    XCTAssertTrue(try SnapshotDatabase(backup.appendingPathComponent("snapshot.sqlite3"),readOnly:true).hasActiveBatch())
                }
                if scenario=="unknown" {
                    XCTAssertThrowsError(try LiteFactoryReset.schedule(in:state,configuredPaths:[pair.source,pair.destination]))
                    let engine=try MirrorEngine(stateDirectory:state,transfer:.rclone(helper),minimumStableAge:0)
                    XCTAssertThrowsError(try engine.scanDestinations([pair]))
                    XCTAssertTrue(try SnapshotDatabase(dbURL).hasActiveBatch())
                } else if scenario=="audit" {
                    do {
                        let engine=try MirrorEngine(stateDirectory:state,transfer:.rclone(helper),minimumStableAge:0)
                        _=try engine.scanDestinations([pair])
                    }
                    let db=try SnapshotDatabase(dbURL)
                    XCTAssertFalse(try db.hasActiveBatch())
                    XCTAssertNotNil(try db.read(pair.id)?.entries["existing.jpg"]?.sourceProof)
                    XCTAssertNil(try db.read(pair.id)?.entries[names[0]])
                    XCTAssertTrue(try LiteFileHistory.events(stateDirectory:state,cycle:fixture.cycle,kind:.new).contains{$0.path=="existing.jpg"})
                    XCTAssertTrue(try SnapshotDatabase(backup.appendingPathComponent("snapshot.sqlite3"),readOnly:true).hasActiveBatch())
                    XCTAssertEqual(try Data(contentsOf:state.appendingPathComponent("settings.json")),settings)
                } else {
                    try LiteFactoryReset.schedule(in:state,configuredPaths:[pair.source,pair.destination])
                    XCTAssertTrue(try LiteFactoryReset.completeIfScheduled(in:state))
                    XCTAssertFalse(fm.fileExists(atPath:dbURL.path))
                    XCTAssertFalse(fm.fileExists(atPath:state.appendingPathComponent("settings.json").path))
                    XCTAssertFalse(try LiteFactoryReset.completeIfScheduled(in:state))
                }
                for name in names {
                    XCTAssertEqual(try Data(contentsOf:source.appendingPathComponent(name)),payload)
                    XCTAssertFalse(fm.fileExists(atPath:target.appendingPathComponent(name).path))
                }
                XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("existing.jpg")),payload)
                XCTAssertEqual(try Data(contentsOf:workspace.appendingPathComponent(names[0])),payload)
                XCTAssertEqual(try Data(contentsOf:workspace.appendingPathComponent("unverified.jpg")),sentinel)
            } else {XCTFail("Unknown upgrade fixture stage")}
        }
        print("LITE_V017_UPGRADE_016 stage=\(stage) stopped_batch=true unknown_worker_blocked=true archives_preserved=true")
    }
}
