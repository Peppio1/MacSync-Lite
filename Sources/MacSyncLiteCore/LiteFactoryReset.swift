import Foundation

/// Reset only the private application data directory. No source/target paths
/// are used as deletion destinations. A persisted marker supports retry on
/// interruption, and neither lock file is removed or replaced.
public enum LiteFactoryReset {
    private static let marker="factory-reset.pending"
    private static func checkDirectory(_ directory:URL)throws {
        guard directory.path != "/",directory.standardizedFileURL.resolvingSymlinksInPath().path==directory.standardizedFileURL.path,
              try !VolumeFingerprint.read(at:directory).isNetworkVolume else{throw MountedCopyError.invalidMapping}
    }
    private static func checkWorker(_ directory:URL)throws {
        let path=directory.appendingPathComponent("snapshot.sqlite3")
        if FileManager.default.fileExists(atPath:path.path) {
            let db=try SnapshotDatabase(path)
            // An explicit reset discards only private application state.
            // A stopped batch is not an active worker; its external files
            // and technical workspaces are deliberately not touched.
            try db.requireStoppedWorkers(currentBoot:MutationIntent.currentBootSession())
        }
    }
    public static func schedule(in directory:URL,configuredPaths:[String])throws {
        try checkDirectory(directory)
        for path in configuredPaths where !path.isEmpty {
            guard !overlaps(canonical(path).path,directory.path) else{throw LiteError.blocked("Una radice sincronizzata coincide con l'area dati: spostarla prima di azzerare")}
        }
        let lock=try ExclusiveArchiveLock(url:directory.appendingPathComponent("lite.lock"))
        try lock.verifyHeld(at:directory.appendingPathComponent("lite.lock"))
        try checkWorker(directory)
        try Data().write(to:directory.appendingPathComponent(marker),options:.atomic)
    }
    /// Caller holds application.lock and has not read settings/database.
    @discardableResult public static func completeIfScheduled(in directory:URL)throws->Bool {
        let fm=FileManager.default,request=directory.appendingPathComponent(marker)
        guard fm.fileExists(atPath:request.path) else{return false}
        try checkDirectory(directory)
        let lock=try ExclusiveArchiveLock(url:directory.appendingPathComponent("lite.lock"))
        try lock.verifyHeld(at:directory.appendingPathComponent("lite.lock"))
        try checkWorker(directory)
        let protected=Set([marker,"lite.lock","application.lock"])
        for url in try fm.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil) where !protected.contains(url.lastPathComponent) {
            try fm.removeItem(at:url)
        }
        guard try fm.contentsOfDirectory(atPath:directory.path).allSatisfy({protected.contains($0)}) else{throw LiteError.blocked("Azzeramento non completato")}
        try fm.removeItem(at:request)
        return true
    }
}
