import Foundation

/// A verified local backup only, never modify or reset live state.
public enum LiteUpdateBackup {
    public static func create(in state:URL)throws->URL {
        let held=try ExclusiveArchiveLock(url:state.appendingPathComponent("lite.lock"))
        defer { withExtendedLifetime(held) {} }
        let fm=FileManager.default
        let base=state.appendingPathComponent("update-backups",isDirectory:true)
        try fm.createDirectory(at:base,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let target=base.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:target,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let sourceDB=state.appendingPathComponent("snapshot.sqlite3")
        let settings=state.appendingPathComponent("settings.json")
        if fm.fileExists(atPath:sourceDB.path) {
            let copy=target.appendingPathComponent("snapshot.sqlite3")
            try ArchiveDatabaseSafety.backup(sourceDB,to:copy)
            try ArchiveDatabaseSafety.verify(copy,readOnly:true)
        }
        if fm.fileExists(atPath:settings.path) {
            let data=try Data(contentsOf:settings)
            _=try JSONSerialization.jsonObject(with:data)
            let copy=target.appendingPathComponent("settings.json")
            try data.write(to:copy,options:.withoutOverwriting)
            try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:copy.path)
            guard try Data(contentsOf:copy)==data else {throw LiteError.blocked("Backup impostazioni non verificato")}
        }
        try Data("MacSync-Lite verified backup\n".utf8).write(to:target.appendingPathComponent("verified.txt"),options:.withoutOverwriting)
        return target
    }
}
