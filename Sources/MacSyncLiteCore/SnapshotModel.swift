import Foundation
import Darwin

public struct MirrorPair: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var source: String
    public var destination: String
    public var hasSource:Bool {!source.isEmpty}
    public var hasDestination:Bool {!destination.isEmpty}
    public var isComplete:Bool {hasSource && hasDestination}
    public init(id:UUID = UUID(), source:String, destination:String) {
        self.id=id
        self.source=source
        self.destination=destination
    }
}
public enum LiteError: LocalizedError {
    case blocked(String)
    public var errorDescription:String? {
        switch self { case .blocked(let reason): return reason }
    }
}
public struct LiteMirrorProtection:Codable,Equatable,Sendable {
    public var protectEmptySource=true
    public var protectAbsolute=true
    public var absoluteLimit=1000
    public var protectFraction=true
    public var minimumFractionCount=100
    public var percentLimit=20
    public init(){}
    func blocks(sourceCount:Int,targetCount:Int,deletions:Int)->Bool {
        guard deletions>0 else{return false}
        return (protectEmptySource && sourceCount==0) ||
            (protectAbsolute && deletions>=max(1,absoluteLimit)) ||
            (protectFraction && deletions>=max(1,minimumFractionCount) && Double(deletions)/Double(max(targetCount,1))>=Double(max(1,min(100,percentLimit)))/100)
    }
}
public struct MirrorResult: Sendable, Equatable {
    public var sourceEntries=0
    public var destinationEntries=0
    public var copied=0
    public var newFiles=0
    public var updatedFiles=0
    public var sourceTotals:ArchiveTotals?
    public var sourceTotalsComplete:Bool?
    public var destinationTotals:ArchiveTotals?
    public var destinationCapacity:[DestinationCapacity]?
    public var createdDirectories=0
    public var deleted=0
    public var renamed=0
    public var skippedUnstable=0
    public var recoveredOperations=0
    public var batchCount=0
    public var batchPreflightSeconds:TimeInterval=0
    public var batchTransferSeconds:TimeInterval=0
    public var batchJournalSeconds:TimeInterval=0
    public var batchVerificationSeconds:TimeInterval=0
    public var ancestorIndexHits=0
    public var ancestorIndexEnumerations=0
    public var ancestorIndexSummary:String? {
        guard ancestorIndexHits>0 || ancestorIndexEnumerations>0 else{return nil}
        return "Indice antenati APFS: "+String(ancestorIndexHits)+" riusi, "+String(ancestorIndexEnumerations)+" letture cartelle"
    }
    public var batchTimingSummary:String? {
        guard batchCount>0 else{return nil}
        return String(format:"Lotti %d — preflight %.2f s, Rclone %.2f s, journal %.2f s, verifica/pubblicazione %.2f s",batchCount,batchPreflightSeconds,batchTransferSeconds,batchJournalSeconds,batchVerificationSeconds)
    }
    public var deferredDeletions=0
    public var errors=0
    public var skippedFailed=0
    public init() {}
}
/// Metadata totals exclude the configured roots and technical files.
public struct ArchiveTotals:Codable,Equatable,Sendable {
    public var files:Int=0
    public var folders:Int=0
    public var bytes:Int64=0
    public init(files:Int=0,folders:Int=0,bytes:Int64=0){self.files=files;self.folders=folders;self.bytes=bytes}
    mutating func add(_ entries:[String:FileStamp]){
        for item in entries.values {
            if item.kind == .directory {folders+=1}
            else {files+=1;bytes+=max(0,item.size)}
        }
    }
}
/// Observations, never a new destination scan. Unknown totals stay nil.
public struct LiteProgress:Sendable,Equatable {
    public let phase:String
    public let path:String
    public let completed:Int
    public let total:Int?
    public let bytes:Int64
    public let seconds:Double
    public let scanning:Bool
    /// Cumulative effective copy throughput, retained between files and phases.
    public let transferBytesPerSecond:Double?
    public init(phase:String,path:String="",completed:Int=0,total:Int?=nil,bytes:Int64=0,seconds:Double=0,scanning:Bool=false,transferBytesPerSecond:Double?=nil){
        self.phase=phase;self.path=path;self.completed=completed;self.total=total;self.bytes=bytes;self.seconds=seconds;self.scanning=scanning;self.transferBytesPerSecond=transferBytesPerSecond
    }
}
struct FileStamp: Codable, Equatable, Sendable {
    enum Kind:String,Codable,Sendable { case file, directory }
    let kind:Kind
    let size:Int64
    let inode:UInt64
    let birthSec:Int64
    let birthNS:Int64
    let mSec:Int64
    let mNS:Int64
    let cSec:Int64
    let cNS:Int64
    init(_ s:stat) throws {
        switch s.st_mode & mode_t(S_IFMT) {
        case mode_t(S_IFREG): kind = .file
        case mode_t(S_IFDIR): kind = .directory
        default: throw LiteError.blocked("Elemento non regolare o collegamento simbolico")
        }
        size=Int64(s.st_size);inode=UInt64(s.st_ino)
        birthSec=Int64(s.st_birthtimespec.tv_sec);birthNS=Int64(s.st_birthtimespec.tv_nsec)
        mSec=Int64(s.st_mtimespec.tv_sec);mNS=Int64(s.st_mtimespec.tv_nsec)
        cSec=Int64(s.st_ctimespec.tv_sec);cNS=Int64(s.st_ctimespec.tv_nsec)
    }
    var modified:Double { Double(mSec)+Double(mNS)/1e9 }
    var stableSince:Double { max(modified,Double(cSec)+Double(cNS)/1e9) }
    func sameObject(_ other:Self)->Bool {
        kind==other.kind && inode==other.inode && birthSec==other.birthSec && birthNS==other.birthNS
    }
    func metadataMatches(_ other:Self)->Bool {
        kind==other.kind && (kind == .directory || (size==other.size && abs(modified-other.modified)<=2))
    }
}
struct SnapshotEntry: Codable, Equatable {
    let target:FileStamp
    let sourceProof:FileStamp?
}
struct PairBinding: Codable, Equatable {
    let sourcePath:String
    let targetPath:String
    let source:DirectoryBinding
    let target:DirectoryBinding
}
func rawStat(_ url:URL) throws -> stat {
    var s=stat()
    guard url.path.withCString({lstat($0,&s)})==0 else {
        throw LiteError.blocked("Percorso non accessibile (codice \(errno))")
    }
    return s
}
func exact(_ a:String,_ b:String)->Bool { a.utf8.elementsEqual(b.utf8) }
func canonical(_ path:String)->URL { URL(fileURLWithPath:path,isDirectory:true).standardizedFileURL.resolvingSymlinksInPath() }
func overlaps(_ a:String,_ b:String)->Bool {
    let x=WindowsPathSafety.folded(a), y=WindowsPathSafety.folded(b)
    return x==y || x.hasPrefix(y+"/") || y.hasPrefix(x+"/")
}
struct BoundPair {
    let source:URL
    let target:URL
    let binding:PairBinding
    let sourceDevice:dev_t
    let targetDevice:dev_t
    init(_ pair:MirrorPair) throws {
        guard pair.source.hasPrefix("/"),pair.destination.hasPrefix("/") else { throw MountedCopyError.invalidMapping }
        source=canonical(pair.source);target=canonical(pair.destination)
        guard source.path != "/",target.path != "/",!overlaps(source.path,target.path) else { throw MountedCopyError.invalidMapping }
        let a=try DirectoryBinding.read(source), b=try DirectoryBinding.read(target)
        guard !a.volume.isNetworkVolume else { throw LiteError.blocked("La sorgente deve essere locale") }
        guard !b.volume.isNetworkVolume || (b.volume.fileSystem=="smbfs" && b.volume.isStrongIdentity) else {
            throw LiteError.blocked("Destinazione di rete non identificabile")
        }
        guard !(a.volume==b.volume && a.inode==b.inode) else { throw MountedCopyError.invalidMapping }
        binding=PairBinding(sourcePath:source.path,targetPath:target.path,source:a,target:b)
        sourceDevice=try rawStat(source).st_dev;targetDevice=try rawStat(target).st_dev
    }
    func verify() throws {
        guard try DirectoryBinding.read(source)==binding.source,
              try DirectoryBinding.read(target)==binding.target,
              try rawStat(source).st_dev==sourceDevice,
              try rawStat(target).st_dev==targetDevice else { throw MountedCopyError.volumeChanged }
    }
}
struct SafeParent {
    let url:URL
    let name:String
    let device:dev_t
    let stamp:FileStamp
    func withFD<T>(_ action:(Int32)throws->T) throws -> T {
        let fd=url.path.withCString{Darwin.open($0,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)}
        guard fd>=0 else { throw MountedCopyError.rootUnavailable }
        defer { Darwin.close(fd) }
        var s=stat()
        guard fstat(fd,&s)==0,s.st_dev==device,try FileStamp(s).sameObject(stamp) else { throw MountedCopyError.volumeChanged }
        return try action(fd)
    }
    func checkedLeaf(_ fd:Int32) throws -> FileStamp? {
        var s=stat()
        let rc=name.withCString{fstatat(fd,$0,&s,AT_SYMLINK_NOFOLLOW)}
        if rc != 0 {
            guard errno==ENOENT else { throw MountedCopyError.destinationChanging }
            return nil
        }
        guard s.st_dev==device else { throw MountedCopyError.volumeChanged }
        return try FileStamp(s)
    }
    func item(literal:Bool=false) throws -> FileStamp? {
        let names=try FileManager.default.contentsOfDirectory(atPath:url.path)
        let aliases:[String]
        if literal {aliases=names.filter{exact($0,name)}}
        else {
            let key=WindowsPathSafety.comparisonFold(name)
            aliases=names.filter{WindowsPathSafety.comparisonFold($0)==key}
        }
        if aliases.isEmpty {
            guard try withFD({try checkedLeaf($0)})==nil else { throw MountedCopyError.destinationConflict }
            return nil
        }
        guard aliases.count==1,(literal ? exact(aliases[0],name):aliases[0]==name) else { throw MountedCopyError.destinationConflict }
        guard let actual=try withFD({try checkedLeaf($0)}) else { throw MountedCopyError.destinationChanging }
        return actual
    }
}
func parentOf(_ path:String, root:URL, device:dev_t, requireValid:Bool=true, literal:Bool=false, expectedDirectory:((String)->FileStamp?)?=nil) throws -> SafeParent? {
    let parts=path.split(separator:"/",omittingEmptySubsequences:false).map(String.init)
    guard !parts.isEmpty,parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }),
          !requireValid || WindowsPathSafety.validRelativePath(path) else { throw MountedCopyError.unsafeFile }
    var parent=root
    var prefix=""
    for part in parts.dropLast() {
        prefix=prefix.isEmpty ? part : prefix+"/"+part
        let s=try rawStat(parent)
        guard s.st_dev==device else { throw MountedCopyError.volumeChanged }
        let access=SafeParent(url:parent,name:part,device:device,stamp:try FileStamp(s))
        // Only expected, non-literal ancestors on a bound APFS copy
        // volume may reuse a live-stamp-checked alias index.
        let observed:FileStamp?
        if !literal,expectedDirectory != nil,let index=LocalAncestorNameIndex.current,index.supports(device) {
            observed=try index.item(access)
        } else {observed=try access.item(literal:literal)}
        guard let item=observed else { return nil }
        guard item.kind == .directory else { throw MountedCopyError.destinationConflict }
        if let expectedDirectory {
            guard let expected=expectedDirectory(prefix),item.sameObject(expected) else { throw MountedCopyError.destinationChanging }
        }
        parent.appendPathComponent(part,isDirectory:true)
    }
    let s=try rawStat(parent)
    guard s.st_dev==device,try FileStamp(s).kind == .directory else { throw MountedCopyError.volumeChanged }
    return SafeParent(url:parent,name:parts.last!,device:device,stamp:try FileStamp(s))
}
enum LiteScanner {
    static let staging=".macsync-lite-staging"
    // The existing MacSync technical directories are never mirrored or removed.
    static func excluded(_ name:String, atRoot:Bool)->Bool {
        ignoredMetadata(name) || (atRoot && [staging,".macsync-staging",".macsync-recovery"].contains(name))
    }
    static func ignoredMetadata(_ name:String)->Bool { name==".DS_Store" || name.hasPrefix("._") }
    static func ignoredPath(_ path:String)->Bool {
        path.split(separator:"/").contains{ignoredMetadata(String($0))}
    }
    /// POSIX metadata inventory adapted from the original LocalScanner.
    /// No file contents, no symlinks, no nested mounts, no silently skipped errors.
    static func scan(_ root:URL, device:dev_t, cancelled:()->Bool,onProgress:(Int,String)->Void={_,_ in}) throws -> [String:FileStamp] {
        var result:[String:FileStamp]=[:]
        var pending:[(URL,String)]=[(root,"")]
        var directoryChecks:[(URL,FileStamp)]=[]
        var lastProgress=ProcessInfo.processInfo.systemUptime
        onProgress(0,root.lastPathComponent)
        while let (folder,prefix)=pending.popLast() {
            if cancelled() { throw SeedVerificationError.cancelled }
            let before=try rawStat(folder)
            guard before.st_dev==device,try FileStamp(before).kind == .directory else { throw MountedCopyError.volumeChanged }
            let initial=try FileStamp(before)
            for name in try FileManager.default.contentsOfDirectory(atPath:folder.path) {
                if cancelled() { throw SeedVerificationError.cancelled }
                if excluded(name,atRoot:prefix.isEmpty) { continue }
                let path=prefix.isEmpty ? name : prefix+"/"+name
                let child=folder.appendingPathComponent(name)
                let s=try rawStat(child)
                guard s.st_dev==device else { throw LiteError.blocked("Volume annidato nella cartella") }
                let entry=try FileStamp(s)
                guard result.updateValue(entry,forKey:path)==nil else { throw LiteError.blocked("Nomi Unicode equivalenti") }
                if entry.kind == .directory { pending.append((child,path)) }
                let now=ProcessInfo.processInfo.systemUptime
                if now-lastProgress>=0.5 {lastProgress=now;onProgress(result.count,path)}
            }
            guard try FileStamp(rawStat(folder))==initial else { throw MountedCopyError.sourceChanging }
            directoryChecks.append((folder,initial))
        }
        for (folder,expected) in directoryChecks {
            if cancelled() { throw SeedVerificationError.cancelled }
            guard try FileStamp(rawStat(folder))==expected else { throw MountedCopyError.sourceChanging }
        }
        onProgress(result.count,root.lastPathComponent)
        return result
    }
}
