import Foundation

/// Reconcile a stopped batch. SMB recovery remains read-only. For a local
/// batch with durable workspace proof, a verified staged file may be
/// published exclusively into an absent final path.
/// The caller holds the exclusive archive lock and supplies root/cancellation
/// verification. Unknown or divergent objects remain journaled, not deleted.
enum BatchRecovery {
    struct Outcome {
        var confirmed: [String: SnapshotEntry] = [:]
        var absent: [String] = []
        var unresolved: [String] = []
        var commitSeconds:TimeInterval=0
    }

    static func reconcile(db: SnapshotDatabase, config: MirrorPair, pair: BoundPair,
                          currentBoot: String?, cycle: UUID? = nil, normalCompletion:Bool=false,
                          cancelled: () -> Bool, check: () throws -> Void) throws -> Outcome {
        let records = try db.batch(config.id)
        guard !records.isEmpty else { return Outcome() }
        try check()
        guard try db.binding(config.id) == pair.binding,
              try db.isDirty(config.id) == true,
              try db.pending(config.id) == records.first,
              records.allSatisfy({ $0.safeToInspect(currentBoot: currentBoot) && $0.localWorkspace==records[0].localWorkspace }),
              records[0].localWorkspace?.valid(for:pair.binding) != false else {
            throw LiteError.blocked("Lotto interrotto: identità o terminazione del processo non confermata")
        }
        // Restore only the recorded workspace of a provably stopped worker.
        // Capture the remaining manifest's known directories before publication.
        // If restoration or capture fails, leave the workspace intact.
        let cleanup:(LocalBatchWorkspace,[String:FileStamp])?
        if let proof=records[0].localWorkspace,
           let workspace=try? LocalBatchWorkspace.restore(proof,pair:pair,check:check),
           let directories=try? workspace.captureDirectories(paths:records.map(\.path),check:check) {
            cleanup=(workspace,directories)
        } else {cleanup=nil}
        var outcome = Outcome()
        var confirmations:[(path:String,entry:SnapshotEntry?,event:LiteFileEvent?)]=[]
        for record in records {
            try check()
            if cancelled() { throw SeedVerificationError.cancelled }
            let verificationStarted=ProcessInfo.processInfo.systemUptime
            let entry: SnapshotEntry?
            do {
                entry = try inspect(record, db: db, pair: pair, cancelled: cancelled, check: check)
            } catch {
                // A failed path is never acknowledged. Root/lock loss and
                // cancellation still abort immediately; other paths can be
                // verified independently if the bound roots remain intact.
                if cancelled() { throw SeedVerificationError.cancelled }
                try check()
                outcome.unresolved.append(record.path)
                continue
            }
            try check()
            let verificationTime=ProcessInfo.processInfo.systemUptime-verificationStarted
            let message=(normalCompletion ? "Conferma lotto: contenuto verificato byte per byte":"Recupero lotto: contenuto verificato byte per byte")+String(format:" (verifica/pubblicazione %.3f s)",verificationTime)
            let detail = entry.flatMap { confirmed in
                cycle.map { id in
                    LiteFileEvent(cycle: id, kind: .new, path: record.path,
                                  sourceRoot: pair.source.path, destinationRoot: pair.target.path,
                                  bytes: confirmed.target.size,
                                  message: message,
                                  sourceRelativePath: record.originalSourcePath)
                }
            }
            // Database failures are not swallowed as ordinary path conflicts.
            if normalCompletion {
                confirmations.append((path:record.path,entry:entry,event:detail))
            } else {
                let began=ProcessInfo.processInfo.systemUptime
                try db.completeBatchMember(config.id,path:record.path,entry:entry,event:detail,currentBoot:currentBoot)
                outcome.commitSeconds+=ProcessInfo.processInfo.systemUptime-began
            }
            if let entry { outcome.confirmed[record.path] = entry }
            else { outcome.absent.append(record.path) }
        }
        if normalCompletion {
            try check()
            let began=ProcessInfo.processInfo.systemUptime
            try db.completeBatchMembers(config.id,outcomes:confirmations,currentBoot:currentBoot)
            outcome.commitSeconds+=ProcessInfo.processInfo.systemUptime-began
        }
        // The journal is now clean only when all members were confirmed or
        // proved absent. The persisted ownership proof is still available in
        // memory. Prune empty known directories, even after an app restart.
        // Nonempty, replaced or unknown objects must survive unchanged.
        if outcome.unresolved.isEmpty,let (workspace,directories)=cleanup {
            if (try? workspace.pruneEmptyDirectories(directories,check:check)) != true {
                try? db.log(config.id,"lotto-temporanei","Area temporanea conservata: elementi non rimossi")
            }
        }
        return outcome
    }

    private static func inspect(_ record: MutationIntent, db: SnapshotDatabase,
                                pair: BoundPair, cancelled: () -> Bool,
                                check: () throws -> Void) throws -> SnapshotEntry? {
        let path = record.path
        guard record.kind == .copy, record.previous == nil,
              let expected = record.source, expected.kind == .file,
              exact(record.originalSourcePath ?? path, path),
              WindowsPathSafety.validRelativePath(path),
              try db.entry(record.pair,path:path) == nil else {
            throw MountedCopyError.destinationChanging
        }
        // Fetch only the indexed ancestor rows; no full snapshot read.
        var parents: [String: FileStamp] = [:]
        var ancestorEntries:[String:SnapshotEntry]=[:]
        var prefix = ""
        for part in path.split(separator: "/").dropLast() {
            prefix = prefix.isEmpty ? String(part) : prefix + "/" + part
            guard let entry = try db.entry(record.pair,path:prefix),
                  entry.target.kind == .directory else { throw MountedCopyError.destinationChanging }
            parents[prefix] = entry.target
            ancestorEntries[prefix]=entry
        }
        func target() throws -> SafeParent {
            guard let access = try parentOf(path,root:pair.target,device:pair.targetDevice,
                                            expectedDirectory:{parents[$0]}) else {
                throw MountedCopyError.destinationChanging
            }
            return access
        }
        let access = try target()
        let actual = try access.item()
        if let actual {
            guard let source = try parentOf(path,root:pair.source,device:pair.sourceDevice,
                                            expectedDirectory:{record.sourceParents[$0]}),
                  try source.item() == expected,
                  expected.metadataMatches(actual),
                  try MutationIntent.equalContents(source:source,expected:expected,target:access,
                                                   actual:actual,cancelled:cancelled) else {
                throw MountedCopyError.destinationChanging
            }
            try check()
            guard let sourceAfter = try parentOf(path,root:pair.source,device:pair.sourceDevice,
                                                 expectedDirectory:{record.sourceParents[$0]}),
                  try sourceAfter.item() == expected,
                  try target().item() == actual else {
                throw MountedCopyError.destinationChanging
            }
            return SnapshotEntry(target:actual,sourceProof:expected)
        }
        // Only a proved stopped local batch may salvage its staged content.
        // On failed publication, acknowledge absence ONLY if the original
        // final path is still absent. A successful rename followed by an
        // error remains pending for normal byte-verified recovery next time.
        // Unverified staged files and orphan workspaces are never deleted.
        if let proof=record.localWorkspace {
            do {
                let workspace=try LocalBatchWorkspace.restore(proof,pair:pair,check:check)
                return try LocalBatchPublication.publish(record,pair:pair,workspace:workspace.url,
                    workspaceStamp:workspace.stamp,scratchStamp:workspace.scratchStamp,
                    snapshot:ancestorEntries,cancelled:cancelled,check:check)
            } catch {
                if cancelled(){throw SeedVerificationError.cancelled}
                try check()
            }
        }
        // Confirm absence again on the same bound roots; a vanished parent
        // is not proof of absence. Retain reserved bytes on all outcomes.
        try check()
        guard try target().item() == nil else { throw MountedCopyError.destinationChanging }
        return nil
    }
}
