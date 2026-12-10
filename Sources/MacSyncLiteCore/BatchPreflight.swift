import Foundation

/// Read-only preflight for new-file batches. The engine must hold its
/// archive lock and pass the current plan; this never creates a directory
/// or launches a transfer. Existing updates use the single-file path.
enum BatchPreflight {
    static func validate(_ records: [MutationIntent], pair: BoundPair,
                         snapshot: [String: SnapshotEntry],
                         check: () throws -> Void) throws -> RcloneNewFileBatch {
        guard let first = records.first else { throw MountedCopyError.invalidMapping }
        let manifest = try RcloneNewFileBatch(records.map { record in
            guard record.pair == first.pair, record.kind == .copy,
                  record.previous == nil, !record.quiescent,
                  record.bootSession == first.bootSession,
                  let stamp = record.source, stamp.kind == .file,
                  exact(record.originalSourcePath ?? record.path, record.path),
                  snapshot[record.path] == nil else {
                throw MountedCopyError.invalidMapping
            }
            return .init(path: record.path, size: stamp.size)
        })
        try check()
        for record in records {
            try check()
            let path = record.path
            guard let source = try parentOf(path, root: pair.source, device: pair.sourceDevice,
                                            expectedDirectory: { record.sourceParents[$0] }),
                  let target = try parentOf(path, root: pair.target, device: pair.targetDevice,
                                            expectedDirectory: { snapshot[$0]?.target }),
                  try source.item() == record.source else {
                throw MountedCopyError.sourceChanging
            }
            guard try target.item() == nil else { throw MountedCopyError.destinationConflict }
        }
        try check()
        return manifest
    }
}
