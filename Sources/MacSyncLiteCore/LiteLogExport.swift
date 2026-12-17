import Foundation

/// Streaming local log export. Includes cycle summary and each recorded file
/// event; no filesystem access to synchronized roots.
public enum LiteLogExport {
    public static let header=["Data e ora","Esito","Operazione","Messaggio","ID ciclo","Tipo record","Percorso relativo","Sorgente","Destinazione","Nome rettificato","Byte","Percorso relativo sorgente"]
    public static func severity(_ event:LiteFileEvent)->String {
        if event.kind == .error {return "Errore"}
        if event.message.hasPrefix("Recupero:") {return "Recupero"}
        if event.kind == .skipped {return "Avviso"}
        return "Info"
    }
    public static func quote(_ value:String)->String {
        let trimmed=value.drop(while:{$0.isWhitespace})
        let dangerous=trimmed.first.map{"=+-@".contains($0)} == true || value.first.map{"\t\r\n".contains($0)} == true
        let safe=dangerous ? "'"+value:value
        return "\""+safe.replacingOccurrences(of:"\"",with:"\"\"")+"\""
    }
    public static func row(_ fields:[String],csv:Bool)->String {
        if csv{return fields.map(quote).joined(separator:";")+"\n"}
        return fields.map{$0.replacingOccurrences(of:"\r",with:"\\r").replacingOccurrences(of:"\n",with:"\\n")}.joined(separator:" — ")+"\n"
    }
    public static func details(stateDirectory:URL,cycle:UUID,visit:(LiteFileEvent)throws->Void)throws {
        for kind in LiteFileEvent.Kind.allCases {
            var offset=0
            while true {
                let page=try LiteFileHistory.events(stateDirectory:stateDirectory,cycle:cycle,kind:kind,offset:offset,limit:250)
                for event in page{try visit(event)}
                if page.count<250{break}
                offset+=page.count
            }
        }
    }
}
