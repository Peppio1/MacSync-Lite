import Foundation
import NetFS
import MacSyncLiteCore

/// Read-only folder health and explicit, opt-in macOS SMB mounting.
/// No credentials are stored or logged. A mount never authorizes a changed root.
enum LiteMountRecovery {
    struct Result:Sendable {
        var sources:[UUID:FolderHealth]=[:]
        var targets:[UUID:FolderHealth]=[:]
        var alternate:[UUID:MirrorPair]=[:]
        var alternateBindings:[String:DirectoryBinding]=[:]
    }
    private static func expectedBinding(_ pair:MirrorPair,_ expected:[String:DirectoryBinding],_ directory:URL)throws->DirectoryBinding?{
        if let saved=try LiteFileHistory.expectedDestination(stateDirectory:directory,pair:pair){return saved}
        return expected[pair.destination]
    }
    static func smbURL(_ source:String)->URL? {
        guard source.hasPrefix("//"),let c=URLComponents(string:"smb:"+source),c.scheme=="smb",
              let host=c.host,!host.isEmpty,c.password==nil,c.query==nil,c.fragment==nil,
              c.path.split(separator:"/").count==1,let url=c.url else{return nil}
        return url
    }
    private static func mount(_ volume:VolumeFingerprint){
        guard volume.fileSystem=="smbfs",let source=volume.mountSource,let url=smbURL(source) else{return}
        let volumes=VolumeFingerprint.mountedVolumes()
        // Never mount a duplicate share or replace a different mounted volume.
        guard !volumes.contains(where:{$0.fileSystem=="smbfs" && $0.mountSource==source}),
              !volumes.contains(where:{$0.mountPath==volume.mountPath}) else{return}
        let options=NSMutableDictionary(dictionary:["UIOption":"NoUI"])
        let mountOptions=NSMutableDictionary()
        var points:Unmanaged<CFArray>?
        _=NetFSMountURLSync(url as CFURL,nil,nil,nil,options as! CFMutableDictionary,mountOptions as! CFMutableDictionary,&points)
        _=points?.takeRetainedValue()
    }
    static func inspect(pairs:[MirrorPair],expected:[String:DirectoryBinding],directory:URL,remount:Bool)->Result {
        var result=Result(),attempted=Set<String>()
        for pair in pairs {
            result.sources[pair.id]=FolderHealth.inspect(path:pair.source)
            guard !pair.destination.isEmpty else{result.targets[pair.id] = .checking;continue}
            do {
                guard let binding=try expectedBinding(pair,expected,directory) else {
                    result.targets[pair.id] = .unverified;continue
                }
                let volume=binding.volume
                if remount,volume.fileSystem=="smbfs",let source=volume.mountSource,
                   attempted.insert(source).inserted,!VolumeFingerprint.mountedVolumes().contains(volume){mount(volume)}
                // The original MacSync accepted a unique, identity-proven
                // alternate mount point. Do not select one by share name alone.
                if remount,volume.fileSystem=="smbfs",let source=volume.mountSource,
                   !VolumeFingerprint.mountedVolumes().contains(volume),
                   let saved=try LiteFileHistory.expectedDestination(stateDirectory:directory,pair:pair),saved==binding {
                    let matches=VolumeFingerprint.mountedVolumes().filter{$0.fileSystem=="smbfs" && $0.mountSource==source}
                    let oldMount=volume.mountPath
                    if matches.count==1,let match=matches.first,
                       pair.destination==oldMount || pair.destination.hasPrefix(oldMount+"/") {
                        let path=match.mountPath+pair.destination.dropFirst(oldMount.count)
                        if let candidate=try? DirectoryBinding.read(URL(fileURLWithPath:path)),
                           candidate.isSameObjectAfterSMBRemount(as:binding),
                           FolderHealth.inspect(path:path,expected:match,destination:true) == .ready {
                            result.alternate[pair.id]=MirrorPair(id:pair.id,source:pair.source,destination:path)
                            result.alternateBindings[path]=candidate
                        }
                    }
                }
                let health=FolderHealth.inspect(path:pair.destination,expected:volume,destination:true)
                if health == .ready {
                    let actual=try DirectoryBinding.read(URL(fileURLWithPath:pair.destination))
                    result.targets[pair.id]=actual==binding ? .ready:.differentVolume
                } else {result.targets[pair.id]=health}
            } catch {result.targets[pair.id] = .unverified}
        }
        return result
    }
    static func requireExpectedDestinations(pairs:[MirrorPair],expected:[String:DirectoryBinding],directory:URL)throws {
        for pair in pairs {
            if let binding=try expectedBinding(pair,expected,directory){
                guard try DirectoryBinding.read(URL(fileURLWithPath:pair.destination))==binding else{
                    throw LiteError.blocked("Destinazione diversa da quella configurata o non montata.")
                }
            } else if pair.destination.hasPrefix("/Volumes/"){
                throw LiteError.blocked("Destinazione non verificata: selezionare nuovamente il percorso montato.")
            }
        }
    }
}
