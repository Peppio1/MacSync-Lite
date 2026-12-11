import Foundation
import Darwin

/// A private, same-volume workspace for one local Rclone batch.
/// The caller holds the archive lock and owns this workspace, or has restored
/// its persisted identity from a provably stopped batch. Cleanup is permitted
/// only after the Rclone worker has definitely exited. Unverified files,
/// nonempty directories and orphan workspaces without proof are retained.
struct LocalBatchWorkspace {
    let url:URL
    let stamp:FileStamp
    let scratchStamp:FileStamp
    private let pair:BoundPair

    /// Persisted inside each member of the local batch journal. No absolute
    /// workspace path is accepted from disk; reconstruct beneath the bound root.
    struct Proof:Codable,Equatable {
        let name:String
        let stamp:FileStamp
        let scratchStamp:FileStamp
        let binding:PairBinding

        func valid(for binding:PairBinding)->Bool {
            UUID(uuidString:name)?.uuidString==name &&
            self.binding==binding && !binding.target.volume.isNetworkVolume &&
            stamp.kind == .directory && scratchStamp.kind == .directory
        }
    }

    var proof:Proof {
        Proof(name:url.lastPathComponent,stamp:stamp,scratchStamp:scratchStamp,binding:pair.binding)
    }

    /// Requires a quiescent journal (or a proved different boot) at the call
    /// site. Restoring identity does not authorize removal of any file.
    static func restore(_ proof:Proof,pair:BoundPair,check:()throws->Void)throws->Self {
        guard proof.valid(for:pair.binding) else{throw MountedCopyError.invalidMapping}
        let scratch=pair.target.appendingPathComponent(LiteScanner.staging,isDirectory:true)
        let result=Self(url:scratch.appendingPathComponent(proof.name,isDirectory:true),
                        stamp:proof.stamp,scratchStamp:proof.scratchStamp,pair:pair)
        try result.verify(check:check)
        return result
    }

    static func create(pair:BoundPair,check:()throws->Void)throws->Self {
        guard !pair.binding.target.volume.isNetworkVolume else{throw MountedCopyError.invalidMapping}
        try check();try pair.verify()
        let root=SafeParent(url:pair.target,name:LiteScanner.staging,device:pair.targetDevice,
                            stamp:try FileStamp(rawStat(pair.target)))
        if try root.item()==nil {
            try root.withFD{fd in
                guard LiteScanner.staging.withCString({mkdirat(fd,$0,0o700)})==0 else {
                    throw MountedCopyError.copyFailed(Int(errno))
                }
            }
        }
        let scratch=pair.target.appendingPathComponent(LiteScanner.staging,isDirectory:true)
        guard let scratchStamp=try root.item(),scratchStamp.kind == .directory else {
            throw MountedCopyError.unsafeFile
        }
        try check();try pair.verify()
        let access=SafeParent(url:scratch,name:UUID().uuidString,device:pair.targetDevice,stamp:scratchStamp)
        let workspaceStamp=try access.withFD{fd -> FileStamp in
            var info=stat()
            guard fstat(fd,&info)==0,info.st_uid==geteuid(),info.st_mode & 0o077==0 else {
                throw MountedCopyError.unsafeFile
            }
            guard try access.checkedLeaf(fd)==nil else{throw MountedCopyError.destinationConflict}
            guard access.name.withCString({mkdirat(fd,$0,0o700)})==0 else {
                throw MountedCopyError.copyFailed(Int(errno))
            }
            guard let created=try access.checkedLeaf(fd),created.kind == .directory else {
                throw MountedCopyError.destinationChanging
            }
            return created
        }
        let result=Self(url:scratch.appendingPathComponent(access.name,isDirectory:true),
                        stamp:workspaceStamp,scratchStamp:scratchStamp,pair:pair)
        try result.verify(check:check)
        return result
    }

    private func access()throws->SafeParent {
        let path=LiteScanner.staging+"/"+url.lastPathComponent
        guard let access=try parentOf(path,root:pair.target,device:pair.targetDevice,
                                      requireValid:false,expectedDirectory:{name in
                                          exact(name,LiteScanner.staging) ? scratchStamp:nil
                                      }) else{throw MountedCopyError.destinationChanging}
        return access
    }

    func verify(check:()throws->Void)throws {
        try check();try pair.verify()
        guard let current=try access().item(),current.sameObject(stamp) else {
            throw MountedCopyError.destinationChanging
        }
        let root=SafeParent(url:url,name:".",device:pair.targetDevice,stamp:stamp)
        try root.withFD{fd in
            var info=stat()
            guard fstat(fd,&info)==0,info.st_uid==geteuid(),info.st_mode & 0o077==0 else {
                throw MountedCopyError.unsafeFile
            }
        }
    }

    /// Capture only manifest ancestors after worker exit and before publishing.
    /// No scan of the workspace or of the configured destination is needed.
    /// Never capture a file or a directory outside the expected path set.
    func captureDirectories(_ manifest:RcloneNewFileBatch,check:()throws->Void)throws->[String:FileStamp] {
        try captureDirectories(paths:manifest.items.map(\.path),check:check)
    }

    /// The remaining journal may contain just one member after a restart.
    /// Capture only ancestors of these exact, already registered paths.
    func captureDirectories(paths members:[String],check:()throws->Void)throws->[String:FileStamp] {
        guard (1...RcloneNewFileBatch.maximumFiles).contains(members.count),
              members.allSatisfy({WindowsPathSafety.validRelativePath($0) && !LiteScanner.ignoredPath($0)}) else {
            throw MountedCopyError.unsafeFile
        }
        try verify(check:check)
        var paths=Set<String>()
        for member in members {
            var prefix=""
            for part in member.split(separator:"/").dropLast() {
                prefix=prefix.isEmpty ? String(part):prefix+"/"+part
                paths.insert(prefix)
            }
        }
        var result:[String:FileStamp]=[:]
        for path in paths.sorted(by:{$0.split(separator:"/").count < $1.split(separator:"/").count}) {
            try verify(check:check)
            if let access=try parentOf(path,root:url,device:pair.targetDevice,
                                       expectedDirectory:{result[$0]}),
               let current=try access.item() {
                guard current.kind == .directory else{throw MountedCopyError.unsafeFile}
                result[path]=current
            }
        }
        return result
    }

    /// Only rmdir proven empty directories; never delete staged files, links
    /// or unknown entries. A failed cleanup is not a failed transfer.
    /// After restart, restore the exact persisted identity before calling.
    /// Orphan workspaces without a journal proof must be retained.
    func pruneEmptyDirectories(_ captured:[String:FileStamp],check:()throws->Void)throws->Bool {
        try verify(check:check)
        for path in captured.keys.sorted(by:{$0.split(separator:"/").count > $1.split(separator:"/").count}) {
            try verify(check:check)
            guard let expected=captured[path],expected.kind == .directory,
                  let access=try parentOf(path,root:url,device:pair.targetDevice,
                                          expectedDirectory:{captured[$0]}) else{continue}
            try removeEmpty(access,expected:expected)
        }
        try verify(check:check)
        let root=try access()
        return try removeEmpty(root,expected:stamp)
    }

    @discardableResult private func removeEmpty(_ access:SafeParent,expected:FileStamp)throws->Bool {
        try access.withFD{fd in
            guard let current=try access.checkedLeaf(fd) else{return true}
            guard current.sameObject(expected),current.kind == .directory else {
                throw MountedCopyError.destinationChanging
            }
            let rc=access.name.withCString{unlinkat(fd,$0,AT_REMOVEDIR)}
            if rc==0{return true}
            if errno==ENOTEMPTY || errno==EEXIST{return false}
            throw MountedCopyError.copyFailed(Int(errno))
        }
    }
}
