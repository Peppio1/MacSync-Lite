import Foundation

/// Effective throughput during copy batches only. Include time between
/// small files; exclude source scans, directory creation and deletions.
struct CopyAverage {
    private var elapsed:Double=0
    private var started:Double?
    private var confirmed:Int64=0
    private var current:Int64=0
    mutating func begin(at now:Double) { if started==nil {started=now} }
    mutating func sample(_ bytes:Int64,limit:Int64) {current=max(current,min(max(0,bytes),max(0,limit)))}
    mutating func finishFile(_ bytes:Int64) {confirmed+=max(0,bytes);current=0}
    mutating func failFile() {current=0}
    mutating func end(at now:Double) {
        if let started {elapsed+=max(0,now-started)}
        started=nil;current=0
    }
    func rate(at now:Double)->Double? {
        let duration=elapsed+(started.map{max(0,now-$0)} ?? 0)
        let bytes=Double(confirmed)+Double(current)
        guard duration>0.001,bytes>0 else{return nil}
        let rate=bytes/duration
        return rate.isFinite ? rate:nil
    }
}
