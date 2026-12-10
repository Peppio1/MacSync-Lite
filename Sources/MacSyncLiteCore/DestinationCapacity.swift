import Foundation
import Darwin

/// Capacity observations are made only during explicit/scheduled destination scans.
/// This is an estimate, not a reservation on a remote filesystem.
public struct DestinationCapacity:Codable,Equatable,Sendable {
    let key:String
    let network:Bool
    public let volume:String
    public let totalBytes:Int64
    public let measuredFreeBytes:Int64
    public var estimatedFreeBytes:Int64
    public let measuredAt:Date
    public var reserveBytes:Int64 {
        // ceil(total * 15/100), without overflowing Int64
        (totalBytes/100)*15+((totalBytes%100)*15+99)/100
    }
    public var measuredFreePercent:Double { 100*Double(measuredFreeBytes)/Double(totalBytes) }
    static func key(for volume:VolumeFingerprint)->String {
        // Same share mounted at a different Finder path keeps its budget.
        // Never expose the mount source (it may contain a user name) in logs/UI.
        if volume.isNetworkVolume,let share=volume.mountSource{return "network:"+share}
        return "local:"+volume.fileSystem+":"+volume.mountPath
    }
    static func measure(_ pair:BoundPair)throws->Self? {
        try measure(root:pair.target,volume:pair.binding.target.volume)
    }
    static func measure(root:URL,volume:VolumeFingerprint)throws->Self? {
        var fs=statfs()
        guard root.path.withCString({statfs($0,&fs)})==0 else{return nil}
        guard fs.f_blocks>0,fs.f_bsize>0 else{return nil}
        let (total,overflow)=UInt64(fs.f_blocks).multipliedReportingOverflow(by:UInt64(fs.f_bsize))
        let (available,freeOverflow)=UInt64(fs.f_bavail).multipliedReportingOverflow(by:UInt64(fs.f_bsize))
        guard !overflow,!freeOverflow,total<=UInt64(Int64.max),available<=total else{return nil}
        return Self(key:key(for:volume),network:volume.isNetworkVolume,
                    volume:volume.mountPath,totalBytes:Int64(total),measuredFreeBytes:Int64(available),
                    estimatedFreeBytes:Int64(available),measuredAt:Date())
    }
    static let overhead:Int64=64*1024
    static func charge(size:Int64)throws->Int64 {
        let (amount,overflow)=max(0,size).addingReportingOverflow(overhead)
        guard !overflow else{throw LiteError.blocked("Dimensione trasferimento non rappresentabile")}
        return amount
    }
    /// Do not double-spend a server disk exposed as different SMB shares.
    /// Without server-side disk identity, all SMB budgets are conservatively
    /// charged together. Distinct local volumes are independently budgeted.
    static func indices(_ rows:[Self],key:String,network:Bool)throws->[Int] {
        guard rows.contains(where:{$0.key==key && $0.network==network}) else {
            throw LiteError.blocked("Spazio destinazione non rilevato: eseguire Scansione destinazione")
        }
        return rows.indices.filter{network ? rows[$0].network:rows[$0].key==key}
    }
    static func debit(_ rows:inout [Self],key:String,network:Bool,amount:Int64)throws {
        let affected=try indices(rows,key:key,network:network)
        for i in affected {
            let item=rows[i]
            guard item.totalBytes>0,item.estimatedFreeBytes>=item.reserveBytes,
                  amount>=0,amount<=item.estimatedFreeBytes-item.reserveBytes else {
                throw LiteError.blocked("Riserva minima 15%: spazio stimato insufficiente su "+item.volume+". Eseguire Scansione destinazione dopo aver liberato spazio.")
            }
        }
        for i in affected {rows[i].estimatedFreeBytes-=amount}
    }
    static func releaseReplacement(_ rows:inout [Self],key:String,network:Bool,incoming:Int64,previous:Int64)throws {
        // Reclaim at most the logical size of the replaced file, never
        // increase the budget above its pre-copy value. Shrinks/deletions
        // may free real bytes, but only the next scan credits that space.
        let credit=min(max(0,incoming),max(0,previous))
        for i in try indices(rows,key:key,network:network) {
            rows[i].estimatedFreeBytes+=credit
        }
    }
}
