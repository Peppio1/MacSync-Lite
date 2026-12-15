import Foundation
import Darwin

/// Operation-local index of immediate children of already bound APFS
/// directories. Only used for ancestor lookup with an expected directory
/// identity during the copy phase. Never used for final leaves, deletion,
/// recovery at startup, scans, or SMB directories. A hit is not a proof of
/// identity: retain exact alias checks, live descriptor stats and the full
/// directory change stamp before and after each lookup.
final class LocalAncestorNameIndex {
    private static let key="org.macsync-lite.copy-ancestor-index"
    static var current:LocalAncestorNameIndex? {
        get {Thread.current.threadDictionary[key] as? LocalAncestorNameIndex}
        set {
            if let newValue {Thread.current.threadDictionary[key]=newValue}
            else {Thread.current.threadDictionary.removeObject(forKey:key)}
        }
    }

    private struct Entry {
        let device:dev_t
        let stamp:FileStamp
        let aliases:[String:[String]]
        let count:Int
        var lastUse:UInt64
    }

    private let devices:Set<dev_t>
    private var entries:[Data:Entry]=[:]
    private var totalNames=0
    private var clock:UInt64=0
    private let maximumDirectories=128
    private let maximumNames=250_000
    private(set) var hits=0
    private(set) var enumerations=0

    init(devices:Set<dev_t>){self.devices=devices}
    func supports(_ device:dev_t)->Bool {devices.contains(device)}

    private func descriptorStamp(_ fd:Int32,device:dev_t)throws->FileStamp {
        var info=stat()
        guard fstat(fd,&info)==0,info.st_dev==device else{throw MountedCopyError.volumeChanged}
        let value=try FileStamp(info)
        guard value.kind == .directory else{throw MountedCopyError.volumeChanged}
        return value
    }
    private func namedStamp(_ parent:SafeParent)throws->FileStamp {
        let info=try rawStat(parent.url)
        guard info.st_dev==parent.device else{throw MountedCopyError.volumeChanged}
        return try FileStamp(info)
    }
    private func remove(_ key:Data) {
        if let old=entries.removeValue(forKey:key){totalNames-=old.count}
    }
    private func save(_ entry:Entry,key:Data) {
        remove(key)
        guard entry.count<=maximumNames else{return}
        while !entries.isEmpty &&
              (entries.count>=maximumDirectories || totalNames+entry.count>maximumNames) {
            guard let victim=entries.min(by:{$0.value.lastUse<$1.value.lastUse})?.key else{break}
            remove(victim)
        }
        entries[key]=entry
        totalNames+=entry.count
    }

    /// The caller still compares the returned object's identity with the
    /// expected ancestor from its source inventory or destination snapshot.
    func item(_ parent:SafeParent)throws->FileStamp? {
        guard supports(parent.device) else{throw MountedCopyError.invalidMapping}
        return try parent.withFD{fd in
            let before=try descriptorStamp(fd,device:parent.device)
            guard try namedStamp(parent)==before else{throw MountedCopyError.destinationChanging}
            let key=Data(parent.url.path.utf8)
            let folded=WindowsPathSafety.comparisonFold(parent.name)
            clock &+= 1
            let aliases:[String]
            if var entry=entries[key],entry.device==parent.device,entry.stamp==before {
                hits+=1
                entry.lastUse=clock
                entries[key]=entry
                aliases=entry.aliases[folded] ?? []
            } else {
                remove(key)
                let names=try FileManager.default.contentsOfDirectory(atPath:parent.url.path)
                enumerations+=1
                var index:[String:[String]]=[:]
                for name in names {index[WindowsPathSafety.comparisonFold(name),default:[]].append(name)}
                guard try descriptorStamp(fd,device:parent.device)==before,
                      try namedStamp(parent)==before else{throw MountedCopyError.destinationChanging}
                aliases=index[folded] ?? []
                save(Entry(device:parent.device,stamp:before,aliases:index,count:names.count,lastUse:clock),key:key)
            }
            // Do not infer existence/absence solely from cached names.
            let actual:FileStamp?
            if aliases.isEmpty {
                guard try parent.checkedLeaf(fd)==nil else{throw MountedCopyError.destinationConflict}
                actual=nil
            } else {
                guard aliases.count==1,aliases[0]==parent.name else{throw MountedCopyError.destinationConflict}
                guard let found=try parent.checkedLeaf(fd) else{throw MountedCopyError.destinationChanging}
                actual=found
            }
            guard try descriptorStamp(fd,device:parent.device)==before,
                  try namedStamp(parent)==before else {
                remove(key)
                throw MountedCopyError.destinationChanging
            }
            return actual
        }
    }
}
