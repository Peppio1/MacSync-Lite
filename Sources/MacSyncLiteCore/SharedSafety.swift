// Extracted from MacSync-Public fb867dc6f723e93e8a9e88c654f306e6f05c274e; independent state and error context.
import Foundation
import Darwin
public enum MountedCopyError: Error, LocalizedError, Equatable {
    case invalidMapping
    case rootUnavailable
    case volumeChanged
    case unsafeFile
    case sourceChanging
    case destinationConflict
    case sourceMissing
    case copyFailed(Int)
    case rcloneUnavailable
    case rcloneLaunchFailed
    case rcloneFailed(Int32)
    case insufficientSpace(required: Int64, available: Int64)
    case stagingIncomplete
    case destinationChanging
    case sourceRootChanged

    public var errorDescription: String? {
        switch self {
        case .invalidMapping: return "Origine e destinazione devono essere cartelle separate"
        case .rootUnavailable: return "Cartella origine/destinazione non accessibile"
        case .volumeChanged: return "Volume destinazione non montato o diverso da quello configurato"
        case .unsafeFile: return "Percorso o collegamento simbolico non sicuro"
        case .sourceChanging: return "File ancora in modifica, trasferimento rimandato"
        case .destinationConflict: return "Destinazione incompatibile: elemento già esistente"
        case .sourceMissing: return "File sorgente mancante: copia rimandata"
        case .copyFailed(let code): return "Copia non riuscita (codice filesystem: \(code)); verificare lo snapshot"
        case .rcloneUnavailable: return "Helper di trasferimento non disponibile; verificare lo snapshot"
        case .rcloneLaunchFailed: return "Avvio del motore di trasferimento non riuscito; verificare lo snapshot"
        case .rcloneFailed(let code): return "Motore Rclone: codice uscita \(code); verificare lo snapshot"
        case .insufficientSpace(let required, let available): return "Spazio insufficiente: richiesti \(required) byte, disponibili \(available) byte"
        case .stagingIncomplete: return "File temporaneo incompleto; verificare lo snapshot"
        case .destinationChanging: return "Destinazione modificata durante la copia; operazione rimandata"
        case .sourceRootChanged: return "Identità della cartella sorgente cambiata; operazioni bloccate"
        }
    }
}

public struct VolumeFingerprint: Equatable, Codable, Sendable {
    public let fileSystem: String
    public let mountPath: String
    /// SMB mount source, e.g. //server/share, as reported by statfs.
    /// Never write this value to activity logs. Nil denotes an old profile
    /// and must not be trusted for unattended background copying.
    public let mountSource: String?

    public init(fileSystem: String, mountPath: String, mountSource: String? = nil) {
        self.fileSystem = fileSystem
        self.mountPath = mountPath
        self.mountSource = mountSource
    }

    public var isStrongIdentity: Bool { mountSource?.isEmpty == false }

    public static func read(at url: URL) throws -> VolumeFingerprint {
        var info = statfs()
        let result = url.path.withCString { statfs($0, &info) }
        guard result == 0 else { throw MountedCopyError.rootUnavailable }
        return fingerprint(from: &info)
    }

    /// Read only the mount table; never mount a share or contact the network.
    /// The exact SMB mount source is used as a strict recovery identifier.
    public static func mountedVolumes() -> [VolumeFingerprint] {
        var entries: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&entries, Int32(MNT_NOWAIT))
        guard count > 0, let entries else { return [] }
        return (0..<Int(count)).map { index in
            var entry = entries[index]
            return fingerprint(from: &entry)
        }
    }

    public static func read(directoryDescriptor: Int32) throws -> VolumeFingerprint {
        var info = statfs()
        guard fstatfs(directoryDescriptor,&info) == 0 else { throw MountedCopyError.rootUnavailable }
        return fingerprint(from:&info)
    }

    private static func fingerprint(from info: inout statfs) -> VolumeFingerprint {
        let fs = withUnsafePointer(to: &info.f_fstypename) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }
        let mount = withUnsafePointer(to: &info.f_mntonname) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }
        let from = withUnsafePointer(to: &info.f_mntfromname) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }
        return VolumeFingerprint(fileSystem: fs, mountPath: mount,
                                 mountSource: from.isEmpty ? nil : from)
    }

    public var isNetworkVolume: Bool {
        let fs = fileSystem.lowercased()
        return fs == "smbfs" || fs == "webdav" || fs == "nfs"
    }
}

public struct DirectoryBinding: Codable, Equatable, Sendable {
    public let volume: VolumeFingerprint
    public let inode: UInt64
    public let birthSeconds: Int64
    public let birthNanos: Int64

    public static func read(_ url: URL) throws -> DirectoryBinding {
        guard url.isFileURL, url.resolvingSymlinksInPath().path == url.path else {
            throw MountedCopyError.unsafeFile
        }
        let fd = url.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else { throw MountedCopyError.rootUnavailable }
        defer { Darwin.close(fd) }
        var s = stat()
        guard fstat(fd,&s) == 0 else { throw MountedCopyError.rootUnavailable }
        return DirectoryBinding(volume: try VolumeFingerprint.read(directoryDescriptor:fd),
            inode:UInt64(s.st_ino), birthSeconds:Int64(s.st_birthtimespec.tv_sec),
            birthNanos:Int64(s.st_birthtimespec.tv_nsec))
    }

    /// A directory observed after a Finder SMB remount. Never used as a
    /// substitute for the strict per-cycle volume and directory checks.
    public func isSameObjectAfterSMBRemount(as old: DirectoryBinding) -> Bool {
        volume.fileSystem.lowercased() == "smbfs" &&
        old.volume.fileSystem.lowercased() == "smbfs" &&
        volume.isStrongIdentity && old.volume.isStrongIdentity &&
        volume.mountSource == old.volume.mountSource &&
        volume.mountPath != old.volume.mountPath &&
        inode == old.inode && birthSeconds == old.birthSeconds &&
        birthNanos == old.birthNanos
    }

    static func encoded(_ url: URL) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding:try encoder.encode(read(url)),as:UTF8.self)
    }
}

public enum WindowsPathSafety {
    // Fixed Windows device names are immutable. Construct once, not for
    // every component of every inventory/audit path.
    private static let reservedDeviceNames:Set<String> = Set(
        ["CON","PRN","AUX","NUL","CLOCK$","CONIN$","CONOUT$"]
        + (1...9).flatMap { ["COM\($0)","LPT\($0)"] }
        + ["COM¹","COM²","COM³","LPT¹","LPT²","LPT³"])
    public static func validComponent(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf16.count <= 255, name != ".", name != "..",
              !name.hasSuffix("."), !name.hasSuffix(" "),
              !name.lowercased().hasPrefix(".macsync-"),
              !name.unicodeScalars.contains(where:{ $0.value < 32 || "<>:\"/\\|?*".unicodeScalars.contains($0) })
        else { return false }
        let stem = String(name.split(separator:".",omittingEmptySubsequences:false).first ?? "")
            .trimmingCharacters(in:.whitespaces).uppercased()
        return !reservedDeviceNames.contains(stem)
    }
    public static func validRelativePath(_ path: String) -> Bool {
        !path.isEmpty && path.split(separator:"/",omittingEmptySubsequences:false).allSatisfy { validComponent(String($0)) }
    }
    private static let comparisonLocale=Locale(identifier:"en_US_POSIX")
    public static func folded(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options:[.caseInsensitive],locale:comparisonLocale)
    }
    /// Conservative Win32 alias detection, NOT a name conversion. Never
    /// use this key as a filesystem path or associate two distinct names.
    public static func comparisonFold(_ name: String) -> String {
        var value = name
        while value.hasSuffix(" ") || value.hasSuffix(".") { value.removeLast() }
        return folded(value)
    }
}
public enum NameRectification {
    public static func proposedName(_ name:String) -> String? {
        guard !WindowsPathSafety.validComponent(name), !name.isEmpty,
              name != ".",name != "..",!name.lowercased().hasPrefix(".macsync-") else { return nil }
        var result=""
        for scalar in name.unicodeScalars {
            if scalar.value<32 || "<>:\"/\\|?*".unicodeScalars.contains(scalar) {
                result += "-"
            } else { result.unicodeScalars.append(scalar) }
        }
        // Remove spaces from the trailing Windows-incompatible suffix and
        // preserve every trailing dot as a hyphen. Keep the previous refusal
        // of empty, reserved-device and managed names after trimming.
        var trailingDots = 0
        while result.hasSuffix(" ") || result.hasSuffix(".") {
            if result.hasSuffix(".") { trailingDots += 1 }
            result.removeLast()
        }
        guard WindowsPathSafety.validComponent(result) else { return nil }
        result += String(repeating: "-", count: trailingDots)
        guard WindowsPathSafety.validComponent(result),result != name else { return nil }
        return result
    }

}
public final class ExclusiveArchiveLock {
    private let fd: Int32
    public init(url: URL) throws {
        let opened = url.path.withCString { Darwin.open($0,O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC,mode_t(0o600)) }
        guard opened >= 0 else { throw JournalError.database("Blocco archivio non accessibile") }
        var s = stat()
        guard fstat(opened,&s) == 0, s.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              flock(opened,LOCK_EX | LOCK_NB) == 0
        else { Darwin.close(opened); throw JournalError.database("Un'altra istanza usa già l'archivio MacSync-Lite") }
        fd = opened
    }

    /// Check that the retained lock still represents this exact lock file.
    /// No second descriptor or new inode is used to authorize maintenance.
    public func verifyHeld(at url: URL) throws {
        var held = stat()
        var named = stat()
        guard fstat(fd, &held) == 0,
              url.path.withCString({ lstat($0, &named) }) == 0,
              named.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              held.st_dev == named.st_dev, held.st_ino == named.st_ino,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw JournalError.database("Blocco esclusivo archivio non verificabile")
        }
    }

    deinit { Darwin.close(fd) }
}


public enum JournalError: LocalizedError { case database(String); public var errorDescription:String? { switch self { case .database(let s): return s } } }
public enum SeedVerificationError: LocalizedError { case cancelled; public var errorDescription:String? { "Operazione interrotta" } }
public enum SyncLogLevel:String,Sendable { case info, success, warning, error }
public enum TechnicalLogVerbosity:String,CaseIterable,Sendable { case normal,detailed,debug; public static var current:Self { .normal } }
