import XCTest
import Foundation
@testable import MacSyncLiteCore

final class SnapshotMirrorTests:XCTestCase {
    struct Lab {
        let base:URL
        let source:URL
        let target:URL
        let state:URL
        let pair:MirrorPair
    }
    private func lab(_ targetRoot:URL?=nil,_ body:(Lab)throws->Void)throws {
        let fm=FileManager.default
        let base=fm.temporaryDirectory.appendingPathComponent("MacSyncLiteTests-"+UUID().uuidString,isDirectory:true).resolvingSymlinksInPath()
        let source=base.appendingPathComponent("source",isDirectory:true)
        let state=base.appendingPathComponent("state",isDirectory:true)
        let target=(targetRoot ?? base).appendingPathComponent("target-"+UUID().uuidString,isDirectory:true)
        // Never create or clean a network fixture on the underlying local
        // directory after an unexpected SMB unmount.
        if let targetRoot {
            guard try VolumeFingerprint.read(at:targetRoot).fileSystem.lowercased()=="smbfs" else {
                throw LiteError.blocked("Required genuine SMB fixture is not mounted")
            }
        }
        defer {
            if targetRoot == nil || (try? VolumeFingerprint.read(at:targetRoot!).fileSystem.lowercased())=="smbfs" {
                try? fm.removeItem(at:target)
            }
            try? fm.removeItem(at:base)
        }
        for directory in [source,state,target] { try fm.createDirectory(at:directory,withIntermediateDirectories:true) }
        try body(Lab(base:base,source:source,target:target,state:state,pair:MirrorPair(source:source.path,destination:target.path)))
    }
    private func write(_ value:String,_ path:String,_ root:URL)throws {
        let url=root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        try Data(value.utf8).write(to:url)
    }
    private func read(_ path:String,_ root:URL)throws->String {
        try String(contentsOf:root.appendingPathComponent(path),encoding:.utf8)
    }
    private func engine(_ l:Lab,_ transfer:StageTransferEngine = .native)throws->MirrorEngine {
        try MirrorEngine(stateDirectory:l.state,transfer:transfer,minimumStableAge:0)
    }
    private func runCycle(_ engine:MirrorEngine,_ pairs:[MirrorPair],mirror:Bool=true,rectify:Bool=true)throws->MirrorResult {
        var scans:[MirrorEngine.ScanSide]=[]
        let result=try engine.synchronize(pairs,mirrorEnabled:mirror,rectifyNames:rectify,onScan:{scans.append($0)})
        XCTAssertFalse(scans.isEmpty)
        XCTAssertTrue(scans.allSatisfy{$0 == .source},"A synchronization must never invoke a full destination scan")
        return result
    }
    func testFreshInventoryInvalidatesDeferredSourceProof()throws {
        try lab { l in
            try write("original","uncertain.jpg",l.source)
            try write("stable","stable.jpg",l.source)
            do {
                let e=try engine(l)
                _=try e.verifyArchive([l.pair])
                _=try e.synchronize([l.pair],mirrorEnabled:false)
            }
            let dbURL=l.state.appendingPathComponent("snapshot.sqlite3")
            do {
                let db=try SnapshotDatabase(dbURL)
                let saved=try XCTUnwrap(db.read(l.pair.id))
                let previous=try XCTUnwrap(saved.entries["uncertain.jpg"])
                XCTAssertNotNil(previous.sourceProof)
                let intent=MutationIntent(pair:l.pair.id,path:"uncertain.jpg",kind:.copy,
                    previous:previous,source:try FileStamp(rawStat(l.source.appendingPathComponent("uncertain.jpg"))),
                    sourceParents:[:],bootSession:MutationIntent.currentBootSession())
                try db.beginMutation(intent)
                try db.markQuiescent(l.pair.id)
                try db.deferPending(l.pair.id)
            }
            do {
                let e=try engine(l)
                _=try e.scanDestinations([l.pair])
            }
            let db=try SnapshotDatabase(dbURL)
            let saved=try XCTUnwrap(db.read(l.pair.id))
            XCTAssertTrue(try db.deferred(l.pair.id).isEmpty)
            XCTAssertNil(saved.entries["uncertain.jpg"]?.sourceProof)
            XCTAssertNotNil(saved.entries["stable.jpg"]?.sourceProof)
            XCTAssertEqual(try read("uncertain.jpg",l.target),"original")
        }
    }

    func testFreshInventoryReplansDeferredCopyAndMirrorConverges()throws {
        try lab { l in
            try write("original","keep.jpg",l.source)
            try write("obsolete","obsolete.jpg",l.source)
            do {
                let e=try engine(l)
                _=try e.verifyArchive([l.pair])
                _=try e.synchronize([l.pair],mirrorEnabled:false)
            }
            let dbURL=l.state.appendingPathComponent("snapshot.sqlite3")
            do {
                let db=try SnapshotDatabase(dbURL)
                let saved=try XCTUnwrap(db.read(l.pair.id))
                let intent=MutationIntent(pair:l.pair.id,path:"keep.jpg",kind:.copy,
                    previous:try XCTUnwrap(saved.entries["keep.jpg"]),
                    source:try FileStamp(rawStat(l.source.appendingPathComponent("keep.jpg"))),
                    sourceParents:[:],bootSession:MutationIntent.currentBootSession())
                try db.beginMutation(intent)
                try db.markQuiescent(l.pair.id)
                try db.deferPending(l.pair.id)
            }
            try write("new source contents","keep.jpg",l.source)
            try write("divergent target","keep.jpg",l.target)
            try FileManager.default.removeItem(at:l.source.appendingPathComponent("obsolete.jpg"))
            let e=try engine(l)
            _=try e.scanDestinations([l.pair])
            let result=try e.synchronize([l.pair],mirrorEnabled:true,continueOnError:true)
            XCTAssertEqual(result.errors,0)
            XCTAssertEqual(result.deferredDeletions,0)
            XCTAssertEqual(try read("keep.jpg",l.target),"new source contents")
            XCTAssertFalse(FileManager.default.fileExists(atPath:l.target.appendingPathComponent("obsolete.jpg").path))
            let again=try e.synchronize([l.pair],mirrorEnabled:true,continueOnError:true)
            XCTAssertEqual(again.copied,0)
            XCTAssertEqual(again.deleted,0)
            XCTAssertEqual(again.errors,0)
        }
    }

    func testUnattendedDirtySnapshotCorrectiveInventory()throws {
        try lab { l in
            try write("original","keep.jpg",l.source)
            try write("obsolete","obsolete.jpg",l.source)
            do {
                let e=try engine(l)
                _=try e.verifyArchive([l.pair])
                _=try e.synchronize([l.pair],mirrorEnabled:false)
            }
            do {
                let db=try SnapshotDatabase(l.state.appendingPathComponent("snapshot.sqlite3"))
                try db.dirty(l.pair.id,true,reason:"[TEST_INTERRUPTION] Simulazione snapshot incerto")
                XCTAssertTrue(try XCTUnwrap(db.dirtyReason(l.pair.id)).contains("TEST_INTERRUPTION"))
            }
            try write("changed","keep.jpg",l.source)
            try FileManager.default.removeItem(at:l.source.appendingPathComponent("obsolete.jpg"))
            let e=try engine(l)
            var scans:[MirrorEngine.ScanSide]=[]
            let cycle=UUID()
            let result=try e.synchronize([l.pair],mirrorEnabled:true,continueOnError:true,onScan:{scans.append($0)},cycle:cycle)
            let warnings=try LiteFileHistory.events(stateDirectory:l.state,cycle:cycle,kind:.skipped)
            XCTAssertTrue(warnings.contains{$0.message.contains("RECOVERY_DIRTY_SNAPSHOT") && $0.message.contains("TEST_INTERRUPTION") && $0.sourceRoot==l.source.path && $0.destinationRoot==l.target.path})
            XCTAssertEqual(scans.filter{$0 == .destination}.count,1)
            XCTAssertEqual(result.errors,0)
            XCTAssertEqual(try read("keep.jpg",l.target),"changed")
            XCTAssertFalse(FileManager.default.fileExists(atPath:l.target.appendingPathComponent("obsolete.jpg").path))
            let again=try runCycle(e,[l.pair])
            XCTAssertEqual(again.copied,0)
            XCTAssertEqual(again.deleted,0)
        }
    }

    private func persistentScenario(_ l:Lab,transfer:StageTransferEngine)throws {
        try write("initial","existing.jpg",l.source)
        try write("old","obsolete/old.jpg",l.target)
        do {
            let e=try engine(l,transfer)
            var sides:[MirrorEngine.ScanSide]=[]
            let audit=try e.verifyArchive([l.pair],onScan:{sides.append($0)})
            XCTAssertEqual(sides,[.source,.destination])
            XCTAssertEqual(audit.destinationEntries,2)
            let first=try runCycle(e,[l.pair])
            XCTAssertEqual(first.copied,1)
            XCTAssertEqual(first.deleted,2)
            XCTAssertEqual(first.destinationEntries,1)
        }
        let dbURL=l.state.appendingPathComponent("snapshot.sqlite3")
        var verified:Date?
        do {
            let db=try SnapshotDatabase(dbURL)
            let saved=try XCTUnwrap(db.read(l.pair.id))
            XCTAssertFalse(saved.dirty)
            XCTAssertEqual(Set(saved.entries.keys),["existing.jpg"])
            XCTAssertNotNil(saved.entries["existing.jpg"]?.sourceProof)
            verified=saved.verifiedAt
        }
        // A new engine instance simulates restarting the application.
        try write("changed and longer","existing.jpg",l.source)
        try write("new","nested/new.jpg",l.source)
        try FileManager.default.createDirectory(at:l.source.appendingPathComponent("empty"),withIntermediateDirectories:true)
        do {
            let e=try engine(l,transfer)
            let delta=try runCycle(e,[l.pair])
            XCTAssertEqual(delta.copied,2)
            XCTAssertEqual(delta.createdDirectories,2)
            XCTAssertEqual(delta.destinationEntries,4)
            XCTAssertEqual(try read("existing.jpg",l.target),"changed and longer")
            XCTAssertEqual(try read("nested/new.jpg",l.target),"new")
            let noop=try runCycle(e,[l.pair])
            XCTAssertEqual(noop.copied,0);XCTAssertEqual(noop.deleted,0)
            XCTAssertEqual(noop.createdDirectories,0)
            try FileManager.default.removeItem(at:l.source.appendingPathComponent("nested"))
            try FileManager.default.removeItem(at:l.source.appendingPathComponent("empty"))
            let deletion=try runCycle(e,[l.pair])
            XCTAssertEqual(deletion.deleted,3)
            XCTAssertEqual(deletion.destinationEntries,1)
            XCTAssertFalse(FileManager.default.fileExists(atPath:l.target.appendingPathComponent("nested").path))
        }
        let db=try SnapshotDatabase(dbURL)
        let last=try XCTUnwrap(db.read(l.pair.id))
        XCTAssertEqual(last.verifiedAt,verified)
        XCTAssertFalse(last.dirty)
        XCTAssertEqual(Set(last.entries.keys),["existing.jpg"])
        XCTAssertEqual(last.entries["existing.jpg"]?.target,try FileStamp(rawStat(l.target.appendingPathComponent("existing.jpg"))))
        print("LITE_SNAPSHOT_PERSISTENCE full_destination_scans=1 sync_destination_scans=0 restart=true additions=true modifications=true deletions=true")
    }
    func testSeparateScansAndCumulativeTotals()throws {
        try lab{l in
            try write("12345","album/a.jpg",l.source)
            try write("123","extra.jpg",l.target)
            let e=try engine(l)
            let source=try e.scanSources([l.pair])
            XCTAssertEqual(source.sourceTotals,ArchiveTotals(files:1,folders:1,bytes:5))
            XCTAssertNil(source.destinationTotals)
            XCTAssertThrowsError(try e.synchronize([l.pair],mirrorEnabled:false))
            var sides:[MirrorEngine.ScanSide]=[]
            let baseline=try e.scanDestinations([l.pair],onScan:{sides.append($0)})
            XCTAssertEqual(sides,[.source,.destination])
            XCTAssertEqual(baseline.destinationTotals,ArchiveTotals(files:1,folders:0,bytes:3))
            let delta=try e.synchronize([l.pair],mirrorEnabled:false)
            XCTAssertEqual(delta.newFiles,1);XCTAssertEqual(delta.updatedFiles,0)
            sides=[]
            let next=try e.scanDestinations([l.pair],onScan:{sides.append($0)})
            XCTAssertEqual(sides,[.destination])
            XCTAssertNil(next.sourceTotals)
            XCTAssertEqual(next.destinationTotals,ArchiveTotals(files:2,folders:1,bytes:8))
            XCTAssertEqual(try e.synchronize([l.pair],mirrorEnabled:false).copied,0)
            try write("123456","album/a.jpg",l.source)
            let update=try e.synchronize([l.pair],mirrorEnabled:false)
            XCTAssertEqual(update.updatedFiles,1);XCTAssertEqual(update.newFiles,0)
            try FileManager.default.removeItem(at:l.target)
            XCTAssertEqual(try e.scanSources([l.pair]).sourceTotals,ArchiveTotals(files:1,folders:1,bytes:6))
        }
    }
    func testConfirmedFileHistoryAndPagination()throws {
        try lab{l in
            try write("a","album/a.jpg",l.source)
            try write("old","obsolete.jpg",l.target)
            let e=try engine(l)
            _=try e.verifyArchive([l.pair])
            let cycle=UUID()
            let delta=try e.synchronize([l.pair],mirrorEnabled:true,cycle:cycle)
            XCTAssertEqual(delta.newFiles,1)
            let first=try LiteFileHistory.events(stateDirectory:l.state,cycle:cycle,kind:.new,limit:1)
            XCTAssertEqual(first.count,1)
            let second=try LiteFileHistory.events(stateDirectory:l.state,cycle:cycle,kind:.new,offset:1,limit:1)
            XCTAssertEqual(second.first?.path,"album/a.jpg")
            XCTAssertEqual(second.first?.destinationURL,l.target.appendingPathComponent("album/a.jpg"))
            XCTAssertEqual(try LiteFileHistory.events(stateDirectory:l.state,cycle:cycle,kind:.deleted).first?.path,"obsolete.jpg")
            try write("updated","album/a.jpg",l.source)
            let next=UUID()
            _=try e.synchronize([l.pair],mirrorEnabled:true,cycle:next,retainedCycles:[cycle])
            XCTAssertEqual(try LiteFileHistory.events(stateDirectory:l.state,cycle:next,kind:.updated).first?.bytes,7)
            XCTAssertEqual(try LiteFileHistory.events(stateDirectory:l.state,cycle:cycle,kind:.new).count,2)
            XCTAssertNotNil(try LiteFileHistory.expectedDestination(stateDirectory:l.state,pair:l.pair))
        }
    }
    func testPersistentDeltaWithoutDestinationScan()throws {
        try lab{try persistentScenario($0,transfer:.native)}
    }
    func testMirrorDisabledPreservesExtrasAndSnapshot()throws {
        try lab{l in
            try write("extra","extra.jpg",l.target)
            let e=try engine(l)
            _=try e.verifyArchive([l.pair])
            let result=try runCycle(e,[l.pair],mirror:false)
            XCTAssertEqual(result.deleted,0);XCTAssertEqual(result.destinationEntries,1)
            XCTAssertEqual(try read("extra.jpg",l.target),"extra")
        }
    }
    func testNoBaselineAndDirtySnapshotBlockAllMutations()throws {
        try lab{l in
            try write("new","new.jpg",l.source)
            do {
                let e=try engine(l)
                XCTAssertThrowsError(try e.synchronize([l.pair],mirrorEnabled:true))
                _=try e.verifyArchive([l.pair])
            }
            do {
                let db=try SnapshotDatabase(l.state.appendingPathComponent("snapshot.sqlite3"))
                try db.dirty(l.pair.id,true)
            }
            let e=try engine(l)
            XCTAssertThrowsError(try e.synchronize([l.pair],mirrorEnabled:true))
            XCTAssertFalse(FileManager.default.fileExists(atPath:l.target.appendingPathComponent("new.jpg").path))
            _=try e.verifyArchive([l.pair])
            XCTAssertEqual(try runCycle(e,[l.pair]).copied,1)
        }
    }
    func testCompleteMutationClearsOnlyItsOwnIntent()throws {
        try lab{l in
            try write("a","a.jpg",l.target)
            do { let e=try engine(l);_=try e.verifyArchive([l.pair]) }
            let db=try SnapshotDatabase(l.state.appendingPathComponent("snapshot.sqlite3"))
            let entry=try XCTUnwrap(db.read(l.pair.id)?.entries["a.jpg"])
            try db.dirty(l.pair.id,true)
            try db.complete(l.pair.id,path:"a.jpg",entry:entry)
            XCTAssertEqual(try db.read(l.pair.id)?.dirty,false)
            try db.dirty(l.pair.id,true)
            XCTAssertEqual(try db.read(l.pair.id)?.dirty,true)
            XCTAssertEqual(try db.read(l.pair.id)?.entries["a.jpg"],entry)
        }
    }
    func testEmptySourceAndIncompleteScanDoNotDelete()throws {
        try lab{l in
            try write("old","old.jpg",l.target)
            let e=try engine(l)
            _=try e.verifyArchive([l.pair])
            XCTAssertThrowsError(try e.synchronize([l.pair],mirrorEnabled:true))
            try FileManager.default.createSymbolicLink(at:l.source.appendingPathComponent("unsafe"),withDestinationURL:l.target)
            XCTAssertThrowsError(try e.synchronize([l.pair],mirrorEnabled:true))
            XCTAssertEqual(try read("old.jpg",l.target),"old")
        }
    }
    func testSourceRectificationAndNestedNames()throws {
        try lab{l in
            try write("new","Album./photo.jpg ",l.source)
            let e=try engine(l)
            _=try e.verifyArchive([l.pair])
            let delta=try runCycle(e,[l.pair])
            XCTAssertEqual(delta.renamed,2)
            XCTAssertEqual(try read("Album-/photo.jpg",l.source),"new")
            XCTAssertEqual(try read("Album-/photo.jpg",l.target),"new")
            XCTAssertEqual(try runCycle(e,[l.pair]).copied,0)
        }
    }
    func testCollisionGetsFirstFreeSuffix()throws {
        try lab{l in
            try write("a","photo.jpg ",l.source)
            try write("b","photo.jpg",l.source)
            try write("c","photo(1).jpg",l.source)
            try write("d","Album./nested.jpg ",l.source)
            try write("e","Album-/keep.jpg",l.source)
            let e=try engine(l)
            _=try e.verifyArchive([l.pair])
            let delta=try runCycle(e,[l.pair])
            XCTAssertEqual(delta.renamed,3)
            XCTAssertEqual(try read("photo(2).jpg",l.source),"a")
            XCTAssertEqual(try read("photo.jpg",l.target),"b")
            XCTAssertEqual(try read("photo(1).jpg",l.target),"c")
            XCTAssertEqual(try read("photo(2).jpg",l.target),"a")
            XCTAssertEqual(try read("Album-(1)/nested.jpg",l.target),"d")
            XCTAssertEqual(try read("Album-/keep.jpg",l.target),"e")
            XCTAssertEqual(try runCycle(e,[l.pair]).copied,0)
        }
    }
    func testIncompletePairsAndAuthoritativeDeletion()throws {
        try lab{l in
            let fm=FileManager.default
            let sourceOnly=l.base.appendingPathComponent("source-only")
            let targetOnly=l.base.appendingPathComponent("target-only")
            try fm.createDirectory(at:sourceOnly,withIntermediateDirectories:true)
            try fm.createDirectory(at:targetOnly,withIntermediateDirectories:true)
            try write("s","solo.jpg",sourceOnly);try write("t","solo.jpg",targetOnly)
            try write("keep","keep.jpg",l.source)
            try write("old","old.jpg",l.target)
            let empty=MirrorPair(source:"",destination:""),src=MirrorPair(source:sourceOnly.path,destination:""),dst=MirrorPair(source:"",destination:targetOnly.path)
            let pairs=[empty,l.pair,src,dst]
            let e=try engine(l)
            XCTAssertEqual(try e.scanSources(pairs).sourceTotals?.files,2)
            let audit=try e.scanDestinations(pairs)
            XCTAssertEqual(audit.destinationTotals?.files,2)
            XCTAssertEqual(audit.destinationCapacity?.count,1)
            // Externally replaced since inventory, but absent from source.
            try write("externally modified","old.jpg",l.target)
            XCTAssertEqual(try runCycle(e,pairs).deleted,1)
            XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent("old.jpg").path))
            XCTAssertEqual(try read("solo.jpg",targetOnly),"t")
            XCTAssertEqual(try read("keep.jpg",l.target),"keep")
        }
    }
    func testExternallyChangedTargetIsNotOverwritten()throws {
        try lab{l in
            try write("original","keep.jpg",l.source)
            let e=try engine(l)
            _=try e.verifyArchive([l.pair]);_=try runCycle(e,[l.pair])
            try write("external change","keep.jpg",l.target)
            try write("new source","keep.jpg",l.source)
            XCTAssertThrowsError(try e.synchronize([l.pair],mirrorEnabled:true))
            XCTAssertEqual(try read("keep.jpg",l.target),"external change")
        }
    }
    func testRootReplacementAndOverlapsBlock()throws {
        try lab{l in
            let e=try engine(l)
            _=try e.verifyArchive([l.pair])
            try FileManager.default.moveItem(at:l.target,to:l.base.appendingPathComponent("original-target"))
            try FileManager.default.createDirectory(at:l.target,withIntermediateDirectories:false)
            try write("new","new.jpg",l.source)
            XCTAssertThrowsError(try e.synchronize([l.pair],mirrorEnabled:true))
            XCTAssertThrowsError(try e.verifyArchive([l.pair]))
            XCTAssertThrowsError(try e.verifyArchive([l.pair,MirrorPair(source:l.source.path,destination:l.target.path)]))
        }
    }
    func testCopiesAcrossPairsPrecedeDeletes()throws {
        try lab{a in try lab{b in
            try write("stay","stay.jpg",a.source)
            try write("move","folder/photo.jpg",a.source)
            let e=try engine(a)
            let pairs=[a.pair,b.pair]
            _=try e.verifyArchive(pairs);_=try runCycle(e,pairs)
            try FileManager.default.moveItem(at:a.source.appendingPathComponent("folder"),to:b.source.appendingPathComponent("folder"))
            let delta=try runCycle(e,pairs)
            XCTAssertEqual(delta.copied,1)
            XCTAssertEqual(delta.deleted,2)
            XCTAssertEqual(try read("folder/photo.jpg",b.target),"move")
            XCTAssertFalse(FileManager.default.fileExists(atPath:a.target.appendingPathComponent("folder").path))
        }}
    }
    func testProcessLockPreventsConcurrentEngine()throws {
        try lab{l in
            let e=try engine(l)
            XCTAssertThrowsError(try engine(l))
            withExtendedLifetime(e) { }
        }
    }
    func testActualSMBRemountPreservesSnapshot()throws {
        let env=ProcessInfo.processInfo.environment
        guard env["MACSYNC_TEST_SMB_HOST"]=="127.0.0.1",
              env["MACSYNC_TEST_SMB_SHARE"]=="MacSyncCI",
              let mountPath=env["MACSYNC_TEST_SMB_MOUNT"],
              let fixturePath=env["MACSYNC_TEST_SMB_ROOT"],
              let runner=env["RUNNER_TEMP"],
              let executable=env["MACSYNC_LITE_TEST_RCLONE"] else {
            if env["MACSYNC_LITE_REQUIRE_SMB"]=="1" {XCTFail("Required disposable SMB fixture absent");return}
            throw XCTSkip("Disposable SMB fixture not requested")
        }
        let root=URL(fileURLWithPath:mountPath,isDirectory:true)
        let fixture=URL(fileURLWithPath:fixturePath,isDirectory:true)
        guard fixture.lastPathComponent=="macsync-smb-fixture",
              fixture.path.hasPrefix(runner+"/"),
              root.path==fixture.appendingPathComponent("mounted").path,
              try VolumeFingerprint.read(at:root).fileSystem.lowercased()=="smbfs" else {
            XCTFail("Unexpected disposable SMB fixture");return
        }
        func run(_ binary:String,_ args:[String])throws->Int32 {
            let process=Process()
            process.executableURL=URL(fileURLWithPath:binary)
            process.arguments=args
            process.standardOutput=FileHandle.nullDevice
            process.standardError=FileHandle.nullDevice
            process.standardInput=FileHandle.nullDevice
            try process.run();process.waitUntilExit()
            return process.terminationStatus
        }
        let auth=try String(contentsOf:fixture.appendingPathComponent("smbclient-auth"),encoding:.utf8)
        let fields=auth.split(separator:"\n").map(String.init)
        let user=String(try XCTUnwrap(fields.first{$0.hasPrefix("username = ")}).dropFirst("username = ".count))
        let password=String(try XCTUnwrap(fields.first{$0.hasPrefix("password = ")}).dropFirst("password = ".count))
        try lab(root){l in
            try write("keep","keep.jpg",l.source)
            try write("old","old.jpg",l.source)
            let e=try engine(l,.rclone(URL(fileURLWithPath:executable)))
            _=try e.verifyArchive([l.pair])
            XCTAssertEqual(try runCycle(e,[l.pair]).copied,2)
            let db=try SnapshotDatabase(l.state.appendingPathComponent("snapshot.sqlite3"))
            let before=try XCTUnwrap(db.read(l.pair.id))
            let binding=try DirectoryBinding.read(l.target)
            guard try run("/sbin/umount",[root.path])==0,
                  try VolumeFingerprint.read(at:root).fileSystem.lowercased() != "smbfs" else {
                throw LiteError.blocked("Disposable SMB unmount not confirmed")
            }
            try write("new","new.jpg",l.source)
            try FileManager.default.removeItem(at:l.source.appendingPathComponent("old.jpg"))
            XCTAssertThrowsError(try e.synchronize([l.pair],mirrorEnabled:true))
            let offline=try XCTUnwrap(db.read(l.pair.id))
            XCTAssertEqual(offline.entries,before.entries)
            XCTAssertEqual(offline.verifiedAt,before.verifiedAt)
            XCTAssertFalse(offline.dirty)
            // The disposable server/client session may need a short time
            // to settle after unmount. Retry only the mount, never the mirror.
            // No raw mount stderr or credential is printed.
            var mounted=false
            for attempt in 1...3 {
                if (try? VolumeFingerprint.read(at:root).fileSystem.lowercased())=="smbfs" {
                    mounted=true;break
                }
                let first=try run("/sbin/mount_smbfs",["-f","0666","-d","0777","-N","//\(user)@127.0.0.1/MacSyncCI",root.path])
                var last=first
                if first != 0,(try? VolumeFingerprint.read(at:root).fileSystem.lowercased()) != "smbfs" {
                    last=try run("/sbin/mount_smbfs",["-f","0666","-d","0777","//\(user):\(password)@127.0.0.1/MacSyncCI",root.path])
                }
                if (try? VolumeFingerprint.read(at:root).fileSystem.lowercased())=="smbfs" {
                    mounted=true;break
                }
                print("LITE_SMB_REMOUNT_RETRY attempt=\(attempt) exit=\(last)")
                if attempt<3 {Thread.sleep(forTimeInterval:2)}
            }
            guard mounted,try DirectoryBinding.read(l.target)==binding else {
                throw LiteError.blocked("Disposable SMB remount or original directory identity not confirmed")
            }
            let resumed=try runCycle(e,[l.pair])
            XCTAssertEqual(resumed.copied,1)
            XCTAssertEqual(resumed.deleted,1)
            XCTAssertEqual(try read("new.jpg",l.target),"new")
            XCTAssertEqual(try read("keep.jpg",l.target),"keep")
            XCTAssertFalse(FileManager.default.fileExists(atPath:l.target.appendingPathComponent("old.jpg").path))
            let after=try XCTUnwrap(db.read(l.pair.id))
            XCTAssertEqual(after.verifiedAt,before.verifiedAt)
            XCTAssertFalse(after.dirty)
            XCTAssertEqual(Set(after.entries.keys),["keep.jpg","new.jpg"])
            print("LITE_SMB_REMOUNT offline_preserved=true resumed=true destination_rescan=false")
        }
    }
    func testActualSMBAndRclonePersistentDelta()throws {
        let env=ProcessInfo.processInfo.environment
        guard env["MACSYNC_TEST_SMB_HOST"]=="127.0.0.1",
              env["MACSYNC_TEST_SMB_SHARE"]=="MacSyncCI",
              let mount=env["MACSYNC_TEST_SMB_MOUNT"],
              let executable=env["MACSYNC_LITE_TEST_RCLONE"] else {
            if env["MACSYNC_LITE_REQUIRE_SMB"]=="1" {XCTFail("Required disposable SMB fixture absent");return}
            throw XCTSkip("Disposable SMB fixture not requested")
        }
        let root=URL(fileURLWithPath:mount,isDirectory:true)
        guard try VolumeFingerprint.read(at:root).fileSystem.lowercased()=="smbfs" else {
            throw LiteError.blocked("Required genuine SMB fixture is not mounted")
        }
        try lab(root){try persistentScenario($0,transfer:.rclone(URL(fileURLWithPath:executable)))}
        print("LITE_SMB_TRANSFER engine=rclone-direct snapshot_commit=per_operation")
        print("LITE_SMB_REAL passed=true")
    }

    func testResetLeavesSynchronizedFilesUntouched()throws{
        try lab{l in
            try write("source","keep.jpg",l.source)
            try write("target","keep.jpg",l.target)
            do{
                let engine=try engine(l)
                _=try engine.verifyArchive([l.pair])
            }
            let fm=FileManager.default
            try Data([1]).write(to:l.state.appendingPathComponent("settings.json"))
            XCTAssertThrowsError(try LiteFactoryReset.schedule(in:l.state,configuredPaths:[l.base.path]))
            try LiteFactoryReset.schedule(in:l.state,configuredPaths:[l.source.path,l.target.path])
            XCTAssertTrue(try LiteFactoryReset.completeIfScheduled(in:l.state))
            XCTAssertEqual(try read("keep.jpg",l.source),"source")
            XCTAssertEqual(try read("keep.jpg",l.target),"target")
            XCTAssertFalse(fm.fileExists(atPath:l.state.appendingPathComponent("snapshot.sqlite3").path))
            XCTAssertFalse(fm.fileExists(atPath:l.state.appendingPathComponent("settings.json").path))
            XCTAssertFalse(try LiteFactoryReset.completeIfScheduled(in:l.state))
        }
    }
    func testUnavailablePairDoesNotBlockOtherCopies()throws{
        try lab{l in try lab{other in
            try write("first","first.jpg",l.source)
            try write("other","second.jpg",other.source)
            let e=try engine(l)
            _=try e.verifyArchive([l.pair,other.pair])
            try FileManager.default.removeItem(at:other.target)
            let delta=try e.synchronize([l.pair,other.pair],mirrorEnabled:true,continueOnError:true)
            XCTAssertEqual(delta.copied,1)
            XCTAssertEqual(delta.errors,1)
            XCTAssertEqual(try read("first.jpg",l.target),"first")
        }}
    }
    func testConfigurableEmptySourceProtection()throws{
        try lab{l in
            try write("old","old.jpg",l.target)
            let e=try engine(l)
            _=try e.verifyArchive([l.pair])
            let guarded=try e.synchronize([l.pair],mirrorEnabled:true,continueOnError:true)
            XCTAssertEqual(guarded.deleted,0)
            XCTAssertEqual(guarded.deferredDeletions,1)
            var protections=LiteMirrorProtection();protections.protectEmptySource=false
            let allowed=try e.synchronize([l.pair],mirrorEnabled:true,protection:protections,continueOnError:true)
            XCTAssertEqual(allowed.deleted,1)
        }
    }

    func testDetailedLogExportEscapesAndReadsEvents()throws{
        try lab{l in
            try write("data","file.jpg",l.source)
            let engine=try engine(l)
            _=try engine.verifyArchive([l.pair])
            let cycle=UUID()
            let value=try engine.synchronize([l.pair],mirrorEnabled:true,cycle:cycle)
            XCTAssertEqual(value.sourceTotals,ArchiveTotals(files:1,folders:0,bytes:4))
            var events:[LiteFileEvent]=[]
            try LiteLogExport.details(stateDirectory:l.state,cycle:cycle){events.append($0)}
            XCTAssertEqual(events.count,1)
            XCTAssertEqual(events.first?.path,"file.jpg")
            XCTAssertEqual(LiteLogExport.quote("=SUM(1)"),"\"'=SUM(1)\"")
            XCTAssertEqual(LiteLogExport.quote("  +x"),"\"'  +x\"")
            XCTAssertEqual(LiteLogExport.quote("a;\"b"),"\"a;\"\"b\"")
        }
    }
}
