import Foundation
import Darwin

/// Serial worker; callers must not run two operations on the same instance.
/// The process lock protects the database across app instances.
public final class MirrorEngine {
    public enum ScanSide:Sendable { case source, destination }
    private let state:URL
    private let db:SnapshotDatabase
    private let lock:ExclusiveArchiveLock
    private let transfer:StageTransferEngine
    private let age:TimeInterval
    private let expectedDestinations:[String:DirectoryBinding]
    private let operation=NSLock()
    private let bootSession=MutationIntent.currentBootSession()
    // The app explicitly enables the validated Rclone batch path.
    // Tests and independent callers can still select the individual path.
    var experimentalSMBBatches=false
    var experimentalLocalBatches=false
    public init(stateDirectory:URL, transfer:StageTransferEngine = .applicationDefault(), minimumStableAge:TimeInterval=2,expectedDestinations:[String:DirectoryBinding]=[:],enableRcloneBatches:Bool=false) throws {
        state=stateDirectory.standardizedFileURL.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at:state,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        guard try !VolumeFingerprint.read(at:state).isNetworkVolume else { throw LiteError.blocked("Il database deve risiedere su disco locale") }
        lock=try ExclusiveArchiveLock(url:state.appendingPathComponent("lite.lock"))
        db=try SnapshotDatabase(state.appendingPathComponent("snapshot.sqlite3"))
        self.transfer=transfer;age=max(0,minimumStableAge);self.expectedDestinations=expectedDestinations
        experimentalSMBBatches=enableRcloneBatches
        experimentalLocalBatches=enableRcloneBatches
    }
    private func acquire() throws {
        guard operation.try() else { throw LiteError.blocked("Operazione già in corso") }
        do { try lock.verifyHeld(at:state.appendingPathComponent("lite.lock")) }
        catch { operation.unlock();throw error }
    }
    private func requireQuiescent(allowBatchRecovery:Bool=false)throws{
        if !allowBatchRecovery,try db.hasActiveBatch(){throw LiteError.blocked("Lotto interrotto ancora da riconciliare: eseguire una scansione destinazione manuale o riprendere la sincronizzazione")}
        try db.requireStoppedWorkers(currentBoot:bootSession)
    }
    private func check(_ pair:BoundPair,_ cancelled:()->Bool) throws {
        if cancelled() { throw SeedVerificationError.cancelled }
        try lock.verifyHeld(at:state.appendingPathComponent("lite.lock"))
        try pair.verify()
    }
    private func pairs(_ configuration:[MirrorPair]) throws -> [(MirrorPair,BoundPair)] {
        let complete=configuration.filter(\.isComplete)
        guard !complete.isEmpty,Set(configuration.map(\.id)).count==configuration.count else {
            throw LiteError.blocked("Configurare almeno una coppia completa distinta")
        }
        let result=try complete.map{($0,try BoundPair($0))}
        var seen:[(URL,DirectoryBinding)]=[]
        for (config,pair) in result {
            if let expected=expectedDestinations[config.destination],expected != pair.binding.target {throw MountedCopyError.volumeChanged}
            for (url,binding) in [(pair.source,pair.binding.source),(pair.target,pair.binding.target)] {
                guard !overlaps(url.path,state.path) else { throw LiteError.blocked("Cartella dati dell'app inclusa nell'archivio") }
                for (other,identity) in seen {
                    guard !overlaps(url.path,other.path) else { throw LiteError.blocked("Radici sovrapposte") }
                    if binding.volume.mountSource==identity.volume.mountSource,
                       binding.volume.fileSystem==identity.volume.fileSystem {
                        let lhs=String(url.path.dropFirst(binding.volume.mountPath.count))
                        let rhs=String(other.path.dropFirst(identity.volume.mountPath.count))
                        if binding.inode==identity.inode || (binding.volume.isNetworkVolume && (lhs.isEmpty || rhs.isEmpty || overlaps(lhs,rhs))) {
                            throw LiteError.blocked("Radici equivalenti o alias della stessa condivisione")
                        }
                    }
                }
                seen.append((url,binding))
            }
        }
        return result
    }
    /// Adopt a unique alternate Finder mount only after proving the very same
    /// directory identity. Updates only snapshot bindings, not inventory rows.
    /// Caller must revoke mirror authorization before invoking this method.
    public func rebindExistingSMB(_ previous:[MirrorPair],to proposed:[MirrorPair])throws {
        try acquire();defer{operation.unlock()}
        try requireQuiescent()
        guard previous.count==proposed.count,Set(previous.map(\.id)).count==previous.count,
            Set(previous.map(\.id))==Set(proposed.map(\.id)) else{throw MountedCopyError.invalidMapping}
        let oldByID=Dictionary(uniqueKeysWithValues:previous.map{($0.id,$0)})
        var changes:[(UUID,PairBinding,PairBinding)]=[]
        for (config,pair) in try pairs(proposed) {
            guard let old=oldByID[config.id],old.source==config.source else{throw MountedCopyError.invalidMapping}
            guard old.destination != config.destination else{_=try read(config,pair);continue}
            guard let saved=try db.binding(config.id),
                  saved.sourcePath==old.source,saved.targetPath==old.destination,
                  saved.source==pair.binding.source,
                  pair.binding.target.isSameObjectAfterSMBRemount(as:saved.target),
                  let source=saved.target.volume.mountSource else{throw MountedCopyError.volumeChanged}
            let mounts=VolumeFingerprint.mountedVolumes().filter{$0.fileSystem=="smbfs" && $0.mountSource==source}
            guard mounts.count==1,mounts.first==pair.binding.target.volume else{throw MountedCopyError.volumeChanged}
            let oldMount=saved.target.volume.mountPath
            let newMount=pair.binding.target.volume.mountPath
            guard old.destination==oldMount || old.destination.hasPrefix(oldMount+"/"),
                  newMount+old.destination.dropFirst(oldMount.count)==config.destination else{throw MountedCopyError.volumeChanged}
            try check(pair,{false})
            changes.append((config.id,saved,pair.binding))
        }
        guard !changes.isEmpty else{return}
        try db.rebind(changes)
    }
    private func read(_ config:MirrorPair,_ pair:BoundPair)throws->SavedPair? {
        let saved=try db.read(config.id)
        guard saved==nil || saved?.binding==pair.binding else {
            throw LiteError.blocked("Identità delle radici differente: nuova configurazione esplicita necessaria")
        }
        return saved
    }
    private func scan(_ pair:BoundPair,_ side:ScanSide,_ cancelled:()->Bool,_ onScan:(ScanSide)->Void,_ onProgress:(LiteProgress)->Void={_ in})throws->[String:FileStamp] {
        try check(pair,cancelled);onScan(side)
        let root=side == .source ? pair.source:pair.target
        let started=ProcessInfo.processInfo.systemUptime
        let result=try LiteScanner.scan(root,device:side == .source ? pair.sourceDevice:pair.targetDevice,cancelled:cancelled){n,path in
            onProgress(LiteProgress(phase:side == .source ? "Scansione sorgente":"Scansione destinazione",path:root.lastPathComponent+"/"+path,completed:n,seconds:ProcessInfo.processInfo.systemUptime-started,scanning:true))
        }
        try check(pair,cancelled)
        return result
    }
    /// Validate destination-compatible exact spellings and reject ambiguous paths.
    private func validPaths(_ entries:[String:FileStamp])throws {
        var folds=Set<String>()
        // Swift String equality is canonical, but Windows component length
        // is counted in UTF-16. Cache exact UTF-8 spellings, not canonical keys.
        var components:[Data:Bool]=[:]
        for path in entries.keys {
            let valid = !path.isEmpty && path.split(separator:"/",omittingEmptySubsequences:false).allSatisfy{part in
                let name=String(part)
                let key=Data(name.utf8)
                if let cached=components[key] {return cached}
                let value=WindowsPathSafety.validComponent(name)
                components[key]=value;return value
            }
            guard valid,folds.insert(WindowsPathSafety.comparisonFold(path)).inserted else {
                throw LiteError.blocked("Nome incompatibile o ambiguo: "+path)
            }
        }
    }
    /// Full scheduled audit includes any independently configured side.
    public func verifyArchive(_ configuration:[MirrorPair], allowStoppedBatch:Bool=true, cancelled:()->Bool={false}, onScan:(ScanSide)->Void={_ in}, onProgress:(LiteProgress)->Void={_ in})throws->MirrorResult {
        try acquire();defer{operation.unlock()}
        try requireQuiescent(allowBatchRecovery:allowStoppedBatch)
        return try inventoryDestinations(configuration,full:true,cancelled:cancelled,onScan:onScan,onProgress:onProgress)
    }
    /// Read a single configured side without requiring the opposite side.
    private func scanStandalone(_ config:MirrorPair,side:ScanSide,cancelled:()->Bool,onScan:(ScanSide)->Void,onProgress:(LiteProgress)->Void)throws->([String:FileStamp],DirectoryBinding) {
        let path=side == .source ? config.source:config.destination
        guard path.hasPrefix("/") else{throw MountedCopyError.invalidMapping}
        let root=canonical(path),binding=try DirectoryBinding.read(root)
        let device=try rawStat(root).st_dev
        guard root.path != "/",!overlaps(root.path,state.path) else{throw MountedCopyError.invalidMapping}
        if side == .source {
            guard !binding.volume.isNetworkVolume else{throw MountedCopyError.invalidMapping}
        } else {
            guard !binding.volume.isNetworkVolume || (binding.volume.fileSystem=="smbfs" && binding.volume.isStrongIdentity) else{throw MountedCopyError.invalidMapping}
            if let expected=expectedDestinations[config.destination],expected != binding{throw MountedCopyError.volumeChanged}
            if config.destination.hasPrefix("/Volumes/"),!binding.volume.isNetworkVolume,binding.volume.mountPath=="/" {throw MountedCopyError.volumeChanged}
        }
        func verify()throws {
            if cancelled(){throw SeedVerificationError.cancelled}
            try lock.verifyHeld(at:state.appendingPathComponent("lite.lock"))
            guard try DirectoryBinding.read(root)==binding,try rawStat(root).st_dev==device else{throw MountedCopyError.volumeChanged}
        }
        try verify();onScan(side)
        let started=ProcessInfo.processInfo.systemUptime
        let rows=try LiteScanner.scan(root,device:device,cancelled:cancelled){count,relative in
            onProgress(LiteProgress(phase:side == .source ? "Scansione sorgente":"Scansione destinazione",path:root.lastPathComponent+"/"+relative,completed:count,seconds:ProcessInfo.processInfo.systemUptime-started,scanning:true))
        }
        try verify()
        return (rows,binding)
    }
    /// Inventory existing literal destination names too. They may be
    /// incompatible with Windows creation rules; retaining them is essential
    /// for a safe mirror. Only the mutation planner grants deletion eligibility.
    private func inventoryDestinations(_ configuration:[MirrorPair],full:Bool,cancelled:()->Bool,onScan:(ScanSide)->Void,onProgress:(LiteProgress)->Void)throws->MirrorResult {
        let complete=configuration.filter(\.isComplete)
        let targets=configuration.filter(\.hasDestination)
        let sources=configuration.filter(\.hasSource)
        guard Set(configuration.map(\.id)).count==configuration.count,
              !targets.isEmpty || (full && !sources.isEmpty) else{throw LiteError.blocked("Nessuna cartella da scansionare")}
        // Validate overlap by selected side. Never count the same archive twice.
        let selected=targets.map{canonical($0.destination).path}+(full ? sources.map{canonical($0.source).path}:[])
        for i in selected.indices {for j in selected.indices where j<i {
            guard !overlaps(selected[i],selected[j]) else{throw MountedCopyError.invalidMapping}
        }}
        let bound=complete.isEmpty ? []:try pairs(complete)
        let needsBaseline=try bound.contains{try read($0.0,$0.1)==nil}
        let allSource=full || needsBaseline
        var result=MirrorResult(),sourceTotals=ArchiveTotals(),destinationTotals=ArchiveTotals()
        var measurements:[(URL,DirectoryBinding)]=[]
        for (config,pair) in bound {
            let previous=try read(config,pair)
            let retired=try db.retiredBatches(matching:pair.binding,excluding:Set(configuration.map(\.id)))
            let stoppedPaths=Set(try db.batch(config.id).map(\.path))
            let unexplainedDirty = try previous?.dirty == true && db.pending(config.id)==nil && db.deferred(config.id).isEmpty
            let source=allSource ? try scan(pair,.source,cancelled,onScan,onProgress):[:]
            let target=try scan(pair,.destination,cancelled,onScan,onProgress)
            if allSource{sourceTotals.add(source)}
            destinationTotals.add(target)
            var rows:[String:SnapshotEntry]=[:]
            for (path,actual) in target {
                var proof:FileStamp?
                if !unexplainedDirty,let old=previous?.entries[path],old.target==actual {proof=old.sourceProof}
                else if previous==nil,let observed=source[path],observed.kind == .file,observed.metadataMatches(actual){proof=observed}
                // An interrupted new-file member is not a confirmed copy.
                // Keep the actual target, but force normal verification/copy
                // on the next sync rather than treating metadata as proof.
                rows[path]=SnapshotEntry(target:actual,sourceProof:stoppedPaths.contains(path) ? nil:proof)
            }
            try check(pair,cancelled)
            try db.replace(config.id,binding:pair.binding,entries:rows,stoppedBatchBoot:bootSession,allowStoppedBatch:true,retired:retired)
            if !retired.isEmpty {try db.log(config.id,"recupero automatico","Lotti di configurazioni precedenti riconciliati: \(retired.count)")}
            try db.log(config.id,"scansione destinazione","elementi=\(target.count)")
            measurements.append((pair.target,pair.binding.target))
        }
        for config in targets where !config.hasSource {
            let (rows,binding)=try scanStandalone(config,side:.destination,cancelled:cancelled,onScan:onScan,onProgress:onProgress)
            destinationTotals.add(rows)
            measurements.append((canonical(config.destination),binding))
        }
        if allSource {
            for config in sources where !config.hasDestination {
                let (rows,_)=try scanStandalone(config,side:.source,cancelled:cancelled,onScan:onScan,onProgress:onProgress)
                sourceTotals.add(rows)
            }
            result.sourceEntries=sourceTotals.files+sourceTotals.folders;result.sourceTotals=sourceTotals
        }
        if !targets.isEmpty {
            var rows:[DestinationCapacity]=[],seen=Set<String>()
            for (root,binding) in measurements {
                let key=DestinationCapacity.key(for:binding.volume)
                guard seen.insert(key).inserted else{continue}
                if cancelled(){throw SeedVerificationError.cancelled}
                try lock.verifyHeld(at:state.appendingPathComponent("lite.lock"))
                guard try DirectoryBinding.read(root)==binding else{throw MountedCopyError.volumeChanged}
                if let value=try DestinationCapacity.measure(root:root,volume:binding.volume){rows.append(value)}
                guard try DirectoryBinding.read(root)==binding else{throw MountedCopyError.volumeChanged}
            }
            try db.saveCapacities(rows)
            result.destinationCapacity=rows
            result.destinationEntries=destinationTotals.files+destinationTotals.folders;result.destinationTotals=destinationTotals
        }
        return result
    }

    /// Independent, read-only local inventory; does not need the SMB volume.
    /// No snapshot row is modified, and failed scans never publish partial totals.
    public func scanSources(_ configuration:[MirrorPair],cancelled:()->Bool={false},onProgress:(LiteProgress)->Void={_ in})throws->MirrorResult {
        try acquire();defer{operation.unlock()}
        let configured=configuration.filter(\.hasSource)
        guard !configured.isEmpty,Set(configuration.map(\.id)).count==configuration.count else{throw LiteError.blocked("Configurare almeno una sorgente")}
        var roots:[URL]=[],totals=ArchiveTotals()
        for config in configured {
            guard config.source.hasPrefix("/") else{throw LiteError.blocked("Sorgente non configurata")}
            let root=canonical(config.source)
            let identity=try DirectoryBinding.read(root)
            let device=try rawStat(root).st_dev
            guard root.path != "/",!identity.volume.isNetworkVolume,!overlaps(root.path,state.path),
                  !roots.contains(where:{overlaps(root.path,$0.path)}) else{throw MountedCopyError.invalidMapping}
            roots.append(root)
            let started=ProcessInfo.processInfo.systemUptime
            let entries=try LiteScanner.scan(root,device:device,cancelled:cancelled){n,path in
                onProgress(LiteProgress(phase:"Scansione sorgente",path:root.lastPathComponent+"/"+path,completed:n,seconds:ProcessInfo.processInfo.systemUptime-started,scanning:true))
            }
            guard !cancelled(),try DirectoryBinding.read(root)==identity,try rawStat(root).st_dev==device else{throw MountedCopyError.volumeChanged}
            try lock.verifyHeld(at:state.appendingPathComponent("lite.lock"))
            totals.add(entries)
        }
        var result=MirrorResult()
        result.sourceEntries=totals.files+totals.folders;result.sourceTotals=totals
        return result
    }

    /// Destination-only inventories ignore empty rows. Incomplete pairs
    /// contribute totals and capacity but never create a mirror baseline.
    public func scanDestinations(_ configuration:[MirrorPair],allowStoppedBatch:Bool=true,cancelled:()->Bool={false},onScan:(ScanSide)->Void={_ in},onProgress:(LiteProgress)->Void={_ in})throws->MirrorResult {
        try acquire();defer{operation.unlock()}
        try requireQuiescent(allowBatchRecovery:allowStoppedBatch)
        return try inventoryDestinations(configuration,full:false,cancelled:cancelled,onScan:onScan,onProgress:onProgress)
    }

    /// Build a complete local rename plan first. No suffix invention, no
    /// overwrite, no rename on the server. Deepest paths first.
    private func rectify(_ items:[String:FileStamp],pair:BoundPair,target:[String:SnapshotEntry],cancelled:()->Bool,cycle:UUID?)throws->[String:(before:FileStamp,after:FileStamp)] {
        var seen=Set<String>()
        guard items.keys.contains(where:{!WindowsPathSafety.validRelativePath($0) || !seen.insert(WindowsPathSafety.comparisonFold($0)).inserted}) else{return [:]}
        var repaired:[String:(before:FileStamp,after:FileStamp)]=[:]
        var occupied:[String:Set<String>]=[:],assigned:[String:String]=[:]
        var sourceCounts:[String:Int]=[:],targetKeys=Set<String>(),assignedKeys=Set<String>()
        let ordered=items.keys.sorted()
        // Reserve every existing source spelling. An unchanged valid file always
        // has priority over a proposed repair, independently of dictionary order.
        for path in ordered {
            let parts=path.split(separator:"/").map(String.init)
            let parent=parts.dropLast().joined(separator:"/")
            let fold=WindowsPathSafety.comparisonFold(parts.last!)
            occupied[parent,default:[]].insert(fold)
            sourceCounts[parent+"\0"+fold,default:0]+=1
        }
        // Also avoid a different known server path when selecting a repaired
        // name. The existing snapshot is sufficient; no extra SMB listing.
        for path in target.keys {
            let parts=path.split(separator:"/").map(String.init)
            let parent=parts.dropLast().joined(separator:"/"),fold=WindowsPathSafety.comparisonFold(parts.last!)
            occupied[parent,default:[]].insert(fold)
            targetKeys.insert(parent+"\0"+fold)
        }
        var moves:[(String,String,FileStamp)]=[]
        var validGroups:[String:Set<String>]=[:]
        for path in ordered {
            let parts=path.split(separator:"/").map(String.init),leaf=parts.last!
            let parent=parts.dropLast().joined(separator:"/")
            let stamp=items[path]!
            let valid=WindowsPathSafety.validComponent(leaf)
            if valid && validGroups[parent,default:[]].insert(WindowsPathSafety.comparisonFold(leaf)).inserted {continue}
            // A second distinct valid local spelling must also get a suffix.
            guard let base=valid ? leaf:NameRectification.proposedName(leaf) else{throw LiteError.blocked("Nome da correggere manualmente: "+path)}
            // Own old spelling may fold to its corrected spelling. Allow
            // that only if no other source or target sibling uses the key.
            let fold=WindowsPathSafety.comparisonFold(base)
            let key=parent+"\0"+fold
            let siblings=(sourceCounts[key] ?? 0)>1
            let targetCollision=targetKeys.contains(key)
            let assignedCollision=assignedKeys.contains(key)
            var name=base
            if (occupied[parent]?.contains(fold)==true) && (fold != WindowsPathSafety.comparisonFold(leaf) || siblings || targetCollision || assignedCollision) {
                let ext=stamp.kind == .file ? (base as NSString).pathExtension:""
                let stem=ext.isEmpty ? base:(base as NSString).deletingPathExtension
                var found:String?
                for n in 1...100_000 {
                    let suffix="(\(n))"+(ext.isEmpty ? "":"."+ext)
                    var prefix=stem
                    while !prefix.isEmpty && (prefix+suffix).utf16.count>255 {prefix.removeLast()}
                    let candidate=prefix+suffix
                    if WindowsPathSafety.validComponent(candidate),occupied[parent]?.contains(WindowsPathSafety.comparisonFold(candidate)) != true {found=candidate;break}
                }
                guard let found else{throw LiteError.blocked("Nessun suffisso disponibile: "+path)}
                name=found
            }
            occupied[parent,default:[]].insert(WindowsPathSafety.comparisonFold(name))
            assignedKeys.insert(parent+"\0"+WindowsPathSafety.comparisonFold(name))
            assigned[path]=name
            moves.append((path,name,stamp))
        }
        for (path,new,original) in moves.sorted(by:{a,b in
            let x=a.0.split(separator:"/").count,y=b.0.split(separator:"/").count
            return x==y ? a.0<b.0:x>y
        }) {
            try check(pair,cancelled)
            guard let parent=try parentOf(path,root:pair.source,device:pair.sourceDevice,requireValid:false,literal:true,expectedDirectory:{items[$0]}),
                  let current=try parent.item(literal:true),current.sameObject(original),
                  original.kind == .directory || current==original else{throw MountedCopyError.sourceChanging}
            let listed=try FileManager.default.contentsOfDirectory(atPath:parent.url.path)
            guard !listed.contains(where:{!exact($0,parent.name) && WindowsPathSafety.comparisonFold($0)==WindowsPathSafety.comparisonFold(new)}) else{throw MountedCopyError.destinationConflict}
            try parent.withFD{fd in
                guard try parent.checkedLeaf(fd)==current else{throw MountedCopyError.sourceChanging}
                let rc=parent.name.withCString{old in new.withCString{renameatx_np(fd,old,fd,$0,UInt32(RENAME_EXCL))}}
                guard rc==0 else{throw MountedCopyError.copyFailed(Int(errno))}
            }
            let final=try FileStamp(rawStat(parent.url.appendingPathComponent(new)))
            guard final.sameObject(original) else{throw MountedCopyError.sourceChanging}
            var oldPrefix="",parts:[String]=[]
            for part in path.split(separator:"/").map(String.init) {
                oldPrefix=oldPrefix.isEmpty ? part:oldPrefix+"/"+part
                parts.append(assigned[oldPrefix] ?? part)
            }
            let finalPath=parts.joined(separator:"/")
            repaired[finalPath]=(original,final)
            if let cycle {
                try db.appendEvent(LiteFileEvent(cycle:cycle,kind:.renamed,path:path,sourceRoot:pair.source.path,destinationRoot:pair.target.path,renamedPath:finalPath,message:"Rettifica nome sulla sorgente"))
            }
        }
        return repaired
    }
    private struct Plan {
        let config:MirrorPair
        let pair:BoundPair
        let source:[String:FileStamp]
        let sourcePaths:[String:String]
        let actualSource:[String:FileStamp]
        var target:[String:SnapshotEntry]
        let directories:[String]
        let copies:[String]
        let deletes:[String]
        var heldPaths:Set<String>=[]
        var incompleteCopies:Set<String>=[]
        func sourcePath(_ path:String)->String {sourcePaths[path] ?? path}
        func sourceLocationForAbsence(_ path:String)->String {
            var parts=path.split(separator:"/").map(String.init),tail:[String]=[]
            while !parts.isEmpty {
                if let mapped=sourcePaths[parts.joined(separator:"/")] {return ([mapped]+Array(tail.reversed())).joined(separator:"/")}
                tail.append(parts.removeLast())
            }
            return path
        }
    }
    private func intent(_ plan:Plan,_ path:String,_ kind:MutationIntent.Kind)->MutationIntent {
        var ancestors:[String:FileStamp]=[:],prefix=""
        let sourcePath=plan.sourcePath(path)
        for component in sourcePath.split(separator:"/").dropLast() {
            prefix=prefix.isEmpty ? String(component):prefix+"/"+component
            if let stamp=plan.actualSource[prefix]{ancestors[prefix]=stamp}
        }
        var record=MutationIntent(pair:plan.config.id,path:path,kind:kind,previous:plan.target[path],source:plan.source[path],sourceParents:ancestors,bootSession:bootSession)
        record.originalSourcePath=sourcePath
        return record
    }
    /// Reconcile an interrupted operation without changing the server.
    /// Then the usual source scan builds a fresh plan from confirmed state.
    private func recover(_ config:MirrorPair,_ pair:BoundPair,cancelled:()->Bool,onProgress:(LiteProgress)->Void,cycle:UUID?,result:inout MirrorResult)throws {
        guard let pending=try db.pending(config.id) else{return}
        guard pending.safeToInspect(currentBoot:bootSession),
              let saved=try read(config,pair),saved.dirty,
              saved.entries[pending.path]==pending.previous else{
            throw LiteError.blocked("Operazione incerta non riconciliabile: eseguire Verifica archivio")
        }
        let path=pending.path
        onProgress(LiteProgress(phase:"Recupero operazione interrotta",path:pair.target.lastPathComponent+"/"+path))
        try check(pair,cancelled)
        let literal=pending.kind == .delete && !WindowsPathSafety.validRelativePath(path)
        guard let target=try parentOf(path,root:pair.target,device:pair.targetDevice,requireValid:!literal,literal:literal,expectedDirectory:pending.kind == .delete ? nil:{saved.entries[$0]?.target}) else{
            throw LiteError.blocked("Cartella di destinazione non riconoscibile: eseguire Verifica archivio")
        }
        let actual=try target.item(literal:literal)
        var entry=pending.previous
        var event:LiteFileEvent.Kind?
        var message="Operazione non pubblicata; ripianificazione"
        if actual==pending.previous?.target {
            // Previous state still intact (including a new path still absent).
            // Retry from the fresh plan, not from stale operations.
        } else if pending.kind == .copy,actual==nil,pending.previous?.target.kind == .file,
                  let expected=pending.source,expected.kind == .file,
                  let source=try parentOf(pending.originalSourcePath ?? path,root:pair.source,device:pair.sourceDevice,expectedDirectory:{pending.sourceParents[$0]}),
                  try source.item()==expected {
            // The old destination vanished during replacement. The parent and
            // absence are checked again below. Plan a fresh exclusive copy.
            entry=nil
            message="Destinazione mancante confermata, copia da ripianificare"
        } else if pending.kind == .delete,actual==nil,pending.previous != nil {
            entry=nil;event = .deleted;message="Recupero: cancellazione già confermata"
        } else if pending.kind == .delete,actual != nil {
            // Live object still exists; retain prior snapshot and retry from fresh source.
        } else if pending.kind != .delete,let actual,let expected=pending.source,
                  let source=try parentOf(pending.originalSourcePath ?? path,root:pair.source,device:pair.sourceDevice,expectedDirectory:{pending.sourceParents[$0]}) {
            if pending.kind == .copy,
               try source.item()==expected,
               expected.metadataMatches(actual),
               try MutationIntent.equalContents(source:source,expected:expected,target:target,actual:actual,cancelled:cancelled) {
                entry=SnapshotEntry(target:actual,sourceProof:expected)
                event=pending.previous==nil ? .new:.updated
                message="Recupero: contenuto già trasferito verificato byte per byte"
            } else if pending.kind == .directory,pending.previous==nil,
                      expected.kind == .directory,actual.kind == .directory,
                      let current=try source.item(),current.sameObject(expected),
                      try FileManager.default.contentsOfDirectory(atPath:target.url.appendingPathComponent(target.name).path).isEmpty {
                // Adopt only a newly observed empty directory. Unknown children
                // could otherwise disappear from the snapshot.
                entry=SnapshotEntry(target:actual,sourceProof:nil)
                event = .new;message="Recupero: cartella vuota già creata"
            } else {
                throw LiteError.blocked("Contenuto o identità non confermabili per "+path+": eseguire Verifica archivio")
            }
            guard let sourceAfter=try parentOf(pending.originalSourcePath ?? path,root:pair.source,device:pair.sourceDevice,expectedDirectory:{pending.sourceParents[$0]}),
                  let current=try sourceAfter.item(),
                  expected.kind == .directory ? current.sameObject(expected):current==expected else{
                throw MountedCopyError.sourceChanging
            }
        } else {
            throw LiteError.blocked("Destinazione modificata o stato incerto per "+path+": eseguire Verifica archivio")
        }
        try check(pair,cancelled)
        guard let confirmed=try parentOf(path,root:pair.target,device:pair.targetDevice,requireValid:!literal,literal:literal,expectedDirectory:pending.kind == .delete ? nil:{saved.entries[$0]?.target}),
              try confirmed.item(literal:literal)==actual else{throw MountedCopyError.destinationChanging}
        let detail:LiteFileEvent?
        if let cycle,let event {
            detail=LiteFileEvent(cycle:cycle,kind:event,path:path,sourceRoot:pair.source.path,destinationRoot:pair.target.path,bytes:entry?.target.kind == .file ? entry?.target.size:nil,message:message,sourceRelativePath:pending.originalSourcePath)
        } else {detail=nil}
        // Retain the reserved capacity on uncertain operations, even when
        // retrying: Rclone may have left an unindexed temporary on the server.
        try db.complete(config.id,path:path,entry:entry,event:detail)
        try db.log(config.id,"recupero",message)
        if let event {
            switch event {
            case .new:
                if entry?.target.kind == .directory {result.createdDirectories+=1}
                else {result.newFiles+=1;result.copied+=1}
            case .updated:result.updatedFiles+=1;result.copied+=1
            case .deleted:result.deleted+=1
            default:break
            }
            result.recoveredOperations+=1
        }
    }
    private func related(_ a:String,_ b:String)->Bool {
        let x=a.split(separator:"/").map{WindowsPathSafety.comparisonFold(String($0))}.joined(separator:"/")
        let y=b.split(separator:"/").map{WindowsPathSafety.comparisonFold(String($0))}.joined(separator:"/")
        return x==y || x.hasPrefix(y+"/") || y.hasPrefix(x+"/")
    }
    /// Retry previously isolated errors before planning. A crash while
    /// promoting a record leaves the original in-flight protection intact.
    private func recoverForContinuation(_ config:MirrorPair,_ pair:BoundPair,cancelled:()->Bool,onProgress:(LiteProgress)->Void,cycle:UUID?,result:inout MirrorResult)throws->Set<String> {
        var held=Set<String>()
        func isolate(_ error:Error)throws {
            if cancelled(){throw error}
            try check(pair,cancelled)
            guard let intent=try db.pending(config.id),intent.safeToInspect(currentBoot:bootSession) else{throw error}
            try db.markQuiescent(config.id)
            try db.deferPending(config.id)
            held.insert(intent.path);result.errors+=1
            if let cycle{try db.appendEvent(LiteFileEvent(cycle:cycle,kind:.error,path:intent.path,sourceRoot:pair.source.path,destinationRoot:pair.target.path,message:"Percorso isolato: "+error.localizedDescription))}
        }
        let deferred=try db.deferred(config.id)
        do{try recover(config,pair,cancelled:cancelled,onProgress:onProgress,cycle:cycle,result:&result)}catch{try isolate(error)}
        for intent in deferred {
            if held.contains(where:{related($0,intent.path)}){held.insert(intent.path);continue}
            try db.promoteDeferred(intent)
            do{try recover(config,pair,cancelled:cancelled,onProgress:onProgress,cycle:cycle,result:&result)}catch{try isolate(error)}
        }
        return held
    }
    private func shallow(_ a:String,_ b:String)->Bool {
        let x=a.split(separator:"/").count,y=b.split(separator:"/").count
        return x==y ? a<b : x<y
    }
    private func prepare(_ config:MirrorPair,_ pair:BoundPair,_ cancelled:()->Bool,_ onScan:(ScanSide)->Void,_ result:inout MirrorResult,mirrorEnabled:Bool,rectifyNames:Bool,protection:LiteMirrorProtection,continueOnError:Bool,onProgress:(LiteProgress)->Void,cycle:UUID?,observedSource:([String:FileStamp])->Void)throws->Plan {
        guard let saved=try read(config,pair),!saved.dirty else {
            throw LiteError.blocked("Snapshot assente o esito precedente incerto: eseguire Verifica archivio")
        }
        // Drop legacy metadata rows locally only, after pending recovery.
        // Never schedule their deletion as ordinary mirror operations.
        let ignored=saved.entries.keys.filter{LiteScanner.ignoredPath($0)}
        let unresolved=try db.deferred(config.id)
        guard !unresolved.contains(where:{LiteScanner.ignoredPath($0.path)}) else {
            throw LiteError.blocked("Metadati esclusi con esito precedente incerto: eseguire Scansione destinazione")
        }
        for path in ignored {try db.remove(config.id,path)}
        var filteredTarget=saved.entries
        for path in ignored {filteredTarget.removeValue(forKey:path)}
        var source=try scan(pair,.source,cancelled,onScan,onProgress)
        let repaired=rectifyNames ? try rectify(source,pair:pair,target:filteredTarget,cancelled:cancelled,cycle:cycle) : [:]
        result.renamed+=repaired.count
        if !repaired.isEmpty { source=try scan(pair,.source,cancelled,onScan,onProgress) }
        observedSource(source)
        try validPaths(source)
        let actualSource=source
        let target=filteredTarget
        var targetFold:[String:[String]]=[:]
        for path in target.keys {
            targetFold[WindowsPathSafety.folded(path),default:[]].append(path)
        }
        // Keep server spelling in snapshot and operation paths. Source lookup
        // uses its own exact spelling, including every ancestor component.
        var mapped:[String:FileStamp]=[:],sourcePaths:[String:String]=[:],destPaths:[String:String]=[:]
        var held=Set<String>(),incomplete=Set<String>()
        var dirs:[String]=[],copies:[String]=[],deletes:[String]=[]
        let now=Date().timeIntervalSince1970
        for sourcePath in actualSource.keys.sorted(by:shallow) {
            let item=actualSource[sourcePath]!
            let parts=sourcePath.split(separator:"/").map(String.init)
            let parent=parts.dropLast().joined(separator:"/")
            let mappedParent=destPaths[parent] ?? parent
            let candidate=mappedParent.isEmpty ? parts.last!:mappedParent+"/"+parts.last!
            let aliases=targetFold[WindowsPathSafety.folded(candidate)] ?? []
            let path=aliases.count==1 ? aliases[0]:candidate
            destPaths[sourcePath]=path
            mapped[path]=item;sourcePaths[path]=sourcePath
            if held.contains(where:{related($0,path)}) {
                incomplete.insert(path);continue
            }
            if aliases.count>1 || (target[path] != nil && target[path]?.target.kind != item.kind) {
                let reason=aliases.count>1 ? "Nomi equivalenti ambigui sul server: ":"Sostituzione file/cartella da verificare: "
                if !continueOnError {throw LiteError.blocked(reason+sourcePath)}
                held.insert(path);incomplete.insert(path);result.errors+=1
                if let cycle {try db.appendEvent(LiteFileEvent(cycle:cycle,kind:.error,path:path,sourceRoot:pair.source.path,destinationRoot:pair.target.path,message:reason+sourcePath,sourceRelativePath:sourcePath))}
                continue
            }
            if item.kind == .directory {
                if target[path]==nil { dirs.append(path) }
            } else if target[path]?.sourceProof != item {
                // A verified rename changes ctime by itself. Use the pre-rename
                // stable age only if the rescan matches the exact post-rename
                // stamp, and content size/mtime/identity did not change.
                var stableSince=item.stableSince
                if let repair=repaired[sourcePath],repair.after==item,repair.before.sameObject(item),
                   repair.before.size==item.size,repair.before.mSec==item.mSec,repair.before.mNS==item.mNS{
                    stableSince=repair.before.stableSince
                }
                if now-stableSince<age {
                    result.skippedUnstable+=1;incomplete.insert(path)
                    if let cycle{try db.appendEvent(LiteFileEvent(cycle:cycle,kind:.skipped,path:path,sourceRoot:pair.source.path,destinationRoot:pair.target.path,bytes:item.size,message:"File in modifica; rimandato",sourceRelativePath:sourcePath))}
                }
                else { copies.append(path) }
            }
        }
        source=mapped
        let sourceFolds=Set(actualSource.keys.map{WindowsPathSafety.folded($0)})
        for (fold,paths) in targetFold where !sourceFolds.contains(fold) {
            for path in paths where !held.contains(where:{related($0,path)}) {deletes.append(path)}
        }
        // Conservative initial threshold: no unattended empty-root or mass purge.
        if mirrorEnabled && protection.blocks(sourceCount:source.count,targetCount:target.count,deletions:deletes.count) {
            let triggers=[
                protection.protectEmptySource && source.isEmpty ? "sorgente vuota":nil,
                protection.protectAbsolute && deletes.count>=max(1,protection.absoluteLimit) ? "soglia assoluta":nil,
                protection.protectFraction && deletes.count>=max(1,protection.minimumFractionCount) && Double(deletes.count)/Double(max(target.count,1))>=Double(max(1,min(100,protection.percentLimit)))/100 ? "soglia percentuale":nil
            ].compactMap{$0}.joined(separator:", ")
            let message="[MIRROR_PROTECTION] Causa accertata: \(triggers). Protezione cancellazioni massive: \(deletes.count) su \(target.count); sorgente=\(source.count); soglia assoluta=\(protection.protectAbsolute ? String(protection.absoluteLimit) : "disattivata"); soglia percentuale=\(protection.protectFraction ? String(protection.percentLimit) : "disattivata"); minimo=\(protection.minimumFractionCount); protezione sorgente vuota=\(protection.protectEmptySource)"
            if !continueOnError {throw LiteError.blocked(message+". Nessuna scrittura sul server per questo ciclo.")}
            result.deferredDeletions+=deletes.count
            if let cycle {
                try db.appendEvent(LiteFileEvent(cycle:cycle,kind:.skipped,path:"",sourceRoot:pair.source.path,destinationRoot:pair.target.path,message:message))
                for path in deletes {
                    try db.appendEvent(LiteFileEvent(cycle:cycle,kind:.skipped,path:path,sourceRoot:pair.source.path,destinationRoot:pair.target.path,message:message))
                }
            }
            deletes=[]
        }
        result.sourceEntries+=source.count;result.destinationEntries+=target.count
        return Plan(config:config,pair:pair,source:source,sourcePaths:sourcePaths,actualSource:actualSource,target:target,directories:dirs.sorted(by:shallow),copies:copies.sorted(),deletes:deletes.sorted{shallow($1,$0)},heldPaths:held,incompleteCopies:incomplete)
    }
    // MacSync-Public v0.19.9 uses Rclone copyto with its native temporary
    // publication on SMB, where renameatx_np and hard links may be unsupported.
    private func smbTransfer(_ pair:BoundPair)->StageTransferEngine? {
        guard pair.binding.target.volume.fileSystem.lowercased()=="smbfs" else { return nil }
        switch transfer {
        case .rclone(let executable), .rcloneDirect(let executable): return .rcloneDirect(executable)
        case .native: return nil
        }
    }
    private func expectedTarget(_ old:SnapshotEntry?,actual:FileStamp?)throws {
        guard old?.target==actual else { throw MountedCopyError.destinationChanging }
    }
    private func createDirectory(_ path:String,plan:Plan,cancelled:()->Bool,diagnostic:(SyncLogLevel,String)->Void)throws->SnapshotEntry {
        let p=plan.pair
        try check(p,cancelled)
        guard let parent=try parentOf(path,root:p.target,device:p.targetDevice,expectedDirectory:{plan.target[$0]?.target}),
              try parent.item()==nil,
              let sourceParent=try parentOf(plan.sourcePath(path),root:p.source,device:p.sourceDevice,expectedDirectory:{plan.actualSource[$0]}),
              let current=try sourceParent.item(),let expected=plan.source[path],
              current.sameObject(expected),current.kind == .directory else { throw MountedCopyError.destinationConflict }
        if let direct=smbTransfer(p) {
            try direct.pathOperation("mkdir",url:parent.url.appendingPathComponent(parent.name),shouldContinue:{ !cancelled() },diagnostic:diagnostic)
        } else {
            let rc=try parent.withFD{fd in parent.name.withCString{mkdirat(fd,$0,0o777)}}
            guard rc==0 else { throw MountedCopyError.copyFailed(Int(errno)) }
        }
        try check(p,cancelled)
        guard let actual=try parent.item(),actual.kind == .directory else { throw MountedCopyError.destinationChanging }
        return SnapshotEntry(target:actual,sourceProof:nil)
    }
    private func staging(_ pair:BoundPair)throws->URL {
        // Never create a technical staging directory on a network volume.
        guard !pair.binding.target.volume.isNetworkVolume else { throw MountedCopyError.rcloneUnavailable }
        let root=pair.target
        let access=SafeParent(url:root,name:LiteScanner.staging,device:pair.targetDevice,stamp:try FileStamp(rawStat(root)))
        if let existing=try access.item() {
            guard existing.kind == .directory else { throw MountedCopyError.unsafeFile }
        } else {
            let rc=try access.withFD{fd in LiteScanner.staging.withCString{mkdirat(fd,$0,0o700)}}
            guard rc==0 else { throw MountedCopyError.copyFailed(Int(errno)) }
        }
        let url=root.appendingPathComponent(LiteScanner.staging,isDirectory:true)
        guard try rawStat(url).st_dev==pair.targetDevice else { throw MountedCopyError.volumeChanged }
        return url
    }
    private func copy(_ path:String,plan:Plan,cancelled:()->Bool,diagnostic:(SyncLogLevel,String)->Void,progress:(Int64,Double)->Void)throws->SnapshotEntry {
        let p=plan.pair
        try check(p,cancelled)
        guard let source=try parentOf(plan.sourcePath(path),root:p.source,device:p.sourceDevice,expectedDirectory:{plan.actualSource[$0]}),
              let target=try parentOf(path,root:p.target,device:p.targetDevice,expectedDirectory:{plan.target[$0]?.target}),
              let expected=plan.source[path],expected.kind == .file,
              try source.item()==expected else { throw MountedCopyError.sourceChanging }
        try expectedTarget(plan.target[path],actual:target.item())
        let sourceURL=source.url.appendingPathComponent(source.name)
        if let direct=smbTransfer(p) {
            // The caller has persisted the single-operation dirty intent.
            // Revalidate the exact source, target and bound ancestors before
            // invoking Rclone. No recursive command, no --inplace.
            let destination=target.url.appendingPathComponent(target.name)
            try check(p,cancelled)
            guard try source.item()==expected else { throw MountedCopyError.sourceChanging }
            try expectedTarget(plan.target[path],actual:target.item())
            try direct.copyDirect(source:sourceURL,destination:destination,newFile:plan.target[path]==nil,shouldContinue:{ !cancelled() },diagnostic:diagnostic,progress:progress)
            try check(p,cancelled)
            guard let sourceAfter=try parentOf(plan.sourcePath(path),root:p.source,device:p.sourceDevice,expectedDirectory:{plan.actualSource[$0]}),
                  let targetAfter=try parentOf(path,root:p.target,device:p.targetDevice,expectedDirectory:{plan.target[$0]?.target}),
                  try sourceAfter.item()==expected,
                  let actual=try targetAfter.item(),
                  actual.kind == .file,actual.size==expected.size,
                  abs(actual.modified-expected.modified)<=2 else { throw MountedCopyError.destinationChanging }
            return SnapshotEntry(target:actual,sourceProof:expected)
        }
        let scratch=try staging(p)
        let scratchStamp=try FileStamp(rawStat(scratch))
        let temporary=UUID().uuidString+".partial"
        let staged=scratch.appendingPathComponent(temporary)
        let stagingParent=SafeParent(url:scratch,name:temporary,device:p.targetDevice,stamp:scratchStamp)
        guard try stagingParent.item()==nil else { throw MountedCopyError.destinationConflict }
        // Clean up only this cycle's verified local temporary after failure.
        // Do not enumerate staging, remove unverified files, or touch SMB.
        var verifiedTemporary:FileStamp?
        var published=false
        defer {
            if !published,let verified=verifiedTemporary {
                if (try? check(p,{false})) != nil {
                    try? stagingParent.withFD { fd in
                        guard try stagingParent.checkedLeaf(fd)==verified else{return}
                        _=temporary.withCString{unlinkat(fd,$0,0)}
                    }
                }
            }
        }
        try transfer.copy(source:sourceURL,staging:staged,shouldContinue:{ !cancelled() },diagnostic:diagnostic,progress:progress)
        try check(p,cancelled)
        guard let transferred=try stagingParent.item(),transferred.kind == .file else { throw MountedCopyError.stagingIncomplete }
        verifiedTemporary=transferred
        guard transferred.size==expected.size else {throw MountedCopyError.stagingIncomplete}
        // Set mtime only on the opened, identity-checked temporary.
        if abs(transferred.modified-expected.modified)>2 {
            try stagingParent.withFD { directory in
                let fd=temporary.withCString{openat(directory,$0,O_WRONLY|O_NOFOLLOW|O_CLOEXEC)}
                guard fd>=0 else { throw MountedCopyError.stagingIncomplete }
                defer { Darwin.close(fd) }
                var actual=stat()
                guard fstat(fd,&actual)==0,actual.st_dev==p.targetDevice,
                      try FileStamp(actual)==transferred else { throw MountedCopyError.stagingIncomplete }
                var times=[actual.st_atimespec,timespec(tv_sec:Int(expected.mSec),tv_nsec:Int(expected.mNS))]
                guard times.withUnsafeMutableBufferPointer({futimens(fd,$0.baseAddress)})==0 else {
                    throw MountedCopyError.copyFailed(Int(errno))
                }
            }
        }
        try check(p,cancelled)
        guard let ready=try stagingParent.item(),ready.kind == .file,ready.sameObject(transferred) else {throw MountedCopyError.stagingIncomplete}
        verifiedTemporary=ready
        guard try source.item()==expected,ready.size==expected.size,
              abs(ready.modified-expected.modified)<=2 else { throw MountedCopyError.stagingIncomplete }
        try expectedTarget(plan.target[path],actual:target.item())
        try stagingParent.withFD{from in try target.withFD{to in
            guard try stagingParent.checkedLeaf(from)==ready,
                  try target.checkedLeaf(to)==plan.target[path]?.target else { throw MountedCopyError.destinationChanging }
            let rc=temporary.withCString{a in target.name.withCString{b in
                if plan.target[path]==nil { return renameatx_np(from,a,to,b,UInt32(RENAME_EXCL)) }
                return renameat(from,a,to,b)
            }}
            // Staged publication is local-only; never fall back to a hard link on SMB.
            guard rc==0 else { throw MountedCopyError.copyFailed(Int(errno)) }
        }}
        published=true
        try check(p,cancelled)
        guard let actual=try target.item(),actual.kind == .file,actual.size==expected.size,
              actual.sameObject(ready),abs(actual.modified-expected.modified)<=2,
              try source.item()==expected else { throw MountedCopyError.destinationChanging }
        return SnapshotEntry(target:actual,sourceProof:expected)
    }
    private func delete(_ path:String,plan:Plan,cancelled:()->Bool,diagnostic:(SyncLogLevel,String)->Void)throws {
        let p=plan.pair
        try check(p,cancelled)
        guard plan.target[path] != nil else{throw MountedCopyError.destinationConflict}
        let literal = !WindowsPathSafety.validRelativePath(path)
        // Literal legacy names are never supplied to Rclone's path parser.
        // Only repairable nontechnical names may be removed.
        guard !literal || path.split(separator:"/",omittingEmptySubsequences:false).allSatisfy({
            let name=String($0)
            return WindowsPathSafety.validComponent(name) || NameRectification.proposedName(name) != nil
        }) else{throw MountedCopyError.unsafeFile}
        func absent()throws {
            if let source=try parentOf(plan.sourceLocationForAbsence(path),root:p.source,device:p.sourceDevice,requireValid:false,literal:true,expectedDirectory:{plan.actualSource[$0]}),
               try source.item(literal:literal) != nil {throw MountedCopyError.sourceChanging}
        }
        try absent()
        guard let parent=try parentOf(path,root:p.target,device:p.targetDevice,requireValid:!literal,literal:literal),
              let actual=try parent.item(literal:literal) else {
            try check(p,cancelled);return
        }
        // The source is authoritative. Historical file timestamps, content,
        // inode and size do not veto removal of a currently absent source path.
        // Verify the live object immediately before mutation instead.
        try absent();try check(p,cancelled)
        if literal {
            let names=try FileManager.default.contentsOfDirectory(atPath:parent.url.path)
            let aliases=names.filter{!exact($0,parent.name) && WindowsPathSafety.comparisonFold($0)==WindowsPathSafety.comparisonFold(parent.name)}
            for alias in aliases {
                let other=SafeParent(url:parent.url,name:alias,device:parent.device,stamp:parent.stamp)
                guard let distinct=try other.item(literal:true),!distinct.sameObject(actual) else{throw MountedCopyError.destinationConflict}
            }
        }
        guard try parent.item(literal:literal)==actual else{throw MountedCopyError.destinationChanging}
        func remove(_ access:SafeParent,_ stamp:FileStamp,_ exactName:Bool)throws {
            if let direct=smbTransfer(p),!exactName {
                try direct.pathOperation(stamp.kind == .directory ? "rmdir":"deletefile",url:access.url.appendingPathComponent(access.name),shouldContinue:{ !cancelled() },diagnostic:diagnostic)
            } else {
                try access.withFD{fd in
                    guard try access.checkedLeaf(fd)==stamp else{throw MountedCopyError.destinationChanging}
                    guard access.name.withCString({unlinkat(fd,$0,stamp.kind == .directory ? AT_REMOVEDIR:0)})==0 else{
                        throw MountedCopyError.copyFailed(Int(errno))
                    }
                }
            }
        }
        do {try remove(parent,actual,literal)}
        catch {
            // Only a failed directory removal permits a targeted inspection.
            // Never recurse into an unknown directory or delete unknown data.
            guard actual.kind == .directory,!cancelled() else{throw error}
            try check(p,cancelled);try absent()
            guard let current=try parent.item(literal:literal) else{try check(p,cancelled);return}
            guard current.sameObject(actual) else{throw MountedCopyError.destinationChanging}
            let folder=parent.url.appendingPathComponent(parent.name,isDirectory:true)
            let names=try FileManager.default.contentsOfDirectory(atPath:folder.path)
            let unknown=names.filter{!LiteScanner.ignoredMetadata($0)}
            guard unknown.isEmpty else{
                throw LiteError.blocked("Cartella non vuota: \(unknown.count) elementi residui non inventariati; conservati. Eseguire Scansione destinazione.")
            }
            // Preflight every residual entry before removing any. Only
            // regular files with exact excluded names may be cleaned.
            var residuals:[(SafeParent,FileStamp)]=[]
            for name in names {
                try check(p,cancelled);try absent()
                let child=SafeParent(url:folder,name:name,device:p.targetDevice,stamp:current)
                guard let stamp=try child.item(literal:true),stamp.kind == .file else{
                    throw LiteError.blocked("Cartella non vuota: metadato residuo non regolare; conservato")
                }
                residuals.append((child,stamp))
            }
            for (child,stamp) in residuals {
                try check(p,cancelled);try absent()
                guard let directory=try parent.item(literal:literal),directory.sameObject(actual),
                      try child.item(literal:true)==stamp else{throw MountedCopyError.destinationChanging}
                // On SMB use the same direct engine, unless a literal legacy
                // path cannot safely be passed to its parser.
                try remove(child,stamp,literal || !WindowsPathSafety.validComponent(child.name))
                guard try child.item(literal:true)==nil else{throw MountedCopyError.destinationChanging}
            }
            try check(p,cancelled);try absent()
            guard let refreshed=try parent.item(literal:literal),refreshed.sameObject(actual) else{throw MountedCopyError.destinationChanging}
            guard try FileManager.default.contentsOfDirectory(atPath:folder.path).isEmpty else{
                throw LiteError.blocked("Cartella non vuota dopo la pulizia; nuovi elementi conservati")
            }
            do {try remove(parent,refreshed,literal)}
            catch {throw LiteError.blocked("Eliminazione cartella non riuscita dopo controllo mirato: "+error.localizedDescription)}
        }
        try check(p,cancelled)
        guard try parent.item(literal:literal)==nil else{throw MountedCopyError.destinationChanging}
    }
    /// One-way incremental mirror. No recursive destination enumeration:
    /// only source scans and exact checks on parents/paths being mutated.
    public func synchronize(_ configuration:[MirrorPair],mirrorEnabled:Bool,rectifyNames:Bool=true,protection:LiteMirrorProtection=LiteMirrorProtection(),continueOnError:Bool=false,cancelled:()->Bool={false},onScan:(ScanSide)->Void={_ in},onProgress:(LiteProgress)->Void={_ in},cycle:UUID?=nil,retainedCycles:[UUID]?=nil)throws->MirrorResult {
        try acquire();defer{operation.unlock()}
        try requireQuiescent(allowBatchRecovery:true)
        if let retainedCycles,let cycle {try db.pruneEvents(keeping:retainedCycles+[cycle])}
        var result=MirrorResult()
        var plans:[Plan]=[]
        var sourceTotals=ArchiveTotals(),observedSourceIDs=Set<UUID>()
        var allPlansComplete=true
        var capacities=try db.capacities()
        var activePath="",activeSource="",activeTarget=""
        do {
            let eligible:[(MirrorPair,BoundPair)]
            if continueOnError {
                let configured=configuration.filter(\.isComplete)
                guard !configured.isEmpty,Set(configuration.map(\.id)).count==configuration.count else{throw MountedCopyError.invalidMapping}
                let roots=configured.flatMap{[$0.source,$0.destination]}.map{canonical($0).path}
                for i in roots.indices {for j in roots.indices where j<i {
                    guard !overlaps(roots[i],roots[j]) else{throw MountedCopyError.invalidMapping}
                }}
                var available:[MirrorPair]=[]
                for config in configured {
                    if cancelled(){throw SeedVerificationError.cancelled}
                    do{_=try pairs([config]);available.append(config)}
                    catch{
                        allPlansComplete=false;result.errors+=1
                        if let cycle{try db.appendEvent(LiteFileEvent(cycle:cycle,kind:.error,path:"",sourceRoot:config.source,destinationRoot:config.destination,message:"Coppia non disponibile: "+error.localizedDescription))}
                    }
                }
                eligible=available.isEmpty ? []:try pairs(available)
            } else {eligible=try pairs(configuration)}
            // One corrective inventory before planning any writes. Keep ordinary
            // same-ID recovery on its content-verifying, incremental path.
            if try db.hasActiveBatch(),eligible.count==configuration.count,
               try eligible.allSatisfy({try db.pending($0.0.id)==nil && db.deferred($0.0.id).isEmpty}),
               try eligible.contains(where:{try !db.retiredBatches(matching:$0.1.binding,excluding:Set(configuration.map(\.id))).isEmpty}) {
                onProgress(LiteProgress(phase:"Scansione correttiva destinazione",path:""))
                if let cycle {try db.appendEvent(LiteFileEvent(cycle:cycle,kind:.skipped,path:"",message:"[RECOVERY_RETIRED_BATCH] Scansione correttiva: lotto di configurazione precedente"))}
                _=try inventoryDestinations(configuration,full:false,cancelled:cancelled,onScan:onScan,onProgress:onProgress)
                capacities=try db.capacities()
            }
            // A dirty snapshot without any surviving journal cannot be
            // recovered incrementally. In unattended mode, refresh only
            // when every configured pair is available and identities match.
            // Never adopt a new binding or discard an outstanding worker.
            if continueOnError,eligible.count==configuration.filter(\.isComplete).count,
               !eligible.isEmpty,try !db.hasActiveBatch(),
               try eligible.allSatisfy({try db.pending($0.0.id)==nil && db.deferred($0.0.id).isEmpty}),
               try eligible.contains(where:{try read($0.0,$0.1)?.dirty==true}) {
                onProgress(LiteProgress(phase:"Scansione correttiva destinazione",path:""))
                if let cycle {
                    for (config,pair) in eligible where try read(config,pair)?.dirty==true {
                        let reason=try db.dirtyReason(config.id) ?? "Causa originaria non disponibile (snapshot precedente o journal mancante)"
                        try db.appendEvent(LiteFileEvent(cycle:cycle,kind:.skipped,path:"",sourceRoot:pair.source.path,destinationRoot:pair.target.path,message:"[RECOVERY_DIRTY_SNAPSHOT] Scansione correttiva: snapshot incerto senza journal; ultima transizione registrata: "+reason))
                    }
                }
                _=try inventoryDestinations(configuration,full:false,cancelled:cancelled,onScan:onScan,onProgress:onProgress)
                capacities=try db.capacities()
            }
            for (config,pair) in eligible {
                activeSource=pair.source.path;activeTarget=pair.target.path
                // SMB requires direct Rclone for every mutation. No native fallback,
                // even if an internal diagnostic override is enabled.
                do {
                    if pair.binding.target.volume.fileSystem.lowercased()=="smbfs",smbTransfer(pair)==nil {
                        throw LiteError.blocked("Le destinazioni SMB richiedono Rclone diretto; trasferimento nativo non consentito")
                    }
                    if try !db.batch(config.id).isEmpty {
                        onProgress(LiteProgress(phase:"Recupero lotto interrotto",path:pair.target.lastPathComponent))
                        let recovered=try BatchRecovery.reconcile(db:db,config:config,pair:pair,currentBoot:bootSession,
                            cycle:cycle,cancelled:cancelled,check:{try self.check(pair,cancelled)})
                        result.copied+=recovered.confirmed.count
                        result.newFiles+=recovered.confirmed.count
                        result.recoveredOperations+=recovered.confirmed.count
                        guard recovered.unresolved.isEmpty else{
                            throw LiteError.blocked("Lotto con file non riconciliati: risolvere i conflitti prima di riprendere questa coppia")
                        }
                    }
                    let held:Set<String>
                    if continueOnError {
                        held=try recoverForContinuation(config,pair,cancelled:cancelled,onProgress:onProgress,cycle:cycle,result:&result)
                    } else {
                        guard try db.deferred(config.id).isEmpty else{throw LiteError.blocked("Percorsi isolati: eseguire sincronizzazione con recupero o Scansione destinazione")}
                        try recover(config,pair,cancelled:cancelled,onProgress:onProgress,cycle:cycle,result:&result)
                        held=[]
                    }
                    var plan=try prepare(config,pair,cancelled,onScan,&result,mirrorEnabled:mirrorEnabled,rectifyNames:rectifyNames,protection:protection,continueOnError:continueOnError,onProgress:onProgress,cycle:cycle,observedSource:{rows in sourceTotals.add(rows);observedSourceIDs.insert(config.id)})
                    plan.heldPaths.formUnion(held)
                    plans.append(plan)
                } catch {
                    if !continueOnError || cancelled(){throw error}
                    try lock.verifyHeld(at:state.appendingPathComponent("lite.lock"))
                    allPlansComplete=false;result.errors+=1
                    if let cycle{try db.appendEvent(LiteFileEvent(cycle:cycle,kind:.error,path:"",sourceRoot:pair.source.path,destinationRoot:pair.target.path,message:"Coppia sospesa: "+error.localizedDescription))}
                }
            }
            // An outstanding batch for an unavailable or unconfigured pair
            // must not authorize deletions elsewhere, even with continuation.
            if try db.hasActiveBatch(){
                guard continueOnError else{throw LiteError.blocked("Lotto pendente su coppia non riconciliata")}
                if allPlansComplete {
                    result.errors+=1
                    if let cycle {
                        try db.appendEvent(LiteFileEvent(cycle:cycle,kind:.error,path:"",sourceRoot:"",destinationRoot:"",
                            message:"Cancellazioni sospese per un lotto di una coppia non riconciliata. Verificare le cartelle originali ed eseguire una scansione destinazione."))
                    }
                }
                allPlansComplete=false
            }
            // Simulate the real execution order before any server mutation.
            // No deletion credit: copies always precede mirror deletions.
            // An unknown capacity must not silently disable the 15% guard.
            if continueOnError {
                var simulated=capacities
                let networkMissing=plans.contains{plan in
                    let v=plan.pair.binding.target.volume
                    return v.isNetworkVolume && !capacities.contains{$0.key==DestinationCapacity.key(for:v)}
                }
                for index in plans.indices {
                    var plan=plans[index]
                    let v=plan.pair.binding.target.volume,key=DestinationCapacity.key(for:v)
                    for path in plan.directories+plan.copies {
                        if plan.heldPaths.contains(where:{related($0,path)}){continue}
                        do {
                            if v.isNetworkVolume && networkMissing {throw LiteError.blocked("Capacità SMB non rilevata: eseguire Scansione destinazione")}
                            var candidate=simulated
                            if let incoming=plan.source[path],incoming.kind == .file {
                                try DestinationCapacity.debit(&candidate,key:key,network:v.isNetworkVolume,amount:DestinationCapacity.charge(size:incoming.size))
                                try DestinationCapacity.releaseReplacement(&candidate,key:key,network:v.isNetworkVolume,incoming:incoming.size,previous:plan.target[path]?.target.size ?? 0)
                            } else {
                                try DestinationCapacity.debit(&candidate,key:key,network:v.isNetworkVolume,amount:DestinationCapacity.overhead)
                            }
                            simulated=candidate
                        } catch {
                            plan.heldPaths.insert(path);plan.incompleteCopies.insert(path);result.errors+=1
                            if let cycle {try db.appendEvent(LiteFileEvent(cycle:cycle,kind:.error,path:path,sourceRoot:plan.pair.source.path,destinationRoot:plan.pair.target.path,message:error.localizedDescription))}
                        }
                    }
                    plans[index]=plan
                }
            } else {
            var simulated=capacities
            // If any mounted SMB share has no observation, we cannot know
            // whether it aliases the same physical disk as another share.
            if plans.contains(where:{$0.pair.binding.target.volume.isNetworkVolume && (!$0.directories.isEmpty || !$0.copies.isEmpty)}) {
                for plan in plans where plan.pair.binding.target.volume.isNetworkVolume {
                    _=try DestinationCapacity.indices(simulated,key:DestinationCapacity.key(for:plan.pair.binding.target.volume),network:true)
                }
            }
            for plan in plans {
                activeSource=plan.pair.source.path;activeTarget=plan.pair.target.path
                let v=plan.pair.binding.target.volume,key=DestinationCapacity.key(for:v)
                for path in plan.directories where !plan.heldPaths.contains(where:{related($0,path)}) {
                    try DestinationCapacity.debit(&simulated,key:key,network:v.isNetworkVolume,amount:DestinationCapacity.overhead)
                }
                for path in plan.copies where !plan.heldPaths.contains(where:{related($0,path)}) {
                    let incoming=plan.source[path]!.size,previous=plan.target[path]?.target.size ?? 0
                    try DestinationCapacity.debit(&simulated,key:key,network:v.isNetworkVolume,amount:DestinationCapacity.charge(size:incoming))
                    try DestinationCapacity.releaseReplacement(&simulated,key:key,network:v.isNetworkVolume,incoming:incoming,previous:previous)
                }
            }
            }
        } catch {
            if let cycle {try? db.appendEvent(LiteFileEvent(cycle:cycle,kind:.error,path:"",sourceRoot:activeSource,destinationRoot:activeTarget,message:error.localizedDescription))}
            throw error
        }
        func event(_ kind:LiteFileEvent.Kind,_ plan:Plan,_ path:String,bytes:Int64?=nil,message:String="")->LiteFileEvent? {
            guard let cycle else{return nil}
            return LiteFileEvent(cycle:cycle,kind:kind,path:path,sourceRoot:plan.pair.source.path,destinationRoot:plan.pair.target.path,bytes:bytes,message:message,sourceRelativePath:plan.sourcePath(path))
        }
        // Persist intent for exactly one operation. Completion updates the
        // corresponding row and clears the intent in a single transaction.
        var activeIntent:UUID?
        func begin(_ plan:Plan,_ path:String,_ kind:MutationIntent.Kind,amount:Int64?=nil)throws {
            if let amount {
                let v=plan.pair.binding.target.volume
                try DestinationCapacity.debit(&capacities,key:DestinationCapacity.key(for:v),network:v.isNetworkVolume,amount:amount)
            }
            try db.beginMutation(intent(plan,path,kind),capacities:amount==nil ? nil:capacities)
            activeIntent=plan.config.id
        }
        var phase="preparazione"
        let allowDeletes=mirrorEnabled && (continueOnError ? allPlansComplete:result.skippedUnstable==0 && result.errors==0)
        let total=plans.reduce(0){$0+$1.directories.count+$1.copies.count+(allowDeletes ? $1.deletes.count:0)}
        let started=ProcessInfo.processInfo.systemUptime
        var completed=0,bytes:Int64=0
        var average=CopyAverage()
        var lastReport:Double=0
        var diagnostics:[String]=[]
        func observeDiagnostic(_ level:SyncLogLevel,_ message:String){
            // Fixed, redacted classifications only; no raw Rclone stderr.
            guard level == .warning || level == .error else{return}
            if diagnostics.count<12 && !diagnostics.contains(message){diagnostics.append(message)}
        }
        func details(_ prefix:String="")->String{([prefix]+diagnostics).filter{!$0.isEmpty}.joined(separator:" · ")}
        func deletionError(_ error:Error)->String {
            if let error=error as? MountedCopyError,case .copyFailed(let code)=error {
                if code==Int(ENOTEMPTY) {return "Eliminazione non riuscita: cartella non vuota (codice \(code))"}
                return "Eliminazione non riuscita (codice filesystem: \(code))"
            }
            return error.localizedDescription
        }
        func report(_ label:String,_ path:String,force:Bool=false){
            let now=ProcessInfo.processInfo.systemUptime
            guard force || now-lastReport>=0.5 else{return}
            lastReport=now
            onProgress(LiteProgress(phase:label,path:path,completed:completed,total:total,bytes:bytes,seconds:now-started,transferBytesPerSecond:average.rate(at:now)))
        }
        var blockedPairs=Set<UUID>()
        func skipped(_ plan:Plan,_ path:String,_ message:String)throws {
            result.skippedFailed+=1;completed+=1
            if let detail=event(.skipped,plan,path,message:message){try db.appendEvent(detail)}
        }
        // Per-operation failure isolation. Only an unconfirmed mutation blocks
        // its own pair. Once the operation is reconciled, independent paths
        // in that pair may continue. Never retry a failed path within the cycle.
        func handle(_ error:Error,plan:inout Plan,path:String)throws {
            guard continueOnError,!cancelled() else{throw error}
            try lock.verifyHeld(at:state.appendingPathComponent("lite.lock"))
            result.errors+=1;completed+=1
            if phase != "cancellazione" {plan.incompleteCopies.insert(path)}
            if phase == "trasferimento file" {average.failFile()}
            if let detail=event(.error,plan,path,message:details("[OPERATION_FAILED] Fase: "+phase+"; errore osservato: "+(phase=="cancellazione" ? deletionError(error):error.localizedDescription)+"; dominio: "+(error as NSError).domain+"; codice: "+String((error as NSError).code))){try db.appendEvent(detail)}
            if let id=activeIntent {
                try db.markQuiescent(id)
                do {
                    try recover(plan.config,plan.pair,cancelled:cancelled,onProgress:{p in report(p.phase,p.path,force:true)},cycle:cycle,result:&result)
                    if let saved=try read(plan.config,plan.pair),!saved.dirty {plan.target=saved.entries}
                    else {blockedPairs.insert(plan.config.id)}
                } catch {
                    // When the roots remain bound, preserve the unresolved
                    // intent separately. Independent paths are still safe.
                    do {
                        try check(plan.pair,cancelled)
                        try db.deferPending(id)
                        plan.heldPaths.insert(path)
                        if let detail=event(.skipped,plan,path,message:"Esito non confermato; percorso isolato: "+error.localizedDescription){try db.appendEvent(detail)}
                    } catch {blockedPairs.insert(plan.config.id)}
                }
                activeIntent=nil
            }
            // A lost mount cannot be used for further operations; other
            // mappings will independently verify their own binding.
            do{try check(plan.pair,cancelled)}catch{blockedPairs.insert(plan.config.id)}
        }
        report("Preparazione trasferimenti","",force:true)
        do {
            // Only already-bound local APFS devices. The copy worker is
            // synchronous, so the index is scoped to this thread and phase.
            var indexDevices=Set<dev_t>()
            for plan in plans {
                if plan.pair.binding.source.volume.fileSystem=="apfs" {indexDevices.insert(plan.pair.sourceDevice)}
                if plan.pair.binding.target.volume.fileSystem=="apfs" {indexDevices.insert(plan.pair.targetDevice)}
            }
            let nameIndex=LocalAncestorNameIndex(devices:indexDevices)
            let priorIndex=LocalAncestorNameIndex.current
            LocalAncestorNameIndex.current=nameIndex
            defer {LocalAncestorNameIndex.current=priorIndex}
            // Across ALL mappings, publish new copies before any delete.
            // A move between source folders never deletes the old mirror
            // merely because the new mirror has not been processed yet.
            for index in plans.indices {
                var plan=plans[index]
                var failedDirectories=Set<String>()
                func dependent(_ path:String)->Bool {failedDirectories.contains{path==$0 || path.hasPrefix($0+"/")} || plan.heldPaths.contains{related($0,path)}}
                for path in plan.directories {
                    if blockedPairs.contains(plan.config.id) || dependent(path){plan.incompleteCopies.insert(path);try skipped(plan,path,"Cartella dipendente da operazione non completata");continue}
                    do {
                    diagnostics.removeAll(keepingCapacity:true)
                    phase="creazione cartella"
                    activePath=path;activeSource=plan.pair.source.path;activeTarget=plan.pair.target.path
                    report("Creazione cartelle",plan.pair.source.lastPathComponent+"/"+path)
                    try check(plan.pair,cancelled);try begin(plan,path,.directory,amount:DestinationCapacity.overhead)
                    let created=try createDirectory(path,plan:plan,cancelled:cancelled,diagnostic:observeDiagnostic)
                    try db.complete(plan.config.id,path:path,entry:created,event:event(.new,plan,path,message:details("Cartella creata")))
                    activeIntent=nil
                    plan.target[path]=created
                    result.createdDirectories+=1;result.destinationEntries+=1;completed+=1
                    } catch {try handle(error,plan:&plan,path:path);if plan.target[path]==nil{failedDirectories.insert(path)}}
                }
                var consumedBatchPaths=Set<String>()
                let localBatch=experimentalLocalBatches && !plan.pair.binding.target.volume.isNetworkVolume
                let batchEngine:StageTransferEngine?
                if localBatch {
                    switch transfer {
                    case .rclone(let executable),.rcloneDirect(let executable):batchEngine = .rcloneDirect(executable)
                    case .native:batchEngine=nil
                    }
                } else {
                    batchEngine=experimentalSMBBatches ? smbTransfer(plan.pair):nil
                }
                for (offset,path) in plan.copies.enumerated() {
                    if consumedBatchPaths.contains(path){continue}
                    if let batchEngine,!blockedPairs.contains(plan.config.id),
                       plan.heldPaths.isEmpty,try db.deferred(plan.config.id).isEmpty {
                        var records:[MutationIntent]=[]
                        var size:Int64=0
                        for candidate in plan.copies.dropFirst(offset).prefix(RcloneNewFileBatch.maximumFiles) {
                            guard !dependent(candidate),plan.target[candidate]==nil,
                                  exact(plan.sourcePath(candidate),candidate),
                                  let stamp=plan.source[candidate],stamp.kind == .file,
                                  stamp.size>=0,stamp.size<=RcloneNewFileBatch.maximumBytes-size else{break}
                            records.append(intent(plan,candidate,.copy));size+=stamp.size
                        }
                        // A failed read-only preflight falls back to the existing
                        // single-file path; no batch intent or mutation exists yet.
                        let preflightStarted=ProcessInfo.processInfo.systemUptime
                        if records.count>=2,
                           let manifest=try? BatchPreflight.validate(records,pair:plan.pair,snapshot:plan.target,check:{try self.check(plan.pair,cancelled)}) {
                            diagnostics.removeAll(keepingCapacity:true)
                            phase="trasferimento lotto"
                            activePath=path;activeSource=plan.pair.source.path;activeTarget=plan.pair.target.path
                            average.begin(at:ProcessInfo.processInfo.systemUptime)
                            let label=plan.pair.source.lastPathComponent+"/lotto "+String(records.count)+" file"
                            report("Trasferimento lotto",label,force:true)
                            // Local transfers use an exclusive private workspace;
                            // SMB continues to transfer directly to the bound root.
                            // The only pre-journal mutation is empty technical
                            // directory creation, never a mirrored path.
                            let workspace:LocalBatchWorkspace?
                            if localBatch {
                                let owned=try LocalBatchWorkspace.create(pair:plan.pair,check:{try self.check(plan.pair,cancelled)})
                                workspace=owned
                                for i in records.indices {records[i].localWorkspace=owned.proof}
                            } else {workspace=nil}
                            // Persist all intents and the complete capacity debit
                            // before launching any subprocess. Never fall back
                            // to individual copies once a batch is journaled.
                            let journalStarted=ProcessInfo.processInfo.systemUptime
                            try db.beginNewFileBatch(records)
                            capacities=try db.capacities()
                            let transferStarted=ProcessInfo.processInfo.systemUptime
                            var transferError:Error?
                            var copyStarted:TimeInterval?
                            do {
                                _=try BatchPreflight.validate(records,pair:plan.pair,snapshot:plan.target,check:{try self.check(plan.pair,cancelled)})
                                if let workspace {try workspace.verify(check:{try self.check(plan.pair,cancelled)})}
                                copyStarted=ProcessInfo.processInfo.systemUptime
                                try batchEngine.copyNewBatch(manifest,sourceRoot:plan.pair.source,destinationRoot:workspace?.url ?? plan.pair.target,
                                    shouldContinue:{
                                        guard !cancelled(),(try? self.check(plan.pair,cancelled)) != nil else{return false}
                                        if let workspace{return (try? workspace.verify(check:{try self.check(plan.pair,cancelled)})) != nil}
                                        return true
                                    },
                                    diagnostic:observeDiagnostic,progress:{ sample,_ in
                                        average.sample(sample,limit:manifest.totalBytes)
                                        report("Trasferimento lotto",label)
                                    })
                            } catch {transferError=error}
                            // copyNewBatch returns only once its child has stopped.
                            // If the process crashes before this point, boot proof
                            // is required before any reconciliation.
                            let transferredAt=ProcessInfo.processInfo.systemUptime
                            try db.markBatchQuiescent(plan.config.id)
                            try check(plan.pair,cancelled)
                            let verifyStarted=ProcessInfo.processInfo.systemUptime
                            report(transferError==nil ? "Conferma lotto":"Recupero lotto interrotto",label,force:true)
                            // Normal completion can commit verified outcomes
                            // together. Interrupted recovery remains incremental.
                            let outcome=try BatchRecovery.reconcile(db:db,config:plan.config,pair:plan.pair,currentBoot:bootSession,
                                cycle:cycle,normalCompletion:transferError==nil,cancelled:cancelled,check:{try self.check(plan.pair,cancelled)})
                            let verifiedAt=ProcessInfo.processInfo.systemUptime
                            let preflightSeconds=journalStarted-preflightStarted+(copyStarted ?? transferredAt)-transferStarted
                            let transferSeconds=copyStarted.map{transferredAt-$0} ?? 0
                            let journalSeconds=transferStarted-journalStarted+verifyStarted-transferredAt
                            let verificationSeconds=max(0,verifiedAt-verifyStarted-outcome.commitSeconds)
                            result.batchCount+=1
                            result.batchPreflightSeconds+=preflightSeconds
                            result.batchTransferSeconds+=transferSeconds
                            result.batchJournalSeconds+=journalSeconds+outcome.commitSeconds
                            result.batchVerificationSeconds+=verificationSeconds
                            let timing=String(format:"preflight=%.3fs rclone=%.3fs journal=%.3fs verifica=%.3fs",preflightSeconds,transferSeconds,journalSeconds+outcome.commitSeconds,verificationSeconds)
                            for record in records {
                                consumedBatchPaths.insert(record.path);completed+=1
                                if let entry=outcome.confirmed[record.path] {
                                    plan.target[record.path]=entry
                                    result.newFiles+=1;result.copied+=1;result.destinationEntries+=1
                                    bytes+=max(0,entry.target.size);average.finishFile(entry.target.size)
                                } else {
                                    plan.incompleteCopies.insert(record.path);result.errors+=1
                                    if let detail=event(.error,plan,record.path,message:details("Lotto: esito non confermato; file non ricopiato in questo ciclo")){try db.appendEvent(detail)}
                                }
                            }
                            average.failFile()
                            if !outcome.unresolved.isEmpty {blockedPairs.insert(plan.config.id)}
                            if let transferError {
                                if !continueOnError{throw transferError}
                                if outcome.absent.isEmpty && outcome.unresolved.isEmpty {result.errors+=1}
                                if let detail=event(.error,plan,path,message:details(transferError.localizedDescription)){try db.appendEvent(detail)}
                            }
                            if !continueOnError && (!outcome.absent.isEmpty || !outcome.unresolved.isEmpty){
                                throw LiteError.blocked("Lotto non completato: riprendere la sincronizzazione")
                            }
                            try db.log(plan.config.id,"lotto-rclone","file="+String(records.count)+" confermati="+String(outcome.confirmed.count)+" "+timing)
                            report("Trasferimento lotto",label,force:true)
                            continue
                        }
                    }
                    if blockedPairs.contains(plan.config.id) || dependent(path){plan.incompleteCopies.insert(path);try skipped(plan,path,"Trasferimento dipendente da operazione non completata");continue}
                    do {
                    diagnostics.removeAll(keepingCapacity:true)
                    phase="trasferimento file"
                    average.begin(at:ProcessInfo.processInfo.systemUptime)
                    activePath=path;activeSource=plan.pair.source.path;activeTarget=plan.pair.target.path
                    report("Trasferimento file",plan.pair.source.lastPathComponent+"/"+path)
                    let incoming=plan.source[path]!.size,previous=plan.target[path]?.target.size ?? 0
                    try check(plan.pair,cancelled);try begin(plan,path,.copy,amount:DestinationCapacity.charge(size:incoming))
                    let displayPath=plan.pair.source.lastPathComponent+"/"+path
                    let copied=try copy(path,plan:plan,cancelled:cancelled,diagnostic:observeDiagnostic,progress:{ sampleBytes,_ in
                        average.sample(sampleBytes,limit:incoming)
                        report("Trasferimento file",displayPath)
                    })
                    let v=plan.pair.binding.target.volume
                    try DestinationCapacity.releaseReplacement(&capacities,key:DestinationCapacity.key(for:v),network:v.isNetworkVolume,incoming:incoming,previous:previous)
                    try db.complete(plan.config.id,path:path,entry:copied,event:event(plan.target[path]==nil ? .new:.updated,plan,path,bytes:copied.target.size,message:details()),capacities:capacities)
                    activeIntent=nil
                    if plan.target[path]==nil { result.destinationEntries+=1;result.newFiles+=1 }
                    else {result.updatedFiles+=1}
                    plan.target[path]=copied
                    result.copied+=1;completed+=1;bytes+=max(0,copied.target.size)
                    average.finishFile(copied.target.size)
                    report("Trasferimento file",displayPath,force:result.copied==1)
                    } catch {try handle(error,plan:&plan,path:path)}
                }
                average.end(at:ProcessInfo.processInfo.systemUptime)
                report("Trasferimenti completati","",force:true)
                plans[index]=plan
            }
            // No cached directory names during any mirror deletion.
            LocalAncestorNameIndex.current=priorIndex
            result.ancestorIndexHits=nameIndex.hits
            result.ancestorIndexEnumerations=nameIndex.enumerations
            // Preserve a previous copy if a potentially corresponding new
            // copy has not succeeded. Source inventories are authoritative;
            // unknown/missing inventories still require a conservative hold.
            // Compare only local snapshot/source metadata, never read SMB
            // contents here. Same-size unrelated files can conservatively
            // delay a deletion, but do not stop unrelated sizes/paths.
            var pendingSizes=Set<Int64>(),pendingNames=Set<String>(),pendingProofs=Set<String>()
            var unknownDependencies = !allPlansComplete || !blockedPairs.isEmpty
            if continueOnError {
                for plan in plans {
                    let uncertain=plan.incompleteCopies.union(plan.heldPaths)
                    let deferredIntents=uncertain.isEmpty ? [] : try db.deferred(plan.config.id)
                    for path in uncertain {
                        if let stamp=plan.source[path],stamp.kind == .file {
                            pendingSizes.insert(stamp.size)
                            pendingNames.insert(WindowsPathSafety.folded((path as NSString).lastPathComponent))
                            pendingProofs.insert("\(stamp.inode):\(stamp.birthSec):\(stamp.birthNS)")
                        } else if plan.source[path]?.kind == .directory {
                            // Include every descendant of a failed directory.
                            for (child,stamp) in plan.source where stamp.kind == .file && child.hasPrefix(path+"/") {
                                pendingSizes.insert(stamp.size)
                                pendingNames.insert(WindowsPathSafety.folded((child as NSString).lastPathComponent))
                                pendingProofs.insert("\(stamp.inode):\(stamp.birthSec):\(stamp.birthNS)")
                            }
                        } else {
                            // A stopped deletion is not an unfinished copy.
                            // Its own path and ancestors remain protected by
                            // heldPaths. Only exclude it from the global move
                            // gate when the journal explicitly proves its kind.
                            let isolated=deferredIntents.filter{related($0.path,path)}
                            let deletionOnly = !plan.incompleteCopies.contains(where:{related($0,path)})
                                && isolated.contains(where:{WindowsPathSafety.comparisonFold($0.path)==WindowsPathSafety.comparisonFold(path)})
                                && isolated.allSatisfy{$0.kind == .delete && $0.safeToInspect(currentBoot:bootSession)}
                            if !deletionOnly {unknownDependencies=true}
                        }
                    }
                }
            }
            func potentialMove(_ plan:Plan,_ path:String)->Bool {
                guard continueOnError,let old=plan.target[path],old.target.kind == .file else{return false}
                if pendingSizes.contains(old.target.size) || pendingNames.contains(WindowsPathSafety.folded((path as NSString).lastPathComponent)){return true}
                if let proof=old.sourceProof,pendingProofs.contains("\(proof.inode):\(proof.birthSec):\(proof.birthNS)"){return true}
                return false
            }
            if mirrorEnabled && (continueOnError ? !unknownDependencies:result.skippedUnstable==0 && result.errors==0 && result.skippedFailed==0) {
                for index in plans.indices {
                    var plan=plans[index]
                    var failedChildren=Set<String>()
                    for path in plan.deletes {
                        if blockedPairs.contains(plan.config.id) || potentialMove(plan,path) || plan.heldPaths.contains(where:{related($0,path)}) || failedChildren.contains(where:{$0.hasPrefix(path+"/")}) {
                            var reasons:[String]=[]
                            if blockedPairs.contains(plan.config.id){reasons.append("coppia con mutazione non confermata")}
                            if potentialMove(plan,path){reasons.append("possibile spostamento: corrispondenza di nome, dimensione o identità sorgente; correlazione non accertata")}
                            if let held=plan.heldPaths.first(where:{related($0,path)}){reasons.append("percorso isolato: "+held)}
                            if let child=failedChildren.first(where:{$0.hasPrefix(path+"/")}){reasons.append("elemento discendente non eliminato: "+child)}
                            failedChildren.insert(path)
                            try skipped(plan,path,"[DELETE_DEPENDENCY] Cancellazione rimandata; "+reasons.joined(separator:"; "))
                            result.deferredDeletions+=1;continue
                        }
                        do {
                        diagnostics.removeAll(keepingCapacity:true)
                        phase="cancellazione"
                        activePath=path;activeSource=plan.pair.source.path;activeTarget=plan.pair.target.path
                        report("Cancellazioni",plan.pair.target.lastPathComponent+"/"+path)
                        try check(plan.pair,cancelled);try begin(plan,path,.delete)
                        try delete(path,plan:plan,cancelled:cancelled,diagnostic:observeDiagnostic)
                        try db.complete(plan.config.id,path:path,entry:nil,event:event(.deleted,plan,path,message:details(plan.target[path]?.target.kind == .directory ? "Cartella eliminata":"File eliminato")));activeIntent=nil;result.deleted+=1;result.destinationEntries-=1;completed+=1
                        plan.target.removeValue(forKey:path)
                        } catch {try handle(error,plan:&plan,path:path);failedChildren.insert(path);result.deferredDeletions+=1}
                    }
                    plans[index]=plan
                }
            } else if mirrorEnabled {
                // Keep the conservative global hold, but expose every deferred
                // path and the actual gate rather than only an aggregate count.
                let reason: String
                if continueOnError {
                    if !allPlansComplete {
                        reason="inventario o riconciliazione incompleta"
                    } else if !blockedPairs.isEmpty {
                        reason="una o più coppie non verificabili"
                    } else {
                        reason="operazione precedente senza sorgente verificabile"
                    }
                } else {
                    reason="ciclo con errori o elementi instabili"
                }
                for plan in plans {
                    for path in plan.deletes {
                        if let detail=event(.skipped,plan,path,message:"Cancellazione rimandata: "+reason){try db.appendEvent(detail)}
                        result.deferredDeletions+=1
                    }
                }
            }
            diagnostics.removeAll(keepingCapacity:true)
            phase="verifica finale"
            activePath="";activeSource="";activeTarget=""
            report("Controlli finali","",force:true)
            for plan in plans where !blockedPairs.contains(plan.config.id) { try check(plan.pair,cancelled) }
            for plan in plans {
                try db.log(plan.config.id,"sincronizzazione","copie=\(result.copied) cartelle=\(result.createdDirectories) eliminazioni=\(result.deleted) instabili=\(result.skippedUnstable)")
            }
        } catch {
            // All transfer methods are synchronous, and Rclone waits for its
            // child to exit before throwing. A force-kill/crash cannot reach
            // this marker, so it remains blocked until a verified new boot.
            if let activeIntent {try? db.markQuiescent(activeIntent)}
            if let cycle {try? db.appendEvent(LiteFileEvent(cycle:cycle,kind:.error,path:activePath,sourceRoot:activeSource,destinationRoot:activeTarget,message:details(phase+": "+error.localizedDescription)))}
            // Already committed rows remain recorded. Only an operation
            // whose completion was not committed leaves its pair dirty.
            for plan in plans { try? db.log(plan.config.id,"interruzione","Fase: "+phase+"; verificare eventuale snapshot non confermato") }
            throw LiteError.blocked(details(phase+": "+error.localizedDescription))
        }
        let configuredSources=configuration.filter(\.hasSource)
        result.sourceTotalsComplete = !configuredSources.isEmpty && configuredSources.allSatisfy{observedSourceIDs.contains($0.id)}
        if result.sourceTotalsComplete == true {result.sourceTotals=sourceTotals}
        result.destinationCapacity=capacities
        return result
    }
}
