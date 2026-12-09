import XCTest
@testable import MacSyncLiteCore

final class LiteUpdateTests:XCTestCase {
    func testIndependentCanonicalAssets()throws {
        let url=try XCTUnwrap(SignedUpdatePolicy.assetURL(version:"0.1.1"))
        XCTAssertEqual(url.absoluteString,"https://github.com/Peppio1/MacSync-Lite/releases/download/v0.1.1/MacSync-Lite-v0.1.1-universal.zip")
        XCTAssertTrue(SignedUpdatePolicy.accepts(installed:"0.1.0",requested:"0.1.1",offered:"0.1.1",channel:nil,asset:url))
        XCTAssertFalse(SignedUpdatePolicy.accepts(installed:"0.1.1",requested:"0.1.0",offered:"0.1.0",channel:nil,asset:SignedUpdatePolicy.assetURL(version:"0.1.0")))
        XCTAssertFalse(SignedUpdatePolicy.accepts(installed:"0.1.0",requested:"0.1.1",offered:"0.1.1",channel:"beta",asset:url))
        XCTAssertFalse(SignedUpdatePolicy.accepts(installed:"0.1.0",requested:"0.1.1",offered:"0.1.1",channel:nil,asset:URL(string:"https://github.com/Peppio1/MacSync-Public/releases/download/v0.1.1/MacSync-v0.1.1-macOS-universal.zip")))
    }
    func testBackupPreservesSnapshotAndSettings()throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        defer {try? FileManager.default.removeItem(at:root)}
        let state=root.appendingPathComponent("state"),source=root.appendingPathComponent("source"),target=root.appendingPathComponent("target")
        for path in [state,source,target] {try FileManager.default.createDirectory(at:path,withIntermediateDirectories:true)}
        let pair=MirrorPair(source:source.path,destination:target.path)
        try Data("a".utf8).write(to:target.appendingPathComponent("a.jpg"))
        do { let engine=try MirrorEngine(stateDirectory:state,transfer:.native,minimumStableAge:0);_=try engine.verifyArchive([pair]) }
        let settings=Data("{\"mirror\":true}".utf8)
        try settings.write(to:state.appendingPathComponent("settings.json"))
        let backup=try LiteUpdateBackup.create(in:state)
        XCTAssertEqual(try Data(contentsOf:backup.appendingPathComponent("settings.json")),settings)
        let db=try SnapshotDatabase(backup.appendingPathComponent("snapshot.sqlite3"))
        let live=try SnapshotDatabase(state.appendingPathComponent("snapshot.sqlite3"))
        XCTAssertEqual(try db.read(pair.id)?.entries,try live.read(pair.id)?.entries)
        XCTAssertEqual(try db.read(pair.id)?.verifiedAt,try live.read(pair.id)?.verifiedAt)
    }
}
