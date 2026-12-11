import Foundation
import Darwin

/// Only one outstanding operation per pair. Stored with dirty and capacity
/// reservation in the existing transaction; normal transfers do no extra SMB I/O.
struct MutationIntent:Codable,Equatable {
    enum Kind:String,Codable {case directory,copy,delete}
    let pair:UUID
    let path:String
    let kind:Kind
    let previous:SnapshotEntry?
    let source:FileStamp?
    let sourceParents:[String:FileStamp]
    let bootSession:String?
    var quiescent:Bool=false
    var originalSourcePath:String?=nil
    // Optional only for local new-file batches. Old single-file journal
    // payloads decode unchanged; the existing batch guard blocks older apps.
    var localWorkspace:LocalBatchWorkspace.Proof?=nil

    static func currentBootSession()->String? {
        // A different, kernel-provided boot UUID proves no old subprocess can
        // still be running. Never infer that from PID reuse or wall-clock time.
        var size=0
        guard sysctlbyname("kern.bootsessionuuid",nil,&size,nil,0)==0,size>1,size<256 else{return nil}
        var bytes=[CChar](repeating:0,count:size)
        let rc=bytes.withUnsafeMutableBytes{sysctlbyname("kern.bootsessionuuid",$0.baseAddress,&size,nil,0)}
        guard rc==0,bytes.last==0 else{return nil}
        return bytes.withUnsafeBufferPointer{UUID(uuidString:String(cString:$0.baseAddress!))?.uuidString}
    }
    func safeToInspect(currentBoot:String?)->Bool {
        if quiescent{return true}
        guard let before=bootSession,let now=currentBoot else{return false}
        return before != now
    }

    /// Compare only the affected file, with opened, non-symlink descriptors and
    /// stable identity/metadata checks. Never accept size/mtime alone.
    static func equalContents(source:SafeParent,expected:FileStamp,target:SafeParent,actual:FileStamp,cancelled:()->Bool)throws->Bool {
        guard expected.kind == .file,actual.kind == .file,expected.size==actual.size,expected.size>=0 else{return false}
        func opened<T>(_ parent:SafeParent,_ stamp:FileStamp,_ body:(Int32)throws->T)throws->T {
            try parent.withFD{dir in
                let fd=parent.name.withCString{openat(dir,$0,O_RDONLY|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK)}
                guard fd>=0 else{throw MountedCopyError.unsafeFile}
                defer{Darwin.close(fd)}
                func verify()throws {
                    var s=stat()
                    guard fstat(fd,&s)==0,s.st_dev==parent.device,try FileStamp(s)==stamp,
                          try parent.checkedLeaf(dir)==stamp else{throw MountedCopyError.destinationChanging}
                }
                try verify()
                let result=try body(fd)
                try verify()
                return result
            }
        }
        func chunk(_ fd:Int32,_ count:Int)throws->Data {
            var data=Data(count:count)
            var offset=0
            while offset<count {
                if cancelled(){throw SeedVerificationError.cancelled}
                let n=data.withUnsafeMutableBytes{Darwin.read(fd,$0.baseAddress!.advanced(by:offset),count-offset)}
                if n<0 && errno==EINTR{continue}
                guard n>0 else{throw MountedCopyError.destinationChanging}
                offset+=n
            }
            return data
        }
        return try opened(source,expected){a in try opened(target,actual){b in
            var remaining=expected.size
            while remaining>0 {
                let n=Int(min(remaining,1_048_576))
                if try chunk(a,n) != chunk(b,n){return false}
                remaining-=Int64(n)
            }
            return true
        }}
    }
}
