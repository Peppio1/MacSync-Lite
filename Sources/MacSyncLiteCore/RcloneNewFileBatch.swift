import Foundation

/// Bounded exact-path input for the experimental new-file batch transport.
/// This is not authorization to mutate a destination. The mirror engine must
/// separately prove path identities, absence, capacity and durable intents.
struct RcloneNewFileBatch {
    static let maximumFiles = 32
    static let maximumBytes: Int64 = 128 * 1024 * 1024

    struct Item {
        let path: String
        let size: Int64
    }

    let items: [Item]
    let totalBytes: Int64

    init(_ items: [Item]) throws {
        guard (2...Self.maximumFiles).contains(items.count) else {
            throw MountedCopyError.invalidMapping
        }
        var seen = Set<String>()
        var directories: [String: Data] = [:]
        var total: Int64 = 0
        for item in items {
            guard WindowsPathSafety.validRelativePath(item.path),
                  !item.path.unicodeScalars.contains(where: { $0.value == 0xFEFF || $0.value == 0x85 || $0.value == 0x2028 || $0.value == 0x2029 }),
                  item.size >= 0, item.size <= Self.maximumBytes - total else {
                throw MountedCopyError.unsafeFile
            }
            let parts = item.path.split(separator: "/").map(String.init)
            guard !parts.contains(where: { $0 == ".DS_Store" || $0.hasPrefix("._") }) else {
                throw MountedCopyError.unsafeFile
            }
            var prefix = ""
            for part in parts.dropLast() {
                prefix = prefix.isEmpty ? part : prefix + "/" + part
                let key = WindowsPathSafety.folded(prefix)
                let bytes = Data(prefix.utf8)
                if let previous = directories[key], previous != bytes {
                    throw MountedCopyError.destinationConflict
                }
                directories[key] = bytes
            }
            guard seen.insert(WindowsPathSafety.folded(item.path)).inserted else {
                throw MountedCopyError.destinationConflict
            }
            total += item.size
        }
        guard seen.isDisjoint(with: directories.keys) else {
            throw MountedCopyError.destinationConflict
        }
        self.items = items
        self.totalBytes = total
    }

    /// Literal UTF-8 paths, no glob expansion, trimming or normalization.
    var rawList: Data {
        Data((items.map(\.path).joined(separator: "\n") + "\n").utf8)
    }
}
