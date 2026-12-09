import SwiftUI
import AppKit
import MacSyncLiteCore

private struct Settings: Codable, Equatable {
    var pairs:[MirrorPair]=[]
    var mirror=false
    var rectify=false
    var auditEnabled=false
    var syncEnabled=false
    var audit=SyncSchedule(frequency:.weekly,interval:1,hour:9,minute:0,weekday:2)
    var sync=SyncSchedule.standard
}
private final class Cancellation: @unchecked Sendable {
    private let lock=NSLock()
    private var stopped=false
    func cancel(){lock.lock();stopped=true;lock.unlock()}
    func isCancelled()->Bool {lock.lock();defer{lock.unlock()};return stopped}
}
@MainActor private final class Model: ObservableObject {
    @Published var settings=Settings() {
        didSet {
            guard settings != oldValue else{return}
            save()
            if settings.audit != oldValue.audit || settings.auditEnabled != oldValue.auditEnabled {
                nextAudit=settings.auditEnabled ? settings.audit.next(after:Date()):nil
            }
            if settings.sync != oldValue.sync || settings.syncEnabled != oldValue.syncEnabled {
                nextSync=settings.syncEnabled ? settings.sync.next(after:Date()):nil
            }
        }
    }
    @Published var status="Pronto. Configurare le cartelle e avviare Verifica archivio."
    @Published var busy=false
    @Published var lastAudit:Date?
    @Published var lastSync:Date?
    @Published var nextAudit:Date?
    @Published var nextSync:Date?
    @Published var result:MirrorResult?
    @Published var ready=false
    @Published var updateMode=false
    private var updateSession:SignedUpdateSession?
    @Published var log:[String]=[]
    private let state=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("MacSync-Lite",isDirectory:true)
    private var appLock:ExclusiveArchiveLock?
    private var timer:Timer?
    private var cancel:Cancellation?
    init() {
        do {
            try FileManager.default.createDirectory(at:state,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            appLock=try ExclusiveArchiveLock(url:state.appendingPathComponent("application.lock"))
            let file=state.appendingPathComponent("settings.json")
            if FileManager.default.fileExists(atPath:file.path) {
                settings=try JSONDecoder().decode(Settings.self,from:Data(contentsOf:file))
            }
            ready=true
            let now=Date()
            nextAudit=settings.auditEnabled ? settings.audit.next(after:now):nil
            nextSync=settings.syncEnabled ? settings.sync.next(after:now):nil
            timer=Timer.scheduledTimer(withTimeInterval:1,repeats:true){[weak self] _ in
                Task { @MainActor in self?.tick() }
            }
        } catch { status=error.localizedDescription }
    }
    private func save(){
        guard appLock != nil else{return}
        do {try JSONEncoder().encode(settings).write(to:state.appendingPathComponent("settings.json"),options:.atomic)}
        catch{ready=false;status="Impossibile salvare la configurazione: "+error.localizedDescription}
    }
    func prepareUpdate(_ release:StableUpdateRelease) {
        guard ready,!busy,!updateMode else {
            status="Terminare la sincronizzazione o la verifica prima di aggiornare.";return
        }
        let installed=Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "0.1.0"
        let requested=String(release.tagName.dropFirst(release.tagName.hasPrefix("v") ? 1:0))
        guard release.isNewer(than:installed),
              SignedUpdatePolicy.accepts(installed:installed,requested:requested,offered:requested,channel:nil,asset:SignedUpdatePolicy.assetURL(version:requested)),
              Bundle.main.object(forInfoDictionaryKey:"MacSyncLiteProductionTrust") as? Bool == true else {
            status="Aggiornamento non autorizzato per questa versione.";return
        }
        updateMode=true;ready=false
        let directory=state
        status="Backup locale prima dell'aggiornamento…"
        DispatchQueue.global(qos:.utility).async {
            do {
                _=try LiteUpdateBackup.create(in:directory)
                DispatchQueue.main.async {
                    do {
                        let session=SignedUpdateSession(installed:installed,requested:requested)
                        self.updateSession=session
                        self.status="Aggiornamento in corso. Sincronizzazione sospesa fino al riavvio."
                        try session.start()
                    } catch {
                        self.status="Aggiornamento non avviato: "+error.localizedDescription+". Riavvia MacSync-Lite."
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.updateMode=false;self.ready=true
                    self.status="Backup aggiornamento non riuscito: "+error.localizedDescription
                }
            }
        }
    }
    func addPair(){settings.pairs.append(MirrorPair(source:"",destination:""))}
    func choose(_ id:UUID,source:Bool) {
        let panel=NSOpenPanel()
        panel.canChooseDirectories=true
        panel.canChooseFiles=false
        panel.allowsMultipleSelection=false
        panel.canCreateDirectories=false
        guard panel.runModal() == .OK,let url=panel.url,
              let i=settings.pairs.firstIndex(where:{$0.id==id}) else{return}
        // Changing a root creates a new mapping, never silently reuses its snapshot.
        let old=settings.pairs[i]
        settings.pairs[i]=MirrorPair(source:source ? url.resolvingSymlinksInPath().path:old.source,
                                     destination:source ? old.destination:url.resolvingSymlinksInPath().path)
        // New roots require explicit review before any unattended destructive action.
        settings.mirror=false
        settings.syncEnabled=false
        settings.auditEnabled=false
        status="Configurazione modificata. Eseguire una nuova verifica archivio."
    }
    func removePair(_ id:UUID){
        settings.pairs.removeAll{$0.id==id}
        settings.mirror=false;settings.syncEnabled=false;settings.auditEnabled=false
    }
    private func tick(){
        guard ready,!busy else{return}
        let now=Date()
        if let next=nextAudit,next<=now {
            nextAudit=settings.audit.nextSlot(after:next,completedAt:now)
            start(audit:true);return
        }
        if let next=nextSync,next<=now {
            nextSync=settings.sync.nextSlot(after:next,completedAt:now)
            start(audit:false)
        }
    }
    func start(audit:Bool){
        guard ready,!busy,!settings.pairs.isEmpty,settings.pairs.allSatisfy({!$0.source.isEmpty && !$0.destination.isEmpty}) else{
            if !busy {status="Configurare entrambe le cartelle di ogni coppia."};return
        }
        let cfg=settings, directory=state, flag=Cancellation()
        cancel=flag;busy=true;result=nil
        status=audit ? "Verifica archivio in corso…":"Sincronizzazione in corso…"
        DispatchQueue.global(qos:.utility).async {
            let outcome:Result<MirrorResult,Error>
            do {
                let engine=try MirrorEngine(stateDirectory:directory)
                let value=try audit ? engine.verifyArchive(cfg.pairs,cancelled:flag.isCancelled) :
                    engine.synchronize(cfg.pairs,mirrorEnabled:cfg.mirror,rectifyNames:cfg.rectify,cancelled:flag.isCancelled)
                outcome = .success(value)
            } catch {outcome = .failure(error)}
            DispatchQueue.main.async {
                self.busy=false;self.cancel=nil
                let now=Date()
                switch outcome {
                case .success(let value):
                    self.result=value
                    if audit {self.lastAudit=now;self.status="Verifica completata. Snapshot aggiornato."}
                    else {
                        self.lastSync=now
                        self.status=value.skippedUnstable>0 ? "Copie completate; file in modifica rimandati e cancellazioni sospese." : "Sincronizzazione completata."
                    }
                case .failure(let error):
                    self.status="Operazione sospesa: "+error.localizedDescription
                }
                self.log.insert(now.formatted(date:.abbreviated,time:.standard)+" — "+self.status,at:0)
                if self.log.count>100 {self.log.removeLast()}
                // Skip missed occurrences instead of a burst after sleep/long run.
                if let next=self.nextAudit,next<=now {self.nextAudit=self.settings.audit.nextSlot(after:next,completedAt:now)}
                if let next=self.nextSync,next<=now {self.nextSync=self.settings.sync.nextSlot(after:next,completedAt:now)}
            }
        }
    }
    func stop(){cancel?.cancel();status="Interruzione richiesta; attesa operazione filesystem…"}
}
private struct ScheduleEditor: View {
    @Binding var enabled:Bool
    @Binding var schedule:SyncSchedule
    var title:String
    var next:Date?
    var body:some View {
        VStack(alignment:.leading,spacing:8) {
            Toggle(title,isOn:$enabled)
            Picker("Frequenza",selection:$schedule.frequency){
                Text("Minuti").tag(SyncSchedule.Frequency.minutes)
                Text("Ore").tag(SyncSchedule.Frequency.hours)
                Text("Ogni giorno").tag(SyncSchedule.Frequency.daily)
                Text("Ogni settimana").tag(SyncSchedule.Frequency.weekly)
            }
            if schedule.frequency == .minutes || schedule.frequency == .hours {
                Stepper("Intervallo: \(schedule.interval)",value:$schedule.interval,in:1...(schedule.frequency == .minutes ? 59:23))
                    .onChange(of:schedule.frequency){_ in schedule.interval=min(schedule.interval,schedule.frequency == .hours ? 23:59)}
            } else {
                if schedule.frequency == .weekly {
                    Picker("Giorno",selection:$schedule.weekday){
                        ForEach(1...7,id:\.self){day in
                            Text(["Domenica","Lunedì","Martedì","Mercoledì","Giovedì","Venerdì","Sabato"][day-1]).tag(day)
                        }
                    }
                }
                HStack{
                    Stepper("Ora \(schedule.hour)",value:$schedule.hour,in:0...23)
                    Stepper("Minuti \(schedule.minute)",value:$schedule.minute,in:0...59)
                }
            }
            Text(next.map{"Prossimo: "+$0.formatted(date:.abbreviated,time:.shortened)} ?? "Non programmata").font(.caption).foregroundStyle(.secondary)
        }.padding(12)
    }
}
private struct Dashboard: View {
    @ObservedObject var model:Model
    @State private var confirmMirror=false
    @State private var confirmRename=false
    var body:some View {
        ScrollView{
            VStack(alignment:.leading,spacing:18){
                HStack{
                    Image(systemName:"arrow.triangle.2.circlepath").font(.system(size:32)).foregroundStyle(.blue)
                    VStack(alignment:.leading){Text("MacSync-Lite").font(.largeTitle.bold());Text("Mirroring incrementale a snapshot").foregroundStyle(.secondary)}
                    Spacer()
                    Text("v"+(Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "0.1.0")).font(.caption)
                }
                GroupBox("Stato e operazioni"){
                    VStack(alignment:.leading,spacing:10){
                        HStack{
                            if model.busy {ProgressView().controlSize(.small)}
                            Text(model.status).textSelection(.enabled)
                        }
                        HStack{
                            Button("Verifica archivio"){model.start(audit:true)}
                            Button("Sincronizza ora"){model.start(audit:false)}.buttonStyle(.borderedProminent)
                        }.disabled(!model.ready || model.busy)
                        if model.busy{Button("Interrompi"){model.stop()}}
                        if let r=model.result {
                            HStack{
                                metric("Sorgente",r.sourceEntries)
                                metric("Snapshot",r.destinationEntries)
                                metric("Copie",r.copied)
                                metric("Cartelle",r.createdDirectories)
                                metric("Eliminati",r.deleted)
                                metric("Rettificati",r.renamed)
                            }
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading).padding(10)
                }
                GroupBox("Cartelle sorgente → destinazione"){
                    VStack(alignment:.leading,spacing:12){
                        if model.settings.pairs.isEmpty{Text("Aggiungi una coppia di cartelle.").foregroundStyle(.secondary)}
                        ForEach(model.settings.pairs){pair in
                            VStack(alignment:.leading,spacing:8){
                                HStack{
                                    Text("Sorgente").frame(width:90,alignment:.leading)
                                    Text(pair.source.isEmpty ? "Non selezionata":pair.source).lineLimit(2).textSelection(.enabled)
                                    Spacer()
                                    Button("Scegli…"){model.choose(pair.id,source:true)}
                                }
                                HStack{
                                    Text("Destinazione").frame(width:90,alignment:.leading)
                                    Text(pair.destination.isEmpty ? "Non selezionata":pair.destination).lineLimit(2).textSelection(.enabled)
                                    Spacer()
                                    Button("Scegli…"){model.choose(pair.id,source:false)}
                                }
                                Button("Rimuovi coppia",role:.destructive){model.removePair(pair.id)}
                                Divider()
                            }
                        }
                        Button("Aggiungi coppia",action:model.addPair)
                        Text("Usare radici separate e dedicate. Non avviare MacSync originale sulle stesse cartelle.").font(.caption).foregroundStyle(.secondary)
                    }.padding(10).disabled(model.busy || !model.ready)
                }
                GroupBox("Pianificazione"){
                    HStack(alignment:.top,spacing:14){
                        ScheduleEditor(enabled:$model.settings.auditEnabled,schedule:$model.settings.audit,title:"Verifica completa",next:model.nextAudit)
                        Divider()
                        ScheduleEditor(enabled:$model.settings.syncEnabled,schedule:$model.settings.sync,title:"Sincronizzazione",next:model.nextSync)
                    }.disabled(model.busy || !model.ready)
                }
                GroupBox("Sicurezza"){
                    VStack(alignment:.leading,spacing:8){
                        Toggle("Cancellazioni speculari",isOn:Binding(get:{model.settings.mirror},set:{v in if v{confirmMirror=true}else{model.settings.mirror=false}}))
                        Toggle("Rettifica automatica nomi incompatibili sulla sorgente",isOn:Binding(get:{model.settings.rectify},set:{v in if v{confirmRename=true}else{model.settings.rectify=false}}))
                        Text("Le verifiche complete leggono anche la destinazione. Le sincronizzazioni leggono la sorgente e verificano soltanto i percorsi da modificare. Una scansione incompleta o una cancellazione massiva blocca le operazioni rischiose.").font(.caption).foregroundStyle(.secondary)
                    }.padding(10).disabled(model.busy || !model.ready)
                }
                GroupBox("Attività recenti"){
                    VStack(alignment:.leading,spacing:5){
                        if model.log.isEmpty{Text("Nessuna operazione nella sessione.").foregroundStyle(.secondary)}
                        ForEach(Array(model.log.enumerated()),id:\.offset){_,line in Text(line).font(.caption).textSelection(.enabled)}
                    }.frame(maxWidth:.infinity,alignment:.leading).padding(10)
                }
            }.padding(20)
        }.frame(minWidth:760,minHeight:620)
        .alert("Attivare il mirroring?",isPresented:$confirmMirror){
            Button("Annulla",role:.cancel){}
            Button("Attiva",role:.destructive){model.settings.mirror=true}
        } message:{Text("I file e le cartelle non più presenti nella sorgente verranno eliminati dalla destinazione. La destinazione deve essere dedicata. Mantieni un backup indipendente.")}
        .alert("Rettificare i nomi sulla sorgente?",isPresented:$confirmRename){
            Button("Annulla",role:.cancel){}
            Button("Attiva"){model.settings.rectify=true}
        } message:{Text("I nomi incompatibili con Windows verranno modificati esclusivamente sulla sorgente secondo le regole MacSync. Le collisioni restano bloccate.")}
    }
    private func metric(_ label:String,_ value:Int)->some View {
        VStack(alignment:.leading){Text("\(value)").font(.title2.monospacedDigit());Text(label).font(.caption).foregroundStyle(.secondary)}.frame(maxWidth:.infinity,alignment:.leading)
    }
}
@main @MainActor struct LiteApp:App {
    @StateObject private var model=Model()
    @StateObject private var updates=SoftwareUpdateController()
    private var updatesConfigured:Bool { Bundle.main.object(forInfoDictionaryKey:"MacSyncLiteProductionTrust") as? Bool == true }
    var body:some Scene {
        WindowGroup("MacSync-Lite"){
            VStack(spacing:0){
                Dashboard(model:model)
                HStack{
                    Toggle("Controllo aggiornamenti automatico",isOn:Binding(get:{updates.automatic},set:{updates.setAutomatic($0)})).disabled(!updatesConfigured || model.updateMode)
                    Spacer()
                    Text(updates.status).font(.caption).lineLimit(2)
                    Button("Verifica aggiornamenti"){updates.check()}.disabled(!updatesConfigured || model.busy || model.updateMode || updates.checking)
                    if updates.available != nil {
                        Button("Aggiorna…"){updates.showAvailable()}.disabled(model.busy || model.updateMode)
                    }
                }.padding(12)
            }.task {
                updates.onPrepareSignedUpdate={release in
                    model.prepareUpdate(release)
                    if model.updateMode {updates.stop()}
                }
                if updatesConfigured {updates.start()}
            }
        }
        .commands {
            CommandGroup(after:.appInfo){
                Button("Verifica aggiornamenti…"){updates.check()}.disabled(!updatesConfigured || model.busy || model.updateMode || updates.checking)
            }
        }
        MenuBarExtra("MacSync-Lite",systemImage:"arrow.triangle.2.circlepath"){
            Text(model.status)
            Button("Verifica archivio"){model.start(audit:true)}.disabled(model.busy || !model.ready)
            Button("Sincronizza ora"){model.start(audit:false)}.disabled(model.busy || !model.ready)
            if model.busy {Button("Interrompi"){model.stop()}}
            Divider()
            Button("Verifica aggiornamenti…"){updates.check()}.disabled(!updatesConfigured || model.busy || model.updateMode || updates.checking)
            Button("Esci"){NSApplication.shared.terminate(nil)}.disabled(model.busy)
        }
    }
}
