import Foundation
import XCTest
import SQLite3
import Darwin
@testable import MacSyncLiteCore

/// Short supplementary regressions based on the original MacSync transfer tests.
/// All files and SMB folders are disposable, never the user's archive.
final class TransferSupplementTests:XCTestCase {
    private struct Lab {
        let base:URL, source:URL, target:URL, state:URL
        let pair:MirrorPair
    }
    private func lab(_ root:URL?=nil,_ body:(Lab)throws->Void)throws {
        let fm=FileManager.default
        let base=fm.temporaryDirectory.appendingPathComponent("lite-transfer-"+UUID().uuidString).resolvingSymlinksInPath()
        let source=base.appendingPathComponent("source"),target=(root ?? base).appendingPathComponent("lite-transfer-"+UUID().uuidString)
        let l=Lab(base:base,source:source,target:target,state:base.appendingPathComponent("state"),pair:MirrorPair(source:source.path,destination:target.path))
        if let root {
            guard try VolumeFingerprint.read(at:root).fileSystem.lowercased()=="smbfs" else {
                throw LiteError.blocked("Required genuine SMB fixture is not mounted")
            }
        }
        defer {
            if root == nil || (try? VolumeFingerprint.read(at:root!).fileSystem.lowercased())=="smbfs" {
                try? fm.removeItem(at:l.target)
            }
            try? fm.removeItem(at:base)
        }
        for path in [l.source,l.target,l.state]{try fm.createDirectory(at:path,withIntermediateDirectories:true)}
        try body(l)
    }
    private func write(_ data:Data,_ path:String,under root:URL,mtime:Date?=nil)throws {
        let u=root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at:u.deletingLastPathComponent(),withIntermediateDirectories:true)
        try data.write(to:u)
        if let mtime{try FileManager.default.setAttributes([.modificationDate:mtime],ofItemAtPath:u.path)}
    }
    private func engine(_ l:Lab,_ transfer:StageTransferEngine)throws->MirrorEngine {
        try MirrorEngine(stateDirectory:l.state,transfer:transfer,minimumStableAge:0)
    }
    // Only the disposable local fixture receives a synthetic estimate.
    // The shared hosted runner may legitimately be below the 15% reserve.
    // Check actual free space before substituting the isolated test budget.
    // The real SMB budget and dedicated production capacity tests stay intact.
    private func localFixtureBudget(_ l:Lab)throws {
        let volume=try VolumeFingerprint.read(at:l.target)
        guard !volume.isNetworkVolume else{return}
        let measured=try XCTUnwrap(DestinationCapacity.measure(root:l.target,volume:volume))
        guard measured.measuredFreeBytes>=100_000_000 else{throw LiteError.blocked("Local test fixture needs at least 100 MB of real free space")}
        let db=try SnapshotDatabase(l.state.appendingPathComponent("snapshot.sqlite3"))
        try db.saveCapacities([DestinationCapacity(key:DestinationCapacity.key(for:volume),network:false,volume:"disposable-local-test",totalBytes:100_000_000,measuredFreeBytes:90_000_000,estimatedFreeBytes:90_000_000,measuredAt:Date())])
    }
    private func sync(_ e:MirrorEngine,_ pairs:[MirrorPair],cycle:UUID?=nil)throws->MirrorResult{
        var sides:[MirrorEngine.ScanSide]=[]
        let result=try e.synchronize(pairs,mirrorEnabled:true,onScan:{sides.append($0)},cycle:cycle)
        XCTAssertFalse(sides.isEmpty)
        XCTAssertTrue(sides.allSatisfy{$0 == .source})
        return result
    }
    private func smb()throws->(URL,URL){
        let env=ProcessInfo.processInfo.environment
        guard env["MACSYNC_TEST_SMB_HOST"]=="127.0.0.1",env["MACSYNC_TEST_SMB_SHARE"]=="MacSyncCI",
              let mount=env["MACSYNC_TEST_SMB_MOUNT"],let helper=env["MACSYNC_LITE_TEST_RCLONE"] else{
            if env["MACSYNC_LITE_REQUIRE_SMB"]=="1"{throw LiteError.blocked("Required isolated SMB fixture absent")}
            throw XCTSkip("Disposable SMB fixture not requested")
        }
        let root=URL(fileURLWithPath:mount,isDirectory:true)
        guard try VolumeFingerprint.read(at:root).fileSystem.lowercased()=="smbfs" else {
            throw LiteError.blocked("Required genuine SMB fixture is not mounted")
        }
        return (root,URL(fileURLWithPath:helper))
    }
    func testOriginalTransferArgumentsAndStats(){
        let src=URL(fileURLWithPath:"/tmp/Foto àè con spazi.psd")
        let dst=URL(fileURLWithPath:"/Volumes/share/Foto àè con spazi.psd")
        // Exact argument sequence from MacSync v0.19.9.
        let original=["copyto","--config","/dev/null","--no-traverse","--ignore-times",
                      "--retries","1","--low-level-retries","1","--multi-thread-streams","0",
                      "--local-no-clone","--buffer-size","16Mi","--use-json-log","--stats","1s",
                      "--stats-log-level","INFO","--log-level","INFO"]
        XCTAssertEqual(StageTransferEngine.directArguments(source:src,destination:dst,newFile:true),original+["--immutable","--",src.path,dst.path])
        XCTAssertEqual(StageTransferEngine.directArguments(source:src,destination:dst,newFile:false),original+["--",src.path,dst.path])
        let parsed=StageTransferEngine.parseStats(Data(#"{"stats":{"bytes":42,"elapsedTime":2.5}}"#.utf8))
        XCTAssertEqual(parsed?.0,42);XCTAssertEqual(parsed?.1,2.5)
        XCTAssertNil(StageTransferEngine.parseStats(Data("invalid".utf8)))
        XCTAssertNil(StageTransferEngine.parseStats(Data(#"{"stats":{"bytes":10,"elapsedTime":0}}"#.utf8)))
    }
    private final class CancelFlag:@unchecked Sendable{
        private let lock=NSLock()
        private var value=false
        func cancel(){lock.lock();value=true;lock.unlock()}
        var active:Bool{lock.lock();defer{lock.unlock()};return !value}
    }
    func testSilentAndStubbornTransferCancellation()throws{
        try lab{l in
            for ignoresTerm in [false,true]{
                let helper=l.base.appendingPathComponent("silent-\(ignoresTerm)")
                let script="#!/bin/sh\n"+(ignoresTerm ? "trap '' TERM\n":"")+"exec /bin/sleep 12\n"
                try script.write(to:helper,atomically:true,encoding:.utf8)
                try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:helper.path)
                let flag=CancelFlag(),started=ProcessInfo.processInfo.systemUptime
                DispatchQueue.global().asyncAfter(deadline:.now()+0.2){flag.cancel()}
                XCTAssertThrowsError(try StageTransferEngine.rcloneDirect(helper).pathOperation("mkdir",url:l.target,shouldContinue:{flag.active})){error in
                    guard case SeedVerificationError.cancelled=error else{XCTFail("Unexpected \(error)");return}
                }
                XCTAssertLessThan(ProcessInfo.processInfo.systemUptime-started,5.0)
            }
        }
    }
    func testActualSMBSameSizePSDUpdateAndFailureRecovery()throws{
        let (root,helper)=try smb()
        try lab(root){l in
            let name="album/Foto àè con spazi.psd",date=Date(timeIntervalSince1970:1700000000)
            let first=Data(repeating:0x25,count:2_000_000),second=Data(repeating:0x42,count:2_000_000),third=Data(repeating:0x68,count:3_000_000)
            let dst=l.target.appendingPathComponent(name)
            try write(first,name,under:l.source,mtime:date)
            do{
                let e=try engine(l,.rclone(helper))
                _=try e.verifyArchive([l.pair])
                XCTAssertEqual(try sync(e,[l.pair]).newFiles,1)
                XCTAssertEqual(try Data(contentsOf:dst),first)
                // Same length and restored mtime: the local source proof must
                // still notice the change (ctime/inode metadata).
                try write(second,name,under:l.source,mtime:date)
                XCTAssertEqual(try sync(e,[l.pair]).updatedFiles,1)
                XCTAssertEqual(try Data(contentsOf:dst),second)
                XCTAssertEqual(try sync(e,[l.pair]).copied,0)
            }
            try write(third,name,under:l.source)
            let failed=UUID()
            do{
                let e=try engine(l,.rclone(l.base.appendingPathComponent("missing-rclone")))
                XCTAssertThrowsError(try sync(e,[l.pair],cycle:failed))
                XCTAssertEqual(try Data(contentsOf:dst),second)
                XCTAssertThrowsError(try sync(e,[l.pair]))
            }
            XCTAssertTrue(try LiteFileHistory.events(stateDirectory:l.state,cycle:failed,kind:.updated).isEmpty)
            XCTAssertFalse(try LiteFileHistory.events(stateDirectory:l.state,cycle:failed,kind:.error).isEmpty)
            do{
                let e=try engine(l,.rclone(helper))
                // Missing helper left the previous version intact: retry without audit.
                XCTAssertEqual(try sync(e,[l.pair]).updatedFiles,1)
                XCTAssertEqual(try Data(contentsOf:dst),third)
                XCTAssertEqual(try sync(e,[l.pair]).copied,0)
            }
        }
        print("LITE_SUPPLEMENT_SMB same_size_update=true unicode=true failed_copy_preserved=true recovered=true")
    }
    func testActualSMBMoveBetweenPairsFailureBeforeDeletion()throws{
        let (root,helper)=try smb()
        try lab(root){a in try lab(root){b in
            let bytes=Data(repeating:0x35,count:1_000_000)
            try write(Data([1]),"stay.jpg",under:a.source)
            try write(bytes,"album/file.dng",under:a.source)
            try FileManager.default.createDirectory(at:b.source.appendingPathComponent("album"),withIntermediateDirectories:true)
            let pairs=[a.pair,b.pair]
            do{
                let e=try engine(a,.rclone(helper))
                _=try e.verifyArchive(pairs);_=try sync(e,pairs)
            }
            try FileManager.default.removeItem(at:b.source.appendingPathComponent("album"))
            try FileManager.default.moveItem(at:a.source.appendingPathComponent("album"),to:b.source.appendingPathComponent("album"))
            do{
                let e=try engine(a,.rclone(a.base.appendingPathComponent("missing-rclone")))
                XCTAssertThrowsError(try sync(e,pairs))
                XCTAssertEqual(try Data(contentsOf:a.target.appendingPathComponent("album/file.dng")),bytes)
            }
            do{
                let e=try engine(a,.rclone(helper))
                // Retry the failed copy using the existing snapshot.
                _=try sync(e,pairs)
                XCTAssertEqual(try Data(contentsOf:b.target.appendingPathComponent("album/file.dng")),bytes)
                XCTAssertFalse(FileManager.default.fileExists(atPath:a.target.appendingPathComponent("album").path))
            }
        }}
        print("LITE_SUPPLEMENT_MOVE copy_before_delete=true failed_destination_preserves_previous=true")
    }
    func testActualSMBNonRecursiveDeleteAndImmutableCopy()throws{
        let (root,helper)=try smb()
        try lab(root){l in
            let direct=StageTransferEngine.rcloneDirect(helper)
            let folder=l.target.appendingPathComponent("protected")
            try direct.pathOperation("mkdir",url:folder,shouldContinue:{true})
            let target=folder.appendingPathComponent("unknown.jpg")
            let old=Data([1,2,3]),new=Data([4,5,6,7])
            try old.write(to:target)
            let src=l.source.appendingPathComponent("new.jpg")
            try new.write(to:src)
            XCTAssertThrowsError(try direct.pathOperation("rmdir",url:folder,shouldContinue:{true}))
            XCTAssertEqual(try Data(contentsOf:target),old)
            XCTAssertThrowsError(try direct.copyDirect(source:src,destination:target,newFile:true,shouldContinue:{true},progress:{_,_ in}))
            XCTAssertEqual(try Data(contentsOf:target),old)
            XCTAssertThrowsError(try direct.pathOperation("purge",url:folder,shouldContinue:{true}))
            XCTAssertEqual(try Data(contentsOf:target),old)
        }
        print("LITE_SUPPLEMENT_DELETE nonrecursive=true immutable=true")
    }

    func testActualSMBNoTechnicalStagingOrNativeFallback()throws{
        let (root,helper)=try smb()
        try lab(root){l in
            let fm=FileManager.default
            let tech=l.target.appendingPathComponent(".macsync-lite-staging")
            let oldTech=l.target.appendingPathComponent(".macsync-staging/old.partial")
            try fm.createDirectory(at:oldTech.deletingLastPathComponent(),withIntermediateDirectories:true)
            try Data([7,8,9]).write(to:oldTech)
            try write(Data([1,2,3]),"nested/file.psd",under:l.source)
            do{
                let e=try engine(l,.native)
                _=try e.verifyArchive([l.pair])
                XCTAssertThrowsError(try sync(e,[l.pair]))
                XCTAssertFalse(fm.fileExists(atPath:tech.path))
                XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent("nested").path))
            }
            do{
                let e=try engine(l,.rclone(helper))
                XCTAssertEqual(try sync(e,[l.pair]).copied,1)
                XCTAssertFalse(fm.fileExists(atPath:tech.path))
                XCTAssertEqual(try Data(contentsOf:oldTech),Data([7,8,9]))
            }
            try write(Data([4,5,6,7]),"nested/file.psd",under:l.source)
            do{
                let e=try engine(l,.rclone(l.base.appendingPathComponent("missing-rclone")))
                XCTAssertThrowsError(try sync(e,[l.pair]))
                XCTAssertFalse(fm.fileExists(atPath:tech.path))
                XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent("nested/file.psd")),Data([1,2,3]))
                XCTAssertEqual(try Data(contentsOf:oldTech),Data([7,8,9]))
            }
        }
        print("LITE_SMB_STAGING_POLICY native_blocked=true missing_rclone_no_fallback=true technical_folders_preserved=true")
    }

    func testLocalVerifiedIncompleteTemporaryIsRemoved()throws{
        try lab{l in
            let fm=FileManager.default
            let staging=l.target.appendingPathComponent(".macsync-lite-staging")
            try fm.createDirectory(at:staging,withIntermediateDirectories:true)
            let unknown=staging.appendingPathComponent("previous.partial")
            try Data([8,9]).write(to:unknown)
            try write(Data([1,2,3,4]),"file.psd",under:l.source)
            let helper=l.base.appendingPathComponent("incomplete-rclone")
            // Deliberately return success with an incomplete staged file.
            try "#!/bin/sh\nfor arg in \"$@\"; do last=\"$arg\"; done\nprintf x > \"$last\"\n".write(to:helper,atomically:true,encoding:.utf8)
            try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:helper.path)
            let e=try engine(l,.rclone(helper))
            _=try e.verifyArchive([l.pair])
            XCTAssertThrowsError(try sync(e,[l.pair]))
            XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent("file.psd").path))
            XCTAssertEqual(try fm.contentsOfDirectory(atPath:staging.path),["previous.partial"])
            XCTAssertEqual(try Data(contentsOf:unknown),Data([8,9]))
        }
        print("LITE_LOCAL_STAGING_POLICY verified_incomplete_removed=true unknown_preserved=true")
    }

    func testCapacityReservePeakAndPersistentSharedBudget()throws{
        try lab{a in try lab{b in
            let fm=FileManager.default
            let first=Data(repeating:1,count:200_000),second=Data(repeating:2,count:200_000)
            let pairs=[a.pair,b.pair]
            try write(first,"first.psd",under:a.source)
            try write(second,"second.psd",under:b.source)
            let v=try VolumeFingerprint.read(at:a.target)
            XCTAssertEqual(DestinationCapacity.key(for:v),DestinationCapacity.key(for:try VolumeFingerprint.read(at:b.target)))
            let key=DestinationCapacity.key(for:v),total:Int64=10_000_000
            let db:SnapshotDatabase
            do{
                let e=try engine(a,.native)
                let audit=try e.verifyArchive(pairs)
                XCTAssertEqual(audit.destinationCapacity?.count,1)
                db=try SnapshotDatabase(a.state.appendingPathComponent("snapshot.sqlite3"))
                func setFree(_ bytes:Int64)throws{
                    try db.saveCapacities([DestinationCapacity(key:key,network:false,volume:"test",totalBytes:total,measuredFreeBytes:bytes,estimatedFreeBytes:bytes,measuredAt:Date(timeIntervalSince1970:1))])
                }
                // One file fits but two do not: block before any mutation.
                try setFree(1_850_000)
                XCTAssertThrowsError(try sync(e,pairs)){error in XCTAssertTrue(error.localizedDescription.contains("15%"))}
                XCTAssertFalse(fm.fileExists(atPath:a.target.appendingPathComponent("first.psd").path))
                XCTAssertFalse(fm.fileExists(atPath:b.target.appendingPathComponent("second.psd").path))
                XCTAssertEqual(try db.capacities().first?.estimatedFreeBytes,1_850_000)
                // Source-only scan must not refresh the simulated budget.
                _=try e.scanSources(pairs)
                XCTAssertEqual(try db.capacities().first?.estimatedFreeBytes,1_850_000)
                try setFree(2_500_000)
                XCTAssertEqual(try sync(e,pairs).copied,2)
                XCTAssertEqual(try db.capacities().first?.estimatedFreeBytes,2_500_000-2*(200_000+DestinationCapacity.overhead))
                XCTAssertEqual(try db.capacities().first?.measuredAt,Date(timeIntervalSince1970:1))
                try setFree(1_600_000)
            }
            // Even a same-size replacement needs a full new temporary file.
            try write(second,"first.psd",under:a.source)
            do{
                let e=try engine(a,.native)
                XCTAssertThrowsError(try sync(e,pairs)){error in XCTAssertTrue(error.localizedDescription.contains("15%"))}
                XCTAssertEqual(try Data(contentsOf:a.target.appendingPathComponent("first.psd")),first)
                XCTAssertEqual(try db.capacities().first?.estimatedFreeBytes,1_600_000)
                try db.saveCapacities([])
                XCTAssertThrowsError(try sync(e,pairs)){error in XCTAssertTrue(error.localizedDescription.contains("Scansione destinazione"))}
                let refreshed=try e.scanDestinations(pairs)
                XCTAssertEqual(refreshed.destinationCapacity?.count,1)
                XCTAssertNotEqual(try db.capacities().first?.measuredAt,Date(timeIntervalSince1970:1))
            }
        }}
        print("LITE_CAPACITY_POLICY reserve_15=true peak_copy=true shared_volume=true persistent=true source_scan_unchanged=true")
    }
    func testCapacityConservativeNetworkAndNoDeletionCredit()throws{
        let now=Date()
        var rows=[
            DestinationCapacity(key:"network:a",network:true,volume:"A",totalBytes:10_000_000,measuredFreeBytes:2_000_000,estimatedFreeBytes:2_000_000,measuredAt:now),
            DestinationCapacity(key:"network:b",network:true,volume:"B",totalBytes:20_000_000,measuredFreeBytes:3_300_000,estimatedFreeBytes:3_300_000,measuredAt:now)
        ]
        let charge=try DestinationCapacity.charge(size:100_000)
        try DestinationCapacity.debit(&rows,key:"network:a",network:true,amount:charge)
        XCTAssertEqual(rows.map(\.estimatedFreeBytes),[2_000_000-charge,3_300_000-charge])
        try DestinationCapacity.releaseReplacement(&rows,key:"network:a",network:true,incoming:100_000,previous:200_000)
        XCTAssertEqual(rows.map(\.estimatedFreeBytes),[2_000_000-DestinationCapacity.overhead,3_300_000-DestinationCapacity.overhead])
        let prior=rows
        XCTAssertThrowsError(try DestinationCapacity.debit(&rows,key:"network:a",network:true,amount:250_000))
        XCTAssertEqual(rows,prior)
        XCTAssertEqual(rows[1].reserveBytes,3_000_000)
    }

    func testRcloneLiveProgressAndRedactedFailureHistory()throws{
        try lab{l in
            let fm=FileManager.default,helper=l.base.appendingPathComponent("stats-helper")
            try write(Data([1,2,3,4]),"file.psd",under:l.source)
            // Deterministic two-second subprocess, with newline-terminated JSON.
            // Use an explicit shebang and integer sleeps, and verify launch.
            let script="#!/bin/sh\n/bin/sleep 1\nprintf '%s\\n' '{\"stats\":{\"bytes\":2,\"elapsedTime\":1.0}}' >&2\n/bin/sleep 1\nprintf '%s\\n' '{\"stats\":{\"bytes\":4,\"elapsedTime\":2.0}}' >&2\nprintf '%s\\n' '{\"level\":\"error\",\"msg\":\"permission denied /private/SENSITIVE-TEST-PATH\"}' >&2\nexit 7\n"
            try script.write(to:helper,atomically:true,encoding:.utf8)
            try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:helper.path)
            let e=try engine(l,.rclone(helper))
            _=try e.verifyArchive([l.pair])
            // This local unit fixture exercises observability, not the
            // runner's free-space policy; reserve a deterministic test budget.
            // Real SMB capacity is exercised independently on the sparse volume.
            let volume=try VolumeFingerprint.read(at:l.target)
            let db=try SnapshotDatabase(l.state.appendingPathComponent("snapshot.sqlite3"))
            try db.saveCapacities([DestinationCapacity(key:DestinationCapacity.key(for:volume),network:false,volume:"test-local",totalBytes:100_000_000,measuredFreeBytes:90_000_000,estimatedFreeBytes:90_000_000,measuredAt:Date())])
            let cycle=UUID()
            var progress:[LiteProgress]=[]
            let started=ProcessInfo.processInfo.systemUptime
            XCTAssertThrowsError(try e.synchronize([l.pair],mirrorEnabled:true,onProgress:{progress.append($0)},cycle:cycle)){error in
                let message=error.localizedDescription
                XCTAssertTrue(message.contains("permessi insufficienti"),"Actual sanitized error: "+message)
                XCTAssertTrue(message.contains("7"),"Expected helper exit code 7: "+message)
                XCTAssertFalse(message.contains("SENSITIVE-TEST-PATH"))
            }
            XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime-started,1.8,"Helper must execute, not fail at preflight")
            let samples=progress.filter{$0.transferBytesPerSecond != nil}
            XCTAssertFalse(samples.isEmpty,"No live transfer samples received")
            XCTAssertTrue(samples.allSatisfy{($0.transferBytesPerSecond ?? 0)>0 && ($0.transferBytesPerSecond ?? 0).isFinite && $0.bytes==0 && $0.completed==0})
            XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent("file.psd").path))
            let events=try LiteFileHistory.events(stateDirectory:l.state,cycle:cycle,kind:.error)
            XCTAssertEqual(events.count,1)
            XCTAssertTrue(events.first?.message.contains("permessi insufficienti")==true,"Actual sanitized history: "+(events.first?.message ?? "missing"))
            XCTAssertFalse(events.first?.message.contains("SENSITIVE-TEST-PATH")==true)
        }
        print("LITE_RCLONE_OBSERVABILITY live_stats=true redacted_diagnostics=true no_false_confirmation=true")
    }

    func testActualSMBRecoverPublishedCopyWithoutRecopyOrAudit()throws{
        let (root,helper)=try smb()
        try lab(root){l in
            let name="file.psd",original=Data(repeating:1,count:200_000),changed=Data(repeating:2,count:200_000)
            let dest=l.target.appendingPathComponent(name)
            try write(original,name,under:l.source)
            let db:SnapshotDatabase
            let verified:Date
            do{
                let e=try engine(l,.rclone(helper))
                _=try e.verifyArchive([l.pair]);_=try sync(e,[l.pair])
                db=try SnapshotDatabase(l.state.appendingPathComponent("snapshot.sqlite3"))
                verified=try XCTUnwrap(db.read(l.pair.id)).verifiedAt
            }
            try write(changed,name,under:l.source)
            let wrapper=l.base.appendingPathComponent("publish-then-error")
            // Disposable fixture: real Rclone completes, then reports an error
            // before the snapshot can acknowledge its publication.
            let escaped=helper.path.replacingOccurrences(of:"'",with:"'\\''")
            try ("#!/bin/sh\n'"+escaped+"' \"$@\" || exit $?\nexit 7\n").write(to:wrapper,atomically:true,encoding:.utf8)
            try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:wrapper.path)
            do{
                let e=try engine(l,.rclone(wrapper))
                XCTAssertThrowsError(try sync(e,[l.pair]))
                XCTAssertEqual(try Data(contentsOf:dest),changed)
                XCTAssertEqual(try db.pending(l.pair.id)?.quiescent,true)
                XCTAssertTrue(try XCTUnwrap(db.read(l.pair.id)).dirty)
            }
            let reserved=try db.capacities()
            let cycle=UUID()
            do{
                // An unavailable helper proves no second copy is needed.
                let e=try engine(l,.rclone(l.base.appendingPathComponent("missing-rclone")))
                let result=try sync(e,[l.pair],cycle:cycle)
                XCTAssertEqual(result.recoveredOperations,1)
                XCTAssertEqual(result.updatedFiles,1)
                XCTAssertEqual(try sync(e,[l.pair]).copied,0)
                XCTAssertEqual(try Data(contentsOf:dest),changed)
                XCTAssertNil(try db.pending(l.pair.id))
                XCTAssertFalse(try XCTUnwrap(db.read(l.pair.id)).dirty)
                XCTAssertEqual(try XCTUnwrap(db.read(l.pair.id)).verifiedAt,verified)
                XCTAssertEqual(try db.capacities(),reserved)
                let events=try LiteFileHistory.events(stateDirectory:l.state,cycle:cycle,kind:.updated)
                XCTAssertEqual(events.count,1)
                XCTAssertTrue(events.first?.message.contains("byte per byte")==true)
            }
            // Same-sized divergent content is never accepted on metadata alone.
            try write(original,name,under:l.source)
            do{
                let e=try engine(l,.rclone(wrapper))
                XCTAssertThrowsError(try sync(e,[l.pair]))
            }
            let foreign=Data(repeating:3,count:200_000)
            let sourceDate=try XCTUnwrap(FileManager.default.attributesOfItem(atPath:l.source.appendingPathComponent(name).path)[.modificationDate] as? Date)
            try write(foreign,name,under:l.target,mtime:sourceDate)
            do{
                let e=try engine(l,.rclone(helper))
                XCTAssertThrowsError(try sync(e,[l.pair]))
                XCTAssertEqual(try Data(contentsOf:dest),foreign)
                XCTAssertNotNil(try db.pending(l.pair.id))
                XCTAssertTrue(try XCTUnwrap(db.read(l.pair.id)).dirty)
            }
        }
        print("LITE_TARGETED_RECOVERY_SMB published_verified=true no_recopy=true no_destination_scan=true divergence_blocked=true capacity_preserved=true")
    }
    func testRecoveryDirectoryDeletionAndUnknownProcess()throws{
        try lab{l in
            let fm=FileManager.default
            try write(Data([1]),"keep.jpg",under:l.source)
            try write(Data([1]),"keep.jpg",under:l.target)
            try write(Data([2]),"old.jpg",under:l.target)
            try fm.createDirectory(at:l.source.appendingPathComponent("album"),withIntermediateDirectories:true)
            let e=try engine(l,.native)
            _=try e.verifyArchive([l.pair])
            let db=try SnapshotDatabase(l.state.appendingPathComponent("snapshot.sqlite3"))
            let before=try XCTUnwrap(db.read(l.pair.id))
            let pending=MutationIntent(pair:l.pair.id,path:"album",kind:.directory,previous:nil,source:try FileStamp(rawStat(l.source.appendingPathComponent("album"))),sourceParents:[:],bootSession:nil)
            try db.beginMutation(pending)
            try fm.createDirectory(at:l.target.appendingPathComponent("album"),withIntermediateDirectories:true)
            // No evidence that an old worker stopped: both audit and sync block.
            XCTAssertThrowsError(try e.synchronize([l.pair],mirrorEnabled:false))
            XCTAssertThrowsError(try e.scanDestinations([l.pair]))
            XCTAssertThrowsError(try e.verifyArchive([l.pair]))
            XCTAssertNotNil(try db.pending(l.pair.id))
            XCTAssertFalse(pending.safeToInspect(currentBoot:nil))
            let oldBoot=UUID().uuidString,newBoot=UUID().uuidString
            let crash=MutationIntent(pair:l.pair.id,path:"album",kind:.directory,previous:nil,source:pending.source,sourceParents:[:],bootSession:oldBoot)
            XCTAssertFalse(crash.safeToInspect(currentBoot:oldBoot))
            XCTAssertTrue(crash.safeToInspect(currentBoot:newBoot))
            XCTAssertNotNil(MutationIntent.currentBootSession(),"Kernel boot session must be available on supported macOS")
            try db.markQuiescent(l.pair.id)
            // Keep mirror disabled: this reconciliation never performs a delete.
            var sides:[MirrorEngine.ScanSide]=[]
            let first=try e.synchronize([l.pair],mirrorEnabled:false,onScan:{sides.append($0)})
            XCTAssertEqual(first.recoveredOperations,1)
            XCTAssertEqual(first.createdDirectories,1)
            XCTAssertTrue(sides.allSatisfy{$0 == .source})
            XCTAssertNil(try db.pending(l.pair.id))
            let old=try XCTUnwrap(db.read(l.pair.id)?.entries["old.jpg"])
            try db.beginMutation(MutationIntent(pair:l.pair.id,path:"old.jpg",kind:.delete,previous:old,source:nil,sourceParents:[:],bootSession:nil))
            try fm.removeItem(at:l.target.appendingPathComponent("old.jpg"))
            try db.markQuiescent(l.pair.id)
            sides=[]
            let next=try e.synchronize([l.pair],mirrorEnabled:false,onScan:{sides.append($0)})
            XCTAssertEqual(next.recoveredOperations,1)
            XCTAssertEqual(next.deleted,1)
            XCTAssertTrue(sides.allSatisfy{$0 == .source})
            XCTAssertNil(try db.pending(l.pair.id))
            XCTAssertNil(try db.read(l.pair.id)?.entries["old.jpg"])
            XCTAssertEqual(try db.read(l.pair.id)?.verifiedAt,before.verifiedAt)
        }
        print("LITE_TARGETED_RECOVERY_LOCAL directory=true deletion=true unknown_process_blocked=true boot_identity=true")
    }

    func testActualSMBAuthoritativeDeleteAndErrorIsolation()throws{
        let (root,helper)=try smb()
        try lab(root){l in
            let fm=FileManager.default
            try write(Data([1]),"keep.jpg",under:l.source)
            try write(Data([2]),"obsolete/old.jpg",under:l.target)
            try write(Data([3]),"remove.jpg",under:l.target)
            do{
                let e=try engine(l,.rclone(helper))
                _=try e.verifyArchive([l.pair])
                // Both modified data and replaced inode remain eligible for
                // mirror deletion because the exact source path is absent.
                try write(Data([4,5,6]),"obsolete/old.jpg",under:l.target)
                try fm.removeItem(at:l.target.appendingPathComponent("remove.jpg"))
                try write(Data([8]),"remove.jpg",under:l.target)
                let delta=try e.synchronize([l.pair],mirrorEnabled:true,continueOnError:true)
                XCTAssertEqual(delta.deleted,3)
                XCTAssertEqual(delta.errors,0)
                XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent("obsolete").path))
                XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent("remove.jpg").path))
            }
            try write(Data([10,11,12]),"a-bad.jpg",under:l.source)
            try write(Data([20,21,22]),"b-good.jpg",under:l.source)
            let bad=l.base.appendingPathComponent("partial-helper")
            let escaped=helper.path.replacingOccurrences(of:"'",with:"'\\''")
            let script="#!/bin/sh\nfor arg in \"$@\"; do last=\"$arg\"; done\ncase \"$last\" in */a-bad.jpg) printf x > \"$last\"; exit 7;; esac\nexec '"+escaped+"' \"$@\"\n"
            try script.write(to:bad,atomically:true,encoding:.utf8)
            try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:bad.path)
            let cycle=UUID()
            do{
                let e=try engine(l,.rclone(bad))
                var sides:[MirrorEngine.ScanSide]=[]
                let delta=try e.synchronize([l.pair],mirrorEnabled:true,continueOnError:true,onScan:{sides.append($0)},cycle:cycle)
                XCTAssertEqual(delta.errors,1)
                XCTAssertEqual(delta.copied,1)
                XCTAssertTrue(sides.allSatisfy{$0 == .source})
                XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent("b-good.jpg")),Data([20,21,22]))
                let db=try SnapshotDatabase(l.state.appendingPathComponent("snapshot.sqlite3"))
                XCTAssertEqual(try db.deferred(l.pair.id).map(\.path),["a-bad.jpg"])
                XCTAssertNil(try db.pending(l.pair.id))
                XCTAssertFalse(try XCTUnwrap(db.read(l.pair.id)).dirty)
                XCTAssertEqual(try LiteFileHistory.events(stateDirectory:l.state,cycle:cycle,kind:.error).first?.path,"a-bad.jpg")
            }
            try write(Data([30]),"c-good.jpg",under:l.source)
            do{
                let e=try engine(l,.rclone(helper))
                let next=try e.synchronize([l.pair],mirrorEnabled:true,continueOnError:true)
                XCTAssertEqual(next.copied,1)
                XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent("c-good.jpg")),Data([30]))
                let db=try SnapshotDatabase(l.state.appendingPathComponent("snapshot.sqlite3"))
                XCTAssertEqual(try db.deferred(l.pair.id).map(\.path),["a-bad.jpg"])
                _=try e.scanDestinations([l.pair])
                XCTAssertTrue(try db.deferred(l.pair.id).isEmpty)
                XCTAssertEqual(try sync(e,[l.pair]).copied,1)
                XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent("a-bad.jpg")),Data([10,11,12]))
            }
        }
        print("LITE_V012_SMB changed_extras_deleted=true independent_copy_continues=true isolated_path_persistent=true")
    }

    func testActualSMBEquivalentAccentedPathsAndSourceTotals()throws{
        let (root,helper)=try smb()
        try lab(root){l in
            let sourceFolder="51424 AD666 - PCB SENS DI PROSSIMITÀ PER OPPO RENO6 PRO 5G"
            let serverFolder=sourceFolder.lowercased().decomposedStringWithCanonicalMapping
            try write(Data([1,2,3]),sourceFolder+"/UPDATE.jpg",under:l.source)
            try write(Data([4,5]),sourceFolder+"/NEW.jpg",under:l.source)
            try write(Data([6]),serverFolder+"/update.jpg",under:l.target)
            try write(Data([7]),serverFolder+"/obsolete.jpg",under:l.target)
            let e=try engine(l,.rclone(helper))
            _=try e.verifyArchive([l.pair])
            let cycle=UUID()
            var sides:[MirrorEngine.ScanSide]=[]
            let result=try e.synchronize([l.pair],mirrorEnabled:true,continueOnError:true,onScan:{sides.append($0)},cycle:cycle)
            XCTAssertEqual(result.errors,0)
            XCTAssertEqual(result.renamed,0)
            XCTAssertEqual(result.createdDirectories,0)
            XCTAssertEqual(result.updatedFiles,1)
            XCTAssertEqual(result.newFiles,1)
            XCTAssertEqual(result.deleted,1)
            XCTAssertEqual(result.sourceTotals,ArchiveTotals(files:2,folders:1,bytes:5))
            XCTAssertEqual(result.sourceTotalsComplete,true)
            XCTAssertEqual(sides,[.source])
            XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(serverFolder+"/update.jpg")),Data([1,2,3]))
            XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(serverFolder+"/NEW.jpg")),Data([4,5]))
            XCTAssertFalse(FileManager.default.fileExists(atPath:l.target.appendingPathComponent(serverFolder+"/obsolete.jpg").path))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:l.target.path).count,1)
            let next=try sync(e,[l.pair]);XCTAssertEqual(next.copied,0);XCTAssertEqual(next.deleted,0)
            let history=try LiteFileHistory.events(stateDirectory:l.state,cycle:cycle,kind:.updated)
            XCTAssertEqual(history.first?.sourceRelativePath,sourceFolder+"/UPDATE.jpg")
            XCTAssertEqual(history.first?.path,serverFolder+"/update.jpg")
        }
        print("LITE_V013_EQUIVALENCE case_unicode=true source_totals=true no_destination_scan=true")
    }
    func testActualSMBIndependentDeletionWithFailedCopy()throws {
        let (root,helper)=try smb()
        try lab(root){l in
            let fm=FileManager.default
            try write(Data([1,2,3]),"a-fail.jpg",under:l.source)
            try write(Data([9,8,7]),"possible-move.jpg",under:l.target)
            try write(Data([4,5,6,7,8,9]),"independent/old.jpg",under:l.target)
            try write(Data([1]),"b-good.jpg",under:l.source)
            let wrapper=l.base.appendingPathComponent("selective-error")
            let escaped=helper.path.replacingOccurrences(of:"'",with:"'\\''")
            try ("#!/bin/sh\nfor arg in \"$@\"; do last=\"$arg\"; done\ncase \"$last\" in */a-fail.jpg) exit 7;; esac\nexec '"+escaped+"' \"$@\"\n").write(to:wrapper,atomically:true,encoding:.utf8)
            try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:wrapper.path)
            let e=try engine(l,.rclone(wrapper))
            _=try e.verifyArchive([l.pair])
            let result=try e.synchronize([l.pair],mirrorEnabled:true,continueOnError:true)
            XCTAssertEqual(result.errors,1)
            XCTAssertEqual(result.copied,1)
            XCTAssertEqual(result.deleted,2)
            XCTAssertEqual(result.deferredDeletions,1)
            XCTAssertTrue(fm.fileExists(atPath:l.target.appendingPathComponent("possible-move.jpg").path))
            XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent("independent").path))
        }
        print("LITE_V013_INDEPENDENT_DELETE unrelated_deleted=true potential_move_preserved=true")
    }

    func testCopyAverageIncludesSmallFileOverheadAndExcludesOtherPhases() {
        var average=CopyAverage()
        XCTAssertNil(average.rate(at:0))
        average.begin(at:10)
        average.finishFile(100)
        XCTAssertEqual(average.rate(at:11),100)
        average.sample(50,limit:100)
        XCTAssertEqual(average.rate(at:12),75)
        average.failFile()
        XCTAssertEqual(average.rate(at:12),50)
        average.finishFile(200)
        average.end(at:13)
        XCTAssertEqual(average.rate(at:100),100)
        average.begin(at:100)
        average.finishFile(100)
        average.end(at:101)
        XCTAssertEqual(average.rate(at:500),100)
    }

    private func metadataMove(_ root:URL?,_ transfer:StageTransferEngine)throws {
        try lab(root){a in try lab(root){b in
            let fm=FileManager.default
            let folder="album à"
            let data=Data([1,2,3])
            try write(Data([1]),"stay.jpg",under:a.source)
            try write(Data([2]),"stay.jpg",under:b.source)
            try write(data,folder+"/nested/file.jpg",under:a.source)
            try write(data,folder+"/.DS_Store",under:a.source)
            try write(data,folder+"/nested/._file.jpg",under:a.source)
            let pairs=[a.pair,b.pair]
            let e=try engine(a,transfer)
            let audit=try e.verifyArchive(pairs)
            XCTAssertEqual(audit.sourceTotals?.files,3)
            if root==nil {try localFixtureBudget(a)}
            _=try sync(e,pairs)
            XCTAssertFalse(fm.fileExists(atPath:a.target.appendingPathComponent(folder+"/.DS_Store").path))
            XCTAssertFalse(fm.fileExists(atPath:a.target.appendingPathComponent(folder+"/nested/._file.jpg").path))
            // Simulate Finder/other applications leaving metadata behind.
            try write(data,folder+"/.DS_Store",under:a.target)
            try write(data,folder+"/nested/._file.jpg",under:a.target)
            // Simulate a legacy snapshot row from a previous Lite version.
            let db=try SnapshotDatabase(a.state.appendingPathComponent("snapshot.sqlite3"))
            let old=folder+"/nested/._file.jpg"
            try db.put(a.pair.id,old,SnapshotEntry(target:try FileStamp(rawStat(a.target.appendingPathComponent(old))),sourceProof:nil))
            try fm.moveItem(at:a.source.appendingPathComponent(folder),to:b.source.appendingPathComponent(folder))
            try write(Data([7,8,9,10]),folder+"/nested/file.jpg",under:b.source)
            var rates:[LiteProgress]=[]
            let forward=try e.synchronize(pairs,mirrorEnabled:true,continueOnError:true,onProgress:{rates.append($0)})
            XCTAssertEqual(forward.errors,0);XCTAssertEqual(forward.copied,1);XCTAssertEqual(forward.deleted,3)
            XCTAssertFalse(fm.fileExists(atPath:a.target.appendingPathComponent(folder).path))
            XCTAssertEqual(try Data(contentsOf:b.target.appendingPathComponent(folder+"/nested/file.jpg")),Data([7,8,9,10]))
            XCTAssertFalse(fm.fileExists(atPath:b.target.appendingPathComponent(folder+"/.DS_Store").path))
            XCTAssertFalse(fm.fileExists(atPath:b.target.appendingPathComponent(folder+"/nested/._file.jpg").path))
            XCTAssertNil(try db.read(a.pair.id)?.entries[old])
            XCTAssertNotNil(rates.last?.transferBytesPerSecond)
            // Reverse direction with an unknown residual: preserve it until
            // an explicit audit inventories the real file.
            try write(data,folder+"/unknown.jpg",under:b.target)
            try fm.moveItem(at:b.source.appendingPathComponent(folder),to:a.source.appendingPathComponent(folder))
            let reverse=try e.synchronize(pairs,mirrorEnabled:true,continueOnError:true)
            XCTAssertEqual(reverse.copied,1)
            XCTAssertGreaterThan(reverse.errors,0)
            XCTAssertEqual(try Data(contentsOf:b.target.appendingPathComponent(folder+"/unknown.jpg")),data)
            XCTAssertEqual(try Data(contentsOf:a.target.appendingPathComponent(folder+"/nested/file.jpg")),Data([7,8,9,10]))
            _=try e.verifyArchive(pairs)
            if root==nil {try localFixtureBudget(a)}
            let repaired=try e.synchronize(pairs,mirrorEnabled:true,continueOnError:true)
            XCTAssertEqual(repaired.errors,0)
            XCTAssertFalse(fm.fileExists(atPath:b.target.appendingPathComponent(folder).path))
            let noop=try sync(e,pairs)
            XCTAssertEqual(noop.copied,0);XCTAssertEqual(noop.deleted,0)
        }}
    }
    func testLocalMetadataMoveAndAverage()throws {
        try metadataMove(nil,.native)
    }
    func testActualSMBMetadataMoveAndAverage()throws {
        let (root,helper)=try smb()
        try metadataMove(root,.rclone(helper))
        print("LITE_V014_METADATA_MOVE bidirectional=true unknown_preserved=true ignored_metadata=true average=true")
    }

    func testLocalBatchRecoveryUsesPersistedWorkspaceProof()throws {
        try lab { l in
            let fm=FileManager.default
            let names=["a.jpg","b.jpg","c.jpg"]
            let payload=Data([1,2,3])
            for name in names {try write(payload,name,under:l.source)}
            do {
                let e=try engine(l,.native)
                _=try e.verifyArchive([l.pair])
            }
            try localFixtureBudget(l)
            let pair=try BoundPair(l.pair)
            let url=l.state.appendingPathComponent("snapshot.sqlite3")
            let boot=MutationIntent.currentBootSession()
            let workspace=try LocalBatchWorkspace.create(pair:pair,check:{try pair.verify()})
            let records=try names.map{path -> MutationIntent in
                var record=MutationIntent(pair:l.pair.id,path:path,kind:.copy,previous:nil,
                    source:try FileStamp(rawStat(l.source.appendingPathComponent(path))),
                    sourceParents:[:],bootSession:boot)
                record.localWorkspace=workspace.proof
                return record
            }
            do {
                let db=try SnapshotDatabase(url)
                var mixed=records
                mixed[1].localWorkspace=nil
                XCTAssertThrowsError(try db.beginNewFileBatch(mixed))
                XCTAssertFalse(try db.hasActiveBatch())
                try db.beginNewFileBatch(records)
                // Synthetic completed/invalid/missing worker output in the
                // isolated test workspace; no real subprocess is running.
                try write(payload,names[0],under:workspace.url)
                try write(Data([4,5,6]),names[1],under:workspace.url)
                for name in names.prefix(2) {
                    let date=try XCTUnwrap(fm.attributesOfItem(atPath:l.source.appendingPathComponent(name).path)[.modificationDate] as? Date)
                    try fm.setAttributes([.modificationDate:date],ofItemAtPath:workspace.url.appendingPathComponent(name).path)
                }
                XCTAssertThrowsError(try BatchRecovery.reconcile(db:db,config:l.pair,pair:pair,
                    currentBoot:boot,cancelled:{false},check:{try pair.verify()}))
                XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent(names[0]).path))
                try db.markBatchQuiescent(l.pair.id)
            }
            let db=try SnapshotDatabase(url)
            XCTAssertEqual(try db.batch(l.pair.id).first?.localWorkspace,workspace.proof)
            let result=try BatchRecovery.reconcile(db:db,config:l.pair,pair:pair,
                currentBoot:boot,cycle:UUID(),cancelled:{false},check:{try pair.verify()})
            XCTAssertEqual(Set(result.confirmed.keys),[names[0]])
            XCTAssertEqual(Set(result.absent),Set(names.dropFirst()))
            XCTAssertTrue(result.unresolved.isEmpty)
            XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(names[0])),payload)
            XCTAssertEqual(try Data(contentsOf:workspace.url.appendingPathComponent(names[1])),Data([4,5,6]))
            XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent(names[1]).path))
            XCTAssertFalse(try db.hasActiveBatch())
            XCTAssertFalse(try XCTUnwrap(db.isDirty(l.pair.id)))
            print("LITE_V015_BATCH_LOCAL_RECOVERY durable_identity=true unknown_worker_blocked=true staged_salvaged=true corrupt_preserved=true missing_replanned=true")
        }
    }

    func testLocalBatchRecoveryCleansWorkspaceWithOneRemainingMember()throws {
        try lab { l in
            let fm=FileManager.default
            let names=["Album/a.jpg","Album/b.jpg"]
            let payload=Data([1,2,3])
            for name in names {try write(payload,name,under:l.source)}
            try fm.createDirectory(at:l.target.appendingPathComponent("Album"),withIntermediateDirectories:true)
            do {
                let e=try engine(l,.native)
                _=try e.verifyArchive([l.pair])
            }
            try localFixtureBudget(l)
            let pair=try BoundPair(l.pair)
            let url=l.state.appendingPathComponent("snapshot.sqlite3")
            let boot=MutationIntent.currentBootSession()
            let ancestor=try FileStamp(rawStat(l.source.appendingPathComponent("Album")))
            let workspace=try LocalBatchWorkspace.create(pair:pair,check:{try pair.verify()})
            let records=try names.map{path -> MutationIntent in
                var record=MutationIntent(pair:l.pair.id,path:path,kind:.copy,previous:nil,
                    source:try FileStamp(rawStat(l.source.appendingPathComponent(path))),
                    sourceParents:["Album":ancestor],bootSession:boot)
                record.localWorkspace=workspace.proof
                return record
            }
            do {
                let db=try SnapshotDatabase(url)
                try db.beginNewFileBatch(records)
                try write(payload,names[1],under:workspace.url)
                let date=try XCTUnwrap(fm.attributesOfItem(atPath:l.source.appendingPathComponent(names[1]).path)[.modificationDate] as? Date)
                try fm.setAttributes([.modificationDate:date],ofItemAtPath:workspace.url.appendingPathComponent(names[1]).path)
                try db.markBatchQuiescent(l.pair.id)
                // Model a previous recovery interrupted after proving the
                // first member absent and retiring only that journal entry.
                XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent(names[0]).path))
                XCTAssertFalse(fm.fileExists(atPath:workspace.url.appendingPathComponent(names[0]).path))
                try db.completeBatchMember(l.pair.id,path:names[0],entry:nil,currentBoot:boot)
            }
            let db=try SnapshotDatabase(url)
            XCTAssertEqual(try db.batch(l.pair.id).map(\.path),[names[1]])
            let outcome=try BatchRecovery.reconcile(db:db,config:l.pair,pair:pair,
                currentBoot:boot,cycle:UUID(),cancelled:{false},check:{try pair.verify()})
            XCTAssertEqual(Set(outcome.confirmed.keys),[names[1]])
            XCTAssertTrue(outcome.unresolved.isEmpty)
            XCTAssertTrue(outcome.absent.isEmpty)
            XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(names[1])),payload)
            XCTAssertFalse(fm.fileExists(atPath:workspace.url.path))
            XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent(names[0]).path))
            XCTAssertFalse(try db.hasActiveBatch())
            print("LITE_V015_BATCH_LOCAL_RECOVERY_LAST_MEMBER verified=true empty_workspace_removed=true")
        }
    }

    func testLocalRcloneBatchExclusivePublication()throws {
        guard let helper=ProcessInfo.processInfo.environment["MACSYNC_LITE_TEST_RCLONE"] else {
            if ProcessInfo.processInfo.environment["MACSYNC_LITE_REQUIRE_SMB"]=="1" {
                throw LiteError.blocked("Required pinned Rclone fixture absent")
            }
            throw XCTSkip("Pinned Rclone fixture not requested")
        }
        try lab { l in
            let fm=FileManager.default
            let names=["Album/a.jpg","Album/b.jpg"]
            let payload=Data(repeating:0x42,count:64*1024)
            for path in names {try write(payload,path,under:l.source)}
            try fm.createDirectory(at:l.target.appendingPathComponent("Album"),withIntermediateDirectories:true)
            do {
                let e=try engine(l,.rclone(URL(fileURLWithPath:helper)))
                _=try e.verifyArchive([l.pair])
            }
            try localFixtureBudget(l)
            let pair=try BoundPair(l.pair)
            let db=try SnapshotDatabase(l.state.appendingPathComponent("snapshot.sqlite3"))
            let snapshot=try XCTUnwrap(db.read(l.pair.id)).entries
            let ancestor=try FileStamp(rawStat(l.source.appendingPathComponent("Album")))
            let boot=MutationIntent.currentBootSession()
            let records=try names.map{path in
                MutationIntent(pair:l.pair.id,path:path,kind:.copy,previous:nil,
                    source:try FileStamp(rawStat(l.source.appendingPathComponent(path))),
                    sourceParents:["Album":ancestor],bootSession:boot)
            }
            let owned=try LocalBatchWorkspace.create(pair:pair,check:{try pair.verify()})
            let workspace=owned.url
            let scratchStamp=owned.scratchStamp
            let workspaceStamp=owned.stamp
            let manifest=try BatchPreflight.validate(records,pair:pair,snapshot:snapshot,check:{try pair.verify()})
            try db.beginNewFileBatch(records)
            let transfer=StageTransferEngine.rcloneDirect(URL(fileURLWithPath:helper))
            try transfer.copyNewBatch(manifest,sourceRoot:pair.source,destinationRoot:workspace,
                shouldContinue:{(try? pair.verify()) != nil},progress:{_,_ in})
            for name in names {
                XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent(name).path))
                XCTAssertEqual(try Data(contentsOf:workspace.appendingPathComponent(name)),payload)
            }
            try db.markBatchQuiescent(l.pair.id)
            let captured=try owned.captureDirectories(manifest,check:{try pair.verify()})
            XCTAssertEqual(Set(captured.keys),["Album"])
            func publish(_ record:MutationIntent)throws->SnapshotEntry {
                try LocalBatchPublication.publish(record,pair:pair,workspace:workspace,
                    workspaceStamp:workspaceStamp,scratchStamp:scratchStamp,snapshot:snapshot,
                    cancelled:{false},check:{try pair.verify()})
            }
            let first=try publish(records[0])
            try db.completeBatchMember(l.pair.id,path:names[0],entry:first,currentBoot:boot)
            let foreign=Data([9,8,7])
            try write(foreign,names[1],under:l.target)
            XCTAssertThrowsError(try publish(records[1]))
            XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(names[1])),foreign)
            XCTAssertEqual(try Data(contentsOf:workspace.appendingPathComponent(names[1])),payload)
            XCTAssertEqual(try db.batch(l.pair.id).map(\.path),[names[1]])
            try fm.removeItem(at:l.target.appendingPathComponent(names[1]))
            let second=try publish(records[1])
            try db.completeBatchMember(l.pair.id,path:names[1],entry:second,currentBoot:boot)
            XCTAssertFalse(try db.hasActiveBatch())
            XCTAssertFalse(try XCTUnwrap(db.isDirty(l.pair.id)))
            for name in names {
                XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(name)),payload)
                XCTAssertFalse(fm.fileExists(atPath:workspace.appendingPathComponent(name).path))
            }
            XCTAssertEqual(try FileStamp(rawStat(l.target.appendingPathComponent(names[0]))),first.target)
            // Unknown entries are never removed, even in a private workspace.
            let unknown=workspace.appendingPathComponent("unknown.jpg")
            try Data([7,8,9]).write(to:unknown)
            XCTAssertFalse(try owned.pruneEmptyDirectories(captured,check:{try pair.verify()}))
            XCTAssertEqual(try Data(contentsOf:unknown),Data([7,8,9]))
            XCTAssertFalse(fm.fileExists(atPath:workspace.appendingPathComponent("Album").path))
            try fm.removeItem(at:unknown)
            XCTAssertTrue(try owned.pruneEmptyDirectories(captured,check:{try pair.verify()}))
            XCTAssertFalse(fm.fileExists(atPath:workspace.path))
            print("LITE_V015_BATCH_LOCAL_WORKSPACE owned=true empty_only=true unknown_preserved=true no_recursive_delete=true")
            print("LITE_V015_BATCH_LOCAL_PUBLICATION rclone_staging=true exclusive=true conflict_preserved=true journal_cleared=true")
        }
    }

    func testLocalRcloneMetadataMove()throws {
        guard let helper=ProcessInfo.processInfo.environment["MACSYNC_LITE_TEST_RCLONE"] else {
            throw XCTSkip("Pinned Rclone fixture not requested")
        }
        try metadataMove(nil,.rclone(URL(fileURLWithPath:helper)))
        print("LITE_V014_LOCAL_RCLONE metadata_move=true")
    }

    private func briefPerformance(_ root:URL?,helper:URL,label:String)throws {
        try lab(root){l in
            let fm=FileManager.default
            let payload=Data(repeating:0x42,count:64*1024)
            let names=(0..<24).map{String(format:"Album %02d/Photo à %02d.jpg",$0/6,$0)}
            for path in names {try write(payload,path,under:l.source)}
            try write(payload,".DS_Store",under:l.source)
            try write(payload,"Album 00/._metadata",under:l.source)
            let e=try engine(l,.rclone(helper))
            let clock={ProcessInfo.processInfo.systemUptime}
            var start=clock()
            let source=try e.scanSources([l.pair])
            let scanSeconds=clock()-start
            XCTAssertEqual(source.sourceTotals?.files,names.count)
            start=clock()
            _=try e.verifyArchive([l.pair])
            let auditSeconds=clock()-start
            if root==nil {try localFixtureBudget(l)}
            var sides:[MirrorEngine.ScanSide]=[]
            var last:LiteProgress?
            start=clock()
            let result=try e.synchronize([l.pair],mirrorEnabled:true,onScan:{sides.append($0)},onProgress:{last=$0})
            let syncSeconds=clock()-start
            XCTAssertEqual(result.copied,names.count)
            XCTAssertEqual(result.errors,0)
            XCTAssertTrue(sides.allSatisfy{$0 == .source})
            for name in names {XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(name)),payload)}
            XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent(".DS_Store").path))
            XCTAssertNotNil(last?.transferBytesPerSecond)
            start=clock()
            let noop=try sync(e,[l.pair])
            let noopSeconds=clock()-start
            XCTAssertEqual(noop.copied,0);XCTAssertEqual(noop.deleted,0)
            print("LITE_V014_TIMING scope=\(label) files=\(names.count) bytes=\(payload.count*names.count) scan_s=\(scanSeconds) audit_s=\(auditSeconds) sync_s=\(syncSeconds) noop_s=\(noopSeconds) average_bps=\(last?.transferBytesPerSecond ?? 0)")
            // Exercise the new bounded batch transport in isolation.
            // MirrorEngine does not use it until durable per-file recovery is proven.
            // Compare direct copyto per file with explicit file-list copy,
            // using the same data and volume, with no traverse or deletes.
            let single=l.target.appendingPathComponent("experiment-single")
            let group=l.target.appendingPathComponent("experiment-group")
            for dir in [single,group] {try fm.createDirectory(at:dir,withIntermediateDirectories:true)}
            let direct=StageTransferEngine.rcloneDirect(helper)
            start=clock()
            for name in names {
                try direct.copyDirect(source:l.source.appendingPathComponent(name),destination:single.appendingPathComponent(name),newFile:true,shouldContinue:{true},progress:{_,_ in})
            }
            let singleSeconds=clock()-start
            let manifest=try RcloneNewFileBatch(names.map{.init(path:$0,size:Int64(payload.count))})
            func batch(_ target:URL)throws->Int32{
                do {
                    try direct.copyNewBatch(manifest,sourceRoot:l.source,destinationRoot:target,shouldContinue:{true},progress:{_,_ in})
                    return 0
                } catch let error as MountedCopyError {
                    if case .rcloneFailed(let code)=error{return code}
                    throw error
                }
            }
            start=clock()
            let code=try batch(group)
            let batchSeconds=clock()-start
            let matching=names.filter{(try? Data(contentsOf:group.appendingPathComponent($0)))==payload}.count
            let excluded=(!fm.fileExists(atPath:group.appendingPathComponent(".DS_Store").path) && !fm.fileExists(atPath:group.appendingPathComponent("Album 00/._metadata").path))
            let conflict=l.target.appendingPathComponent("experiment-conflict")
            let original=Data([9,8,7])
            try write(original,names[0],under:conflict)
            let failureCode=try batch(conflict)
            let conflictPreserved=(try? Data(contentsOf:conflict.appendingPathComponent(names[0])))==original
            let independent=names.dropFirst().filter{(try? Data(contentsOf:conflict.appendingPathComponent($0)))==payload}.count
            print("LITE_V014_BATCH_EXPERIMENT scope=\(label) files=\(names.count) single_s=\(singleSeconds) batch_s=\(batchSeconds) exit=\(code) matching=\(matching) excluded=\(excluded) conflict_exit=\(failureCode) conflict_preserved=\(conflictPreserved) independent=\(independent)")
            XCTAssertEqual(code,0);XCTAssertEqual(matching,names.count);XCTAssertTrue(excluded)
            XCTAssertNotEqual(failureCode,0)
            XCTAssertTrue(conflictPreserved)
            XCTAssertEqual(independent,names.count-1)
            // Test the production transport primitive, not a production mirror batch.
        }
    }

    func testLocalAncestorIndexWideDirectoryInvalidation()throws {
        try lab { l in
            let fm=FileManager.default
            guard try VolumeFingerprint.read(at:l.source).fileSystem=="apfs" else{
                throw XCTSkip("APFS fixture required for local ancestor index")
            }
            for i in 0..<2500 {
                try fm.createDirectory(at:l.source.appendingPathComponent(String(format:"Album %04d",i)),withIntermediateDirectories:false)
            }
            let folder=l.source.appendingPathComponent("Album 0000")
            let expected=try FileStamp(rawStat(folder))
            let device=try rawStat(l.source).st_dev
            let path="Album 0000/photo.jpg"
            let prior=LocalAncestorNameIndex.current
            defer{LocalAncestorNameIndex.current=prior}
            func lookup()throws->SafeParent? {
                try parentOf(path,root:l.source,device:device,expectedDirectory:{_ in expected})
            }
            LocalAncestorNameIndex.current=nil
            let uncachedStart=ProcessInfo.processInfo.systemUptime
            for _ in 0..<100 {XCTAssertNotNil(try lookup())}
            let uncached=ProcessInfo.processInfo.systemUptime-uncachedStart
            let index=LocalAncestorNameIndex(devices:[device])
            LocalAncestorNameIndex.current=index
            let cachedStart=ProcessInfo.processInfo.systemUptime
            for _ in 0..<100 {XCTAssertNotNil(try lookup())}
            let cached=ProcessInfo.processInfo.systemUptime-cachedStart
            XCTAssertEqual(index.enumerations,1)
            XCTAssertEqual(index.hits,99)
            // A Windows-equivalent sibling must invalidate the cache and
            // remain a conflict, even though the expected object survives.
            let alias=l.source.appendingPathComponent("Album 0000.")
            try fm.createDirectory(at:alias,withIntermediateDirectories:false)
            XCTAssertThrowsError(try lookup())
            XCTAssertEqual(index.enumerations,2)
            try fm.removeItem(at:alias)
            XCTAssertNotNil(try lookup())
            XCTAssertEqual(index.enumerations,3)
            // A replaced ancestor may not be accepted just because the name
            // is unchanged. Old identity remains authoritative.
            try fm.moveItem(at:folder,to:l.source.appendingPathComponent("old-album"))
            try fm.createDirectory(at:folder,withIntermediateDirectories:false)
            XCTAssertThrowsError(try lookup())
            print("LITE_V016_WIDE_APFS siblings=2500 checks=100 uncached_s=\(uncached) cached_s=\(cached) reads=1 hits=99 alias_invalidation=true replaced_identity_blocked=true")
        }
    }

    func testMissingTargetDuringReplacementReplansExclusiveCopy()throws {
        try lab { l in
            let name="updated.jpg",data=Data([1,2,3])
            try write(data,name,under:l.source)
            try write(Data([0]),name,under:l.target)
            let e=try engine(l,.native)
            _=try e.verifyArchive([l.pair])
            try localFixtureBudget(l)
            let db=try SnapshotDatabase(l.state.appendingPathComponent("snapshot.sqlite3"))
            let old=try XCTUnwrap(db.read(l.pair.id)?.entries[name])
            let intent=MutationIntent(pair:l.pair.id,path:name,kind:.copy,previous:old,
                source:try FileStamp(rawStat(l.source.appendingPathComponent(name))),
                sourceParents:[:],bootSession:MutationIntent.currentBootSession())
            try db.beginMutation(intent)
            try FileManager.default.removeItem(at:l.target.appendingPathComponent(name))
            try db.markQuiescent(l.pair.id)
            let delta=try sync(e,[l.pair])
            XCTAssertEqual(delta.newFiles,1)
            XCTAssertEqual(delta.errors,0)
            XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(name)),data)
            XCTAssertNil(try db.pending(l.pair.id))
            XCTAssertEqual(try sync(e,[l.pair]).copied,0)
        }
    }

    func testRetiredBatchRequiresSameRootsAndCompleteScan()throws {
        try lab { l in
            let names=["one.jpg","two.jpg"]
            for name in names {try write(Data([1,2]),name,under:l.source)}
            let e=try engine(l,.native)
            _=try e.verifyArchive([l.pair])
            try localFixtureBudget(l)
            let db=try SnapshotDatabase(l.state.appendingPathComponent("snapshot.sqlite3"))
            let intents=try names.map{path in
                MutationIntent(pair:l.pair.id,path:path,kind:.copy,previous:nil,
                    source:try FileStamp(rawStat(l.source.appendingPathComponent(path))),
                    sourceParents:[:],bootSession:MutationIntent.currentBootSession())
            }
            try db.beginNewFileBatch(intents)
            let next=MirrorPair(source:l.source.path,destination:l.target.path)
            XCTAssertThrowsError(try e.scanDestinations([next]))
            try db.markBatchQuiescent(l.pair.id)
            let other=l.base.appendingPathComponent("other")
            try FileManager.default.createDirectory(at:other,withIntermediateDirectories:true)
            let unrelated=MirrorPair(source:l.source.path,destination:other.path)
            _=try e.scanDestinations([unrelated])
            XCTAssertTrue(try db.hasActiveBatch())
            var scanning=false
            XCTAssertThrowsError(try e.synchronize([next],mirrorEnabled:true,
                cancelled:{scanning},onScan:{if $0 == .destination {scanning=true}}))
            XCTAssertTrue(scanning)
            XCTAssertTrue(try db.hasActiveBatch())
            try FileManager.default.copyItem(at:l.source.appendingPathComponent(names[0]),
                                             to:l.target.appendingPathComponent(names[0]))
            _=try e.scanDestinations([next])
            XCTAssertFalse(try db.hasActiveBatch())
            XCTAssertNil(try db.read(l.pair.id))
            let saved=try XCTUnwrap(db.read(next.id))
            XCTAssertNotNil(saved.entries[names[0]])
            XCTAssertNil(saved.entries[names[0]]?.sourceProof)
            try localFixtureBudget(l)
            XCTAssertEqual(try sync(e,[next]).copied,2)
            XCTAssertEqual(try sync(e,[next]).copied,0)

            // An automatic cycle can finish recovery without a manual scan.
            let more=try ["c.jpg","d.jpg"].map{path -> MutationIntent in
                try write(Data([4]),path,under:l.source)
                let stamp=try FileStamp(rawStat(l.source.appendingPathComponent(path)))
                try FileManager.default.removeItem(at:l.source.appendingPathComponent(path))
                return MutationIntent(pair:next.id,path:path,kind:.copy,previous:nil,
                    source:stamp,sourceParents:[:],bootSession:MutationIntent.currentBootSession())
            }
            try db.beginNewFileBatch(more)
            try db.markBatchQuiescent(next.id)
            let finalPair=MirrorPair(source:l.source.path,destination:l.target.path)
            var scans=0
            let result=try e.synchronize([finalPair],mirrorEnabled:false,continueOnError:true,
                onScan:{if $0 == .destination {scans+=1}})
            XCTAssertEqual(scans,1)
            XCTAssertEqual(result.errors,0)
            XCTAssertEqual(result.deleted,0)
            XCTAssertFalse(try db.hasActiveBatch())
            XCTAssertEqual(try sync(e,[finalPair]).copied,0)
        }
    }

    func testStoppedBatchAllowsReadOnlyAuditAndReset()throws {
        try lab { l in
            let fm=FileManager.default
            let names=["a.jpg","b.jpg"]
            for name in names {try write(Data([1,2,3]),name,under:l.source)}
            do {
                let e=try engine(l,.native)
                _=try e.verifyArchive([l.pair])
            }
            try localFixtureBudget(l)
            let url=l.state.appendingPathComponent("snapshot.sqlite3")
            let boot=MutationIntent.currentBootSession()
            let intents=try names.map{path in
                MutationIntent(pair:l.pair.id,path:path,kind:.copy,previous:nil,
                    source:try FileStamp(rawStat(l.source.appendingPathComponent(path))),sourceParents:[:],bootSession:boot)
            }
            do {
                let db=try SnapshotDatabase(url)
                try db.beginNewFileBatch(intents)
            }
            XCTAssertThrowsError(try LiteFactoryReset.schedule(in:l.state,configuredPaths:[l.source.path,l.target.path]))
            do {let e=try engine(l,.native);XCTAssertThrowsError(try e.scanDestinations([l.pair]))}
            try write(Data([9,8,7]),names[0],under:l.target)
            do {let db=try SnapshotDatabase(url);try db.markBatchQuiescent(l.pair.id)}
            do {
                let e=try engine(l,.native)
                XCTAssertThrowsError(try e.scanDestinations([l.pair],allowStoppedBatch:false))
                XCTAssertThrowsError(try e.scanDestinations([l.pair],cancelled:{true}))
                XCTAssertTrue(try SnapshotDatabase(url).hasActiveBatch())
                _=try e.scanDestinations([l.pair])
            }
            do {
                let db=try SnapshotDatabase(url)
                XCTAssertFalse(try db.hasActiveBatch())
                let saved=try XCTUnwrap(db.read(l.pair.id))
                XCTAssertNil(saved.entries[names[0]]?.sourceProof)
                XCTAssertNotNil(saved.entries[names[0]])
                XCTAssertNil(saved.entries[names[1]])
            }
            XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(names[0])),Data([9,8,7]))
            XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent(names[1]).path))
            // Seed another stopped new-file batch and verify the reset is
            // permitted without touching either archive.
            try localFixtureBudget(l)
            let newNames=["c.jpg","d.jpg"]
            for name in newNames {try write(Data([4]),name,under:l.source)}
            let pending=try newNames.map{path in
                MutationIntent(pair:l.pair.id,path:path,kind:.copy,previous:nil,
                    source:try FileStamp(rawStat(l.source.appendingPathComponent(path))),sourceParents:[:],bootSession:boot)
            }
            do {
                let db=try SnapshotDatabase(url)
                try db.beginNewFileBatch(pending)
                try db.markBatchQuiescent(l.pair.id)
            }
            try LiteFactoryReset.schedule(in:l.state,configuredPaths:[l.source.path,l.target.path])
            XCTAssertTrue(try LiteFactoryReset.completeIfScheduled(in:l.state))
            XCTAssertFalse(fm.fileExists(atPath:url.path))
            XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(names[0])),Data([9,8,7]))
            XCTAssertEqual(try Data(contentsOf:l.source.appendingPathComponent(newNames[0])),Data([4]))
        }
    }

    func testNewFileBatchJournalDurableIndependentCompletion() throws {
        try lab { l in
            let fm=FileManager.default
            let names=["a.jpg","b.jpg","c.jpg"]
            for name in names {try write(Data([1,2,3]),name,under:l.source)}
            do {
                let e=try engine(l,.native)
                _=try e.verifyArchive([l.pair])
            }
            try localFixtureBudget(l)
            let url=l.state.appendingPathComponent("snapshot.sqlite3")
            let boot=MutationIntent.currentBootSession()
            let intents=try names.map{path in
                MutationIntent(pair:l.pair.id,path:path,kind:.copy,previous:nil,
                    source:try FileStamp(rawStat(l.source.appendingPathComponent(path))),
                    sourceParents:[:],bootSession:boot)
            }
            var expectedBudget:[DestinationCapacity]=[]
            let initial=try SnapshotDatabase(url).capacities()
            do {
                let db=try SnapshotDatabase(url)
                expectedBudget=initial
                let v=try VolumeFingerprint.read(at:l.target)
                for record in intents {
                    try DestinationCapacity.debit(&expectedBudget,key:DestinationCapacity.key(for:v),network:false,amount:DestinationCapacity.charge(size:try XCTUnwrap(record.source).size))
                }
                try db.beginNewFileBatch(intents)
                XCTAssertEqual(try db.batch(l.pair.id),intents)
                XCTAssertEqual(try db.pending(l.pair.id),intents[0])
                // Read the legacy payload exactly as v0.1.3/v0.1.4 did.
                // A manual downgrade must fail closed while a batch exists.
                var rawDB:OpaquePointer?
                XCTAssertEqual(sqlite3_open_v2(url.path,&rawDB,SQLITE_OPEN_READONLY,nil),SQLITE_OK)
                let legacyDB=try XCTUnwrap(rawDB)
                defer {sqlite3_close(legacyDB)}
                var rawStatement:OpaquePointer?
                XCTAssertEqual(sqlite3_prepare_v2(legacyDB,"SELECT payload FROM lite_pending",-1,&rawStatement,nil),SQLITE_OK)
                let statement=try XCTUnwrap(rawStatement)
                defer {sqlite3_finalize(statement)}
                XCTAssertEqual(sqlite3_step(statement),SQLITE_ROW)
                let rawBytes=try XCTUnwrap(sqlite3_column_blob(statement,0))
                let legacyPayload=Data(bytes:rawBytes,count:Int(sqlite3_column_bytes(statement,0)))
                XCTAssertThrowsError(try JSONDecoder().decode(MutationIntent.self,from:legacyPayload))
                XCTAssertEqual(String(data:legacyPayload,encoding:.utf8),"MACSYNC-LITE-BATCH-V1:"+l.pair.id.uuidString)

                XCTAssertEqual(try db.capacities(),expectedBudget)
                XCTAssertTrue(try XCTUnwrap(db.read(l.pair.id)).dirty)
                XCTAssertThrowsError(try db.beginNewFileBatch(intents))
                XCTAssertThrowsError(try db.complete(l.pair.id,path:names[0],entry:nil))
                XCTAssertThrowsError(try db.markQuiescent(l.pair.id))
                XCTAssertThrowsError(try db.completeBatchMember(l.pair.id,path:names[0],entry:nil,currentBoot:boot))
                XCTAssertEqual(try db.capacities(),expectedBudget)
            }
            // Fresh connection; a simulated confirmed copy can be acknowledged
            // out of order. Remaining intents and capacity survive a restart.
            let db=try SnapshotDatabase(url)
            XCTAssertTrue(try db.hasActiveBatch())
            XCTAssertEqual(try db.batch(l.pair.id),intents)
            do {
                let e=try engine(l,.native)
                XCTAssertThrowsError(try e.synchronize([l.pair],mirrorEnabled:true))
                XCTAssertThrowsError(try e.verifyArchive([l.pair]))
            }
            try db.markBatchQuiescent(l.pair.id)
            let record=intents[1]
            let src=l.source.appendingPathComponent(record.path)
            let dst=l.target.appendingPathComponent(record.path)
            try fm.copyItem(at:src,to:dst)
            let stamp=try FileStamp(rawStat(dst))
            let proof=try XCTUnwrap(record.source)
            let entry=SnapshotEntry(target:stamp,sourceProof:proof)
            let cycle=UUID()
            let detail=LiteFileEvent(cycle:cycle,kind:.new,path:record.path,bytes:stamp.size)
            XCTAssertThrowsError(try db.completeBatchMember(l.pair.id,path:record.path,entry:SnapshotEntry(target:stamp,sourceProof:nil),currentBoot:boot))
            try db.completeBatchMember(l.pair.id,path:record.path,entry:entry,event:detail,currentBoot:boot)
            XCTAssertEqual(try db.batch(l.pair.id).map(\.path),[names[0],names[2]])
            XCTAssertEqual(try XCTUnwrap(db.read(l.pair.id)).entries[record.path],entry)
            XCTAssertTrue(try XCTUnwrap(db.read(l.pair.id)).dirty)
            XCTAssertEqual(try db.events(cycle:cycle,kind:.new,query:"",offset:0,limit:10),[detail])
            XCTAssertThrowsError(try db.completeBatchMember(l.pair.id,path:record.path,entry:entry,currentBoot:boot))
            for path in [names[0],names[2]] {
                XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent(path).path))
                try db.completeBatchMember(l.pair.id,path:path,entry:nil,currentBoot:boot)
            }
            XCTAssertFalse(try db.hasActiveBatch())
            XCTAssertNil(try db.pending(l.pair.id))
            XCTAssertFalse(try XCTUnwrap(db.read(l.pair.id)).dirty)
            XCTAssertEqual(try db.capacities(),expectedBudget)
            // Exhausted budget must fail atomically without persisting intents.
            var low=expectedBudget
            for index in low.indices {low[index].estimatedFreeBytes=low[index].reserveBytes}
            try db.saveCapacities(low)
            XCTAssertThrowsError(try db.beginNewFileBatch([intents[0],intents[2]]))
            XCTAssertEqual(try db.capacities(),low)
            XCTAssertFalse(try db.hasActiveBatch())
            XCTAssertFalse(try XCTUnwrap(db.read(l.pair.id)).dirty)
            print("LITE_V015_BATCH_JOURNAL durable=true independent=true dirty_until_last=true capacity_atomic=true legacy_blocked=true")
        }
    }

    func testBatchRecoveryVerifiesContentAndPreservesConflict() throws {
        try lab { l in
            let fm=FileManager.default
            let names=["Album/a.jpg","Album/b.jpg","Album/c.jpg"]
            let payload=Data([1,2,3])
            let divergent=Data([4,5,6])
            for name in names {try write(payload,name,under:l.source)}
            try fm.createDirectory(at:l.target.appendingPathComponent("Album"),withIntermediateDirectories:true)
            do {
                let e=try engine(l,.native)
                _=try e.verifyArchive([l.pair])
            }
            try localFixtureBudget(l)
            let url=l.state.appendingPathComponent("snapshot.sqlite3")
            let pair=try BoundPair(l.pair)
            let boot=UUID().uuidString
            let ancestor=try FileStamp(rawStat(l.source.appendingPathComponent("Album")))
            let intents=try names.map{path in
                MutationIntent(pair:l.pair.id,path:path,kind:.copy,previous:nil,
                    source:try FileStamp(rawStat(l.source.appendingPathComponent(path))),
                    sourceParents:["Album":ancestor],bootSession:boot)
            }
            let cycle=UUID()
            do {
                let db=try SnapshotDatabase(url)
                try db.beginNewFileBatch(intents)
                // Construct a stopped-worker fixture: one complete copy,
                // one conflicting same-size object, one absent object.
                // This simulates the outcomes; it is not the transfer engine.
                try fm.copyItem(at:l.source.appendingPathComponent(names[0]),to:l.target.appendingPathComponent(names[0]))
                try write(divergent,names[1],under:l.target)
                let date=try XCTUnwrap(try fm.attributesOfItem(atPath:l.source.appendingPathComponent(names[1]).path)[.modificationDate] as? Date)
                try fm.setAttributes([.modificationDate:date],ofItemAtPath:l.target.appendingPathComponent(names[1]).path)
                XCTAssertThrowsError(try BatchRecovery.reconcile(db:db,config:l.pair,pair:pair,currentBoot:boot,cycle:cycle,cancelled:{false},check:{try pair.verify()}))
                XCTAssertEqual(try db.batch(l.pair.id),intents)
                try db.markBatchQuiescent(l.pair.id)
            }
            // Fresh connection models a restart after the worker stopped.
            let db=try SnapshotDatabase(url)
            let reserved=try db.capacities()
            let first=try BatchRecovery.reconcile(db:db,config:l.pair,pair:pair,currentBoot:boot,cycle:cycle,cancelled:{false},check:{try pair.verify()})
            XCTAssertEqual(Set(first.confirmed.keys),[names[0]])
            XCTAssertEqual(first.absent,[names[2]])
            XCTAssertEqual(first.unresolved,[names[1]])
            XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(names[1])),divergent)
            XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent(names[2]).path))
            XCTAssertEqual(try db.batch(l.pair.id).map(\.path),[names[1]])
            XCTAssertTrue(try XCTUnwrap(db.isDirty(l.pair.id)))
            XCTAssertNil(try db.entry(l.pair.id,path:names[1]))
            XCTAssertNil(try db.entry(l.pair.id,path:names[2]))
            XCTAssertEqual(try db.capacities(),reserved)
            XCTAssertEqual(try db.events(cycle:cycle,kind:.new,query:"",offset:0,limit:10).map(\.path),[names[0]])
            // User/fixture removes the conflicting file externally. Recovery
            // itself must never delete, overwrite or recopy it.
            try fm.removeItem(at:l.target.appendingPathComponent(names[1]))
            let second=try BatchRecovery.reconcile(db:db,config:l.pair,pair:pair,currentBoot:boot,cycle:cycle,cancelled:{false},check:{try pair.verify()})
            XCTAssertEqual(second.absent,[names[1]])
            XCTAssertTrue(second.unresolved.isEmpty)
            XCTAssertFalse(try db.hasActiveBatch())
            XCTAssertFalse(try XCTUnwrap(db.isDirty(l.pair.id)))
            XCTAssertEqual(try db.capacities(),reserved)
            XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(names[0])),payload)
            print("LITE_V015_BATCH_RECOVERY bytes_verified=true conflict_preserved=true absent_replanned=true restart=true no_filesystem_mutation=true")
        }
    }

    func testBatchPreflightRejectsChangedSourceAndDestinationConflict() throws {
        try lab { l in
            let fm=FileManager.default
            let names=["Album/a.jpg","Album/b.jpg"]
            for name in names {try write(Data([1,2,3]),name,under:l.source)}
            try fm.createDirectory(at:l.target.appendingPathComponent("Album"),withIntermediateDirectories:true)
            do {
                let e=try engine(l,.native)
                _=try e.verifyArchive([l.pair])
            }
            let db=try SnapshotDatabase(l.state.appendingPathComponent("snapshot.sqlite3"))
            let snapshot=try XCTUnwrap(db.read(l.pair.id)).entries
            let pair=try BoundPair(l.pair)
            let ancestor=try FileStamp(rawStat(l.source.appendingPathComponent("Album")))
            let boot=UUID().uuidString
            let records=try names.map{path in
                MutationIntent(pair:l.pair.id,path:path,kind:.copy,previous:nil,
                    source:try FileStamp(rawStat(l.source.appendingPathComponent(path))),
                    sourceParents:["Album":ancestor],bootSession:boot)
            }
            let manifest=try BatchPreflight.validate(records,pair:pair,snapshot:snapshot,check:{try pair.verify()})
            XCTAssertEqual(manifest.items.map(\.path),names)
            let conflict=l.target.appendingPathComponent(names[1])
            try write(Data([8]),names[1],under:l.target)
            XCTAssertThrowsError(try BatchPreflight.validate(records,pair:pair,snapshot:snapshot,check:{try pair.verify()}))
            XCTAssertEqual(try Data(contentsOf:conflict),Data([8]))
            try fm.removeItem(at:conflict)
            try write(Data([9,8,7,6]),names[0],under:l.source)
            XCTAssertThrowsError(try BatchPreflight.validate(records,pair:pair,snapshot:snapshot,check:{try pair.verify()}))
            XCTAssertFalse(try db.hasActiveBatch())
            XCTAssertFalse(try XCTUnwrap(db.isDirty(l.pair.id)))
            XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent(names[0]).path))
            print("LITE_V015_BATCH_PREFLIGHT exact=true changed_source_rejected=true conflict_preserved=true read_only=true")
        }
    }

    func testSynchronizeRecoversStoppedBatchWithoutDestinationScan() throws {
        try lab { l in
            let fm=FileManager.default
            let names=["Album/a.jpg","Album/b.jpg"]
            let payload=Data([1,2,3])
            for name in names {try write(payload,name,under:l.source)}
            try fm.createDirectory(at:l.target.appendingPathComponent("Album"),withIntermediateDirectories:true)
            do {
                let e=try engine(l,.native)
                _=try e.verifyArchive([l.pair])
            }
            try localFixtureBudget(l)
            let url=l.state.appendingPathComponent("snapshot.sqlite3")
            let boot=MutationIntent.currentBootSession()
            let ancestor=try FileStamp(rawStat(l.source.appendingPathComponent("Album")))
            let records=try names.map{path in
                MutationIntent(pair:l.pair.id,path:path,kind:.copy,previous:nil,
                    source:try FileStamp(rawStat(l.source.appendingPathComponent(path))),
                    sourceParents:["Album":ancestor],bootSession:boot)
            }
            let db=try SnapshotDatabase(url)
            try db.beginNewFileBatch(records)
            let completed=l.target.appendingPathComponent(names[0])
            try fm.copyItem(at:l.source.appendingPathComponent(names[0]),to:completed)
            let stamp=try FileStamp(rawStat(completed))
            do {
                let e=try engine(l,.native)
                XCTAssertThrowsError(try e.synchronize([l.pair],mirrorEnabled:true))
                XCTAssertThrowsError(try e.verifyArchive([l.pair]))
            }
            try db.markBatchQuiescent(l.pair.id)
            let e=try engine(l,.native)
            let result=try sync(e,[l.pair],cycle:UUID())
            XCTAssertEqual(result.recoveredOperations,1)
            XCTAssertEqual(result.copied,2)
            XCTAssertEqual(result.newFiles,2)
            XCTAssertEqual(result.deleted,0)
            XCTAssertEqual(try FileStamp(rawStat(completed)),stamp)
            XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(names[1])),payload)
            XCTAssertFalse(try db.hasActiveBatch())
            XCTAssertFalse(try XCTUnwrap(db.isDirty(l.pair.id)))
            XCTAssertEqual(try sync(e,[l.pair]).copied,0)
            print("LITE_V015_BATCH_SYNC_RECOVERY no_destination_scan=true no_recopy=true missing_replanned=true worker_blocked=true")
        }
    }

    func testBatchAliasIndexReuseAndInvalidation() throws {
        try lab { l in
            let names=["a.jpg","b.jpg","c.jpg","d.jpg","e.jpg","f.jpg"]
            for name in names {try write(Data([1,2,3]),name,under:l.source)}
            do {
                let e=try engine(l,.native)
                _=try e.verifyArchive([l.pair])
            }
            try localFixtureBudget(l)
            let url=l.state.appendingPathComponent("snapshot.sqlite3")
            let boot=MutationIntent.currentBootSession()
            let db=try SnapshotDatabase(url)
            func record(_ path:String)throws->MutationIntent {
                MutationIntent(pair:l.pair.id,path:path,kind:.copy,previous:nil,
                    source:try FileStamp(rawStat(l.source.appendingPathComponent(path))),
                    sourceParents:[:],bootSession:boot)
            }
            func retire(_ paths:[String])throws {
                try db.markBatchQuiescent(l.pair.id)
                for path in paths {
                    try db.completeBatchMember(l.pair.id,path:path,entry:nil,currentBoot:boot)
                }
            }
            try db.beginNewFileBatch([record("a.jpg"),record("b.jpg")])
            XCTAssertEqual(db.batchAliasIndexBuilds,1)
            try db.markBatchQuiescent(l.pair.id)
            let source=try XCTUnwrap(record("a.jpg").source)
            let stamp=SnapshotEntry(target:source,sourceProof:source)
            try db.completeBatchMember(l.pair.id,path:"a.jpg",entry:stamp,currentBoot:boot)
            try db.completeBatchMember(l.pair.id,path:"b.jpg",entry:nil,currentBoot:boot)
            try db.beginNewFileBatch([record("c.jpg"),record("d.jpg")])
            XCTAssertEqual(db.batchAliasIndexBuilds,1)
            try retire(["c.jpg","d.jpg"])
            // Same connection: a case-equivalent snapshot key must be
            // rejected even when the cached index was already built.
            try db.put(l.pair.id,"E.JPG",stamp)
            XCTAssertThrowsError(try db.beginNewFileBatch([record("e.jpg"),record("f.jpg")]))
            XCTAssertFalse(try db.hasActiveBatch())
            try db.remove(l.pair.id,"E.JPG")
            try db.beginNewFileBatch([record("e.jpg"),record("f.jpg")])
            try retire(["e.jpg","f.jpg"])
            let builds=db.batchAliasIndexBuilds
            // A second SQLite connection invalidates the first index.
            let other=try SnapshotDatabase(url)
            try other.put(l.pair.id,"C.JPG",stamp)
            XCTAssertThrowsError(try db.beginNewFileBatch([record("c.jpg"),record("d.jpg")]))
            XCTAssertEqual(db.batchAliasIndexBuilds,builds+1)
            XCTAssertFalse(try db.hasActiveBatch())
            XCTAssertFalse(try XCTUnwrap(db.isDirty(l.pair.id)))
            try other.remove(l.pair.id,"C.JPG")
            try db.beginNewFileBatch([record("c.jpg"),record("d.jpg")])
            try retire(["c.jpg","d.jpg"])
            XCTAssertEqual(try db.entry(l.pair.id,path:"a.jpg"),stamp)
            XCTAssertFalse(try db.hasActiveBatch())
            print("LITE_V015_BATCH_ALIAS_CACHE reused=true own_writes=true external_invalidated=true conflict_rejected=true")
        }
    }

    func testBatchTransportRejectsRootSymlinkWithoutLaunching() throws {
        try lab { l in
            let fm=FileManager.default
            let sourceAlias=l.base.appendingPathComponent("source-alias")
            let targetAlias=l.base.appendingPathComponent("target-alias")
            try fm.createSymbolicLink(at:sourceAlias,withDestinationURL:l.source)
            try fm.createSymbolicLink(at:targetAlias,withDestinationURL:l.target)
            let batch=try RcloneNewFileBatch([.init(path:"a.jpg",size:1),.init(path:"b.jpg",size:1)])
            let transfer=StageTransferEngine.rcloneDirect(URL(fileURLWithPath:"/usr/bin/false"))
            var launched=false
            for (source,target) in [(sourceAlias,l.target),(l.source,targetAlias)] {
                XCTAssertThrowsError(try transfer.copyNewBatch(batch,sourceRoot:source,destinationRoot:target,
                    shouldContinue:{true},launched:{launched=true},progress:{_,_ in})){error in
                    guard let mounted=error as? MountedCopyError,case .invalidMapping=mounted else {
                        return XCTFail("Expected invalid mapping before launch")
                    }
                }
            }
            XCTAssertFalse(launched)
            XCTAssertTrue(try fm.contentsOfDirectory(atPath:l.target.path).isEmpty)
            print("LITE_V015_BATCH_ROOTS symlink_rejected=true no_launch=true")
        }
    }

    func testNewFileBatchRejectsUnsafeManifest() throws {
        func manifest(_ paths:[String])throws->RcloneNewFileBatch {
            try RcloneNewFileBatch(paths.map{.init(path:$0,size:1)})
        }
        let paths=["Album/ Foto à.jpg","Album/#literal.jpg"]
        let valid=try manifest(paths)
        XCTAssertEqual(valid.totalBytes,2)
        XCTAssertEqual(valid.rawList,Data((paths.joined(separator:"\n")+"\n").utf8))
        for bad in [["one.jpg"],["a.jpg","A.JPG"],["Album/a.jpg","album/b.jpg"],
                    ["Album","Album/a.jpg"],["/outside.jpg","ok.jpg"],["../outside.jpg","ok.jpg"],
                    ["a\nb.jpg","ok.jpg"],["a\rb.jpg","ok.jpg"],["a\\b.jpg","ok.jpg"],
                    ["Album/.DS_Store","ok.jpg"],["Album/._hidden","ok.jpg"],
                    [".macsync-lite-staging/a.jpg","ok.jpg"],["\u{FEFF}hidden.jpg","ok.jpg"]] {
            XCTAssertThrowsError(try manifest(bad))
        }
        XCTAssertThrowsError(try manifest((0...RcloneNewFileBatch.maximumFiles).map{"\($0).jpg"}))
        XCTAssertThrowsError(try RcloneNewFileBatch([.init(path:"a.jpg",size:RcloneNewFileBatch.maximumBytes),.init(path:"b.jpg",size:1)]))
        XCTAssertThrowsError(try RcloneNewFileBatch([.init(path:"a.jpg",size:-1),.init(path:"b.jpg",size:1)]))
        print("LITE_V015_BATCH_MANIFEST bounded=true literal=true aliases_rejected=true metadata_rejected=true")
    }

    func testActualSMBOptInBatchMirrorIntegration()throws {
        let (root,helper)=try smb()
        try lab(root){l in
            let names=(0..<8).map{"Album/Foto à \($0).jpg"}
            let payload=Data(repeating:0x42,count:64*1024)
            for name in names {try write(payload,name,under:l.source)}
            try write(payload,"Album/.DS_Store",under:l.source)
            try write(payload,"Album/._metadata",under:l.source)
            let e=try engine(l,.rclone(helper))
            e.experimentalSMBBatches=true
            _=try e.verifyArchive([l.pair])
            let cycle=UUID()
            var sides:[MirrorEngine.ScanSide]=[]
            var batchReports=0
            let result=try e.synchronize([l.pair],mirrorEnabled:true,onScan:{sides.append($0)},onProgress:{p in
                if p.phase=="Trasferimento lotto"{batchReports+=1}
            },cycle:cycle)
            XCTAssertGreaterThan(batchReports,0)
            XCTAssertEqual(result.copied,names.count)
            XCTAssertEqual(result.newFiles,names.count)
            XCTAssertEqual(result.errors,0)
            XCTAssertFalse(sides.isEmpty)
            XCTAssertTrue(sides.allSatisfy{$0 == .source})
            for name in names {
                XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(name)),payload)
            }
            let db=try SnapshotDatabase(l.state.appendingPathComponent("snapshot.sqlite3"))
            XCTAssertFalse(try db.hasActiveBatch())
            XCTAssertNil(try db.pending(l.pair.id))
            XCTAssertFalse(try XCTUnwrap(db.isDirty(l.pair.id)))
            let events=try db.events(cycle:cycle,kind:.new,query:"",offset:0,limit:30)
            XCTAssertEqual(Set(events.filter{$0.bytes != nil}.map(\.path)),Set(names))
            XCTAssertFalse(FileManager.default.fileExists(atPath:l.target.appendingPathComponent("Album/.DS_Store").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath:l.target.appendingPathComponent("Album/._metadata").path))
            XCTAssertEqual(try sync(e,[l.pair]).copied,0)
            let changed=Data([9,8,7])
            try write(changed,names[0],under:l.source)
            let delta=try sync(e,[l.pair])
            XCTAssertEqual(delta.updatedFiles,1)
            XCTAssertEqual(delta.newFiles,0)
            XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(names[0])),changed)
            XCTAssertFalse(try db.hasActiveBatch())
            print("LITE_V015_BATCH_MIRROR_SMB actual=true journal_cleared=true history=true no_destination_scan=true no_recopy=true update_individual=true")
        }
    }

    func testActualSMBBatchConflictPreservesExistingFileAndMirror()throws {
        let (root,helper)=try smb()
        try lab(root){l in
            let fm=FileManager.default
            let names=["Album/a.jpg","Album/b.jpg","Album/c.jpg"]
            let payload=Data(repeating:0x42,count:64*1024)
            let previous=Data(repeating:0x11,count:64*1024)
            let old="Album/old.jpg"
            try write(previous,old,under:l.source)
            do {
                let e=try engine(l,.rclone(helper))
                _=try e.verifyArchive([l.pair])
                XCTAssertEqual(try sync(e,[l.pair]).copied,1)
            }
            try fm.removeItem(at:l.source.appendingPathComponent(old))
            for name in names {try write(payload,name,under:l.source)}
            // Create the conflict after both preflight checks, just before
            // starting the actual pinned Rclone subprocess.
            let wrapper=l.base.appendingPathComponent("batch-conflict")
            let escaped=helper.path.replacingOccurrences(of:"'",with:"'\\''")
            let script="#!/bin/sh\nfor arg in \"$@\"; do last=\"$arg\"; done\nif [ \"$1\" = copy ]; then\n  (set -C; printf x > \"$last/Album/b.jpg\") || exit 9\nfi\nexec '"+escaped+"' \"$@\"\n"
            try script.write(to:wrapper,atomically:true,encoding:.utf8)
            try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:wrapper.path)
            let url=l.state.appendingPathComponent("snapshot.sqlite3")
            var confirmed:FileStamp?
            do {
                let e=try engine(l,.rclone(wrapper))
                e.experimentalSMBBatches=true
                var batchReports=0
                let result=try e.synchronize([l.pair],mirrorEnabled:true,continueOnError:true,onProgress:{p in
                    if p.phase=="Trasferimento lotto"{batchReports+=1}
                })
                XCTAssertGreaterThan(batchReports,0)
                XCTAssertEqual(result.copied,2)
                XCTAssertGreaterThan(result.errors,0)
                XCTAssertEqual(result.deleted,0)
                XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(old)),previous)
                XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(names[1])),Data([120]))
                XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(names[0])),payload)
                XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(names[2])),payload)
                let db=try SnapshotDatabase(url)
                XCTAssertEqual(try db.batch(l.pair.id).map(\.path),[names[1]])
                XCTAssertTrue(try XCTUnwrap(db.isDirty(l.pair.id)))
                confirmed=try FileStamp(rawStat(l.target.appendingPathComponent(names[0])))
            }
            // Only the test/user resolves the foreign object; the engine
            // never removes or overwrites it to force the batch to finish.
            try fm.removeItem(at:l.target.appendingPathComponent(names[1]))
            let e=try engine(l,.rclone(helper))
            e.experimentalSMBBatches=true
            let next=try sync(e,[l.pair])
            XCTAssertEqual(next.copied,1)
            XCTAssertEqual(next.deleted,1)
            XCTAssertEqual(try FileStamp(rawStat(l.target.appendingPathComponent(names[0]))),confirmed)
            XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(names[1])),payload)
            XCTAssertFalse(try SnapshotDatabase(url).hasActiveBatch())
            print("LITE_V015_BATCH_CONFLICT_SMB independent=true conflict_preserved=true old_mirror_preserved=true resume_without_recopy=true")
        }
    }

    func testActualSMBBatchCancellationAndRestart()throws {
        let (root,helper)=try smb()
        try lab(root){l in
            let fm=FileManager.default
            let names=["Album/a.jpg","Album/b.jpg","Album/c.jpg"]
            let payload=Data(repeating:0x34,count:64*1024)
            for name in names {try write(payload,name,under:l.source)}
            // Fault injector: one real Rclone copy, then a cancellable
            // stopped-progress worker. No detached child remains on cancel.
            let wrapper=l.base.appendingPathComponent("batch-cancel")
            let signal=l.base.appendingPathComponent("first-copy-done")
            let escaped=helper.path.replacingOccurrences(of:"'",with:"'\\''")
            let signalPath=signal.path.replacingOccurrences(of:"'",with:"'\\''")
            let script="#!/bin/sh\nif [ \"$1\" != copy ]; then exec '"+escaped+"' \"$@\"; fi\nprev=''\nlast=''\nfor arg in \"$@\"; do prev=\"$last\"; last=\"$arg\"; done\n'"+escaped+"' copyto --config /dev/null --immutable -- \"$prev/Album/a.jpg\" \"$last/Album/a.jpg\" || exit $?\n/usr/bin/touch '"+signalPath+"'\nexec /bin/sleep 10\n"
            try script.write(to:wrapper,atomically:true,encoding:.utf8)
            try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:wrapper.path)
            let url=l.state.appendingPathComponent("snapshot.sqlite3")
            var stamp:FileStamp?
            do {
                let e=try engine(l,.rclone(wrapper))
                e.experimentalSMBBatches=true
                _=try e.verifyArchive([l.pair])
                XCTAssertThrowsError(try e.synchronize([l.pair],mirrorEnabled:true,cancelled:{fm.fileExists(atPath:signal.path)}))
                XCTAssertTrue(fm.fileExists(atPath:signal.path))
                let db=try SnapshotDatabase(url)
                let pending=try db.batch(l.pair.id)
                XCTAssertEqual(pending.map(\.path),names)
                XCTAssertTrue(pending.allSatisfy{$0.quiescent})
                XCTAssertTrue(try XCTUnwrap(db.isDirty(l.pair.id)))
                stamp=try FileStamp(rawStat(l.target.appendingPathComponent(names[0])))
                for path in names.dropFirst(){XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent(path).path))}
            }
            let e=try engine(l,.rclone(helper))
            e.experimentalSMBBatches=true
            let next=try sync(e,[l.pair])
            XCTAssertEqual(next.recoveredOperations,1)
            XCTAssertEqual(next.copied,3)
            XCTAssertEqual(try FileStamp(rawStat(l.target.appendingPathComponent(names[0]))),stamp)
            for name in names {XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(name)),payload)}
            XCTAssertFalse(try SnapshotDatabase(url).hasActiveBatch())
            XCTAssertEqual(try sync(e,[l.pair]).copied,0)
            print("LITE_V015_BATCH_CANCEL_SMB partial_real_copy=true stopped_worker=true journal_preserved=true resume_without_recopy=true")
        }
    }

    func testLocalRcloneBatchCancellationAndRestart()throws {
        guard let executable=ProcessInfo.processInfo.environment["MACSYNC_LITE_TEST_RCLONE"] else {
            if ProcessInfo.processInfo.environment["MACSYNC_LITE_REQUIRE_SMB"]=="1" {throw LiteError.blocked("Required pinned Rclone fixture absent")}
            throw XCTSkip("Pinned Rclone fixture not requested")
        }
        let helper=URL(fileURLWithPath:executable)
        try lab{l in
            let fm=FileManager.default
            let names=["Album/a.jpg","Album/b.jpg","Album/c.jpg"]
            let payload=Data(repeating:0x34,count:64*1024)
            for name in names {try write(payload,name,under:l.source)}
            // Fault injector: one real Rclone copy, then a cancellable
            // stopped-progress worker. No detached child remains on cancel.
            let wrapper=l.base.appendingPathComponent("batch-cancel")
            let signal=l.base.appendingPathComponent("first-copy-done")
            let escaped=helper.path.replacingOccurrences(of:"'",with:"'\\''")
            let signalPath=signal.path.replacingOccurrences(of:"'",with:"'\\''")
            let script="#!/bin/sh\nif [ \"$1\" != copy ]; then exec '"+escaped+"' \"$@\"; fi\nprev=''\nlast=''\nfor arg in \"$@\"; do prev=\"$last\"; last=\"$arg\"; done\n'"+escaped+"' copyto --config /dev/null --immutable -- \"$prev/Album/a.jpg\" \"$last/Album/a.jpg\" || exit $?\n/usr/bin/touch '"+signalPath+"'\nexec /bin/sleep 10\n"
            try script.write(to:wrapper,atomically:true,encoding:.utf8)
            try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:wrapper.path)
            let url=l.state.appendingPathComponent("snapshot.sqlite3")
            var stamp:FileStamp?
            var interruptedWorkspace:URL?
            do {
                let e=try engine(l,.rclone(wrapper))
                e.experimentalLocalBatches=true
                _=try e.verifyArchive([l.pair])
                try localFixtureBudget(l)
                XCTAssertThrowsError(try e.synchronize([l.pair],mirrorEnabled:true,cancelled:{fm.fileExists(atPath:signal.path)}))
                XCTAssertTrue(fm.fileExists(atPath:signal.path))
                let db=try SnapshotDatabase(url)
                let pending=try db.batch(l.pair.id)
                XCTAssertEqual(pending.map(\.path),names)
                XCTAssertTrue(pending.allSatisfy{$0.quiescent})
                XCTAssertTrue(try XCTUnwrap(db.isDirty(l.pair.id)))
                let proof=try XCTUnwrap(pending.first?.localWorkspace)
                XCTAssertTrue(pending.allSatisfy{$0.localWorkspace==proof})
                let owned=try LocalBatchWorkspace.restore(proof,pair:BoundPair(l.pair),check:{})
                interruptedWorkspace=owned.url
                stamp=try FileStamp(rawStat(owned.url.appendingPathComponent(names[0])))
                for path in names {XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent(path).path))}
                for path in names.dropFirst(){XCTAssertFalse(fm.fileExists(atPath:owned.url.appendingPathComponent(path).path))}
            }
            // A different, unjournaled workspace must not be swept or
            // inspected during recovery of the interrupted batch.
            let unrelated=try LocalBatchWorkspace.create(pair:BoundPair(l.pair),check:{})
            let sentinel=unrelated.url.appendingPathComponent("unverified.jpg")
            try Data([9,8,7]).write(to:sentinel)
            let e=try engine(l,.rclone(helper))
            e.experimentalLocalBatches=true
            let next=try sync(e,[l.pair])
            XCTAssertEqual(next.recoveredOperations,1)
            XCTAssertEqual(next.copied,3)
            XCTAssertTrue(try FileStamp(rawStat(l.target.appendingPathComponent(names[0]))).sameObject(XCTUnwrap(stamp)))
            for name in names {XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(name)),payload)}
            XCTAssertFalse(try SnapshotDatabase(url).hasActiveBatch())
            XCTAssertFalse(fm.fileExists(atPath:try XCTUnwrap(interruptedWorkspace).path))
            XCTAssertEqual(try Data(contentsOf:sentinel),Data([9,8,7]))
            XCTAssertEqual(try sync(e,[l.pair]).copied,0)
            XCTAssertEqual(try Data(contentsOf:sentinel),Data([9,8,7]))
            print("LITE_V015_BATCH_LOCAL_RECOVERY_CLEANUP empty_workspace_removed=true unrelated_preserved=true")
            print("LITE_V015_BATCH_CANCEL_LOCAL partial_real_copy=true stopped_worker=true journal_preserved=true exclusive_recovery=true resume_without_recopy=true")
        }
    }

    func testActualSMBBatchCrossPairMovePreservesOldMirrorUntilConfirmed()throws {
        let (root,helper)=try smb()
        try lab(root){a in try lab(root){b in
            let fm=FileManager.default
            let names=["album/a.jpg","album/b.jpg"]
            let payload=Data(repeating:0x42,count:64*1024)
            let pairs=[a.pair,b.pair]
            try write(Data([1]),"stay.jpg",under:a.source)
            try write(Data([2]),"stay.jpg",under:b.source)
            for path in names {try write(payload,path,under:a.source)}
            do {
                let e=try engine(a,.rclone(helper))
                _=try e.verifyArchive(pairs)
                XCTAssertEqual(try sync(e,pairs).copied,4)
            }
            try fm.moveItem(at:a.source.appendingPathComponent("album"),to:b.source.appendingPathComponent("album"))
            try write(Data([3,4,5]),"independent.jpg",under:a.source)
            // Force a conflict after preflight while copying the moved
            // directory to the second mapping. All actual transfers use
            // the pinned Rclone executable, including the independent copy.
            let wrapper=a.base.appendingPathComponent("cross-pair-batch-conflict")
            let escaped=helper.path.replacingOccurrences(of:"'",with:"'\\''")
            let script="#!/bin/sh\nfor arg in \"$@\"; do last=\"$arg\"; done\nif [ \"$1\" = copy ]; then\n  (set -C; printf x > \"$last/album/b.jpg\") || exit 9\nfi\nexec '"+escaped+"' \"$@\"\n"
            try script.write(to:wrapper,atomically:true,encoding:.utf8)
            try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:wrapper.path)
            let url=a.state.appendingPathComponent("snapshot.sqlite3")
            var stamp:FileStamp?
            do {
                let e=try engine(a,.rclone(wrapper))
                e.experimentalSMBBatches=true
                let partial=try e.synchronize(pairs,mirrorEnabled:true,continueOnError:true)
                XCTAssertEqual(partial.copied,2)
                XCTAssertGreaterThan(partial.errors,0)
                XCTAssertEqual(partial.deleted,0)
                for path in names {
                    XCTAssertEqual(try Data(contentsOf:a.target.appendingPathComponent(path)),payload)
                }
                XCTAssertEqual(try Data(contentsOf:a.target.appendingPathComponent("independent.jpg")),Data([3,4,5]))
                XCTAssertEqual(try Data(contentsOf:b.target.appendingPathComponent(names[0])),payload)
                XCTAssertEqual(try Data(contentsOf:b.target.appendingPathComponent(names[1])),Data([120]))
                let db=try SnapshotDatabase(url)
                XCTAssertTrue(try XCTUnwrap(db.isDirty(b.pair.id)))
                XCTAssertFalse(try XCTUnwrap(db.isDirty(a.pair.id)))
                XCTAssertEqual(try db.batch(b.pair.id).map(\.path),[names[1]])
                stamp=try FileStamp(rawStat(b.target.appendingPathComponent(names[0])))
            }
            // Resolve the synthetic foreign object outside the engine.
            try fm.removeItem(at:b.target.appendingPathComponent(names[1]))
            let e=try engine(a,.rclone(helper))
            e.experimentalSMBBatches=true
            let resumed=try sync(e,pairs)
            XCTAssertEqual(resumed.copied,1)
            XCTAssertEqual(resumed.deleted,3)
            XCTAssertEqual(try FileStamp(rawStat(b.target.appendingPathComponent(names[0]))),stamp)
            for path in names {
                XCTAssertEqual(try Data(contentsOf:b.target.appendingPathComponent(path)),payload)
            }
            XCTAssertFalse(fm.fileExists(atPath:a.target.appendingPathComponent("album").path))
            XCTAssertFalse(try SnapshotDatabase(url).hasActiveBatch())
            XCTAssertEqual(try sync(e,pairs).copied,0)
            print("LITE_V015_BATCH_CROSS_PAIR_SMB old_mirror_preserved=true independent_copy=true conflict_preserved=true copy_before_delete=true no_recopy=true")
        }}
    }

    func testActualSMBBatchEndToEndTiming()throws {
        let (root,helper)=try smb()
        let names=(0..<24).map{String(format:"Album %02d/Photo à %02d.jpg",$0/6,$0)}
        let payload=Data(repeating:0x42,count:64*1024)
        func measure(_ grouped:Bool)throws->Double {
            var elapsed=0.0
            try lab(root){l in
                for name in names {try write(payload,name,under:l.source)}
                let e=try MirrorEngine(stateDirectory:l.state,transfer:.rclone(helper),minimumStableAge:0,enableRcloneBatches:grouped)
                _=try e.verifyArchive([l.pair])
                var sides:[MirrorEngine.ScanSide]=[]
                var observedBatch=false
                let start=ProcessInfo.processInfo.systemUptime
                let result=try e.synchronize([l.pair],mirrorEnabled:true,onScan:{sides.append($0)},onProgress:{p in
                    if p.phase=="Trasferimento lotto"{observedBatch=true}
                })
                elapsed=ProcessInfo.processInfo.systemUptime-start
                XCTAssertEqual(result.copied,names.count)
                XCTAssertEqual(result.errors,0)
                XCTAssertEqual(observedBatch,grouped)
                XCTAssertTrue(sides.allSatisfy{$0 == .source})
                for name in names {XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(name)),payload)}
                XCTAssertEqual(try sync(e,[l.pair]).copied,0)
            }
            return elapsed
        }
        let single=try measure(false)
        let grouped=try measure(true)
        XCTAssertGreaterThan(single,0)
        XCTAssertGreaterThan(grouped,0)
        // Do not impose a speed threshold on shared hosted runners.
        print("LITE_V015_BATCH_E2E_SMB files=\(names.count) bytes=\(payload.count*names.count) individual_s=\(single) grouped_s=\(grouped) speedup=\(single/grouped)")
    }

    func testCoordinatedDestinationAuditThenSourceScanAndRclone()throws {
        let (root,helper)=try smb()
        try lab(root){l in
            let fm=FileManager.default
            let e=try engine(l,.rclone(helper))
            try write(Data([1,2,3]),"already.jpg",under:l.source)
            _=try e.verifyArchive([l.pair])
            XCTAssertEqual(try sync(e,[l.pair]).copied,1)
            let payload=Data(repeating:0x42,count:64*1024)
            let names=["new-a.jpg","new-b.jpg"]
            for name in names {try write(payload,name,under:l.source)}
            var events:[String]=[]
            let audited=try e.scanDestinations([l.pair],onScan:{side in
                events.append(side == .destination ? "destination":"source")
            })
            XCTAssertEqual(audited.errors,0)
            XCTAssertEqual(events,["destination"])
            for name in names {XCTAssertFalse(fm.fileExists(atPath:l.target.appendingPathComponent(name).path))}
            e.experimentalSMBBatches=true
            let result=try e.synchronize([l.pair],mirrorEnabled:true,onScan:{side in
                events.append(side == .source ? "source":"destination")
            },onProgress:{progress in
                if progress.phase=="Trasferimento lotto" || progress.phase=="Trasferimento file" {events.append("copy")}
            })
            XCTAssertEqual(result.copied,2)
            XCTAssertEqual(result.errors,0)
            XCTAssertEqual(Array(events.prefix(2)),["destination","source"])
            XCTAssertEqual(events.filter{$0=="destination"}.count,1)
            XCTAssertEqual(events.filter{$0=="source"}.count,1)
            XCTAssertTrue(events.contains("copy"))
            for name in names {XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(name)),payload)}
            XCTAssertEqual(try sync(e,[l.pair]).copied,0)
            print("LITE_COORDINATED_SCAN_ORDER destination=true source_before_copy=true no_duplicate_scan=true rclone=true")
        }
    }

    // Realistic-size synthetic photo files, not user data. Default 100
    // for the isolated CI; 500 and 1000 can be requested explicitly.
    private func photoBenchmark(root:URL?,helper:URL)throws {
        let countsText=ProcessInfo.processInfo.environment["MACSYNC_LITE_PHOTO_BENCHMARK_COUNTS"] ?? "100"
        let counts=countsText.split(separator:",").compactMap{Int($0)}
        guard !counts.isEmpty,counts.allSatisfy({[100,500,1000].contains($0)}) else {
            throw LiteError.blocked("Invalid photo benchmark counts")
        }
        let mib=1_048_576
        for count in counts {
            let fixtures=(0..<count).map { i -> (String,Int) in
                let ext=i%50==0 ? "psd":i%10==0 ? "dng":"jpg"
                let bytes=(ext=="psd" ? 50:ext=="dng" ? 25:2+i%2)*mib
                return (String(format:"Album %04d/Foto à %04d.%@",i/5,i,ext),bytes)
            }
            let bytes=fixtures.reduce(Int64(0)){$0+Int64($1.1)}
            func measure(_ grouped:Bool)throws->(Double,String) {
                var elapsed=0.0,summary=""
                try lab(root){l in
                    let sourceVolume=try VolumeFingerprint.read(at:l.source)
                    let initial=try XCTUnwrap(DestinationCapacity.measure(root:l.source,volume:sourceVolume))
                    guard initial.measuredFreeBytes>2*bytes+100_000_000 else{throw LiteError.blocked("Insufficient real disk space for photo fixture")}
                    for (path,size) in fixtures {
                        var data=Data(count:size)
                        data.withUnsafeMutableBytes{(buffer:UnsafeMutableRawBufferPointer) in
                            arc4random_buf(buffer.baseAddress!,buffer.count)
                        }
                        try write(data,path,under:l.source)
                    }
                    let e=try MirrorEngine(stateDirectory:l.state,transfer:.rclone(helper),minimumStableAge:0,enableRcloneBatches:grouped)
                    _=try e.verifyArchive([l.pair])
                    let volume=try VolumeFingerprint.read(at:l.target)
                    if !volume.isNetworkVolume {
                        let measured=try XCTUnwrap(DestinationCapacity.measure(root:l.target,volume:volume))
                        guard measured.measuredFreeBytes>bytes+100_000_000 else{throw LiteError.blocked("Insufficient destination fixture space")}
                        let budget=2*bytes+100_000_000
                        try SnapshotDatabase(l.state.appendingPathComponent("snapshot.sqlite3")).saveCapacities([DestinationCapacity(key:DestinationCapacity.key(for:volume),network:false,volume:"photo-fixture",totalBytes:budget,measuredFreeBytes:budget*9/10,estimatedFreeBytes:budget*9/10,measuredAt:Date())])
                    }
                    let started=ProcessInfo.processInfo.systemUptime
                    let result=try e.synchronize([l.pair],mirrorEnabled:false)
                    elapsed=ProcessInfo.processInfo.systemUptime-started
                    XCTAssertEqual(result.copied,count)
                    XCTAssertEqual(result.errors,0)
                    XCTAssertEqual(result.batchCount>0,grouped)
                    summary=[result.batchTimingSummary ?? "individual",result.ancestorIndexSummary ?? ""].joined(separator:" ")
                    for (path,_) in fixtures {
                        XCTAssertEqual(try Data(contentsOf:l.source.appendingPathComponent(path)),try Data(contentsOf:l.target.appendingPathComponent(path)))
                    }
                    XCTAssertFalse(try SnapshotDatabase(l.state.appendingPathComponent("snapshot.sqlite3")).hasActiveBatch())
                    XCTAssertEqual(try sync(e,[l.pair]).copied,0)
                }
                return (elapsed,summary)
            }
            let single=try measure(false)
            let grouped=try measure(true)
            XCTAssertGreaterThan(single.0,0)
            XCTAssertGreaterThan(grouped.0,0)
            print("LITE_V016_PHOTO_BENCHMARK scope=\(root==nil ? "local":"smb") files=\(count) bytes=\(bytes) single_s=\(single.0) grouped_s=\(grouped.0) speedup=\(single.0/grouped.0) \(grouped.1)")
        }
    }

    func testPhotoSizedLocalRcloneBenchmark()throws {
        guard let executable=ProcessInfo.processInfo.environment["MACSYNC_LITE_TEST_RCLONE"] else {
            if ProcessInfo.processInfo.environment["MACSYNC_LITE_REQUIRE_SMB"]=="1"{throw LiteError.blocked("Required pinned Rclone fixture absent")}
            throw XCTSkip("Pinned Rclone fixture not requested")
        }
        try photoBenchmark(root:nil,helper:URL(fileURLWithPath:executable))
    }
    func testPhotoSizedSMBRcloneBenchmark()throws {
        let (root,helper)=try smb()
        try photoBenchmark(root:root,helper:helper)
    }

    func testLocalRcloneBatchEndToEndTiming()throws {
        guard let executable=ProcessInfo.processInfo.environment["MACSYNC_LITE_TEST_RCLONE"] else {
            if ProcessInfo.processInfo.environment["MACSYNC_LITE_REQUIRE_SMB"]=="1" {throw LiteError.blocked("Required pinned Rclone fixture absent")}
            throw XCTSkip("Pinned Rclone fixture not requested")
        }
        let helper=URL(fileURLWithPath:executable)
        let names=(0..<24).map{String(format:"Album %02d/Photo à %02d.jpg",$0/6,$0)}
        let payload=Data(repeating:0x42,count:64*1024)
        func measure(_ grouped:Bool)throws->Double {
            var elapsed=0.0
            try lab{l in
                for name in names {try write(payload,name,under:l.source)}
                let e=try MirrorEngine(stateDirectory:l.state,transfer:.rclone(helper),minimumStableAge:0,enableRcloneBatches:grouped)
                _=try e.verifyArchive([l.pair])
                try localFixtureBudget(l)
                var sides:[MirrorEngine.ScanSide]=[]
                var observedBatch=false
                let start=ProcessInfo.processInfo.systemUptime
                let result=try e.synchronize([l.pair],mirrorEnabled:true,onScan:{sides.append($0)},onProgress:{p in
                    if p.phase=="Trasferimento lotto"{observedBatch=true}
                })
                elapsed=ProcessInfo.processInfo.systemUptime-start
                XCTAssertEqual(result.copied,names.count)
                XCTAssertEqual(result.errors,0)
                XCTAssertEqual(observedBatch,grouped)
                XCTAssertTrue(sides.allSatisfy{$0 == .source})
                for name in names {XCTAssertEqual(try Data(contentsOf:l.target.appendingPathComponent(name)),payload)}
                let db=try SnapshotDatabase(l.state.appendingPathComponent("snapshot.sqlite3"))
                XCTAssertFalse(try db.hasActiveBatch())
                XCTAssertFalse(try XCTUnwrap(db.isDirty(l.pair.id)))
                let scratch=l.target.appendingPathComponent(LiteScanner.staging)
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath:scratch.path).isEmpty)
                XCTAssertEqual(try sync(e,[l.pair]).copied,0)
            }
            return elapsed
        }
        let single=try measure(false)
        let grouped=try measure(true)
        XCTAssertGreaterThan(single,0)
        XCTAssertGreaterThan(grouped,0)
        // Do not impose a speed threshold on shared hosted runners.
        print("LITE_V015_BATCH_E2E_LOCAL files=\(names.count) bytes=\(payload.count*names.count) individual_s=\(single) grouped_s=\(grouped) speedup=\(single/grouped)")
    }

    func testActualSMBBriefRclonePerformanceExperiment()throws {
        let (root,helper)=try smb()
        try briefPerformance(nil,helper:helper,label:"local")
        try briefPerformance(root,helper:helper,label:"smb")
    }
}
