import Foundation
import SQLite3

struct SavedPair {
    let binding:PairBinding
    let dirty:Bool
    let verifiedAt:Date
    let entries:[String:SnapshotEntry]
}
final class SnapshotDatabase {
    private var db:OpaquePointer?
    private var batchSchemaAvailable=false
    // Connection-local index, derived from a fully decoded snapshot.
    // Other SQLite connections invalidate it through PRAGMA data_version.
    private final class BatchAliasIndex {
        var canonical=Set<String>()
        var folded:[String:Int]=[:]
        func insert(_ path:String)->Bool {
            guard canonical.insert(path).inserted else{return false}
            folded[WindowsPathSafety.comparisonFold(path),default:0]+=1
            return true
        }
        func remove(_ path:String)->Bool {
            guard canonical.remove(path) != nil else{return false}
            let key=WindowsPathSafety.comparisonFold(path)
            guard let count=folded[key],count>0 else{return false}
            if count==1{folded.removeValue(forKey:key)}
            else{folded[key]=count-1}
            return true
        }
    }
    private var batchAliases:[UUID:BatchAliasIndex]=[:]
    private var batchAliasVersion:Int64?
    private(set) var batchAliasIndexBuilds=0
    private let transient=unsafeBitCast(-1,to:sqlite3_destructor_type.self)
    init(_ url:URL,readOnly:Bool=false) throws {
        var handle:OpaquePointer?
        guard sqlite3_open_v2(url.path,&handle,(readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE|SQLITE_OPEN_CREATE)|SQLITE_OPEN_FULLMUTEX,nil)==SQLITE_OK,
              let handle else {
            if let handle { sqlite3_close(handle) }
            throw JournalError.database("Apertura snapshot SQLite fallita")
        }
        db=handle
        do {
            if readOnly {
                try exec("PRAGMA busy_timeout=1000; PRAGMA query_only=ON;")
                batchSchemaAvailable=try statement("SELECT 1 FROM sqlite_master WHERE type='table' AND name='lite_batch'"){s in
                    let rc=sqlite3_step(s)
                    guard rc==SQLITE_ROW || rc==SQLITE_DONE else{throw failure()}
                    return rc==SQLITE_ROW
                }
                return
            }
            try exec("PRAGMA busy_timeout=5000; PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON;")
            try exec("""
                CREATE TABLE IF NOT EXISTS lite_pair(id TEXT PRIMARY KEY, binding BLOB NOT NULL, dirty INTEGER NOT NULL CHECK(dirty IN(0,1)), verified REAL NOT NULL);
                CREATE TABLE IF NOT EXISTS lite_dirty_reason(pair TEXT PRIMARY KEY REFERENCES lite_pair(id) ON DELETE CASCADE, reason TEXT NOT NULL, time REAL NOT NULL);
                CREATE TABLE IF NOT EXISTS lite_entry(pair TEXT NOT NULL REFERENCES lite_pair(id) ON DELETE CASCADE,path TEXT NOT NULL COLLATE BINARY,stamp BLOB NOT NULL,PRIMARY KEY(pair,path)) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS lite_history(id INTEGER PRIMARY KEY, time REAL NOT NULL, pair TEXT NOT NULL, action TEXT NOT NULL, result TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS lite_deferred(pair TEXT NOT NULL REFERENCES lite_pair(id) ON DELETE CASCADE,path TEXT NOT NULL COLLATE BINARY,payload BLOB NOT NULL,PRIMARY KEY(pair,path)) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS lite_pending(pair TEXT PRIMARY KEY REFERENCES lite_pair(id) ON DELETE CASCADE,payload BLOB NOT NULL);
                CREATE TABLE IF NOT EXISTS lite_batch(pair TEXT PRIMARY KEY REFERENCES lite_pair(id) ON DELETE CASCADE,payload BLOB NOT NULL);
                CREATE TABLE IF NOT EXISTS lite_capacity(id INTEGER PRIMARY KEY CHECK(id=1), payload BLOB NOT NULL);
                CREATE TABLE IF NOT EXISTS lite_event(id INTEGER PRIMARY KEY,cycle TEXT NOT NULL,kind TEXT NOT NULL,path TEXT NOT NULL,payload BLOB NOT NULL);
                CREATE INDEX IF NOT EXISTS lite_event_cycle_kind ON lite_event(cycle,kind,id);
                """)
            batchSchemaAvailable=true
        } catch { sqlite3_close(handle);db=nil;throw error }
    }
    deinit { if let db { sqlite3_close(db) } }
    private func failure()->JournalError { .database("SQLite: "+String(cString:sqlite3_errmsg(db))) }
    private func exec(_ sql:String)throws {
        guard sqlite3_exec(db,sql,nil,nil,nil)==SQLITE_OK else { throw failure() }
    }
    private func statement<T>(_ sql:String,_ action:(OpaquePointer)throws->T)throws->T {
        var stmt:OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil)==SQLITE_OK,let stmt else { throw failure() }
        defer { sqlite3_finalize(stmt) }
        return try action(stmt)
    }
    private func bind(_ text:String,_ i:Int32,_ stmt:OpaquePointer)throws {
        guard sqlite3_bind_text(stmt,i,text,-1,transient)==SQLITE_OK else { throw failure() }
    }
    private func bind(_ data:Data,_ i:Int32,_ stmt:OpaquePointer)throws {
        let rc=data.withUnsafeBytes{sqlite3_bind_blob(stmt,i,$0.baseAddress,Int32($0.count),transient)}
        guard rc==SQLITE_OK else { throw failure() }
    }
    private func blob(_ stmt:OpaquePointer,_ i:Int32)throws->Data {
        let n=sqlite3_column_bytes(stmt,i)
        guard n>0,let p=sqlite3_column_blob(stmt,i) else { throw failure() }
        return Data(bytes:p,count:Int(n))
    }
    private func done(_ stmt:OpaquePointer)throws { guard sqlite3_step(stmt)==SQLITE_DONE else { throw failure() } }
    private func transaction(_ work:()throws->Void)throws {
        try exec("BEGIN IMMEDIATE")
        do { try work();try exec("COMMIT") }
        catch { try? exec("ROLLBACK");batchAliases.removeAll();batchAliasVersion=nil;throw error }
    }
    func binding(_ id:UUID)throws->PairBinding? {
        try statement("SELECT binding FROM lite_pair WHERE id=?"){s in
            try bind(id.uuidString,1,s)
            let rc=sqlite3_step(s)
            if rc==SQLITE_DONE{return nil}
            guard rc==SQLITE_ROW else{throw failure()}
            return try JSONDecoder().decode(PairBinding.self,from:blob(s,0))
        }
    }
    func rebind(_ changes:[(UUID,PairBinding,PairBinding)])throws {
        try transaction {
            for (id,old,new) in changes {
                try requireNoBatch(id)
                guard try binding(id)==old else{throw LiteError.blocked("Snapshot modificato durante il rimontaggio")}
                try statement("UPDATE lite_pair SET binding=? WHERE id=?"){s in
                    try bind(JSONEncoder().encode(new),1,s);try bind(id.uuidString,2,s);try done(s)
                    guard sqlite3_changes(db)==1 else{throw failure()}
                }
            }
        }
    }
    func appendEvent(_ event:LiteFileEvent)throws {
        try statement("INSERT INTO lite_event(cycle,kind,path,payload) VALUES(?,?,?,?)"){s in
            try bind(event.cycle.uuidString,1,s);try bind(event.kind.rawValue,2,s)
            try bind(event.path,3,s);try bind(JSONEncoder().encode(event),4,s);try done(s)
        }
    }
    func events(cycle:UUID,kind:LiteFileEvent.Kind,query:String,offset:Int,limit:Int)throws->[LiteFileEvent]{
        try statement("SELECT payload FROM lite_event WHERE cycle=? AND kind=? AND ( ?='' OR instr(lower(path),lower(?))>0 ) ORDER BY id LIMIT ? OFFSET ?"){s in
            try bind(cycle.uuidString,1,s);try bind(kind.rawValue,2,s);try bind(query,3,s);try bind(query,4,s)
            guard sqlite3_bind_int64(s,5,Int64(max(1,min(250,limit))))==SQLITE_OK,
                  sqlite3_bind_int64(s,6,Int64(max(0,offset)))==SQLITE_OK else{throw failure()}
            var rows:[LiteFileEvent]=[]
            while true{
                let rc=sqlite3_step(s)
                if rc==SQLITE_DONE{return rows}
                guard rc==SQLITE_ROW else{throw failure()}
                rows.append(try JSONDecoder().decode(LiteFileEvent.self,from:blob(s,0)))
            }
        }
    }
    // Keep detail history for the same rolling set of completed cycle summaries.
    func pruneEvents(keeping cycles:[UUID])throws {
        let ids=cycles.map{"'"+$0.uuidString+"'"}.joined(separator:",")
        try exec(ids.isEmpty ? "DELETE FROM lite_event":"DELETE FROM lite_event WHERE cycle NOT IN ("+ids+")")
    }
    /// Indexed lookups for batch acknowledgments and ancestor verification.
    /// No decoding of the complete archive for an individual file.
    func isDirty(_ id:UUID)throws->Bool? {
        try statement("SELECT dirty FROM lite_pair WHERE id=?"){s in
            try bind(id.uuidString,1,s)
            let rc=sqlite3_step(s)
            if rc==SQLITE_DONE{return nil}
            guard rc==SQLITE_ROW else{throw failure()}
            return sqlite3_column_int(s,0)==1
        }
    }
    func entry(_ id:UUID,path:String)throws->SnapshotEntry? {
        try statement("SELECT stamp FROM lite_entry WHERE pair=? AND path=?"){s in
            try bind(id.uuidString,1,s);try bind(path,2,s)
            let rc=sqlite3_step(s)
            if rc==SQLITE_DONE{return nil}
            guard rc==SQLITE_ROW else{throw failure()}
            return try JSONDecoder().decode(SnapshotEntry.self,from:blob(s,0))
        }
    }
    func read(_ id:UUID)throws->SavedPair? {
        let header:(PairBinding,Bool,Date)?=try statement("SELECT binding,dirty,verified FROM lite_pair WHERE id=?"){s in
            try bind(id.uuidString,1,s)
            let rc=sqlite3_step(s)
            if rc==SQLITE_DONE { return nil }
            guard rc==SQLITE_ROW else { throw failure() }
            return (try JSONDecoder().decode(PairBinding.self,from:blob(s,0)),sqlite3_column_int(s,1)==1,Date(timeIntervalSince1970:sqlite3_column_double(s,2)))
        }
        guard let header else { return nil }
        let entries:[String:SnapshotEntry]=try statement("SELECT path,stamp FROM lite_entry WHERE pair=?"){s in
            try bind(id.uuidString,1,s)
            var rows:[String:SnapshotEntry]=[:]
            while true {
                let rc=sqlite3_step(s)
                if rc==SQLITE_DONE { break }
                guard rc==SQLITE_ROW,let p=sqlite3_column_text(s,0) else { throw failure() }
                let key=String(cString:p)
                guard rows.updateValue(try JSONDecoder().decode(SnapshotEntry.self,from:blob(s,1)),forKey:key)==nil else { throw LiteError.blocked("Snapshot con nomi Unicode equivalenti") }
            }
            return rows
        }
        return SavedPair(binding:header.0,dirty:header.1,verifiedAt:header.2,entries:entries)
    }
    func retiredBatches(matching binding:PairBinding,excluding configured:Set<UUID>)throws->[UUID] {
        guard try hasActiveBatch() else{return []}
        var ids=[UUID]()
        for row in try pending() where !configured.contains(row.pair) {
            guard try !batch(row.pair).isEmpty,let old=try self.binding(row.pair),
                  old==binding,old.sourcePath.utf8.elementsEqual(binding.sourcePath.utf8),
                  old.targetPath.utf8.elementsEqual(binding.targetPath.utf8),
                  try deferred(row.pair).isEmpty else{continue}
            ids.append(row.pair)
        }
        return ids
    }
    func replace(_ id:UUID,binding:PairBinding,entries:[String:SnapshotEntry],stoppedBatchBoot:String?=nil,allowStoppedBatch:Bool=false,retired:[UUID]=[])throws {
        batchAliases.removeValue(forKey:id)
        try transaction {
            // A fresh inventory supersedes stopped single-operation journals
            // as well as batches. Never retain a source proof for an uncertain
            // path or its descendants merely because metadata still matches.
            let isolated = try deferred(id)
            let single = try pending(id)
            let uncertain = isolated + (single.map { [$0] } ?? [])
            var unconfirmed=Set(uncertain.map{WindowsPathSafety.comparisonFold($0.path)})
            for owner in [id]+retired {
                let outstanding=try batch(owner)
                if owner==id && outstanding.isEmpty {continue}
                // A complete, explicit destination inventory may supersede
                // a stopped batch. Never publish staged content or grant
                // a source proof for a member merely observed in the scan.
                guard allowStoppedBatch,!outstanding.isEmpty,try self.binding(owner)==binding,
                      try isDirty(owner)==true,try pending(owner)==outstanding.first,
                      outstanding.allSatisfy({$0.safeToInspect(currentBoot:stoppedBatchBoot)})
                else{throw LiteError.blocked("Lotto precedente ancora in verifica")}
                unconfirmed.formUnion(outstanding.map{WindowsPathSafety.comparisonFold($0.path)})
                if owner==id {
                    guard outstanding.allSatisfy({entries[$0.path]?.sourceProof==nil}) else{
                        throw LiteError.blocked("Conferma lotto senza verifica")
                    }
                    try storeBatch(id,[])
                } else {
                    guard try deferred(owner).isEmpty else{throw failure()}
                    // Cascade only the obsolete snapshot and its stopped journal.
                    try statement("DELETE FROM lite_pair WHERE id=?"){s in
                        try bind(owner.uuidString,1,s);try done(s)
                        guard sqlite3_changes(db)==1 else{throw failure()}
                    }
                    batchAliases.removeValue(forKey:owner)
                }
            }
            try statement("INSERT INTO lite_pair VALUES(?,?,0,?) ON CONFLICT(id) DO UPDATE SET binding=excluded.binding,dirty=0,verified=excluded.verified"){s in
                try bind(id.uuidString,1,s);try bind(JSONEncoder().encode(binding),2,s)
                guard sqlite3_bind_double(s,3,Date().timeIntervalSince1970)==SQLITE_OK else { throw failure() }
                try done(s)
            }
            try clearPending(id)
            try statement("DELETE FROM lite_dirty_reason WHERE pair=?"){s in try bind(id.uuidString,1,s);try done(s)}
            try statement("DELETE FROM lite_deferred WHERE pair=?"){s in try bind(id.uuidString,1,s);try done(s)}
            try statement("DELETE FROM lite_entry WHERE pair=?"){s in try bind(id.uuidString,1,s);try done(s)}
            try statement("INSERT INTO lite_entry VALUES(?,?,?)"){s in
                let encoder=JSONEncoder()
                for (path,entry) in entries {
                    try bind(id.uuidString,1,s);try bind(path,2,s)
                    let foldedPath=WindowsPathSafety.comparisonFold(path)
                    let saved = unconfirmed.contains(where:{foldedPath==$0 || foldedPath.hasPrefix($0+"/")})
                        ? SnapshotEntry(target:entry.target,sourceProof:nil) : entry
                    try bind(encoder.encode(saved),3,s);try done(s)
                    guard sqlite3_reset(s)==SQLITE_OK,sqlite3_clear_bindings(s)==SQLITE_OK else { throw failure() }
                }
            }
        }
    }
    func capacities()throws->[DestinationCapacity] {
        try statement("SELECT payload FROM lite_capacity WHERE id=1"){s in
            let rc=sqlite3_step(s)
            if rc==SQLITE_DONE{return []}
            guard rc==SQLITE_ROW else{throw failure()}
            return try JSONDecoder().decode([DestinationCapacity].self,from:blob(s,0))
        }
    }
    func saveCapacities(_ values:[DestinationCapacity])throws {
        try statement("INSERT OR REPLACE INTO lite_capacity(id,payload) VALUES(1,?)"){s in
            try bind(JSONEncoder().encode(values),1,s);try done(s)
        }
    }
    /// An older executable cannot decode this deliberately incompatible
    /// legacy-pending payload. It therefore fails closed instead of silently
    /// clearing the first member and ignoring the rest of an in-flight batch.
    /// No format change is made to ordinary single-file pending records.
    private func batchGuard(_ id:UUID)->Data {
        Data(("MACSYNC-LITE-BATCH-V1:"+id.uuidString).utf8)
    }
    private func decodePending(_ id:UUID,_ data:Data)throws->MutationIntent {
        let rows=try batch(id)
        if let first=rows.first {
            guard data==batchGuard(id) else{
                throw LiteError.blocked("Protezione journal lotto non coerente")
            }
            return first
        }
        let intent=try JSONDecoder().decode(MutationIntent.self,from:data)
        guard intent.pair==id else{throw LiteError.blocked("Journal operazione non coerente")}
        return intent
    }
    func pending()throws->[MutationIntent] {
        try statement("SELECT pair,payload FROM lite_pending"){s in
            var rows:[MutationIntent]=[]
            while true{
                let rc=sqlite3_step(s)
                if rc==SQLITE_DONE{return rows}
                guard rc==SQLITE_ROW,let raw=sqlite3_column_text(s,0),
                      let id=UUID(uuidString:String(cString:raw)) else{throw failure()}
                rows.append(try decodePending(id,blob(s,1)))
            }
        }
    }
    /// Every outstanding member must be proved stopped, not just the
    /// representative pending row. Fail closed on orphaned batch guards.
    func requireStoppedWorkers(currentBoot:String?)throws {
        let rows=try pending()
        var batchIDs=Set<UUID>()
        if batchSchemaAvailable {
            batchIDs=try statement("SELECT pair FROM lite_batch"){s in
                var ids=Set<UUID>()
                while true {
                    let rc=sqlite3_step(s)
                    if rc==SQLITE_DONE{return ids}
                    guard rc==SQLITE_ROW,let raw=sqlite3_column_text(s,0),
                          let id=UUID(uuidString:String(cString:raw)) else{throw failure()}
                    ids.insert(id)
                }
            }
        }
        guard batchIDs.isSubset(of:Set(rows.map(\.pair))) else {
            throw LiteError.blocked("Journal lotto senza protezione coerente")
        }
        for row in rows {
            let members=try batch(row.pair)
            guard row.safeToInspect(currentBoot:currentBoot),
                  members.allSatisfy({$0.safeToInspect(currentBoot:currentBoot)}) else {
                throw LiteError.blocked("Processo precedente non confermato come terminato: riavviare il Mac")
            }
        }
    }
    func pending(_ id:UUID)throws->MutationIntent?{
        try statement("SELECT payload FROM lite_pending WHERE pair=?"){s in
            try bind(id.uuidString,1,s)
            let rc=sqlite3_step(s)
            if rc==SQLITE_DONE{return nil}
            guard rc==SQLITE_ROW else{throw failure()}
            return try decodePending(id,blob(s,0))
        }
    }
    private func storePendingPayload(_ id:UUID,_ data:Data)throws {
        try statement("INSERT OR REPLACE INTO lite_pending(pair,payload) VALUES(?,?)"){s in
            try bind(id.uuidString,1,s);try bind(data,2,s);try done(s)
        }
    }
    private func storePending(_ intent:MutationIntent)throws {
        try storePendingPayload(intent.pair,JSONEncoder().encode(intent))
    }
    private func clearPending(_ id:UUID)throws{
        try statement("DELETE FROM lite_pending WHERE pair=?"){s in try bind(id.uuidString,1,s);try done(s)}
    }
    func markQuiescent(_ id:UUID)throws {
        try requireNoBatch(id)
        guard var intent=try pending(id) else{return}
        intent.quiescent=true
        try storePending(intent)
    }
    func deferred(_ id:UUID)throws->[MutationIntent] {
        try statement("SELECT payload FROM lite_deferred WHERE pair=? ORDER BY path"){s in
            try bind(id.uuidString,1,s)
            var rows:[MutationIntent]=[]
            while true{
                let rc=sqlite3_step(s)
                if rc==SQLITE_DONE{return rows}
                guard rc==SQLITE_ROW else{throw failure()}
                rows.append(try JSONDecoder().decode(MutationIntent.self,from:blob(s,0)))
            }
        }
    }
    /// A quiescent but unresolved path is not a pending worker. Retain the
    /// exact intent and block only related paths; never discard its evidence.
    func deferPending(_ id:UUID)throws {
        try transaction {
            try requireNoBatch(id)
            guard let intent=try pending(id),intent.quiescent else{throw LiteError.blocked("Processo precedente non confermato come terminato")}
            try statement("INSERT OR REPLACE INTO lite_deferred(pair,path,payload) VALUES(?,?,?)"){s in
                try bind(id.uuidString,1,s);try bind(intent.path,2,s);try bind(JSONEncoder().encode(intent),3,s);try done(s)
            }
            try clearPending(id);try dirty(id,false)
        }
    }
    func promoteDeferred(_ intent:MutationIntent)throws {
        try transaction {
            try requireNoBatch(intent.pair)
            guard intent.quiescent,try pending(intent.pair)==nil else{throw LiteError.blocked("Operazione precedente ancora in corso")}
            try statement("DELETE FROM lite_deferred WHERE pair=? AND path=?"){s in
                try bind(intent.pair.uuidString,1,s);try bind(intent.path,2,s);try done(s)
                guard sqlite3_changes(db)==1 else{throw failure()}
            }
            try storePending(intent);try dirty(intent.pair,true,reason:"[DEFERRED_RETRY] \(intent.kind.rawValue): \(intent.path)")
        }
    }
    /// Durable in-flight batch only, not a queue of future sync events.
    /// The legacy pending row is a fail-closed guard for older binaries;
    /// the current reader exposes the first member and dirty remains true.
    func batch(_ id:UUID)throws->[MutationIntent] {
        guard batchSchemaAvailable else{return []}
        return try statement("SELECT payload FROM lite_batch WHERE pair=?"){s in
            try bind(id.uuidString,1,s)
            let rc=sqlite3_step(s)
            if rc==SQLITE_DONE{return []}
            guard rc==SQLITE_ROW else{throw failure()}
            let rows=try JSONDecoder().decode([MutationIntent].self,from:blob(s,0))
            guard !rows.isEmpty,rows.allSatisfy({$0.pair==id}) else{throw LiteError.blocked("Journal lotto non valido")}
            return rows
        }
    }
    func hasActiveBatch()throws->Bool {
        guard batchSchemaAvailable else{return false}
        return try statement("SELECT 1 FROM lite_batch LIMIT 1"){s in
            let rc=sqlite3_step(s)
            guard rc==SQLITE_ROW || rc==SQLITE_DONE else{throw failure()}
            return rc==SQLITE_ROW
        }
    }
    private func requireNoBatch(_ id:UUID)throws {
        guard try batch(id).isEmpty else{throw LiteError.blocked("Lotto precedente ancora in verifica")}
    }
    private func storeBatch(_ id:UUID,_ rows:[MutationIntent])throws {
        if rows.isEmpty {
            try statement("DELETE FROM lite_batch WHERE pair=?"){s in try bind(id.uuidString,1,s);try done(s)}
            try clearPending(id)
            try dirty(id,false)
        } else {
            try statement("INSERT OR REPLACE INTO lite_batch(pair,payload) VALUES(?,?)"){s in
                try bind(id.uuidString,1,s);try bind(JSONEncoder().encode(rows),2,s);try done(s)
            }
            try storePendingPayload(id,batchGuard(id))
            try dirty(id,true,reason:"[BATCH_PENDING] Lotto non ancora confermato; elementi=\(rows.count); primo percorso=\(rows[0].path)")
        }
    }
    /// Reserve capacity and persist ALL intents in a single FULL transaction
    /// before launching Rclone. No filesystem mutation is performed here.
    private func batchAliasIndex(_ id:UUID)throws->BatchAliasIndex {
        let version:Int64=try statement("PRAGMA data_version"){s in
            guard sqlite3_step(s)==SQLITE_ROW else{throw failure()}
            return sqlite3_column_int64(s,0)
        }
        if batchAliasVersion != version{
            batchAliases.removeAll()
            batchAliasVersion=version
        }
        if let index=batchAliases[id]{return index}
        guard let saved=try read(id),!saved.dirty else{
            throw LiteError.blocked("Snapshot non disponibile per il lotto")
        }
        let index=BatchAliasIndex()
        for path in saved.entries.keys {
            guard index.insert(path) else{throw LiteError.blocked("Snapshot con nomi Unicode equivalenti")}
        }
        batchAliases[id]=index
        batchAliasIndexBuilds+=1
        return index
    }
    func beginNewFileBatch(_ intents:[MutationIntent])throws {
        guard let first=intents.first else{throw MountedCopyError.invalidMapping}
        let id=first.pair
        let manifest=try RcloneNewFileBatch(intents.map{record in
            guard record.pair==id,record.kind == .copy,record.previous==nil,
                  !record.quiescent,record.bootSession==first.bootSession,
                  record.localWorkspace==first.localWorkspace,
                  let source=record.source,source.kind == .file,
                  exact(record.originalSourcePath ?? record.path,record.path) else {
                throw MountedCopyError.invalidMapping
            }
            return .init(path:record.path,size:source.size)
        })
        try transaction {
            try requireNoBatch(id)
            guard try pending(id)==nil,try deferred(id).isEmpty,
                  let binding=try self.binding(id),try isDirty(id)==false else {
                throw LiteError.blocked("Snapshot o operazioni precedenti non riconciliati")
            }
            if let workspace=first.localWorkspace {
                guard workspace.valid(for:binding) else{throw MountedCopyError.invalidMapping}
            }
            let index=try batchAliasIndex(id)
            for item in manifest.items {
                guard index.folded[WindowsPathSafety.comparisonFold(item.path)]==nil,
                      try entry(id,path:item.path)==nil else{throw MountedCopyError.destinationConflict}
            }
            var budget=try capacities()
            let volume=binding.target.volume
            for item in manifest.items {
                try DestinationCapacity.debit(&budget,key:DestinationCapacity.key(for:volume),network:volume.isNetworkVolume,amount:DestinationCapacity.charge(size:item.size))
            }
            try storeBatch(id,intents)
            try saveCapacities(budget)
        }
    }
    /// Caller may mark stopped only after proving the subprocess has exited.
    /// Recovery after a crash instead uses the existing kernel boot proof.
    func markBatchQuiescent(_ id:UUID)throws {
        try transaction {
            var rows=try batch(id)
            guard !rows.isEmpty else{throw LiteError.blocked("Lotto non presente")}
            for index in rows.indices {rows[index].quiescent=true}
            try storeBatch(id,rows)
        }
    }
    /// Caller must verify the live object/absence and source identity first.
    /// A nil entry means verified absence; no capacity credit is issued.
    func completeBatchMember(_ id:UUID,path:String,entry:SnapshotEntry?,event:LiteFileEvent?=nil,currentBoot:String?)throws {
        try completeBatchMembers(id, outcomes:[(path:path,entry:entry,event:event)],currentBoot:currentBoot)
    }
    /// Confirm only already-verified members. One FULL transaction per
    /// successful batch, rather than rewriting the entire journal per file.
    /// A crash before commit retains the original durable intents.
    func completeBatchMembers(_ id:UUID,outcomes:[(path:String,entry:SnapshotEntry?,event:LiteFileEvent?)],currentBoot:String?)throws {
        guard !outcomes.isEmpty else{return}
        try transaction {
            var rows=try batch(id)
            guard try isDirty(id)==true,try pending(id)==rows.first,
                  rows.allSatisfy({$0.safeToInspect(currentBoot:currentBoot)}) else{
                throw LiteError.blocked("Esito lotto non riconciliabile")
            }
            for outcome in outcomes {
                let path=outcome.path
                guard let index=rows.firstIndex(where:{exact($0.path,path)}),
                      try self.entry(id,path:path)==nil else{throw LiteError.blocked("Esito lotto non riconciliabile")}
                let intent=rows[index]
                if let entry=outcome.entry {
                    guard let source=intent.source,entry.target.kind == .file,
                          entry.sourceProof==source,source.metadataMatches(entry.target) else{
                        throw MountedCopyError.destinationChanging
                    }
                    if let event=outcome.event {
                        guard event.kind == .new,exact(event.path,path),event.bytes==entry.target.size else{
                            throw LiteError.blocked("Evento lotto incoerente")
                        }
                    }
                    try put(id,path,entry)
                } else if outcome.event != nil {
                    throw LiteError.blocked("Nessuna conferma per file assente")
                }
                if let event=outcome.event {try appendEvent(event)}
                rows.remove(at:index)
            }
            try storeBatch(id,rows)
        }
    }
    func beginMutation(_ intent:MutationIntent,capacities:[DestinationCapacity]?=nil)throws {
        try transaction {
            try requireNoBatch(intent.pair)
            guard try pending(intent.pair)==nil else{throw LiteError.blocked("Operazione precedente ancora in verifica")}
            try dirty(intent.pair,true,reason:"[MUTATION_PENDING] \(intent.kind.rawValue): \(intent.path)")
            try storePending(intent)
            if let capacities {try saveCapacities(capacities)}
        }
    }
    func dirty(_ id:UUID,_ value:Bool,reason:String="[UNKNOWN] Causa non registrata")throws {
        try statement("UPDATE lite_pair SET dirty=? WHERE id=?"){s in
            guard sqlite3_bind_int(s,1,value ? 1:0)==SQLITE_OK else { throw failure() }
            try bind(id.uuidString,2,s);try done(s)
            guard sqlite3_changes(db)==1 else { throw failure() }
        }
        if value {
            try statement("INSERT OR REPLACE INTO lite_dirty_reason(pair,reason,time) VALUES(?,?,?)"){s in
                try bind(id.uuidString,1,s);try bind(reason,2,s)
                guard sqlite3_bind_double(s,3,Date().timeIntervalSince1970)==SQLITE_OK else{throw failure()}
                try done(s)
            }
        } else {
            try statement("DELETE FROM lite_dirty_reason WHERE pair=?"){s in try bind(id.uuidString,1,s);try done(s)}
        }
    }
    func dirtyReason(_ id:UUID)throws->String? {
        try statement("SELECT reason,time FROM lite_dirty_reason WHERE pair=?"){s in
            try bind(id.uuidString,1,s)
            let rc=sqlite3_step(s)
            if rc==SQLITE_DONE{return nil}
            guard rc==SQLITE_ROW,let reason=sqlite3_column_text(s,0) else{throw failure()}
            return String(cString:reason)+"; registrato="+ISO8601DateFormatter().string(from:Date(timeIntervalSince1970:sqlite3_column_double(s,1)))
        }
    }
    func put(_ id:UUID,_ path:String,_ entry:SnapshotEntry)throws {
        let index=batchAliases[id]
        let wasPresent:Bool
        if index != nil{wasPresent=try self.entry(id,path:path) != nil}
        else{wasPresent=false}
        try statement("INSERT OR REPLACE INTO lite_entry VALUES(?,?,?)"){s in
            try bind(id.uuidString,1,s);try bind(path,2,s);try bind(JSONEncoder().encode(entry),3,s);try done(s)
        }
        if let index,!wasPresent,!index.insert(path){
            // Exact SQLite keys can be canonically equivalent in Swift.
            // Do not cache ambiguous state; the next full read fails closed.
            batchAliases.removeValue(forKey:id)
        }
    }
    func remove(_ id:UUID,_ path:String)throws {
        try statement("DELETE FROM lite_entry WHERE pair=? AND path=?"){s in try bind(id.uuidString,1,s);try bind(path,2,s);try done(s)}
        if sqlite3_changes(db)>0,let index=batchAliases[id],!index.remove(path){
            batchAliases.removeValue(forKey:id)
        }
    }
    func complete(_ id:UUID,path:String,entry:SnapshotEntry?,event:LiteFileEvent?=nil,capacities:[DestinationCapacity]?=nil)throws {
        try transaction {
            try requireNoBatch(id)
            if let intent=try pending(id),intent.path != path {throw LiteError.blocked("Percorso di completamento diverso dall'operazione registrata")}
            if let entry { try put(id,path,entry) }
            else { try remove(id,path) }
            if let event {try appendEvent(event)}
            if let capacities {try saveCapacities(capacities)}
            try clearPending(id)
            try dirty(id,false)
        }
    }
    func log(_ id:UUID,_ action:String,_ result:String)throws {
        try statement("INSERT INTO lite_history(time,pair,action,result) VALUES(?,?,?,?)"){s in
            guard sqlite3_bind_double(s,1,Date().timeIntervalSince1970)==SQLITE_OK else { throw failure() }
            try bind(id.uuidString,2,s);try bind(action,3,s);try bind(result,4,s);try done(s)
        }
        try exec("DELETE FROM lite_history WHERE id < (SELECT MAX(id)-10000 FROM lite_history)")
    }
}

public struct LiteFileEvent:Codable,Equatable,Sendable,Identifiable {
    public enum Kind:String,Codable,Sendable,CaseIterable {
        case new,updated,deleted,renamed,skipped,error
        public var title:String {
            switch self{case .new:return "Nuovi";case .updated:return "Aggiornati";case .deleted:return "Eliminati";case .renamed:return "Rettificati";case .skipped:return "Saltati";case .error:return "Errori"}
        }
    }
    public let id:UUID
    public let cycle:UUID
    public let kind:Kind
    public let path:String
    public let sourceRoot:String
    public let destinationRoot:String
    public let renamedPath:String?
    public let sourceRelativePath:String?
    public let bytes:Int64?
    public let message:String
    public let at:Date
    public init(cycle:UUID,kind:Kind,path:String,sourceRoot:String="",destinationRoot:String="",renamedPath:String?=nil,bytes:Int64?=nil,message:String="",sourceRelativePath:String?=nil){
        id=UUID();self.cycle=cycle;self.kind=kind;self.path=path;self.sourceRoot=sourceRoot;self.destinationRoot=destinationRoot;self.renamedPath=renamedPath;self.sourceRelativePath=sourceRelativePath;self.bytes=bytes;self.message=message;at=Date()
    }
    public var sourceURL:URL? { Self.safeURL(root:sourceRoot,path:renamedPath ?? sourceRelativePath ?? path) }
    public var destinationURL:URL? { Self.safeURL(root:destinationRoot,path:path) }
    private static func safeURL(root:String,path:String)->URL? {
        guard root.hasPrefix("/"),!path.isEmpty,!path.hasPrefix("/"),
            path.split(separator:"/",omittingEmptySubsequences:false).allSatisfy({!$0.isEmpty && $0 != "." && $0 != ".."}) else{return nil}
        return URL(fileURLWithPath:root).appendingPathComponent(path)
    }
}
/// Read-only, paginated history; never opens or changes mirror state.
public enum LiteFileHistory {
    public static func events(stateDirectory:URL,cycle:UUID,kind:LiteFileEvent.Kind,query:String="",offset:Int=0,limit:Int=100)throws->[LiteFileEvent]{
        let url=stateDirectory.appendingPathComponent("snapshot.sqlite3")
        guard FileManager.default.fileExists(atPath:url.path) else{return []}
        let db=try SnapshotDatabase(url,readOnly:true)
        return try db.events(cycle:cycle,kind:kind,query:query,offset:offset,limit:limit)
    }
    public static func expectedDestination(stateDirectory:URL,pair:MirrorPair)throws->DirectoryBinding?{
        let url=stateDirectory.appendingPathComponent("snapshot.sqlite3")
        guard FileManager.default.fileExists(atPath:url.path) else{return nil}
        let db=try SnapshotDatabase(url,readOnly:true)
        guard let binding=try db.binding(pair.id),binding.targetPath==pair.destination,binding.sourcePath==pair.source else{return nil}
        return binding.target
    }
}
