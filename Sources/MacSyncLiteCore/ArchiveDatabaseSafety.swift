import Foundation
import Darwin
import SQLite3

public enum ArchiveDatabaseSafety {
    public static func fileIdentity(_ url: URL) throws -> String {
        var s = stat()
        guard url.path.withCString({ lstat($0,&s) }) == 0, s.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw JournalError.database("File database non valido")
        }
        return "\(s.st_ino):\(s.st_birthtimespec.tv_sec):\(s.st_birthtimespec.tv_nsec)"
    }
    private static func open(_ url: URL, flags: Int32) throws -> OpaquePointer {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path,&db,flags,nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw JournalError.database("Database non accessibile")
        }
        sqlite3_busy_timeout(db,5000)
        return db
    }
    /// The operational database is opened without CREATE, in read/write
    /// mode so SQLite can recover a committed WAL even when its SHM sidecar
    /// was removed on the previous clean close. Published snapshots use
    /// read-only verification and must not depend on WAL/SHM sidecars.
    public static func verify(_ url: URL, readOnly: Bool = false) throws {
        _ = try fileIdentity(url)
        let db = try open(url,flags:readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(db,"PRAGMA quick_check;",-1,&stmt,nil)
        guard prepareResult == SQLITE_OK else {
            if let stmt { sqlite3_finalize(stmt) }
            throw JournalError.database("Controllo integrità SQLite non riuscito (codice \(prepareResult)): " + String(cString:sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let value = sqlite3_column_text(stmt,0), String(cString:value) == "ok",
              sqlite3_step(stmt) == SQLITE_DONE else {
            throw JournalError.database("Database SQLite non integro: operazioni bloccate")
        }
    }
    private static func requireAbsent(_ url: URL, phase: String) throws {
        var info = stat()
        let (rc,code) = url.path.withCString { path -> (Int32,Int32) in
            let result = lstat(path,&info)
            return (result,result == 0 ? 0 : errno)
        }
        guard rc != 0, code == ENOENT else {
            throw JournalError.database("Backup SQLite bloccato (\(phase)): \(url.lastPathComponent), lstat=\(rc), errno=\(code)")
        }
    }

    /// VACUUM INTO produces a consistent, compact standalone snapshot,
    /// including committed WAL data. The source is NOT vacuumed in place.
    /// MacSync uses explicit IDs for operational records; implicit rowids
    /// are not used as identifiers. Never replace an existing backup.
    public static func backup(_ source: URL, to target: URL) throws {
        try verify(source)
        guard source.isFileURL, target.isFileURL,
              source.standardizedFileURL != target.standardizedFileURL else {
            throw JournalError.database("Percorso backup non valido")
        }
        let suffixes = ["-wal","-shm","-journal"]
        try requireAbsent(target,phase:"destinazione iniziale")
        for suffix in suffixes { try requireAbsent(URL(fileURLWithPath:target.path+suffix),phase:"destinazione iniziale") }

        // Own a private staging directory on the same filesystem as the
        // final backup. SQLite may create/delete its own sidecars here.
        let stage = target.deletingLastPathComponent()
            .appendingPathComponent(".backup-"+UUID().uuidString,isDirectory:true)
        guard stage.path.withCString({ mkdir($0,mode_t(0o700)) }) == 0 else {
            throw JournalError.database("Cartella temporanea backup non creata (errno \(errno))")
        }
        let tmp = stage.appendingPathComponent("snapshot.sqlite")
        // POSIX cleanup is non-throwing and touches only known private
        // paths. ENOENT is expected after SQLite removes a journal or
        // exclusive publication moves the main file. Never clean the source.
        defer {
            for suffix in [""] + suffixes {
                _ = (tmp.path+suffix).withCString { Darwin.unlink($0) }
            }
            _ = stage.path.withCString { Darwin.rmdir($0) }
        }
        // Let SQLite create the snapshot itself. Some macOS SQLite builds
        // reject a pre-created empty output file. The exclusive mode-0700
        // staging directory protects the previously absent path; the final
        // file is restricted to mode 0600 before publication.
        try requireAbsent(tmp,phase:"prima di VACUUM INTO")
        for suffix in suffixes { try requireAbsent(URL(fileURLWithPath:tmp.path+suffix),phase:"prima di VACUUM INTO") }
        // Bind its path instead of interpolating SQL.
        do {
            let src = try open(source,flags:SQLITE_OPEN_READWRITE)
            var openConnection = true
            defer { if openConnection { sqlite3_close(src) } }
            do {
                var statement: OpaquePointer?
                let prepare = sqlite3_prepare_v2(src,"VACUUM main INTO ?;",-1,&statement,nil)
                guard prepare == SQLITE_OK, let statement else {
                    if let statement { sqlite3_finalize(statement) }
                    throw JournalError.database("Preparazione VACUUM INTO non riuscita (codice \(prepare)): " + String(cString:sqlite3_errmsg(src)))
                }
                defer { sqlite3_finalize(statement) }
                let transient = unsafeBitCast(-1,to:sqlite3_destructor_type.self)
                let bind = tmp.path.withCString { sqlite3_bind_text(statement,1,$0,-1,transient) }
                guard bind == SQLITE_OK else {
                    throw JournalError.database("Percorso VACUUM INTO non associato (codice \(bind))")
                }
                let step = sqlite3_step(statement)
                guard step == SQLITE_DONE else {
                    throw JournalError.database("VACUUM INTO non riuscito (codice \(step)): " + String(cString:sqlite3_errmsg(src)))
                }
            }
            let closed = sqlite3_close(src)
            guard closed == SQLITE_OK else {
                throw JournalError.database("Chiusura connessione backup non riuscita (codice \(closed))")
            }
            openConnection = false
        }
        // Validate the closed SQLite file, not a snapshot that still
        // depends on private sidecars. Recheck after read-only verification.
        for suffix in suffixes { try requireAbsent(URL(fileURLWithPath:tmp.path+suffix),phase:"snapshot chiuso") }
        try verify(tmp,readOnly:true)
        for suffix in suffixes { try requireAbsent(URL(fileURLWithPath:tmp.path+suffix),phase:"snapshot verificato") }
        let header = try FileHandle(forReadingFrom:tmp)
        let bytes: Data
        do {
            defer { try? header.close() }
            bytes = try header.read(upToCount:100) ?? Data()
        }
        guard bytes.count >= 100, bytes[18] == 1, bytes[19] == 1 else {
            throw JournalError.database("Il backup SQLite non è autonomo")
        }

        // Explicitly request a flush of the finished standalone file
        // before exposing it. Do not modify or delete source sidecars.
        let flushFD = tmp.path.withCString { Darwin.open($0,O_RDWR | O_NOFOLLOW | O_CLOEXEC) }
        guard flushFD >= 0 else {
            throw JournalError.database("Snapshot non accessibile per flush (errno \(errno))")
        }
        // SQLite creates the file using its own default permissions.
        // Restrict the verified regular file while still in private staging.
        var snapshotStat = stat()
        guard fstat(flushFD,&snapshotStat) == 0,
              snapshotStat.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              fchmod(flushFD,mode_t(0o600)) == 0 else {
            let code = errno
            Darwin.close(flushFD)
            throw JournalError.database("Permessi snapshot non impostati (errno \(code))")
        }
        let flushResult = fsync(flushFD)
        let flushError = errno
        Darwin.close(flushFD)
        guard flushResult == 0 else {
            throw JournalError.database("Flush snapshot non riuscito (errno \(flushError))")
        }

        // Do not use FileManager.moveItem/removeItem for SQLite artifacts:
        // publish exactly the verified main file via exclusive native rename.
        // No copy fallback, no overwrite, no deletion of other backups.
        try requireAbsent(target,phase:"prima della pubblicazione")
        for suffix in suffixes { try requireAbsent(URL(fileURLWithPath:target.path+suffix),phase:"prima della pubblicazione") }
        let rc = tmp.path.withCString { old in
            target.path.withCString { new in
                renameatx_np(AT_FDCWD,old,AT_FDCWD,new,UInt32(RENAME_EXCL))
            }
        }
        guard rc == 0 else {
            throw JournalError.database("Pubblicazione esclusiva backup non riuscita (errno \(errno))")
        }
        try verify(target,readOnly:true)
        for suffix in suffixes { try requireAbsent(URL(fileURLWithPath:target.path+suffix),phase:"backup pubblicato") }
    }
}
