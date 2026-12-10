import Foundation
import Darwin

/// Experimental local-only publication primitive. Rclone transfers a batch
/// into a private, same-volume UUID workspace. The caller must own that
/// workspace and persist all mutation intents before transferring/publishing.
/// Never publish an update or a network target here.
enum LocalBatchPublication {
    static func publish(_ record: MutationIntent, pair: BoundPair,
                        workspace: URL, workspaceStamp: FileStamp,
                        scratchStamp: FileStamp, snapshot: [String: SnapshotEntry],
                        cancelled: () -> Bool, check: () throws -> Void) throws -> SnapshotEntry {
        let path=record.path
        let scratch=pair.target.appendingPathComponent(LiteScanner.staging,isDirectory:true)
        guard !pair.binding.target.volume.isNetworkVolume,
              workspace.isFileURL,
              UUID(uuidString:workspace.lastPathComponent) != nil,
              exact(workspace.deletingLastPathComponent().path,scratch.path),
              workspaceStamp.kind == .directory,scratchStamp.kind == .directory,
              record.kind == .copy,record.previous == nil,
              let expected=record.source,expected.kind == .file,
              exact(record.originalSourcePath ?? path,path),
              WindowsPathSafety.validRelativePath(path),
              snapshot[path]==nil else{throw MountedCopyError.invalidMapping}
        func verifyWorkspace()throws {
            if cancelled(){throw SeedVerificationError.cancelled}
            try check()
            try pair.verify()
            let technical=LiteScanner.staging+"/"+workspace.lastPathComponent
            guard let access=try parentOf(technical,root:pair.target,device:pair.targetDevice,
                                          requireValid:false,expectedDirectory:{name in
                                              exact(name,LiteScanner.staging) ? scratchStamp:nil
                                          }),
                  let actual=try access.item(),actual.sameObject(workspaceStamp) else {
                throw MountedCopyError.destinationChanging
            }
        }
        func source()throws->SafeParent {
            guard let access=try parentOf(path,root:pair.source,device:pair.sourceDevice,
                                          expectedDirectory:{record.sourceParents[$0]}),
                  try access.item()==expected else{throw MountedCopyError.sourceChanging}
            return access
        }
        func target()throws->SafeParent {
            guard let access=try parentOf(path,root:pair.target,device:pair.targetDevice,
                                          expectedDirectory:{snapshot[$0]?.target}) else {
                throw MountedCopyError.destinationChanging
            }
            return access
        }
        func staged()throws->SafeParent {
            guard let access=try parentOf(path,root:workspace,device:pair.targetDevice) else {
                throw MountedCopyError.stagingIncomplete
            }
            return access
        }
        try verifyWorkspace()
        let from=try staged(),to=try target(),original=try source()
        guard try to.item()==nil else{throw MountedCopyError.destinationConflict}
        guard let ready=try from.item(),ready.kind == .file,expected.metadataMatches(ready),
              try MutationIntent.equalContents(source:original,expected:expected,target:from,actual:ready,cancelled:cancelled)
        else{throw MountedCopyError.stagingIncomplete}
        try verifyWorkspace()
        let fromAfter=try staged(),toAfter=try target()
        guard fromAfter.stamp.sameObject(from.stamp),toAfter.stamp.sameObject(to.stamp),
              try fromAfter.item()==ready,try toAfter.item()==nil else {
            throw MountedCopyError.destinationChanging
        }
        _=try source()
        try fromAfter.withFD{fromFD in try toAfter.withFD{toFD in
            guard try fromAfter.checkedLeaf(fromFD)==ready,
                  try toAfter.checkedLeaf(toFD)==nil else{throw MountedCopyError.destinationConflict}
            let rc=fromAfter.name.withCString{a in toAfter.name.withCString{b in
                renameatx_np(fromFD,a,toFD,b,UInt32(RENAME_EXCL))
            }}
            guard rc==0 else{throw MountedCopyError.copyFailed(Int(errno))}
        }}
        // Only acknowledge the exact object that was exclusively published.
        // On any failure after rename, leave recovery to the durable journal.
        try verifyWorkspace()
        _=try source()
        guard let actual=try target().item(),actual.sameObject(ready),expected.metadataMatches(actual) else{
            throw MountedCopyError.destinationChanging
        }
        return SnapshotEntry(target:actual,sourceProof:expected)
    }
}
